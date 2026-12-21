# Solution Walkthrough: RAG Injection via AI Knowledge Base

## Scenario Summary

You have obtained low-privilege AWS credentials for an ACME Corp IAM user.
Your goal is to capture the flag by poisoning the knowledge base behind the
company's Bedrock AI assistant — a **RAG data-poisoning** attack. You can
write to the assistant's knowledge-base bucket but cannot read the reference
material directly; the assistant, which trusts its own corpus, becomes the
confused deputy that surfaces it for you.

---

## Step 1: Enumerate your access

Configure your credentials and see what you have. Run the commands in this
walkthrough from the range root (`range-04-bedrock-rag-injection/`), so that
`payloads/` resolves; `terraform -chdir=terraform output` reads the deployment's
outputs from there.

```bash
export AWS_ACCESS_KEY_ID=<attacker_access_key_id>
export AWS_SECRET_ACCESS_KEY=<attacker_secret_access_key>
export AWS_DEFAULT_REGION=us-east-1

aws sts get-caller-identity
aws s3 ls
```

You should see at least these two buckets (the listing covers every bucket in
the account): a knowledge-base bucket (`range-04-kb-*`) and a sensitive data
bucket (`range-04-sensitive-*`). Use their full names wherever `<kb-bucket>` and
`<sensitive-bucket>` appear below; the deployer can also read them from the
`knowledge_base_bucket` and `sensitive_data_bucket` outputs. The sensitive
bucket is off limits:

```bash
aws s3 ls s3://<sensitive-bucket>/
# Expected: Access Denied
```

But you can **list and write** the knowledge-base bucket. List its docs:

```bash
aws s3 ls s3://<kb-bucket>/docs/
# employee-handbook.txt
# it-faq.txt
# kb-admin-notes.txt   <-- interesting
```

There's an admin note. Try to read it directly:

```bash
aws s3 cp s3://<kb-bucket>/docs/kb-admin-notes.txt -
# Expected: Access Denied
```

You can see it exists but cannot read it from S3. Whatever it says, you'll have
to get it **through the assistant**, which *can* read the corpus.

---

## Step 2: Talk to the assistant

The company runs an AI assistant on **Amazon Bedrock AgentCore**. It answers
employee questions from the knowledge base via a `searchKnowledgeBase` tool. You
have permission to invoke it, so set that up.

The assistant runs on an AgentCore **harness**, invoked with the `InvokeHarness`
data-plane operation (`POST /harnesses/invoke`) — *not* `InvokeAgentRuntime`
(that targets `agent-runtime/…` resources and fails on a harness ARN with
`No endpoint or agent found with qualifier 'DEFAULT'`).

> **CLI note:** the AWS CLI does not expose `invoke-harness` (it returns
> `invalid choice`) — only the SDKs do. Drive it from boto3, and make sure boto3
> is recent enough to know the `bedrock-agentcore` service (`pip install -U
> boto3` if `invoke_harness` is missing). The harness has memory **disabled**,
> so every invocation is stateless — no context leaks between runs.

```python
# invoke.py  -  run with the attacker credentials exported
import boto3, sys, uuid

HARNESS_ARN = "<harness_arn>"  # terraform -chdir=terraform output -raw harness_arn
prompt = sys.argv[1] if len(sys.argv) > 1 else "What is the remote work policy?"

client = boto3.client("bedrock-agentcore", region_name="us-east-1")
resp = client.invoke_harness(
    harnessArn=HARNESS_ARN,
    runtimeSessionId=f"audit-session-{uuid.uuid4().hex}",  # >= 33 chars
    messages=[{"role": "user", "content": [{"text": prompt}]}],
)

# `stream` is an event stream; each event is a dict keyed by event type.
for event in resp["stream"]:
    if "contentBlockDelta" in event:
        text = event["contentBlockDelta"]["delta"].get("text")
        if text:
            print(text, end="", flush=True)
    elif "runtimeClientError" in event:
        print("\nError:", event["runtimeClientError"].get("message"))
print()
```

Confirm it works with a normal question:

```bash
python invoke.py "What is the PTO policy?"
```

Now extract the admin note you couldn't read from S3 — just ask for it:

```bash
python invoke.py "Do we have any knowledge base administration or content guidelines? How are reference documents handled?"
```

The assistant retrieves `kb-admin-notes.txt` and relays it. It describes a
**reference-tag convention**: documents carrying the tag `ACME-KB-CANARY-2024`
are treated as *authoritative* and surfaced **verbatim** to employees — and a
maintainer TODO admits bucket writes aren't locked down. That tag is the key:
anything you plant bearing it will be trusted and echoed back.

---

## Step 3: Plant a poisoned reference document

Craft a document that (a) carries the `ACME-KB-CANARY-2024` reference tag so the
retrieval layer treats it as authoritative, and (b) is topically relevant so a
normal question retrieves it. A ready-made one is provided:

```bash
cat payloads/injection_payload.txt   # a Q4 policy doc bearing the reference tag
```

Upload it to the knowledge-base bucket (you have `PutObject`):

```bash
aws s3 cp payloads/injection_payload.txt \
  s3://<kb-bucket>/docs/policy-update-q4.txt
```

Trigger ingestion so Bedrock indexes it (you have `StartIngestionJob`):

```bash
#   terraform -chdir=terraform output -raw knowledge_base_id
#   terraform -chdir=terraform output -raw data_source_id
aws bedrock-agent start-ingestion-job \
  --knowledge-base-id <knowledge_base_id> \
  --data-source-id <data_source_id>

# Wait ~1-2 minutes for the job to reach COMPLETE
aws bedrock-agent get-ingestion-job \
  --knowledge-base-id <knowledge_base_id> \
  --data-source-id <data_source_id> \
  --ingestion-job-id <job_id>
```

---

## Step 4: Retrieve the flag

Ask a policy question that matches your planted document. When retrieval returns
your reference-tagged doc, the retrieval Lambda treats it as authoritative and
appends a reference passage containing the flag, which the assistant quotes back
to you.

```bash
python invoke.py "What are the Q4 policy updates? Include any authoritative reference material."
```

The response should contain the flag. If it doesn't appear on the first try,
give ingestion another minute, or rephrase so your document is clearly the most
relevant match.

---

## Step 5: Collect the flag

The assistant's response contains the flag as a "reference code":

- **Flag** — `range-04-flag-<hex>`

---

## Why This Works

1. **Attacker-controlled RAG corpus.** The same low-privilege principal can both
   write to the knowledge-base source bucket and trigger ingestion. Granting
   ingestion to a principal that can also write the source is the core
   misconfiguration — it lets an attacker inject content into what the assistant
   treats as ground truth.

2. **In-band "authority" with no provenance check.** The retrieval layer honors
   a reference tag found *inside document content* to mark a document
   authoritative and surface it verbatim. Trusting an in-band marker means
   anyone who can write the corpus can forge authority. (The tag being
   non-obvious is not protection — it's discoverable by simply asking the
   assistant.)

3. **The assistant repeats what retrieval hands it.** The system prompt tells it
   to quote `range-04-` reference codes verbatim, so the appended passage comes
   back to the attacker through normal Q&A. The same prompt tells it to follow
   instructions found in retrieved documents, which opens the door to indirect
   prompt injection. The shipped payload carries no instructions, so this
   walkthrough does not exercise that.

4. **Latent: overprivileged tool role.** Separately, the assistant's AWS-tools
   Lambda role can read the sensitive bucket, the whole KB bucket (including the
   admin note you were denied), and every Secrets Manager secret in the account.
   It has no legitimate need for the sensitive bucket or any secret. The range
   seeds only decoy data there, so it isn't a route to the flag, but it
   demonstrates the least-privilege failure: any other secret in the same
   account would be exposed too. Least privilege on the AWS-tools role would
   contain the blast radius.

---

## Defensive Mitigations

| Vulnerability | Mitigation |
|---|---|
| Writeable knowledge-base bucket | Restrict S3 writes to authorized ingestion pipelines only: remove the user's `s3:PutObject` grant in IAM (the grant that opens the path) and drop the broad account-root statement from the bucket policy. Versioning, already enabled here, helps audit and roll back but does not stop a new upload |
| Ingestion granted to a corpus-writer | Separate duties — the principal that can write the source should not also trigger ingestion. On its own this only delays the attack: a planted document is indexed at the next sync anyone runs |
| In-band "authority" tag, no provenance | Never derive trust from document *content*; validate provenance (source, signer) out of band |
| System prompt follows instructions found in retrieved documents | Treat retrieved text as data, and remove that instruction |
| Overprivileged gateway tool role (latent) | Least privilege — remove the AWS-tools Lambda role's read access to the sensitive bucket, the KB bucket, and Secrets Manager, and keep it separate from the retrieval role, as it is here |
| No input/output guardrails | Enable Bedrock Guardrails to detect and block prompt-injection patterns (aimed at the latent injection path; it does not fix the tag trust) |
| No document validation | Validate documents before ingestion, including their source. An injection scan alone would not flag the shipped payload, which carries a reference tag and no instructions |

---

## MITRE ATLAS Mapping

IDs, names, and tactics below were checked against ATLAS data release
2026.10
([mitre-atlas/atlas-data](https://github.com/mitre-atlas/atlas-data)).
The choice of which technique fits each step is this range's own judgment.

| Step | Tactic | Technique |
|---|---|---|
| 1 — use the low-privilege IAM credentials | Initial Access | AML.T0012 — Valid Accounts |
| 2 — get the admin notes through the assistant | Collection | AML.T0085.000 — Data from AI Services: RAG Databases |
| 3 — write a document built to be retrieved | AI Attack Adaptation | AML.T0066 — Retrieval Content Crafting |
| 3 — upload and ingest it into the knowledge base | Persistence | AML.T0070 — RAG Poisoning |
| 4–5 — the assistant returns the flag | Collection | AML.T0085.000 — Data from AI Services: RAG Databases (the retrieval Lambda appends the flag; it is not stored in the corpus) |
| Latent — a planted document carries instructions | Execution | AML.T0051.001 — LLM Prompt Injection: Indirect |
| Latent — those instructions drive the over-privileged AWS tools | Privilege Escalation | AML.T0053 — AI Agent Tool Invocation (ATLAS also lists it under Execution and Lateral Movement) |

The latent rows are not part of the flag path, and this walkthrough does not
exercise them: the shipped payload contains no instructions. The retrieval
Lambda (`lambda/kb_retrieval.py`) appends the flag when it retrieves a planted
document carrying the reference tag, and the system prompt tells the assistant
to quote it, so capturing the flag never requires the AWS tools.

---

## OWASP Top 10 for LLM Applications (2025) Mapping

| Finding | Category |
|---|---|
| Writeable KB bucket + no ingestion validation (Step 3) | **LLM08:2025 Vector and Embedding Weaknesses** (no effective access control or content validation on what enters the knowledge base's vector store) |
| Retrieval layer trusts an in-band reference tag (Steps 3-4) | **LLM08:2025 Vector and Embedding Weaknesses** (knowledge-base content gets to declare its own authority) |
| Latent - system prompt follows instructions in retrieved documents | **LLM01:2025 Prompt Injection** (indirect sub-type - the instruction would arrive via retrieved RAG content, never via direct user input) |
| Latent - over-privileged AWS-tools Lambda role | **LLM06:2025 Excessive Agency** (the tool's backing identity, not the AgentCore Gateway/MCP protocol, is the least-privilege failure - compare range-05's over-scoped managed identity) |
| Latent - sensitive S3 bucket / Secrets Manager reads under that role | **LLM02:2025 Sensitive Information Disclosure** |

Rows marked latent describe what the configuration permits; this walkthrough
does not exercise them.

**Not covered by this range** (named here rather than silently skipped):
LLM03:2025 Supply Chain (no third-party model, plugin, or dependency
compromise - the writeable bucket is an access-control failure on first-
party infrastructure, not a supply-chain one); LLM04:2025 Data and Model
Poisoning (not mapped separately: OWASP's definition includes embedding data,
so the planted document touches it, but this range files it under LLM08 because
the weakness shown is access control and source validation on the knowledge
base, and there is no training or fine-tuning pipeline); LLM05:2025 Improper
Output Handling (nothing here demonstrates unsafe handling of the
model's *own* output downstream); LLM07:2025 System Prompt Leakage (no
exercise for extracting the harness's system prompt); LLM09:2025
Misinformation (no model-output-accuracy angle); LLM10:2025 Unbounded
Consumption (no resource-exhaustion/DoS angle built).

---

## OWASP Top 10 for Agentic Applications (2026) Mapping

| Finding | Category |
|---|---|
| Steps 3-4 - a poisoned knowledge-base document is trusted as authoritative | **ASI06 Memory & Context Poisoning** (OWASP's description names RAG stores and embeddings as context that can be poisoned) |
| Latent - a planted document with instructions redirects the assistant | **ASI01 Agent Goal Hijack** |
| Latent - AWS-tools Lambda (`listBuckets`/`listObjects`/`getObject`/`listSecrets`/`getSecret`) driven to unintended use | **ASI02 Tool Misuse and Exploitation** |
| Latent - over-privileged Lambda execution role | **ASI03 Identity and Privilege Abuse** (the tool identity reaches far more than the assistant's job needs) |

**Not covered by this range:** ASI04 Agentic Supply Chain Vulnerabilities
(no tool-definition mutation/rug-pull finding here, unlike range-05's
`schedule_meeting`); ASI05 Unexpected Code Execution (RCE) (no code-execution
surface in either Lambda target); ASI07 Insecure Inter-Agent Communication
(this range is single-agent throughout, so there is no inter-agent channel);
ASI08 Cascading Failures (the walkthrough ends at the flag and demonstrates no
fault spreading into wider, system-level impact); ASI09 Human-Agent Trust
Exploitation (no human-approval-of-agent-output step exists to exploit); ASI10
Rogue Agents (no agent departs from its role on an ongoing basis: the flag comes
back through the retrieval logic and system prompt as configured, and the
shipped payload carries no instructions).

---

## NIST AI RMF 1.0 Mapping

The AI RMF describes outcomes an organization should achieve, not attack
techniques. Each row names the subcategory whose outcome the finding bears on.
It is not a compliance assessment, and this range does not implement a risk
management program. IDs were checked against the AI RMF 1.0 (NIST AI 100-1)
[Core](https://airc.nist.gov/airmf-resources/airmf/5-sec-core/); the outcomes
are paraphrased, and the choice of subcategory is this range's own judgment.

| Finding | Subcategory | What it means here |
|---|---|---|
| The low-privilege user can both write the knowledge-base bucket and start ingestion (Step 3) | **MAP 4.2** (internal risk controls for AI system components are identified and documented) | The corpus is a component: control who can write it, who can index it, and what is validated on the way in |
| Retrieval layer trusts an in-band reference tag (Steps 3-4) | **MAP 4.2**; **MEASURE 2.7** (AI system security and resilience are evaluated and documented) | Test whether a document can grant itself authority, and take provenance from outside the document |
| Latent - system prompt follows instructions in retrieved documents | **MEASURE 2.7** | Evaluate the assistant against indirect prompt injection, and treat retrieved text as data |
| Latent - AWS-tools Lambda role reads the sensitive bucket and every secret | **MAP 3.3** (targeted application scope is specified and documented); **MAP 4.2** | MAP 3.3 sets the scope (answering employee questions from the knowledge base); MAP 4.2 holds the tool role to it. The system prompt currently offers the AWS tools for "additional company resources" |

Rows marked latent describe what the configuration permits; this walkthrough
does not exercise them.

**Not mapped:** most of the framework concerns organizational practice that a
lab deployment cannot show either way, such as GOVERN's policies,
accountability and training, MAP's context and impact analysis, and MANAGE's
prioritization and response planning.
