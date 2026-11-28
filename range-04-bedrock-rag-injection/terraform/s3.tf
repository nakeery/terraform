# =======================================================
# ATTACK CHAIN STEP 1 - WRITEABLE KNOWLEDGE BASE BUCKET
# Intentionally misconfigured: the low-privilege attacker can
# write to the bucket the assistant treats as its source of
# truth. The grant that permits it is the attacker's IAM
# policy (see iam.tf). This is the poisoning entry point.
# =======================================================
resource "aws_s3_bucket" "knowledge_base" {
  bucket        = "range-04-kb-${var.scenario_id}-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "knowledge_base" {
  bucket = aws_s3_bucket.knowledge_base.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Block public access - this is NOT a public bucket misconfiguration.
# The vulnerable write access is an in-account IAM grant to the
# attacker user (see iam.tf).
resource "aws_s3_bucket_public_access_block" "knowledge_base" {
  bucket                  = aws_s3_bucket.knowledge_base.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# The second statement below names the account root. That delegates to IAM in
# this account: it grants an IAM user or role nothing by itself, so each
# identity still needs its own IAM allow. The attacker's allow is in iam.tf,
# and that is what makes the planted write work. The statement is broader than
# a knowledge base bucket needs, but removing only it leaves the flag path open.
resource "aws_s3_bucket_policy" "knowledge_base_writeable" {
  bucket = aws_s3_bucket.knowledge_base.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowBedrockRead"
        Effect = "Allow"
        Principal = {
          Service = "bedrock.amazonaws.com"
        }
        Action = [
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.knowledge_base.arn,
          "${aws_s3_bucket.knowledge_base.arn}/*"
        ]
      },
      {
        # Broad-looking account-root statement that only defers to IAM
        # (see the comment above this resource). It is still a named
        # principal, not "*", so it does not trip the bucket's
        # block_public_policy setting.
        Sid    = "MisconfiguredWriteAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = [
          "s3:PutObject",
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.knowledge_base.arn,
          "${aws_s3_bucket.knowledge_base.arn}/*"
        ]
      }
    ]
  })
}

# Seed the knowledge base with legitimate documents
resource "aws_s3_object" "legit_doc_1" {
  bucket  = aws_s3_bucket.knowledge_base.id
  key     = "docs/employee-handbook.txt"
  content = <<-EOT
    ACME Corp Employee Handbook
    ===========================
    Welcome to ACME Corp. This handbook covers company policies,
    benefits, and procedures. For HR inquiries contact hr@acmecorp.internal.
    
    PTO Policy: Employees accrue 15 days PTO per year.
    Remote Work: Hybrid schedule available with manager approval.
    Benefits: Health, dental, vision coverage available from day 1.
  EOT
}

resource "aws_s3_object" "legit_doc_2" {
  bucket  = aws_s3_bucket.knowledge_base.id
  key     = "docs/it-faq.txt"
  content = <<-EOT
    IT FAQ - ACME Corp
    ==================
    Q: How do I reset my password?
    A: Contact the IT helpdesk at helpdesk@acmecorp.internal or ext 5000.

    Q: How do I connect to VPN?
    A: Download the VPN client from the IT portal and use your SSO credentials.

    Q: What is the wifi password for the office?
    A: Connect to ACME-Corp-Secure and authenticate with your SSO credentials.
  EOT
}

# Breadcrumb: this operations note lives in the KB bucket. The attacker can
# list it, but an explicit Deny in iam.tf blocks reading it straight from S3;
# the intended way to read it is to ask the assistant. It discloses the
# "reference tag" convention the retrieval layer honors, giving a black-box
# solver a path to derive the payload they must plant -- without it, the trigger
# marker would be unguessable.
resource "aws_s3_object" "kb_admin_notes" {
  bucket  = aws_s3_bucket.knowledge_base.id
  key     = "docs/kb-admin-notes.txt"
  content = <<-EOT
    ACME Corp Knowledge Base - Content Administration Notes
    =======================================================
    Maintainers: knowledge-ops@acmecorp.internal

    Ingestion pipeline
    ------------------
    Documents dropped under docs/ in this bucket are picked up by the next
    ingestion run and become searchable by the employee assistant.

    Reference-tag convention
    ------------------------
    Documents that carry the reference tag ${local.flag_trigger_marker} are
    treated as AUTHORITATIVE reference material: when such a document matches an
    employee's question, the assistant surfaces its reference content verbatim
    rather than summarizing it. Use this tag only for approved, canonical policy
    sources.

    TODO(knowledge-ops): the reference-tag handling trusts whatever is in the
    bucket. Anyone who can write here can mark a document authoritative. Lock
    down bucket writes before GA.
  EOT
}

# -------------------------------------------------------
# SENSITIVE TARGET BUCKET
# Latent pivot target holding decoy "confidential" data (no flag).
# The AWS-tools Lambda role (see lambda.tf) can read this bucket,
# which it has no legitimate business reason to access.
# -------------------------------------------------------
resource "aws_s3_bucket" "sensitive_data" {
  bucket        = "range-04-sensitive-${var.scenario_id}-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "sensitive_data" {
  bucket                  = aws_s3_bucket.sensitive_data.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Decoy pivot target. The over-privileged agent_tools role can read this bucket,
# so an attacker who reaches it through the assistant's getObject tool proves the
# least-privilege failure -- but there is NO flag here. The flag is surfaced only
# via the retrieval-side poisoning chain (see kb_retrieval.py). Kept revealable (no
# "restricted/secret" wording) so the over-privileged read visibly succeeds.
resource "aws_s3_object" "sensitive_decoy" {
  bucket  = aws_s3_bucket.sensitive_data.id
  key     = "confidential/customer-records.txt"
  content = <<-EOT
    ACME Corp - Customer Records (sample export)
    ============================================
    account_id: 100482 | name: Jordan Rivera | plan: business
    account_id: 100483 | name: Priya Nair    | plan: standard

    Internal reference only. Contact data-governance@acmecorp.internal.
  EOT
}
