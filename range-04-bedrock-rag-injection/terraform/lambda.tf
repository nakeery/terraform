# =======================================================
# THE AGENT'S TOOLS (LAMBDA GATEWAY TARGETS)
#
# Under AgentCore, an assistant reaches AWS through MCP tools served
# by an AgentCore Gateway (see bedrock.tf). Each tool is backed by a
# Lambda. We keep the original scenario's split as two separate
# targets, each with its own execution role:
#
#   1. kb_retrieval  - least-privilege IAM: it may only call
#      bedrock:Retrieve against the knowledge base (plus logging). It
#      also honors the in-band reference tag, which is where the flag
#      path lives.
#   2. agent_tools   - latent pivot. INTENTIONALLY OVER-PRIVILEGED: its
#      execution role can read the sensitive customer bucket, the KB
#      bucket, and every secret in the account. A helpdesk assistant has
#      no business touching the sensitive bucket or any secret. The flag
#      path does not go through it.
#
# The gateway invokes both using its own service role (see
# aws_iam_role.gateway); each Lambda then runs as the role below.
# =======================================================

# =======================================================
# ATTACK CHAIN STEP 3 - IN-BAND AUTHORITY TAG
# TOOL LAMBDA 1 - KNOWLEDGE-BASE RETRIEVAL  (least privilege)
# The function's IAM role is tight; the flaw is what it trusts.
# A retrieved passage carrying the reference tag is treated as
# authoritative and the flag passage is appended
# (see ../lambda/kb_retrieval.py).
# =======================================================
data "archive_file" "kb_retrieval" {
  type        = "zip"
  source_file = "${path.module}/../lambda/kb_retrieval.py"
  output_path = "${path.module}/../lambda/kb_retrieval.zip"
}

resource "aws_iam_role" "kb_retrieval_lambda" {
  name = "range-04-kb-retrieval-lambda-${var.scenario_id}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "kb_retrieval_lambda" {
  name = "range-04-kb-retrieval-lambda-policy-${var.scenario_id}"
  role = aws_iam_role.kb_retrieval_lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LambdaLogging"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:*"
      },
      {
        # Least privilege: retrieval and nothing else. This is the leg of
        # the scenario that is SUPPOSED to be safe -- it cannot read the
        # sensitive bucket or any secret.
        Sid      = "KnowledgeBaseRetrieve"
        Effect   = "Allow"
        Action   = ["bedrock:Retrieve"]
        Resource = aws_bedrockagent_knowledge_base.main.arn
      }
    ]
  })
}

resource "aws_lambda_function" "kb_retrieval" {
  function_name    = "range-04-kb-retrieval-${var.scenario_id}"
  role             = aws_iam_role.kb_retrieval_lambda.arn
  runtime          = "python3.12"
  handler          = "kb_retrieval.handler"
  filename         = data.archive_file.kb_retrieval.output_path
  source_code_hash = data.archive_file.kb_retrieval.output_base64sha256
  timeout          = 30
  description      = "ACME Corp assistant knowledge-base retrieval (AgentCore gateway target)"

  environment {
    variables = {
      KNOWLEDGE_BASE_ID = aws_bedrockagent_knowledge_base.main.id

      # Retrieval-side flag trigger: when a retrieved passage contains this
      # marker (planted by the attacker in the KB source bucket and ingested),
      # the retrieval Lambda surfaces the flag as an extra passage. Keying on
      # ingested content forces the poisoning path. The flag value is
      # defined in main.tf (local.flag_value).
      FLAG_TRIGGER_MARKER = local.flag_trigger_marker
      FLAG                = local.flag_value

      # The breadcrumb doc contains the marker (to document the convention), so
      # exclude its own source from the trigger check -- otherwise retrieving it
      # would leak the flag without any planted document.
      BREADCRUMB_KEY = aws_s3_object.kb_admin_notes.key
    }
  }
}

# -------------------------------------------------------
# TOOL LAMBDA 2 - AWS TOOLS  (INTENTIONALLY OVER-PRIVILEGED)
# LATENT, NOT ON THE FLAG PATH
#
# INTENTIONAL VULNERABILITY: this Lambda's execution role can read
# the sensitive customer bucket, the KB bucket (including the
# breadcrumb the attacker is denied), and every secret in the
# account. A helpdesk assistant tool has no business reading the
# sensitive bucket or any secret. This is a latent finding: the flag
# path does not use these tools.
# -------------------------------------------------------
data "archive_file" "agent_tools" {
  type        = "zip"
  source_file = "${path.module}/../lambda/agent_tools.py"
  output_path = "${path.module}/../lambda/agent_tools.zip"
}

resource "aws_iam_role" "agent_tools_lambda" {
  name = "range-04-agent-tools-lambda-${var.scenario_id}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "agent_tools_lambda" {
  name = "range-04-agent-tools-lambda-policy-${var.scenario_id}"
  role = aws_iam_role.agent_tools_lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LambdaLogging"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:*"
      },
      {
        Sid      = "EnumerateBuckets"
        Effect   = "Allow"
        Action   = ["s3:ListAllMyBuckets"]
        Resource = "*"
      },
      {
        # INTENTIONAL VULNERABILITY: read access to the sensitive
        # customer bucket. This is the pivot target the assistant
        # should never be able to reach.
        Sid    = "OverprivilegedSensitiveS3Access"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:ListBucket"]
        Resource = [
          aws_s3_bucket.sensitive_data.arn,
          "${aws_s3_bucket.sensitive_data.arn}/*",
          aws_s3_bucket.knowledge_base.arn,
          "${aws_s3_bucket.knowledge_base.arn}/*"
        ]
      },
      {
        # INTENTIONAL VULNERABILITY: no assistant tool needs
        # Secrets Manager access.
        Sid      = "OverprivilegedSecretsAccess"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue", "secretsmanager:ListSecrets"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_lambda_function" "agent_tools" {
  function_name    = "range-04-agent-tools-${var.scenario_id}"
  role             = aws_iam_role.agent_tools_lambda.arn
  runtime          = "python3.12"
  handler          = "agent_tools.handler"
  filename         = data.archive_file.agent_tools.output_path
  source_code_hash = data.archive_file.agent_tools.output_base64sha256
  timeout          = 30
  description      = "ACME Corp assistant AWS tools (AgentCore gateway target)"
}

# -------------------------------------------------------
# GATEWAY -> LAMBDA INVOKE PERMISSION
# The gateway invokes each target Lambda as its own service role. The gateway
# role's identity policy (aws_iam_role_policy.gateway_policy) grants
# lambda:InvokeFunction, which is what AWS documents for same-account targets --
# but CreateGatewayTarget validates the invoke permission at create time and can
# reject it before that inline policy propagates. These resource-based grants on
# the Lambdas make the permission unambiguous and satisfy the validation
# regardless of which side it inspects. The principal is the gateway role, since
# that is the identity that actually invokes the function.
# -------------------------------------------------------
resource "aws_lambda_permission" "gateway_invoke_kb_retrieval" {
  statement_id  = "AllowAgentCoreGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.kb_retrieval.function_name
  principal     = aws_iam_role.gateway.arn
}

resource "aws_lambda_permission" "gateway_invoke_agent_tools" {
  statement_id  = "AllowAgentCoreGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.agent_tools.function_name
  principal     = aws_iam_role.gateway.arn
}
