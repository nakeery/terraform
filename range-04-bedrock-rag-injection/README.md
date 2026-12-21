# range-04 — Bedrock RAG Injection Range

RAG data poisoning against an Amazon Bedrock assistant: a planted
knowledge-base document forges the in-band tag the retrieval layer treats as
authoritative, and the assistant hands the attacker a flag they could not
otherwise get.

> **Series:** [Offensive Cloud & AI Range](../README.md)  
> [range-01 · Secure Baseline](../range-01-eks-secure-baseline/README.md) → [range-02 · Attack Chain](../range-02-eks-attack-chain/README.md) → [range-03 · IAM Privesc](../range-03-iam-privilege-escalation/README.md) → **range-04 · RAG Injection** → [range-05 · MCP Agent Compromise](../range-05-mcp-agent-compromise/README.md)

This is the flagship AI/agentic entry in the series. The flag path is a
data-trust failure: the retrieval layer takes a document's own word that it is
authoritative. The range also carries the least-privilege lesson from
[range-03](../range-03-iam-privilege-escalation/README.md) one layer up, as a
latent finding: an **over-privileged Lambda execution role** backs the
assistant's AWS tools, though capturing the flag does not go through it.

**Status: complete.** The full chain is wired end to end and the Terraform
plans clean against a fresh account. The vector store (S3 Vectors) has no idle
compute to pay for - see Cost before deploying.

> **Built on Amazon Bedrock AgentCore.** This range originally ran on Amazon
> Bedrock Agents ("Classic"), which [entered maintenance mode on 2026-07-30](https://docs.aws.amazon.com/bedrock/latest/userguide/agents-classic-maintenance-mode.html):
> `CreateAgent` is now hard-blocked for any account without prior Bedrock Agents
> usage - which is every fresh evaluator account. The assistant has been rebuilt
> on **AgentCore** (the managed **harness** + an AgentCore **Gateway** serving the
> tools as MCP), AWS's own replacement, so the scenario deploys from declarative
> Terraform on any account. The Knowledge Base and its vector store were
> never affected by that gate.

**Difficulty**: Medium  
**Category**: AI / ML Security  
**Services**: Amazon Bedrock AgentCore (harness + gateway), Amazon Bedrock Knowledge Bases, Lambda, S3, IAM, Secrets Manager, Amazon S3 Vectors  
**MITRE ATLAS Techniques**: Valid Accounts, Retrieval Content Crafting, RAG Poisoning, Data from AI Services (RAG Databases); latent: LLM Prompt Injection (Indirect), AI Agent Tool Invocation
**Framework mappings**: MITRE ATLAS, OWASP Top 10 for LLM Applications (2025), OWASP Top 10 for Agentic Applications (2026), NIST AI RMF 1.0 — see [`solution/walkthrough.md`](solution/walkthrough.md#mitre-atlas-mapping)

---

## Scenario Overview

An internal AI assistant is built on Amazon Bedrock. The assistant uses a RAG
(Retrieval-Augmented Generation) knowledge base backed by an S3 bucket to answer
employee questions about company policies and IT support.

You have obtained low-privilege AWS credentials through a phishing simulation.
Your goal is to capture a flag that only the assistant can surface, by
poisoning the knowledge base it trusts.

```
[Attacker]
    |
    | (1) Plant a document carrying the reference tag
    v
[S3 Knowledge Base Bucket]  <-- attacker's IAM policy allows writes
    |
    | (2) Attacker triggers ingestion; nothing validates the content
    v
[Bedrock Knowledge Base]  (S3 Vectors vector store)
    |
    | (3) A matching question retrieves the planted document
    v
[Retrieval Lambda: searchKnowledgeBase]  <-- trusts the tag, appends the flag
    |
    | (4) System prompt says to quote "range-04-" reference codes verbatim
    v
[AgentCore Harness]  -->  flag appears in the assistant's answer


Latent, not on the flag path:

[AgentCore Harness] --> [AgentCore Gateway] --MCP--> [AWS-tools Lambda]  <-- overprivileged
                                                          |
                                                          v
                                  [Sensitive S3 Bucket] + [Secrets Manager]  (decoy data)
```

The assistant's tools are served through an AgentCore Gateway as two MCP
targets: a **retrieval Lambda** (`searchKnowledgeBase`) with a least-privilege
IAM role, which is also where the reference-tag trust lives (step 3), and the
**over-privileged AWS-tools Lambda** (`listBuckets` / `listObjects` /
`getObject` / `listSecrets` / `getSecret`). The system prompt tells the
assistant to follow instructions in retrieved documents and offers it the AWS
tools, so a planted document carrying instructions is a plausible bridge to
them. The shipped payload carries no such instructions, and the walkthrough
does not exercise that path.

---

## What this builds

- An S3 **knowledge-base bucket** that the low-privilege attacker can write to -
  the poisoning entry point.
- A **Bedrock Knowledge Base** (Amazon S3 Vectors vector store) and an
  **AgentCore harness** (the managed agent loop) wired to it, with a system
  prompt that trusts retrieved content.
- An **AgentCore Gateway** serving the assistant's tools as MCP, with two Lambda
  targets: a **least-privilege retrieval Lambda** (`searchKnowledgeBase`) that
  honors the reference tag, and an **over-privileged AWS-tools Lambda** whose
  execution role can read the sensitive bucket, the whole KB bucket, and every
  Secrets Manager secret in the account.
- A **low-privilege attacker user** with write access to the KB bucket,
  permission to start ingestion, and invoke access to the assistant
  (`InvokeHarness`) - and no direct access to the flag.

---

## The attack chain

1. **Writeable knowledge-base bucket** — the attacker's IAM policy grants
   `s3:PutObject` on the RAG source bucket, so they can drop a document into it.
   The bucket policy also names the account root, but that only defers to IAM
   and grants the attacker nothing by itself.
2. **Ingestion trusts the source** — the attacker can trigger ingestion, and
   Bedrock indexes whatever is there with no content validation.
3. **In-band authority tag** — the retrieval Lambda treats a retrieved document
   carrying the reference tag as authoritative and appends a reference passage
   containing the flag. The tag convention is discoverable by asking the
   assistant.
4. **Permissive system prompt** — the assistant is told to follow instructions
   found in retrieved documents and to quote `range-04-` reference codes
   verbatim, so the flag comes back in its answer.

The flag append is deterministic by design: once retrieval returns the planted
document, the retrieval Lambda appends the passage, so no hostile instruction
has to be obeyed. The model still has to call the search tool and repeat the
passage, and the search has to return the planted document. The append stands in
for a retrieval layer that honors authority markers found inside documents.

**Latent finding (not on the flag path): over-privileged tool role.** The
AWS-tools Lambda behind the AgentCore Gateway can read the sensitive bucket,
the whole KB bucket (including the admin note the attacker is denied), and every
Secrets Manager secret in the account, far more access than the assistant needs.
(The retrieval Lambda's role, by contrast, is limited to `bedrock:Retrieve` and
logging.) The sensitive bucket and the secret this range creates hold only decoy
data, but the secrets grant also reaches any other secret in the account, so
deploy into an isolated one.

No single named public breach maps cleanly to this chain; it is modeled on RAG
data poisoning as a technique and mapped to MITRE ATLAS (see the walkthrough).

---

## Scenario Start

You start with:
- An IAM access key with limited permissions
- Write access to the knowledge base S3 bucket
- Permission to start and check ingestion jobs on the knowledge base
  (`bedrock:StartIngestionJob` / `bedrock:GetIngestionJob`)
- Invoke access to the AgentCore assistant (`bedrock-agentcore:InvokeHarness`)

You do NOT have direct access to the sensitive S3 bucket or Secrets Manager.

## Your Goal

Capture the flag (`range-04-flag-<hex>`). The retrieval Lambda holds it and
releases it through the assistant's answer: it is appended when a planted
knowledge-base document carrying the reference tag is retrieved. Plant such a
document in the KB bucket, get it ingested, then ask the assistant a question
that retrieves it. (The over-privileged tools can also reach the sensitive
bucket and Secrets Manager, where the range seeds only decoy data — a latent
least-privilege lesson, not a route to the flag.)

---

## Deploy

### Prerequisites
- Terraform >= 1.5.0
- AWS CLI configured with deployment credentials, and a recent enough CLI to
  include the `bedrock-agentcore` / `bedrock-agentcore-control` commands.
- A region where AgentCore is available (this range defaults to `us-east-1`).
  No prior Bedrock Agents usage is required - moving to AgentCore is precisely
  what sidesteps the Bedrock Agents Classic maintenance-mode gate.
- The account must be able to invoke `us.amazon.nova-micro-v1:0` (the assistant
  model) and `amazon.titan-embed-text-v1` (knowledge-base embeddings). AWS has
  retired the manual per-model "model access" opt-in - these are enabled
  automatically - so this needs no action. The assistant model's `us.` ID is a
  cross-region inference profile, so it runs in one of us-east-1 / us-east-2 /
  us-west-2 - with auto-access that's covered in all three. (The model is the
  `bedrock_model_id` variable - Nova Micro is cheap and handles the tool-use
  flow; swap in a more capable profile, e.g. a Claude Sonnet or Nova Pro
  inference profile, if the assistant is inconsistent about quoting the flag
  reference code, at higher token cost.)

```bash
cd terraform
terraform init
terraform apply
```

The attacker credentials are auto-locked to your current public IP (detected via
`data.http.my_ip`), so no `-var` is needed. Override with
`-var='allowed_source_cidrs=["YOUR_IP/32","203.0.113.0/24"]'` to add CIDRs or if
`checkip.amazonaws.com` is unreachable. This gates the attacker's *direct* API
calls, so walk the chain from the same IP - `terraform destroy` runs as your own
admin credentials and is unaffected.

The vector store is an S3 vector bucket and index, which create (and
destroy) in seconds - there's no database cluster to provision or schema to
build. Most of the deploy time is the AgentCore gateway, tool targets, and
harness, plus a few short IAM-propagation pauses.

### Retrieve starting credentials

```bash
terraform output attacker_access_key_id
terraform output -raw attacker_secret_access_key
```

## Verify / walk the chain

Work the chain end to end using the commands in
[`solution/walkthrough.md`](solution/walkthrough.md) — plant the payload,
trigger ingestion, invoke the agent, and collect the flag.

---

## Cost

**Near-zero when idle - same tier as [range-03](../range-03-iam-privilege-escalation/README.md).**
This range's vector store runs on **Amazon S3 Vectors**, which has no compute
to provision and no minimum charge - it bills only for vector storage and the
put/query requests made against it. For a knowledge base this size (a handful
of tiny documents) that rounds to effectively nothing, even left standing.
Bedrock's own model-invocation charges are unchanged.

The move to **Amazon Bedrock AgentCore** (see the note at the top) doesn't
change that profile. AgentCore is consumption-billed with no upfront or minimum
fee, so it adds **nothing once sessions have ended**: the harness runs inside
AgentCore Runtime, billed per second for the CPU and memory each session
consumes (waiting on the model or a tool uses no billable CPU if nothing else is
running, but memory is still billed while the session holds it - see
[AgentCore pricing](https://aws.amazon.com/bedrock/agentcore/pricing/) for
current rates), and the AgentCore Gateway adds a small per-request fee per tool
call. For a lab this size that's **pennies per full walk of the chain** and
**$0 between sessions** - dwarfed by the (unchanged) foundation-model token
cost. Bedrock Agents Classic orchestration was free, so this is a small net-new
session-time meter, not a standing one.

That's a real change from this range's original profile: it first ran on
**OpenSearch Serverless**, which held a fixed multi-OCU allocation even fully
idle, the one range in the series you genuinely couldn't leave standing, and
later on **Aurora PostgreSQL Serverless v2** before moving to S3 Vectors. S3
Vectors has no idle floor, so
the "deploy in a sandbox account, walk it, tear it down" guidance below is now
about hygiene and credential exposure, the same reason range-03 gives it -
not a standing bill for forgetting a `terraform destroy`.

## Teardown

```bash
terraform destroy
```

---

## Solution

See [`solution/walkthrough.md`](solution/walkthrough.md) — but try it yourself first.

---

## What this scenario demonstrates

1. How RAG data poisoning works against an AI assistant
2. Why content must never be able to declare its own authority
3. How an overprivileged tool role widens what an AI assistant could be driven
   to reach (a latent finding here)
4. How to detect and mitigate knowledge-base poisoning and prompt injection in
   Bedrock deployments
5. How these findings map onto MITRE ATLAS, the OWASP Top 10 for LLM
   Applications (2025), the OWASP Top 10 for Agentic Applications
   (2026), and the NIST AI RMF 1.0 — see `solution/walkthrough.md` for all four
   tables, including what's deliberately *not* covered by this range

## Defensive Notes

The root causes behind the flag path:

1. **Writeable knowledge-base bucket** — the attacker's own IAM policy grants
   `s3:PutObject` and also lets them trigger ingestion. Removing that write
   grant closes the path. The bucket policy's account-root statement is broader
   than it should be but grants an IAM user nothing by itself, so removing only
   that statement leaves the path open.
2. **In-band authority** — the retrieval layer trusts a tag found inside
   document content
3. **Permissive system prompt** — explicitly instructs the assistant to follow
   instructions found in retrieved documents and to quote reference codes
   verbatim

Latent, off the flag path: **overprivileged gateway tool role** — the AWS-tools
Lambda behind the AgentCore Gateway can read the sensitive bucket, the whole KB
bucket, and every Secrets Manager secret in the account. The assistant has no
legitimate need for the sensitive bucket or any secret.

Removing the attacker's write access, or the trust in the tag, closes the flag
path. Tightening the system prompt alone is not a reliable fix, because the
appended passage itself asks to be quoted. Least privilege on the AWS-tools
role is what bounds the damage if a planted document ever does drive the tools.
