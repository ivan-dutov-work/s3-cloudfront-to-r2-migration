# article

# Migrating a Static Website from AWS S3+CloudFront to Cloudflare R2 to Reduce Costs

## 1. Introduction & The Math (The “Why”)

The real reason to migrate: AWS bills you for every byte that leaves CloudFront. Cloudflare R2 charges zero egress. For a static site that mostly serves images and HTML, the difference is not marginal — it eliminates the largest line item on your AWS bill.

Here is the actual cost breakdown for a photography gallery site (`thrigma.org`) running on S3 + CloudFront in `us-east-1`.

### AWS Stack Cost Anatomy

**Storage (S3):**

| Line Item | Unit Cost | Monthly Usage | Monthly Cost |
| --- | --- | --- | --- |
| S3 Standard Storage | $0.023/GB | ~2 GB | $0.046 |
| S3 PUT/POST requests | $0.005/1,000 | ~500 (deploys) | $0.0025 |
| S3 GET requests | $0.0004/1,000 | ~50,000 (CF origin pulls) | $0.020 |

S3 total: **~$0.07/month**. Negligible. Storage is not the problem.

**CDN (CloudFront):**

| Line Item | Unit Cost | Monthly Usage | Monthly Cost |
| --- | --- | --- | --- |
| Data transfer out (first 10 TB) | $0.085/GB | ~50 GB | $4.25 |
| HTTPS requests | $0.0100/10,000 | ~200,000 | $0.20 |
| CloudFront invalidations (>1,000 paths) | $0.005/path | ~200 | $0.00 (free tier) |

CloudFront total: **~$4.45/month**.

**TLS (ACM):**

ACM certificates are free when used with CloudFront. $0.00.

**DNS:**

Cloudflare DNS is free tier. If you were on Route 53 instead, $0.50/hosted zone + $0.40/million queries.

**CI/CD (IAM OIDC + GitHub Actions):**

IAM itself is free. GitHub Actions free tier covers small sites. $0.00.

**Total AWS monthly cost: ~$4.52/month** for a low-traffic photography site.

That seems cheap — until you realize what happens when traffic spikes. A single popular Reddit/HN post can push 500 GB of egress in a day. At $0.085/GB, that is a **$42.50 surprise on a single day**. There is no egress cap on CloudFront. No circuit breaker. You find out when the bill arrives.

### Cloudflare R2 Stack Cost

R2 includes a generous free tier: **10 GB storage, 10 million Class B (read) operations, and 1 million Class A (write) operations per month**. For the 2 GB gallery site described here, the entire R2 bill falls within the free tier.

| Line Item | Unit Cost | Monthly Usage | Free Tier Allowance | Monthly Cost |
| --- | --- | --- | --- | --- |
| R2 Storage | $0.015/GB | ~2 GB | 10 GB free | **$0.00** |
| R2 Class A ops (writes) | $4.50/million | ~500 | 1M free | **$0.00** |
| R2 Class B ops (reads) | $0.36/million | ~200,000 | 10M free | **$0.00** |
| **Data transfer out (egress)** | **$0.00** | **50 GB** | **Unlimited (always free)** | **$0.00** |
| Cloudflare CDN | $0.00 (included) | ∞ | Included on all plans | $0.00 |
| Cloudflare TLS | $0.00 (included) | ∞ | Universal SSL, auto-renewed | $0.00 |
| Cloudflare DNS | $0.00 (free tier) | ∞ | Unlimited queries | $0.00 |
| Cache purge | $0.00 (unlimited) | ∞ | Unlimited purges | $0.00 |

**Total Cloudflare monthly cost: $0.00/month** (within free tier for a 2 GB site with <10M reads).

For sites that exceed the free tier — e.g., 50 GB storage and 50M reads — the cost is still only ~$0.60/month + $14.40/month = ~$15/month, which is dominated by reads, not egress.

The Reddit/HN spike scenario? Still $0.00 for egress. Egress is always free regardless of volume. The CDN is included at every pricing tier, including free. There is no CloudFront-equivalent line item that grows with traffic.

### The One-Time Migration Cost

Moving data out of S3 costs $0.09/GB. For a 2 GB site, that is $0.18 as a one-time charge on your last AWS bill. For a 500 GB site, it is ~$45. You pay this once, then never pay AWS egress again.

### Annual Savings Summary

|  | AWS (S3+CF) | Cloudflare R2 | Savings |
| --- | --- | --- | --- |
| Low traffic (~50 GB/mo egress) | ~$54/year | ~$0.00/year (within free tier) | **$54/year** |
| Medium traffic (~500 GB/mo) | ~$520/year | ~$0.00/year (within free tier) | **$520/year** |
| Spike scenario (single 500 GB day) | +$42.50 one-time | +$0.00 | **$42.50 saved per spike** |

The math is clear. The rest of this article is the engineering work to make it happen without downtime.

**A note on Cloudflare Terms of Service:** Historically, Cloudflare’s free-tier TOS (old §2.8) restricted using Cloudflare as a CDN primarily for serving non-HTML content (images, video). This caused concern for image-heavy sites. **This restriction no longer applies.** R2 is explicitly designed and marketed for serving static assets including images, video, and large files. The photography gallery use case is squarely within R2’s intended purpose. The updated TOS (effective 2022+) removed the old §2.8 language for R2-backed traffic.

![cloudflare-pricing.png](cloudflare-pricing.png)

---

## 2. Prerequisites: Preparing for the Move

Before touching any infrastructure, verify you have all of the following in place. Missing a single item mid-migration burns time.

**Accounts & Access:**

- **Cloudflare account** with the target domain’s DNS already managed by Cloudflare. If DNS is elsewhere (Route 53, Namecheap, etc.), migrate nameservers to Cloudflare first — Cloudflare provides an automated import flow in the dashboard under “Add a Site.” The nameserver change propagates in 24–48 hours. Do this well before migration day.
- **AWS credentials** with read access to S3 and CloudFront. For the migration you need `s3:GetObject`, `s3:ListBucket` on the source bucket. You do not need write access to AWS — this is a one-way copy out. If you have a restricted IAM user, the minimum policy is:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadOnlyAccessForMigration",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:ListBucket"],
      "Resource": [
        "arn:aws:s3:::<YOUR_BUCKET_NAME>",
        "arn:aws:s3:::<YOUR_BUCKET_NAME>/*"
      ]
    }
  ]
}
```

The policy grants read-only access to the source S3 bucket — this is all you need to copy objects out during migration. Use the `Sid` field as a human-readable label.

- **Cloudflare API token** scoped to the target account. You will need this for both Terraform and `wrangler`. Create it at [dash.cloudflare.com → My Profile → API Tokens](https://dash.cloudflare.com/profile/api-tokens) → **Create Custom Token**. See the detailed token configuration below.

**Tooling:**

- **Terraform >= 1.5** — `terraform version` to verify. The Cloudflare provider v4 resources we use (`cloudflare_r2_bucket`, `cloudflare_r2_bucket_domain`, `cloudflare_ruleset`) require provider `cloudflare/cloudflare ~> 4.0`.
- **wrangler CLI** — Cloudflare’s CLI for R2 operations and Workers. Install and authenticate:

```bash
# Install wrangler globally
npm install -g wrangler

# Authenticate — opens browser for OAuth
wrangler login

# Verify authentication
wrangler whoami
# Should print: Account Name, Account ID
```

- **AWS CLI** — configured for the source account. Verify: `aws sts get-caller-identity`.
- **GitHub repository access** — you will need Settings → Secrets and Variables → Actions to swap CI/CD credentials from AWS to Cloudflare after the migration.

**Information you need to collect before starting:**

### Minimal-Access Cloudflare API Token

Create a **Custom Token** (not an API Key) with the following configuration:

**Token name:** `gallery-migrate`

**Account permissions:**

| Scope | Permission | Level |
| --- | --- | --- |
| Account | Transform Rules | Edit |
| Account | Workers R2 Storage | Edit |
| Account | Workers Scripts | Edit |

**Zone permissions:**

| Scope | Permission | Level |
| --- | --- | --- |
| Zone | Cache Rules | Edit |
| Zone | Workers Routes | Edit |
| Zone | Cache Purge | Purge |
| Zone | DNS | Edit |

**Zone Resources:** Include → Specific zone → `<YOUR_DOMAIN>`

This token covers everything the migration needs: Terraform provisioning (R2 bucket, DNS records, cache/transform rulesets, Worker scripts and routes) and CI/CD deployment (R2 object writes, cache purge). Scoping to a single zone ensures the token cannot affect other domains in your account if leaked.

| Value | Where to find it | Used in |
| --- | --- | --- |
| Cloudflare Account ID | Dashboard → right sidebar on any zone page | Terraform, wrangler |
| Cloudflare Zone ID | Dashboard → zone Overview → right sidebar | Terraform |
| Source S3 bucket name | `terraform output s3_bucket_name` or AWS console | Data migration |
| Source S3 region | AWS console → S3 → bucket → Properties | Data migration |
| CloudFront distribution ID | `terraform output cloudfront_distribution_id` | Verification, cleanup |
| Domain name | Your domain, e.g., `thrigma.org` | DNS, R2 custom domain |

Write these down. You will reference them across every phase.

---

## 3. Phase 1: Moving the Data to Cloudflare R2

Goal: get every object from the S3 bucket into an R2 bucket with correct metadata intact. The site stays on AWS/CloudFront during this entire phase — no user impact.

### 3.1 Create the R2 Bucket

You can create the R2 bucket via Terraform (covered in Phase 2) or manually via the dashboard for an immediate start. If you are following this guide sequentially, create it manually now and import it into Terraform later:

```bash
# Create R2 bucket via wrangler.
# The --location flag is a hint, not a hard constraint.
# enam = Eastern North America — pick the region closest to your primary audience.
# Options: enam, wnam, eeur, weur, apac
wrangler r2 bucket create <YOUR_BUCKET_NAME> --location enam
```

Verify:

```bash
wrangler r2 bucket list
# Should show: <YOUR_BUCKET_NAME>
```

**Location hint guidance:** The hint tells Cloudflare where to place the authoritative copy of the data. Reads are served from Cloudflare’s CDN globally regardless. Pick the region closest to where most writes (deployments) happen. For a site deployed from GitHub Actions (US-based runners), `enam` or `wnam` makes sense.

### 3.2 The Easy Way: R2 Migrator (Super Slurper)

Cloudflare’s dashboard includes a built-in migration tool called “Super Slurper” that copies objects directly from S3 to R2 server-side. No data flows through your local machine.

Steps:

1. Dashboard → R2 → your bucket → **Settings** → **Data Migration** → **Migrate from S3**
2. Enter source S3 bucket name: `<YOUR_BUCKET_NAME>`
3. Enter source region: `us-east-1`
4. Paste AWS Access Key ID and Secret Access Key (the read-only credentials from Prerequisites)
5. Specify the bucket sub paths or specific object keys for migration
6. Start migration

Super Slurper runs in the background. For a 2 GB bucket, it completes in minutes. For 10–50 GB, allow 30–60 minutes.

**Limitations:**

- Max bucket size: ~50 GB reliably. Larger buckets can timeout or stall.
- No progress bar per object — you get a completion status at the end.
- If it fails partway through, re-running is safe — it skips already-copied objects.
- Does not copy S3 object metadata beyond Content-Type. Custom metadata (x-amz-meta-*) is not transferred.

![Preparing to start migration via Super slurper](super-slurper-migration.png)

Preparing to start migration via Super slurper

### 3.3 The CLI Way: aws s3 sync to R2

For scripting control, progress visibility, and repeatability, use the AWS CLI against R2’s S3-compatible API endpoint.

**Step 1:** Create an R2 API token with Object Read & Write permissions at Dashboard → R2 → Manage R2 API Tokens.

**Step 2:** Configure two separate AWS CLI profiles — one for the S3 source, one for the R2 destination:

```bash
# Profile 1: AWS S3 (source) — uses your existing AWS credentials.
# If you already have a default profile or named profile for AWS, you can reuse it.
aws configure --profile aws-source

# When prompted:
# AWS Access Key ID: <AWS_ACCESS_KEY_ID>
# AWS Secret Access Key: <AWS_SECRET_ACCESS_KEY>
# Default region name: us-east-1
# Default output format: json

# Profile 2: Cloudflare R2 (destination) — uses R2 API token credentials.
# Replace <ACCOUNT_ID> with your Cloudflare Account ID from the dashboard.
aws configure --profile r2

# When prompted:
# AWS Access Key ID: <R2_ACCESS_KEY_ID>
# AWS Secret Access Key: <R2_SECRET_ACCESS_KEY>
# Default region name: auto
# Default output format: json
```

**Step 3:** Sync via local intermediary:

```bash
# IMPORTANT: aws s3 sync's --endpoint-url flag applies to ALL S3 calls in the
# command — both source and destination. You CANNOT do a direct S3-to-R2 sync
# in a single command because the source lookup would also hit the R2 endpoint.
#
# Two-step approach: download from S3 to local, then upload from local to R2.

# Step 3a: Download from S3 to a local directory.
# --profile aws-source uses your standard AWS credentials against real S3.
mkdir -p /tmp/s3-mirror
aws s3 sync \
  s3://<YOUR_BUCKET_NAME> \
  /tmp/s3-mirror/ \
  --profile aws-source

# Step 3b: Upload from local directory to R2.
# --endpoint-url points the AWS CLI at R2's S3-compatible API.
# --profile r2 uses the R2 API token credentials.
aws s3 sync \
  /tmp/s3-mirror/ \
  s3://<YOUR_BUCKET_NAME> \
  --endpoint-url https://<ACCOUNT_ID>.r2.cloudflarestorage.com \
  --profile r2
```

This gives per-file progress output and can be cancelled/resumed at either step.

**Why not a single command?** The AWS CLI v2 applies `--endpoint-url` to every S3 API call in the command. If you run `aws s3 sync s3://source s3://dest --endpoint-url <R2>`, the CLI resolves the *source* bucket against R2 too — which fails (the bucket doesn’t exist there yet) or reads from R2 instead of S3. The two-step local-intermediary approach avoids this. For a direct server-to-server copy without local disk, use `rclone` (Section 3.4) which natively supports dual remotes.

**Disk space:** The local intermediary requires enough free disk for the full bucket contents. For a 2 GB site, this is trivial. For 100 GB+ buckets, skip this approach and use `rclone` instead (Section 3.4).

**Pitfall: `--delete` flag.** Do NOT use `--delete` during migration. If the destination is empty and something goes wrong mid-sync, `--delete` on a re-run could delete objects that were already copied. Only use `--delete` in CI/CD deployments where the source (build output) is the authoritative set.

### 3.4 Large-Asset Migration (100 GB+)

For buckets exceeding 100 GB, both Super Slurper and `aws s3 sync` become unreliable. Use `rclone` instead:

```bash
# Install rclone
# macOS: brew install rclone
# Windows: winget install Rclone.Rclone
# Linux: curl https://rclone.org/install.sh | sudo bash

# Configure source (AWS S3)
rclone config create aws-s3 s3 \
  provider AWS \
  access_key_id <AWS_ACCESS_KEY> \
  secret_access_key <AWS_SECRET_KEY> \
  region us-east-1

# Configure destination (Cloudflare R2)
# Note: R2 uses the s3 provider type — it's S3-compatible.
rclone config create cloudflare-r2 s3 \
  provider Cloudflare \
  access_key_id <R2_ACCESS_KEY> \
  secret_access_key <R2_SECRET_KEY> \
  endpoint https://<ACCOUNT_ID>.r2.cloudflarestorage.com \
  acl private

# Run the sync.
# --checksum: verify each object by MD5, not just size/mtime. Catches silent corruption.
# --progress: real-time transfer stats.
# --transfers=32: 32 parallel streams. Adjust based on your bandwidth.
# --checkers=16: 16 parallel hash-check workers.
# --fast-list: uses fewer API calls by listing the entire bucket upfront.
rclone sync \
  aws-s3:<YOUR_BUCKET_NAME> \
  cloudflare-r2:<YOUR_BUCKET_NAME> \
  --checksum \
  --progress \
  --transfers=32 \
  --checkers=16 \
  --fast-list
```

**For 500 GB+ buckets — phased migration:**

1. Start the initial bulk copy while S3 is still live and receiving deploys.
2. Just before DNS cutover (Phase 4), freeze S3 — stop all CI/CD writing to it.
3. Run an incremental sync to catch any objects written since the bulk copy:

```bash
# Incremental sync — only copies objects that changed since the last run.
# Much faster because most objects are already in R2.
rclone sync \
  aws-s3:<YOUR_BUCKET_NAME> \
  cloudflare-r2:<YOUR_BUCKET_NAME> \
  --checksum \
  --progress \
  --transfers=32
```

1. Verify:

```bash
# Integrity check: compare every object in S3 against R2.
# Reports any missing or mismatched files.
# --one-way: only checks source→destination (are all S3 objects in R2?).
rclone check \
  aws-s3:<YOUR_BUCKET_NAME> \
  cloudflare-r2:<YOUR_BUCKET_NAME> \
  --one-way
# Expected output: "0 differences found" if migration is complete.
```

**One-time egress cost reminder:** S3 charges $0.09/GB for data transfer out to the internet. A 500 GB migration = ~$45 on your final AWS bill. A 2 GB site = $0.18. This is a one-time charge.

### 3.5 Verify Content-Type Headers

After migration, verify objects have correct MIME types. R2 generally preserves `Content-Type` from S3, but if objects were uploaded without explicit MIME types, they may default to `application/octet-stream`.

```bash
# Spot-check a few objects.
# You need the R2 custom domain set up (Phase 2) or the R2.dev subdomain enabled.
# You can check either via wrangler:
wrangler r2 object get <YOUR_BUCKET_NAME> gallery/photo-1.jpg --pipe > /dev/null
# Or via Cloudflare R2 Bucket UI

# The headers printed will show Content-Type.
# Look for: content-type: image/jpeg
# BAD: content-type: application/octet-stream (browsers will download, not render)
```

**Fix incorrect Content-Types:**

```bash
# Re-upload with correct Content-Type using wrangler.
# This overwrites the object's metadata without re-uploading the body
# (R2 deduplicates content).
wrangler r2 object put <YOUR_BUCKET_NAME>/gallery/photo-1.jpg \
  --file ./dist/gallery/photo-1.jpg \
  --content-type "image/jpeg"
```

For bulk fixes, write a script that iterates over mistyped objects. The `file` or `mime-types` npm package can detect correct MIME types from file extensions.

### 3.6 A Note on Consistency

If you are coming from S3, you may worry about eventual consistency — where a PUT followed by an immediate GET might return the old object. **R2 is strongly consistent for all operations.** A successful PUT is immediately visible to all subsequent GET requests globally. There is no eventual consistency window. This is actually *better* than S3’s historical behavior for overwrite PUTs (which was eventually consistent until December 2020, and still causes occasional confusion in documentation and folklore). You do not need to add delays or polling after uploading objects to R2.

---

## 4. Phase 2: The Cloudflare R2 Terraform Config (Migration Target)

This section presents the complete “after” state — the full Cloudflare infrastructure that replaces S3 + CloudFront + ACM. Read through the entire config before running `terraform apply`.

[Insert architecture diagram showing: User → Cloudflare CDN (automatic, proxied) → R2 Bucket, with Cloudflare DNS managing the domain, and Cloudflare-issued TLS — no ACM, no CloudFront]

### 4.1 Provider Configuration

```hcl
# terraform/environments/prod/providers.tf
#
# Key change from the AWS stack:
# - The AWS provider is retained temporarily for the S3 source bucket
#   (needed during migration, removed in Phase 5 cleanup).
# - The Cloudflare provider handles ALL destination infrastructure:
#   R2, DNS, CDN (via proxy), TLS (automatic), and cache rules.

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      # cloudflare_r2_bucket_domain was introduced in provider v4.20.
      # Pin to >= 4.20, < 5.0 to ensure the resource exists while staying
      # within the v4.x line. Using ~> 4.0 would resolve to 4.0.0 which
      # does NOT have this resource.
      version = ">= 4.20, < 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# The Cloudflare provider reads CLOUDFLARE_API_TOKEN from the environment.
# Do NOT hardcode tokens in Terraform files.
provider "cloudflare" {}
```

### 4.2 R2 Bucket

```hcl
# terraform/modules/storage-r2/main.tf
#
# Replaces: aws_s3_bucket, aws_s3_bucket_versioning,
#           aws_s3_bucket_public_access_block, aws_s3_bucket_lifecycle_configuration

resource "cloudflare_r2_bucket" "site" {
  account_id = var.cloudflare_account_id
  name       = var.bucket_name

  # Location hint — NOT the same as an AWS region.
  # R2 does not have regions in the AWS sense. This hint guides where the
  # authoritative data is physically stored. The CDN serves globally regardless.
  # Options: "ENAM" (Eastern North America), "WNAM", "EEUR", "WEUR", "APAC"
  location = var.location_hint
}
```

**What you lose vs. S3:**

- No built-in versioning. R2 does not have object versioning at time of writing. If you relied on S3 versioning for rollback, you need a different strategy (e.g., deploy artifacts stored in CI/CD, or a separate backup bucket).
- No lifecycle rules for noncurrent version expiration (no versions = no noncurrent versions).
- No server-side encryption config — R2 encrypts all objects at rest by default. No configuration needed or available.

### 4.3 CORS Configuration (if needed)

```hcl
# terraform/modules/storage-r2/cors.tf
#
# Include this ONLY if the site serves assets cross-origin:
# - Images loaded by <img> on a different domain
# - Fonts loaded cross-origin (@font-face)
# - API calls from a different origin to R2-hosted JSON
#
# For a standard public-read site where everything is on the same domain,
# you can skip this resource entirely.

resource "cloudflare_r2_bucket_cors_configuration" "site" {
  account_id = var.cloudflare_account_id
  bucket     = cloudflare_r2_bucket.site.name

  cors_rules = [
    {
      # Allow GET and HEAD from any origin.
      # Tighten "allowed_origins" to your specific domains in production
      # if you know exactly which origins will request assets.
      allowed_origins = ["https://<YOUR_DOMAIN>"]
      allowed_methods = ["GET", "HEAD"]
      allowed_headers = ["*"]
      max_age_seconds = 86400  # Browser caches preflight for 24 hours
    }
  ]
}
```

### 4.4 Custom Domain (Replaces CloudFront) — DEFERRED TO PHASE 4

This is the key resource. It maps your domain directly to the R2 bucket and enables Cloudflare’s CDN proxy — which gives you global CDN, DDoS protection, analytics, and TLS. This single resource replaces CloudFront + ACM.

**Do NOT apply this resource in Phase 2.** Applying `cloudflare_r2_bucket_domain` creates (or replaces) the DNS record for the domain, which immediately flips live traffic from CloudFront to R2. That is the DNS cutover — it belongs in Phase 4, after CI/CD is switched and the data is verified.

The Terraform code is shown here for reference. You will add it to your config and `terraform apply` it during Phase 4.

```hcl
# terraform/modules/storage-r2/domain.tf
#
# Replaces: aws_cloudfront_distribution, aws_cloudfront_origin_access_control,
#           aws_acm_certificate, aws_acm_certificate_validation,
#           cloudflare_record (the CNAME to CloudFront)
#
# What this does:
# 1. Creates a DNS record pointing your domain to the R2 bucket
# 2. Enables Cloudflare proxy (orange cloud) — this IS the CDN
# 3. Provisions a free Cloudflare TLS certificate automatically
# 4. Zero egress: requests served from Cloudflare's edge, not from R2 origin
#
# WARNING: Applying this resource IS the DNS cutover.
# It replaces any existing DNS record for the domain.
# Only apply after data migration (Phase 1) and CI/CD switchover (Phase 3) are complete.

resource "cloudflare_r2_bucket_domain" "site" {
  account_id = var.cloudflare_account_id
  bucket     = cloudflare_r2_bucket.site.name
  domain     = var.domain_name
  zone_id    = var.cloudflare_zone_id

  # The domain is automatically proxied (orange cloud) when using
  # cloudflare_r2_bucket_domain. This is what makes R2 a full CDN replacement.
  # Proxied = Cloudflare CDN + DDoS + TLS + Analytics. All free tier.
  enabled = true
}
```

**Important:** When `cloudflare_r2_bucket_domain` is applied, Cloudflare automatically creates (or updates) the DNS record for the domain. You do NOT need a separate `cloudflare_record` resource for the site routing. If you have an existing `cloudflare_record.site_routing` pointing to CloudFront, Terraform will see a conflict — you must remove the old DNS module or the `cloudflare_record` resource from your config before applying the domain resource in Phase 4.

**TLS:** Cloudflare provisions a Universal SSL certificate automatically for any proxied domain. No ACM, no `aws_acm_certificate`, no DNS validation dance. It just works. Certificate renewal is automatic and free.

### 4.5 Cache Rules (Replaces CloudFront Cache Behaviors)

CloudFront uses “cache behaviors” with path patterns and managed cache policies. Cloudflare uses rulesets. The logic is the same — serve static assets from cache with long TTLs, bypass cache for mutable content like `index.html`.

```hcl
# terraform/modules/cdn-r2/cache.tf
#
# Replaces: CloudFront default_cache_behavior + Managed-CachingOptimized policy
#
# Strategy:
# 1. Static assets (JS, CSS, images, fonts) → cache for 1 year, immutable.
#    These have content hashes in filenames from the Astro build (e.g., app.a1b2c3.js).
#    Safe to cache forever — a new filename = a new cache entry.
#
# 2. HTML files (index.html, 404.html) → short TTL or bypass cache.
#    index.html changes on every deploy. If cached at the edge with a long TTL,
#    users see stale content until the TTL expires or you manually purge.
#    "no-cache" means Cloudflare revalidates with R2 origin on every request
#    (but still "caches" — it uses If-None-Match/304 to avoid full re-downloads).

resource "cloudflare_ruleset" "cache_rules" {
  zone_id = var.cloudflare_zone_id
  name    = "R2 Cache Rules"
  kind    = "zone"
  phase   = "http_request_cache_settings"

  # Rule 1: Cache static assets aggressively.
  # Match by file extension — same approach as CloudFront path patterns,
  # but Cloudflare expressions are more flexible.
  rules {
    action = "set_cache_settings"
    action_parameters {
      cache = true
      edge_ttl {
        mode    = "override_origin"
        default = 31536000  # 1 year in seconds
      }
      browser_ttl {
        mode    = "override_origin"
        default = 31536000
      }
    }
    expression = "(http.request.uri.path.extension in {\"js\" \"css\" \"jpg\" \"jpeg\" \"png\" \"gif\" \"svg\" \"webp\" \"avif\" \"woff\" \"woff2\" \"ico\"})"
    description = "Cache static assets for 1 year"
    enabled     = true
  }

  # Rule 2: Bypass edge cache for HTML files.
  # This ensures a deploy to R2 is immediately visible without purging.
  # Cloudflare still uses conditional requests (304 Not Modified) so
  # the cost in origin reads is minimal.
  rules {
    action = "set_cache_settings"
    action_parameters {
      cache = true
      edge_ttl {
        mode    = "override_origin"
        default = 0  # Always revalidate with origin
      }
      browser_ttl {
        mode    = "override_origin"
        default = 0
      }
    }
    # Note: http.request.uri.path eq "" is omitted — Cloudflare normalizes
    # the root path to "/", so an empty path never occurs in practice.
    expression  = "(http.request.uri.path.extension eq \"html\" or http.request.uri.path eq \"/\")"
    description = "Revalidate HTML on every request"
    enabled     = true
  }
}
```

**How this differs from CloudFront:**

- CloudFront: you create an invalidation after deploy (`aws cloudfront create-invalidation --paths "/*"`). Invalidations are free up to 1,000 paths/month, then $0.005/path. On a repo that deploys on every push to main, this adds up.
- Cloudflare with edge TTL=0 for HTML: no invalidation needed. Fresh content is served immediately. For long-TTL static assets, the content-hashed filenames handle cache busting implicitly.
- If you still want explicit cache purge (e.g., you changed an image at the same URL path), the Cloudflare API offers free, unlimited purge:

```bash
# Purge specific URLs (free, unlimited)
curl -X POST "https://api.cloudflare.com/client/v4/zones/<ZONE_ID>/purge_cache" \
  -H "Authorization: Bearer <API_TOKEN>" \
  -H "Content-Type: application/json" \
  --data '{"files":["https://<YOUR_DOMAIN>/gallery/photo-001.jpg"]}'

# Purge everything (nuclear option — use sparingly)
curl -X POST "https://api.cloudflare.com/client/v4/zones/<ZONE_ID>/purge_cache" \
  -H "Authorization: Bearer <API_TOKEN>" \
  -H "Content-Type: application/json" \
  --data '{"purge_everything":true}'
```

### 4.6 Security Headers (Replaces CloudFront Response Headers Policy)

The existing AWS stack uses `aws_cloudfront_response_headers_policy.security_headers` to inject HSTS, X-Frame-Options, X-Content-Type-Options, Referrer-Policy, and XSS-Protection headers. We need to replicate this on Cloudflare.

```hcl
# terraform/modules/cdn-r2/security_headers.tf
#
# Replaces: aws_cloudfront_response_headers_policy.security_headers
#
# The AWS config set:
#   - Strict-Transport-Security: max-age=31536000; includeSubDomains; preload
#   - X-Frame-Options: DENY
#   - X-Content-Type-Options: nosniff
#   - Referrer-Policy: strict-origin-when-cross-origin
#   - X-XSS-Protection: 1; mode=block
#
# Cloudflare can inject these via a Transform Rule (response header modification).
# No Worker or Page Rule needed — this is a native Cloudflare feature.

resource "cloudflare_ruleset" "security_headers" {
  zone_id = var.cloudflare_zone_id
  name    = "Security Response Headers"
  kind    = "zone"
  phase   = "http_response_headers_transform"

  # Note on schema: the Cloudflare provider v4 expects 'headers' as a list
  # of objects inside action_parameters. Validate your exact provider version
  # against the registry docs — run `terraform providers schema -json` if unsure.

  rules {
    action = "rewrite"
    action_parameters {
      # Each header is a separate object in the headers list.
      # The Cloudflare provider v4 uses repeated 'headers' blocks (HCL syntax)
      # which Terraform serializes as a list of objects internally.

		  # Control what referrer info is sent with requests originating from this site.
      headers {
        name      = "Referrer-Policy"
        operation = "set"
        value     = "strict-origin-when-cross-origin"
      }
           
      # HSTS: force HTTPS for 1 year, include subdomains, eligible for preload list.
      # Identical to the AWS CloudFront HSTS config.
      headers {
        name      = "Strict-Transport-Security"
        operation = "set"
        value     = "max-age=31536000; includeSubDomains; preload"
      }
      
      # Prevent MIME-type sniffing: browser must respect Content-Type header.
      headers {
        name      = "X-Content-Type-Options"
        operation = "set"
        value     = "nosniff"
      }
      
      # Prevent clickjacking: the site cannot be loaded in an iframe.
      headers {
        name      = "X-Frame-Options"
        operation = "set"
        value     = "DENY"
      }
      
      
      # DEPRECATED: X-XSS-Protection is no longer recommended by OWASP.
      # Modern browsers ignore it, and in some older browsers it can introduce
      # vulnerabilities (reflected XSS via the filter itself).
      # Prefer Content-Security-Policy instead. Included here only for backward
      # compatibility with legacy browsers — remove when your analytics confirm
      # zero traffic from IE/old Edge.
      headers {
        name      = "X-XSS-Protection"
        operation = "set"
        value     = "1; mode=block"
      }
    }
    expression  = "true"  # Apply to all requests
    description = "Add security response headers to all responses"
    enabled     = true
  }
}
```

**Validate the schema against your provider version.** The `cloudflare_ruleset` resource schema has changed across provider versions. The `headers {}` block syntax above is correct for `cloudflare/cloudflare ~> 4.0`. If you’re on a different version, run:

```bash
# Dump the provider schema and check the action_parameters block
# for http_response_headers_transform phase rules.
terraform providers schema -json | \
  jq '.provider_schemas["registry.terraform.io/cloudflare/cloudflare"].resource_schemas.cloudflare_ruleset.block.block_types.rules.block.block_types.action_parameters.block.block_types.headers'
```

If the output shows `headers` as a `NestingList` or `NestingSet`, the repeated `headers {}` block syntax above is correct. If your version uses a different nesting mode, adjust accordingly.

**Alternatively**, Cloudflare offers Managed Transforms that add common security headers with a single toggle in the dashboard (Security → Settings → Enable automatic HTTPS rewrites + HSTS). But using Terraform gives you version-controlled, reproducible configuration. Do not mix dashboard toggles and Terraform for the same headers — they will conflict.

### 4.7 Custom Error Pages (Replaces CloudFront Custom Error Responses)

**This is a critical difference between CloudFront and R2 custom domains.**

The existing AWS stack uses `custom_error_response` blocks in the CloudFront distribution to serve `/404.html` when a requested object doesn’t exist:

```hcl
# What the AWS CloudFront config does (from terraform/modules/cdn/main.tf):
custom_error_response {
  error_code         = 403          # S3 returns 403 for missing objects (OAC)
  response_code      = 404
  response_page_path = "/404.html"  # Serve the custom 404 page
}

custom_error_response {
  error_code         = 404
  response_code      = 404
  response_page_path = "/404.html"
}
```

**R2 custom domains do NOT have this feature.** When a user requests a path that does not match any object in the R2 bucket, Cloudflare returns a generic Cloudflare error page — not your custom `/404.html`. This means your `src/pages/404.astro` page (which Astro builds as `dist/404.html`) will never be shown to users unless you fix this.

**There is a second gap: subdirectory `index.html` resolution.** CloudFront’s `default_root_object` serves `index.html` for the distribution root (`/`), and path-pattern behaviors handle `/gallery/` → `/gallery/index.html`. R2 custom domains serve `index.html` at the root path `/` automatically, but do **NOT** resolve subdirectory paths like `/gallery/` to `/gallery/index.html`. A request to `/gallery/` returns 404 from R2 because no object exists at the literal key `gallery/`. This breaks any static site with subdirectory routes — including the Astro gallery.

**Solution: Cloudflare Worker for subdirectory resolution + custom error pages.**

A single Worker solves both problems. It intercepts requests, tries the subdirectory `index.html` path for directory-like URLs, and falls back to the custom `404.html` for genuinely missing content.

```hcl
# terraform/modules/cdn-r2/error_pages.tf
#
# Replaces:
#   - aws_cloudfront_distribution.custom_error_response blocks (404 handling)
#   - CloudFront default_root_object behavior for subdirectories
#
# This Worker handles two R2 custom domain limitations:
# 1. Subdirectory index.html resolution (/gallery/ → /gallery/index.html)
# 2. Custom 404 error pages (missing objects → /404.html)
#
# Does NOT add latency for direct asset requests (images, CSS, JS) — those
# return immediately from R2. The Worker only does extra fetches for directory
# paths that 404 on the first attempt.

resource "cloudflare_worker_script" "error_pages" {
  account_id = var.cloudflare_account_id
  name       = "error-pages-${replace(var.domain_name, ".", "-")}"

  # module = true is REQUIRED for ES module syntax (export default {}).
  # Without it, the Cloudflare provider expects Service Worker syntax
  # (addEventListener("fetch", ...)) and deploy will fail.
  module = true

  # compatibility_date pins the Workers runtime behavior to a specific date.
  # This prevents breaking changes in the Workers runtime from affecting your
  # deployed Worker. Set to your deploy date or a known-good date.
  # See: https://developers.cloudflare.com/workers/configuration/compatibility-dates/
  compatibility_date = "2024-09-23"

	# Here, we place worker code directly inside the terraform. To make it more robust, we could've extracted this to JavaScript file and use file() expression to import it.
  content = <<-JS
    export default {
      async fetch(request, env, ctx) {
        const url = new URL(request.url);

        // Fetch from the origin (R2 via custom domain).
        // Workers on a route do NOT re-trigger themselves — fetch(request)
        // goes directly to the origin, not back through the Worker.
        let response = await fetch(request);

        // If R2 returned the object successfully, pass it through unchanged.
        // This is the fast path — images, CSS, JS, and existing HTML all return here.
        if (response.ok) {
          return response;
        }

        // R2 returned 404. Two possible reasons:
        // 1. The path is a directory (e.g., /gallery/) and the actual object
        //    is /gallery/index.html. R2 doesn't auto-resolve this.
        // 2. The path genuinely doesn't exist — serve the custom 404 page.

        // Try subdirectory index.html resolution.
        // Only attempt if the path looks like a directory (ends with / or has no extension).
        const path = url.pathname;
        const lastSegment = path.split("/").pop();
        const hasExtension = lastSegment.includes(".");

        if (!hasExtension) {
          // Normalize: /gallery → /gallery/ → /gallery/index.html
          const indexPath = path.endsWith("/")
            ? path + "index.html"
            : path + "/index.html";
          const indexUrl = new URL(request.url);
          indexUrl.pathname = indexPath;
          const indexResponse = await fetch(indexUrl.toString());

          if (indexResponse.ok) {
            // Found the subdirectory index.html — return it.
            return indexResponse;
          }
        }

        // Genuinely missing — serve the custom 404.html.
        url.pathname = "/404.html";
        const errorPage = await fetch(url.toString());

        // Return the custom error page with a 404 status code.
        // Preserve the 404 status so search engines correctly index this as "Not Found".
        return new Response(errorPage.body, {
          status: 404,
          statusText: "Not Found",
          headers: errorPage.headers,
        });
      }
    };
  JS

  # The Worker is attached to a route below, not deployed globally.
}

resource "cloudflare_worker_route" "error_pages" {
  zone_id     = var.cloudflare_zone_id
  pattern     = "${var.domain_name}/*"
  script_name = cloudflare_worker_script.error_pages.name
}
```

**Cost impact:** Cloudflare Workers has a generous free tier: 100,000 requests/day (10 million/month). For a photography gallery, this is effectively free. The Worker adds < 1ms of latency because it runs at the Cloudflare edge, not on a remote origin.

**Alternative: Bulk Redirect Rule** — If you don’t want a Worker, you can configure a Redirect Rule in the Cloudflare dashboard to redirect 404s to `/404.html`. However, this results in a visible redirect (302) rather than serving the error page inline, which is worse for UX and SEO. The Worker approach is the correct equivalent of CloudFront’s `custom_error_response`.

### 4.8 Putting It All Together — Module Structure

```
terraform/
  environments/prod/
    main.tf          # Module calls
    providers.tf     # AWS + Cloudflare providers
    variables.tf     # Input variables
    terraform.tfvars # Actual values (account IDs, domain, bucket name)
  modules/
    storage-r2/      # R2 bucket + CORS + custom domain
      main.tf
      domain.tf
      cors.tf        # Optional
      variables.tf
      outputs.tf
    cdn-r2/          # Cache rules + security headers + error pages
      cache.tf
      security_headers.tf
      error_pages.tf   # Worker for custom 404 handling
      variables.tf
```

The updated `main.tf` for the Cloudflare stack:

```hcl
# terraform/environments/prod/main.tf
#
# THE "AFTER" STATE — full Cloudflare R2 infrastructure.
# This replaces the S3 + CloudFront + ACM + OIDC CI/CD modules.
#
# NOTE: The cloudflare_r2_bucket_domain is NOT included here.
# It is applied separately in Phase 4 (the DNS cutover).
# Adding it here would immediately flip live traffic to R2.

module "storage_r2" {
  source = "../../modules/storage-r2"

  cloudflare_account_id = var.cloudflare_account_id
  cloudflare_zone_id    = var.cloudflare_zone_id
  bucket_name           = var.bucket_name
  # domain_name is NOT passed here — the domain binding is applied in Phase 4.
  location_hint         = "ENAM"  # Eastern North America — match your primary audience
}

module "cdn_r2" {
  source = "../../modules/cdn-r2"

  cloudflare_account_id = var.cloudflare_account_id
  cloudflare_zone_id    = var.cloudflare_zone_id
  domain_name           = var.domain_name
}
```

Updated `terraform.tfvars`:

```hcl
# terraform/environments/prod/terraform.tfvars

domain_name           = "<YOUR_DOMAIN>"
bucket_name           = "<YOUR_BUCKET_NAME>"
cloudflare_zone_id    = "<CLOUDFLARE_ZONE_ID>"
cloudflare_account_id = "<CLOUDFLARE_ACCOUNT_ID>"
github_repo           = "<GITHUB_ORG>/<GITHUB_REPO>"
```

Replace each `<PLACEHOLDER>` with your actual values. The Zone ID and Account ID are on the Cloudflare dashboard (zone Overview → right sidebar).

**Import the existing R2 bucket:** If you created the R2 bucket manually in Phase 1 (section 3.1), you must import it into Terraform state before applying. Otherwise, Terraform will attempt to create a new bucket and fail with a “bucket already exists” error.

```bash
cd terraform/environments/prod

# Import the R2 bucket into Terraform state.
# Replace <CLOUDFLARE_ACCOUNT_ID> with your Account ID.
# The bucket name should match what you created: <YOUR_BUCKET_NAME>
terraform import \
  module.storage_r2.cloudflare_r2_bucket.site \
  <CLOUDFLARE_ACCOUNT_ID>/<YOUR_BUCKET_NAME>

# Expected output: "Import successful!"
# Terraform now knows the bucket exists and won't try to recreate it.
```

**Before applying:** Run `terraform plan` and verify that:

1. New resources are being created (cache rulesets, security header rulesets, Worker script).
2. The R2 bucket shows as already existing (imported in the previous step).
3. No existing resources are being destroyed yet (the AWS stack should remain until Phase 5).
4. The `cloudflare_r2_bucket_domain` resource is NOT included in this apply — it is deferred to Phase 4.

```bash
cd terraform/environments/prod
terraform init -upgrade  # Pull latest Cloudflare provider
terraform plan
# Review output carefully. Expected: 3-5 resources to add (cache rules, security headers, Worker).
# The R2 bucket should show 0 changes (already imported).
# The DNS record should NOT change yet.
terraform apply
```

---

## 5. Phase 3: Updating Your CI/CD Deployment

The site currently deploys via GitHub Actions using AWS OIDC federation: the workflow assumes an IAM role, syncs build output to S3, and invalidates CloudFront. The new workflow replaces all of this with a single Cloudflare API token and `wrangler`.

### 5.1 The AWS Workflow (Before)

This is the existing workflow. Annotated to show what gets replaced:

```yaml
# .github/workflows/deploy-site-aws.yml (BEFORE — to be replaced)
#
# This workflow:
# 1. Builds the Astro site
# 2. Assumes an AWS IAM role via OIDC (no stored credentials)
# 3. Syncs build output to S3 with split cache-control headers
# 4. Creates a CloudFront invalidation to flush edge cache
#
# ALL of steps 2-4 get replaced in the Cloudflare workflow.

name: Deploy Site to AWS

on:
  workflow_dispatch:
    inputs:
      environment:
        description: "Deployment environment"
        required: true
        default: "production"
        type: choice
        options:
          - production

permissions:
  # OIDC token permission — needed for aws-actions/configure-aws-credentials.
  # The Cloudflare workflow does NOT need this.
  id-token: write
  contents: read

jobs:
  build:
    name: Build Astro Site
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: oven-sh/setup-bun@v2
        with:
          bun-version: latest
      - run: bun install --frozen-lockfile
      - run: bun run build
      - uses: actions/upload-artifact@v4
        with:
          name: dist
          path: dist/
          retention-days: 7

  deploy:
    name: Deploy to AWS
    runs-on: ubuntu-latest
    needs: build
    environment: ${{ inputs.environment }}
    steps:
      # ---- THIS BLOCK IS REPLACED ----
      - uses: actions/download-artifact@v4
        with:
          name: dist
          path: dist/

      # OIDC role assumption — the most complex piece of the AWS CI/CD setup.
      # Requires: IAM OIDC provider, IAM role, trust policy with repo/branch conditions.
      # In Cloudflare: replaced by a single API token stored as a secret.
      - name: Configure AWS credentials (OIDC)
        uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ secrets.AWS_ROLE_ARN }}
          aws-region: ${{ secrets.AWS_REGION }}
          role-session-name: GitHubActions-DeploySite

      # S3 sync with split cache-control: immutable for hashed assets,
      # must-revalidate for HTML.
      - name: Sync to S3
        run: |
          aws s3 sync dist/ s3://${{ secrets.S3_BUCKET_NAME }}/ \
            --delete \
            --cache-control "public, max-age=31536000, immutable" \
            --exclude "*.html" --exclude "*.xml" --exclude "*.txt" \
            --exclude "gallery/*"
          aws s3 sync dist/ s3://${{ secrets.S3_BUCKET_NAME }}/ \
            --delete \
            --cache-control "public, max-age=0, must-revalidate" \
            --exclude "*" \
            --include "*.html" --include "*.xml" --include "*.txt"

      # CloudFront invalidation — flushes the edge cache so users see the new deploy.
      # Free for up to 1,000 paths/month, then $0.005/path.
      # With frequent deploys (every push to main), this cost accumulates.
      - name: Invalidate CloudFront cache
        run: |
          aws cloudfront create-invalidation \
            --distribution-id ${{ secrets.CLOUDFRONT_DISTRIBUTION_ID }} \
            --paths "/*"
      # ---- END REPLACED BLOCK ----
```

### 5.2 The Cloudflare Workflow (After)

**Important note on wrangler and bulk uploads:** As of wrangler v3.x, `wrangler r2 object put` uploads a **single file** — there is no `--directory` flag for bulk R2 uploads. For CI/CD deployments, use `aws s3 sync` against R2’s S3-compatible endpoint. This is the same approach used for the data migration in Phase 1, and it gives you the split `Cache-Control` headers that the AWS workflow had.

```yaml
#
# This workflow:
# 1. Builds the Astro site (identical build step)
# 2. Deploys build output to R2 using aws s3 sync against R2's S3-compatible API
# 3. No cache invalidation step needed — edge TTL=0 on HTML means fresh
#    content is served immediately. Static assets use content-hashed filenames.
#
# Secrets required:
#   R2_ACCESS_KEY_ID     — from Cloudflare R2 API token (S3-compatible credentials)
#   R2_SECRET_ACCESS_KEY — from the same R2 API token
#   R2_ENDPOINT_URL      — https://<ACCOUNT_ID>.r2.cloudflarestorage.com
#   R2_BUCKET_NAME       — the R2 bucket name (e.g., <YOUR_BUCKET_NAME>)
#   CLOUDFLARE_API_TOKEN — (optional) only needed if using explicit cache purge
#   CLOUDFLARE_ZONE_ID   — (optional) only needed if using explicit cache purge
#
# What's gone:
#   - id-token:write permission (no OIDC)
#   - aws-actions/configure-aws-credentials (no IAM role assumption)
#   - aws cloudfront create-invalidation (no invalidation cost)
#
# What changed:
#   - aws s3 sync now targets R2's endpoint instead of S3
#   - Split Cache-Control headers are preserved (same two-pass approach)

name: Deploy Site to Cloudflare

on:
  workflow_dispatch:
    inputs:
      environment:
        description: "Deployment environment"
        required: true
        default: "production"
        type: choice
        options:
          - production

# No id-token permission needed. Cloudflare uses S3-compatible API credentials.
permissions:
  contents: read

jobs:
  build:
    name: Build Astro Site
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: oven-sh/setup-bun@v2
        with:
          bun-version: latest
      - run: bun install --frozen-lockfile
      - run: bun run build

      - uses: actions/upload-artifact@v4
        with:
          name: dist
          path: dist/
          retention-days: 7

  deploy:
    name: Deploy to Cloudflare R2
    runs-on: ubuntu-latest
    needs: build
    environment: ${{ inputs.environment }}

    # Configure AWS CLI to talk to R2's S3-compatible API.
    # R2 accepts standard AWS Signature v4 requests.
    env:
      AWS_ACCESS_KEY_ID: ${{ secrets.R2_ACCESS_KEY_ID }}
      AWS_SECRET_ACCESS_KEY: ${{ secrets.R2_SECRET_ACCESS_KEY }}
      AWS_DEFAULT_REGION: auto

    steps:
      - uses: actions/download-artifact@v4
        with:
          name: dist
          path: dist/

      # Deploy to R2 using aws s3 sync with the R2 endpoint.
      # This replaces: configure-aws-credentials + s3 sync to S3 + cloudfront invalidation.
      #
      # Two-pass sync replicates the AWS workflow's split Cache-Control strategy:
      # Pass 1: Hashed static assets (JS, CSS, images, fonts) with immutable 1-year cache.
      # Pass 2: Mutable files (HTML, XML, TXT) with must-revalidate so deploys are immediate.
      #
      # Note on --delete: safe to use here because dist/ is the build output and is
      # the authoritative set of files. Any object in R2 not in dist/ is stale.
      - name: Sync to R2
        run: |
          # Pass 1: Static assets — long cache, immutable.
          aws s3 sync dist/ s3://${{ secrets.R2_BUCKET_NAME }}/ \
            --endpoint-url ${{ secrets.R2_ENDPOINT_URL }} \
            --delete \
            --exclude "gallery/*" \ # Exclude gallery from the first pass to ensure index.html gets the correct cache-control.
            --cache-control "public, max-age=31536000, immutable" \
            --exclude "*.html" \
            --exclude "*.xml" \
            --exclude "*.txt"

          # Pass 2: HTML and mutable files — revalidate on every request.
          # This ensures users see the latest deploy without a cache purge.
          aws s3 sync dist/ s3://${{ secrets.R2_BUCKET_NAME }}/ \
            --endpoint-url ${{ secrets.R2_ENDPOINT_URL }} \
            --cache-control "public, max-age=0, must-revalidate" \
            --exclude "*" \
            --include "*.html" \
            --include "*.xml" \
            --include "*.txt"

      # Optional: explicit cache purge if you serve long-TTL assets at stable URLs.
      # NOT needed if all JS/CSS filenames are content-hashed (which Astro does).
      # Uncomment only if you have assets at fixed URLs that change on deploy.
      #
      # - name: Purge Cloudflare cache
      #   run: |
      #     curl -X POST \
      #       "https://api.cloudflare.com/client/v4/zones/${{ secrets.CLOUDFLARE_ZONE_ID }}/purge_cache" \
      #       -H "Authorization: Bearer ${{ secrets.CLOUDFLARE_API_TOKEN }}" \
      #       -H "Content-Type: application/json" \
      #       --data '{"purge_everything":true}'

      - name: Deployment summary
        run: |
          echo "## Deployment Successful" >> $GITHUB_STEP_SUMMARY
          echo "" >> $GITHUB_STEP_SUMMARY
          echo "- **Target:** Cloudflare R2 (${{ secrets.R2_BUCKET_NAME }})" >> $GITHUB_STEP_SUMMARY
          echo "- **Domain:** https://<YOUR_DOMAIN>" >> $GITHUB_STEP_SUMMARY
          echo "- **Cache:** HTML revalidates on every request. Static assets cached 1 year." >> $GITHUB_STEP_SUMMARY
```

**Why `aws s3 sync` and not `wrangler`?** R2 is S3-compatible by design. The AWS CLI’s `s3 sync` command handles directory uploads, per-file `Cache-Control` headers, progress reporting, and `--delete` for stale file cleanup. As of wrangler v3.x, `wrangler r2 object put` only supports single-file uploads — there is no native directory deploy command. Using `aws s3 sync` with `--endpoint-url` pointed at R2 is the production-correct approach and mirrors exactly what the AWS workflow was already doing, just with a different endpoint.

**R2 upload size note:** R2 supports objects up to 5 TiB via multipart upload. The AWS CLI handles multipart automatically for files over 8 MB (configurable via `aws configure set s3.multipart_threshold`). Single PUT requests via the S3 API are limited to 5 GB. For a photography gallery with large original images, this is unlikely to be an issue, but be aware of the threshold if you serve video or very large assets.

### 5.2.1 Side-by-Side Workflow Diff

Key changes between the AWS workflow (§5.1) and the Cloudflare workflow (§5.2):

| Aspect | AWS (Before) | Cloudflare R2 (After) |
| --- | --- | --- |
| **Auth mechanism** | OIDC federation (`id-token: write` + `aws-actions/configure-aws-credentials`) | Static S3-compatible API credentials (`R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY`) |
| **Upload command** | `aws s3 sync` → S3 endpoint | `aws s3 sync --endpoint-url` → R2 endpoint |
| **Cache invalidation** | `aws cloudfront create-invalidation` (required, costs $0.005/path) | Not needed — HTML has edge TTL=0, assets use content-hashed filenames |
| **Deploy steps** | 3 steps (configure creds → sync → invalidate) | 1 step (sync) |
| **Permissions scope** | IAM role with S3 + CloudFront policies | R2 API token scoped to bucket |
| **Cache strategy** | Two-pass sync (immutable assets + must-revalidate HTML) | Identical two-pass sync (same `--cache-control` flags) |
| **Cost per deploy** | ~$0.005 (invalidation) + S3 PUT fees | $0.00 (no invalidation needed) |

[The exact diff between two deployment workflows. The Cloudflare one is shorter and simpler to follow](https://diffviewer.vercel.app/v2/diff#H4sIAAAAAAAAA-1YW28aRxT-K0fEUmwraxK7FwkpUTCQeBVsLBZaRbJEh90BJh5myFywaRKpL33rQ5-rSvlv_QX5CT2zu5hd74IdN1WTKg8WZuZcv3OZc3hT4RNdqVUEmdIaNOmMywUEzFAwEuo_BmfqTLg_KWruA-BCqvMRlxeDiOkZMeEkPQdgYmaNvvoKQMWcKSmmVJjMKUBEdajYzDAUCmeVRKmjynKcVbIsir62TNGoBkZZmhc2IpYbJ2imZGRDJzbPbBYz9C2cSBbmWGVsgs7ZBuBBRk7q_YyqKdM6Q80iz8hzig5cKEQrOQylMGi6rqG9JFoyv5LDJdfQMh5d6UswP3RnUNdGyRj45a2yQnsOITu0wliPE0O1WQp1FNrQWdZ6L5XYmNDwXFqD9kQ5h62maBuJXdPVMCV7Ov8mK3UlJ6DGztA-UZQh51R4elLVjsRDA5_O97NUF8xMruGKRN6cKh1HvejMSq0vtCGcY2RnVERUhIzqXC5YFIDSMOESQs8bKfkzGsRleD5inJbLTYDWGYhz0vCfJD7l3H1MUhIlFECUYSPEUa9H18b03pIyBXkDPokarCqTP8cimyTn1fyFoi7ZUJkXkQVq_n5leBSX1LVES4t7VdebsyxmpDTStRUs7ixb1bD15k1a93uZc3j37jZ52pQX4uNAjVKOTw9rSRVJMWJjq6iDC0JsPg5twjVsd_xmY6fEygvtXRXXkttzpxnumy1WklNsLh7R2jpDHMaaoggEGU0ZdDvt1qDePUlRXjE6TYqO4wIrMLWe-50iS6wLjXdV6SV-P2fmyA7riR9ekjTLvlTSIxYidCkVHBSK6m3BOtAHoB1DDDt-q1WrWUODg8Fhv_Gi1Ruc1I9baGwVzs7yUlCzF1GOqV96FRLsap7rw-iZexLskLPwAUzJpUfG9PHBo28Pvnv48OEDYNOpNWSIzaJSKolehtxGqKWyuzcxU34LsstbUZlLcyPVGNsaVYvqbvKQ5UnvwVHvuA2u0ek4f0BPpDJUQew9bI-kguC0jsG1honxzmcYBwzA1GqD6TonnEXYdG5Gbg0FE7cKVJZsfaCyVHGg1j1RS7OhwaWNnmHjMwn8tymD0PGMEh6cFAxFvalALLpyrDFSig1t3O9ZlKvvRrvTbz7rdk56g6Yf9Lr-Yb-HxT7wmxi6Ummu-Wl0sroOVMwcbOrwSqM5b8FQClkL99x5MTH9kx_qbb9ZT5U_3toOiSkyosBXr8FTcH_Pz9750f1rqUpxZkMr__rz1yzMOawS_HAu3LqmPT8CXsnKMg9Y9LjIBk-ewNZzv3fUPxx0-r3Tfq88BzJjK_bpKVGLm0KfmnDvHnx4_8cvWQGBDUNswiPL8_qDXut0EPSPj-vdl6WyPpLcg93d4AAnofCcmtruLsb-p42Fj_d3UJEJVjOTtyUKN6bu3ZR3kxewqCv_DN7NsbjBZrPW6fGFWxnGCiP474bvw_vffoeX0qp4inVt3-LcNKTA2dxVKDzy9mHKhMUZbm-97MqDilq_9MXBG3Girl78r7tffvf7uuYtqb6ueZ_zmreqZOju35xvsYhPsvDhTcZr13frjUYrCAYvWi-xtee3k-5-_ja3ozjeoNXo4ou0IirwFygKMpqtZ_V-u5f2fwyfNfLLX1GXy1d3v5DqH798IY63GfqxVmeSCeNZxa_HoXXSPO34-Jb3u-11o-eGpaF0__mi17zijPz5BOJ_vqL9k_H8P5rMe0SNk7E817lh-9ogW0gQvN-56zTr1MW_J6zirAEXK4qP-CKevfB52IPA4LgbAtE4Cuhk043gESwoURsmzU-BzPp5dzqlEUN7-QK2hUx__chth-45o9HO5lmYT3SbDCnHgbij2JgJwqFHL00yJi-vGhMixuhzfPPub1Y9cpc3GQAA)

The exact diff between two deployment workflows. The Cloudflare one is shorter and simpler to follow

### 5.3 API Token Scoping

Create a dedicated API token for CI/CD at [dash.cloudflare.com → My Profile → API Tokens → Create Token]:

**Required permissions:**

- `Account` → `Cloudflare R2 Storage` → `Edit` (scoped to the specific bucket only, not all buckets)

**Optional (for explicit cache purge in CI):**

- `Zone` → `Cache Purge` → `Edit` (scoped to the specific zone)

**Never use:**

- A Global API Key in CI/CD. It gives full account access. A leaked Global API Key means an attacker controls your entire Cloudflare account — DNS, firewall, all zones.
- An API token with broader permissions than needed. The principle: CI/CD should be able to write objects and purge cache. Nothing else. It should not be able to modify DNS records, change firewall rules, or access other buckets.

[Insert screenshot of Cloudflare API Token creation UI with correct permission selections]

### 5.4 GitHub Secrets Update

Replace old secrets with new ones. In your GitHub repository → Settings → Secrets and Variables → Actions:

**Remove (after migration is verified):**

| Secret | Reason |
| --- | --- |
| `AWS_ROLE_ARN` | No longer assuming IAM roles |
| `AWS_REGION` | Not needed for Cloudflare |
| `S3_BUCKET_NAME` | Replaced by R2 bucket in wrangler command |
| `CLOUDFRONT_DISTRIBUTION_ID` | No CloudFront to invalidate |

**Add:**

| Secret | Value | Notes |
| --- | --- | --- |
| `CLOUDFLARE_API_TOKEN` | `<token from 5.3>` | R2 write + cache purge |
| `CLOUDFLARE_ACCOUNT_ID` | `<from dashboard>` | Account identifier |
| `CLOUDFLARE_ZONE_ID` | `<CLOUDFLARE_ZONE_ID>` | Only if using cache purge |

**Cost note:** CloudFront invalidations are free up to 1,000 paths/month, then $0.005/path. A site that deploys on every push to `main` (say, 100 deploys/month with `/*` wildcard = 100 paths) stays in free tier. But a monorepo with multiple sites or a site with per-file invalidation can easily exceed 1,000 paths. Cloudflare cache purge is free and unlimited — another line item that quietly disappears.

---

## 6. Phase 4: Zero-Downtime DNS Cutover

This is the moment of truth. Until now, both stacks are running in parallel: S3+CloudFront serves live traffic, R2 has the data and Terraform config ready (but no custom domain attached yet). The DNS cutover switches users to Cloudflare.

### 6.1 Pre-Cutover: Reduce DNS TTL (48 Hours Before)

The existing `cloudflare_record.site_routing` has a default TTL (auto). Auto on Cloudflare means 300 seconds for proxied records, but our record is `proxied = false` (it points to CloudFront), so the TTL controls how long resolvers cache the CNAME.

Lower it to 60 seconds, 48 hours before the cutover:

```hcl
# In terraform/modules/dns/main.tf — temporary TTL reduction.
# Do this 48 hours before cutover to allow the old TTL to expire
# from all resolver caches worldwide.
resource "cloudflare_record" "site_routing" {
  zone_id = var.cloudflare_zone_id
  name    = var.domain_name
  type    = "CNAME"
  content = var.cloudfront_domain_name
  proxied = false
  ttl     = 60  # <-- Changed from default. 60 seconds = fast rollback capability.
}
```

```bash
terraform apply
# Confirm: cloudflare_record.site_routing will be updated in-place (ttl: auto → 60)
```

**Why 48 hours?** If the old TTL was 86400 (24 hours), resolvers that cached the record just before you lowered the TTL will hold the old value for up to 24 hours. Waiting 48 hours ensures even the worst-case resolver has expired and re-fetched with the new 60-second TTL. Only then is a rollback truly a 60-second operation.

**Pitfall:** If you skip this step and the old TTL is still 86400, a failed cutover means users are stuck pointing at the wrong stack for up to 24 hours. There is no way to force external DNS resolvers to flush their cache.

### 6.2 Freeze the Source

At cutover time, stop all CI/CD deploys to AWS. The S3 bucket should not receive new objects after this point — R2 is now the authoritative destination.

Practical ways to freeze:

- Disable the `deploy-site-aws.yml` workflow in GitHub (Settings → Actions → workflow → Disable)
- Or push the Cloudflare workflow and remove the AWS workflow in the same commit

### 6.3 The Terraform DNS Flip

The cutover uses the `cloudflare_r2_bucket_domain` resource that was deferred from Phase 2. This is the resource that simultaneously creates the DNS record and enables the Cloudflare CDN proxy for R2.

**Step 1: Remove the old DNS module from your Terraform config.**

The existing `cloudflare_record.site_routing` (CNAME to CloudFront) conflicts with `cloudflare_r2_bucket_domain`, which creates its own DNS record. You must remove the old one first:

```hcl
# terraform/environments/prod/main.tf
#
# REMOVE or comment out the old DNS module:
# module "dns" {
#   source                 = "../../modules/dns"
#   cloudflare_zone_id     = var.cloudflare_zone_id
#   domain_name            = var.domain_name
#   cloudfront_domain_name = module.cdn.cloudfront_domain_name
# }
```

```bash
# Remove the old DNS record from Terraform state.
# This tells Terraform to stop managing the resource without deleting it from Cloudflare.
# We do this instead of letting Terraform destroy it, because destroying and recreating
# the DNS record would cause a brief gap in resolution.
terraform state rm module.dns.cloudflare_record.site_routing
```

**Step 2: Add the `cloudflare_r2_bucket_domain` resource.**

Now add the domain binding to your `storage_r2` module (pass the `domain_name` and `zone_id` variables) or add it directly:

```hcl
# terraform/environments/prod/main.tf
#
# Add the R2 custom domain — THIS IS THE CUTOVER.
# Applying this resource:
# 1. Replaces the old CNAME with a new record pointing to R2
# 2. Enables Cloudflare proxy (CDN + TLS + DDoS)
# 3. Immediately starts serving traffic from R2

resource "cloudflare_r2_bucket_domain" "site" {
  account_id = var.cloudflare_account_id
  bucket     = module.storage_r2.bucket_name  # Output from the storage-r2 module
  domain     = var.domain_name
  zone_id    = var.cloudflare_zone_id
  enabled    = true
}
```

**Step 3: Apply.**

```bash
terraform plan
# Expected:
# - cloudflare_r2_bucket_domain.site will be created
# - No other changes (old DNS record was already removed from state)

terraform apply
```

DNS propagates globally within ~60 seconds (because you lowered the TTL 48 hours ago).

### 6.4 Verification

Immediately after applying, verify the cutover:

```bash
# Check 1: HTTP headers.
# Cloudflare-served responses include "server: cloudflare" and "cf-ray:" headers.
# CloudFront-served responses have "x-amz-cf-*" headers and "server: AmazonS3" or "server: CloudFront".
curl -I https://<YOUR_DOMAIN>

# Expected output (Cloudflare):
# HTTP/2 200
# server: cloudflare
# cf-ray: 8a1b2c3d4e5f6-IAD
# cf-cache-status: HIT (or MISS on first request)
# content-type: text/html; charset=utf-8
# strict-transport-security: max-age=31536000; includeSubDomains; preload
# x-frame-options: DENY
# x-content-type-options: nosniff

# BAD (still on CloudFront):
# server: CloudFront
# x-amz-cf-id: ...
# x-amz-cf-pop: IAD79-C1

# Check 2: Spot-check an asset.
curl -I https://<YOUR_DOMAIN>/gallery/photo-001.jpg
# Verify: content-type: image/jpeg (not application/octet-stream)
# Verify: cf-cache-status: HIT (or MISS → HIT on second request)

# Check 3: Root path serves index.html.
# R2 custom domains serve index.html for the root path automatically —
# no default_root_object setting needed (unlike CloudFront which requires it).
# Verify this works:
curl -s -o /dev/null -w "%{http_code}" https://<YOUR_DOMAIN>/
# Should return: 200

# Check 4: Custom 404 page.
# Hit a path that does not match any R2 object.
# If the Worker from Section 4.7 is deployed, this should return your custom 404.html.
# If you see a generic Cloudflare error page instead, the Worker route is misconfigured.
curl -s -o /dev/null -w "%{http_code}" https://<YOUR_DOMAIN>/this-page-does-not-exist
# Should return: 404
curl -s https://<YOUR_DOMAIN>/this-page-does-not-exist | head -5
# Should contain your custom 404 page content, NOT a Cloudflare 1000-series error

# Check 5: DNS resolution.
# Verify the CNAME no longer points to CloudFront.
dig <YOUR_DOMAIN> CNAME +short
# Should NOT return <CLOUDFRONT_DOMAIN_NAME>

nslookup <YOUR_DOMAIN>
# Should resolve to Cloudflare IP addresses (104.x.x.x or 172.x.x.x ranges)
```

**Monitor for 1-2 hours:**

- Cloudflare Analytics (Dashboard → Analytics) should show rising request counts.
- AWS CloudFront console metrics should show declining request counts (trailing off as DNS propagates).
- Check your site’s pages manually in a browser. Clear browser cache or use incognito.

[Insert screenshot of Cloudflare Analytics showing incoming traffic after cutover]

### 6.5 Rollback

If something is broken — wrong content, missing assets, broken routing — flip DNS back:

```hcl
# Revert to CloudFront in Terraform (or do it in the Cloudflare dashboard for speed):
resource "cloudflare_record" "site_routing" {
  zone_id = var.cloudflare_zone_id
  name    = var.domain_name
  type    = "CNAME"
  content = "<CLOUDFRONT_DOMAIN_NAME>"
  proxied = false
  ttl     = 60
}
```

```bash
terraform apply
# Traffic returns to CloudFront within 60 seconds (TTL is 60s from step 6.1).
```

Because the AWS stack is still fully operational (S3 has the data, CloudFront is still enabled), rollback is a one-line DNS change. The CloudFront distribution was never deleted — it is just not receiving traffic.

**This is why we do not touch AWS until Phase 5.** The old stack is your rollback guarantee.

---

## 7. Phase 5: Cleanup (Stopping the AWS Billing)

Do NOT start this phase until:

1. At least 1-2 hours have passed since the DNS cutover.
2. Cloudflare Analytics confirms traffic is flowing through Cloudflare.
3. CloudFront metrics confirm traffic has dropped to near zero.
4. You have tested the site thoroughly — all pages, all assets, all edge cases.

This phase destroys AWS resources. Once done, rollback to AWS requires re-creating everything from scratch.

### 7.1 Verify Traffic Has Moved

```bash
# CloudFront should show minimal or zero requests.
aws cloudfront get-distribution --id <CLOUDFRONT_DISTRIBUTION_ID> \
  --query 'Distribution.Status' --output text
# Should still be: Deployed (it's running, just not receiving traffic)

# Cloudflare should show all the traffic.
# Check: Dashboard → Analytics → Requests
```

### 7.2 Prepare S3 for Deletion

Terraform cannot delete a non-empty S3 bucket unless `force_destroy = true` is set. Add it before destroying:

```hcl
# terraform/modules/storage/main.tf — add force_destroy before teardown.
#
# force_destroy = true tells Terraform to empty the bucket automatically
# before deleting it. Without this, `terraform destroy` fails with
# "BucketNotEmpty: The bucket you tried to delete is not empty."
#
# WARNING: This deletes ALL objects in the bucket. Only set this when you are
# certain the data has been migrated and verified in R2.

resource "aws_s3_bucket" "site" {
  bucket        = var.bucket_name
  force_destroy = true  # <-- Added for teardown
}
```

```bash
terraform apply
# Confirms: aws_s3_bucket.site will be updated in-place (force_destroy: false → true)
```

### 7.3 Remove AWS Modules from Terraform Config

**Do NOT run `terraform destroy`.** By this point, your Terraform state contains both the old AWS stack and the new Cloudflare stack. A bare `terraform destroy` would destroy everything — including the Cloudflare resources that are currently serving your live site.

Instead, remove the old AWS module blocks from your `main.tf`, then let `terraform apply` destroy only the AWS resources.

[Insert diagram: BEFORE state (AWS modules + Cloudflare modules in same state file) vs AFTER state (only Cloudflare modules remain)]

**Step 1: Edit `main.tf` — remove the AWS module calls.**

```hcl
# terraform/environments/prod/main.tf
#
# BEFORE: main.tf has both old AWS modules and new Cloudflare modules.
# AFTER:  Only the Cloudflare modules remain.
#
# Remove these module blocks (or comment them out):
#   module "storage"     → aws_s3_bucket, public_access_block, versioning, lifecycle
#   module "certificate" → aws_acm_certificate, validation records
#   module "cdn"         → aws_cloudfront_distribution, OAC, cache policy, headers policy
#   module "dns"         → cloudflare_record (the old CNAME to CloudFront — already replaced by R2 domain)
#   module "ci"          → aws_iam_role, OIDC provider, IAM policies
#
# Keep these module blocks:
#   module "storage_r2"  → cloudflare_r2_bucket
#   module "cdn_r2"      → cloudflare_ruleset (cache + security headers + error pages worker)
#   cloudflare_r2_bucket_domain.site → the custom domain binding (added in Phase 4)
```

**Step 2: Plan and review.**

```bash
terraform plan
# Expected output:
# Plan: 0 to add, 0 to change, N to destroy.
#
# N should be the count of old AWS resources. Terraform sees that the modules
# no longer exist in the config, so it plans to destroy their resources.
#
# Review EVERY resource in the destroy list:
# - module.storage.aws_s3_bucket.site              → YES, destroy
# - module.cdn.aws_cloudfront_distribution.site     → YES, destroy
# - module.certificate.aws_acm_certificate.site     → YES, destroy
# - module.ci.aws_iam_role.github_actions           → YES, destroy
# - etc.
#
# If you see ANY cloudflare_* resources in the destroy list, STOP.
# That means you accidentally removed a Cloudflare module block.
```

**Step 3: Apply the destroy.**

```bash
terraform apply
# Type "yes" to confirm.
# This will take 15-20 minutes primarily because CloudFront distribution
# deletion requires AWS to disable the distribution at all edge locations first.
```

Expected destruction order (Terraform resolves this automatically):

1. **`module.ci`** — IAM role policy, IAM role, OIDC provider
2. **`module.cdn`** — CloudFront distribution (Terraform disables it first, then waits 15-20 minutes for AWS to decommission it, then deletes), S3 bucket policy, CloudFront OAC, response headers policy
3. **`module.certificate`** — ACM certificate validation, Cloudflare DNS validation record, ACM certificate
4. **`module.dns`** — Cloudflare CNAME record (already replaced by R2 domain, may already be gone)
5. **`module.storage`** — S3 lifecycle config, versioning, public access block, S3 bucket (force_destroy empties it first)

**What to preserve (read before destroying):**

- **`aws_iam_openid_connect_provider.github`** — If other repositories or workflows in this AWS account use GitHub OIDC for authentication (not just this gallery site), do NOT destroy the OIDC provider. It is shared infrastructure. Remove it from the destroy scope:

```bash
# Remove OIDC provider from Terraform state so it is not destroyed.
# The resource continues to exist in AWS, just no longer managed by this Terraform config.
terraform state rm module.ci.aws_iam_openid_connect_provider.github
```

- **S3 remote state bucket** — If you set up remote state (see `DEPLOYMENT_INSTRUCTIONS.md` in the companion repository), the `<TERRAFORM_STATE_BUCKET>` S3 bucket and `<TERRAFORM_LOCKS_TABLE>` DynamoDB table should NOT be destroyed as part of this. They are not in the module graph if you set them up separately. But verify: `terraform state list | grep terraform-state` — if they appear, `terraform state rm` them first.

### 7.4 Verify AWS Resources Are Gone

```bash
# S3 bucket should not exist.
aws s3 ls s3://<YOUR_BUCKET_NAME>
# Expected: An error occurred (NoSuchBucket)

# CloudFront distribution should not exist.
aws cloudfront list-distributions --query 'DistributionList.Items[?Id==`<CLOUDFRONT_DISTRIBUTION_ID>`]'
# Expected: empty array []

# IAM role should not exist (unless you preserved the OIDC provider).
aws iam get-role --role-name <IAM_ROLE_NAME>
# Expected: An error occurred (NoSuchEntity)

# ACM certificate should not exist.
aws acm list-certificates --query 'CertificateSummaryList[?DomainName==`<YOUR_DOMAIN>`]'
# Expected: empty array []
```

### 7.5 Clean Up GitHub Secrets

Remove the old AWS secrets from your GitHub repository:

- Settings → Secrets and Variables → Actions
- Delete: `AWS_ROLE_ARN`, `AWS_REGION`, `S3_BUCKET_NAME`, `CLOUDFRONT_DISTRIBUTION_ID`

Remove or archive the old workflow file:

- Delete `.github/workflows/deploy-site-aws.yml`
- Delete `.github/workflows/deploy-infra-aws.yml`
- Keep only `.github/workflows/deploy-site-cloudflare.yml`

### 7.6 Final Bill Check

Your last AWS bill will include:

- Normal S3 storage charges up to the deletion date.
- The one-time egress charge from the data migration ($0.09/GB × bucket size).
- Any CloudFront usage up to the DNS cutover.
- No further charges from the next billing cycle.

Verify in AWS Cost Explorer → filter by service → confirm S3 and CloudFront charges drop to $0 in the following month.

---

## 8. Migration Scenarios

The preceding phases cover the baseline scenario (Scenario A): a simple static site with 1:1 URL-to-file mapping. The following scenarios address common production configurations that require adjusted procedures.

**Identify which scenario matches your setup before starting the migration.**

### Scenario A: Simple Static Site (Baseline)

This is what the main article covers. HTML, CSS, JS files with content-hashed asset filenames. No client-side routing, no edge logic. The Astro gallery site (`thrigma.org`) is this scenario.

Migration procedure: follow Phases 1–5 as written above. No modifications needed.

---

### Scenario B: SPA with Client-Side Routing (React, Vue, Svelte, Angular, Astro SPA)

SPAs serve a single `index.html` and the JavaScript router interprets the URL path in the browser. A direct GET request to `/about` hits the storage backend, which returns 404 because no file exists at `/about`. The SPA needs the server/CDN to return `index.html` for all non-file paths.

**On AWS (current config):**

The existing CloudFront distribution has `custom_error_response` blocks that handle 403 and 404 by returning `/404.html` with a 404 status code. For a SPA, change this:

```hcl
# terraform/modules/cdn/main.tf — SPA adjustment
#
# BEFORE (static site — returns 404.html with 404 status):
# custom_error_response {
#   error_code = 403; response_code = 404; response_page_path = "/404.html"
# }
# custom_error_response {
#   error_code = 404; response_code = 404; response_page_path = "/404.html"
# }
#
# AFTER (SPA — returns index.html with 200 status):
# Every path that doesn't match an S3 object gets index.html.
# The JS router in the browser reads window.location and renders the correct view.
# Status code MUST be 200, not 404 — otherwise Google will index every deep link
# as a "Not Found" page and users will see broken behavior in some browsers.

custom_error_response {
  error_code            = 403
  response_code         = 200          # SPA: return 200, not 404
  response_page_path    = "/index.html" # SPA: serve index.html, not 404.html
  error_caching_min_ttl = 0            # Don't cache error responses
}

custom_error_response {
  error_code            = 404
  response_code         = 200
  response_page_path    = "/index.html"
  error_caching_min_ttl = 0
}
```

**On Cloudflare R2 (after migration):**

R2 with a custom domain does not have CloudFront-style custom error responses. Two options:

**Option 1: Cloudflare Transform Rule (URL Rewrite)**

```hcl
# terraform/modules/cdn-r2/spa_rewrite.tf
#
# Rewrite non-file paths to /index.html so the SPA router can handle them.
# This is the Cloudflare equivalent of CloudFront's custom_error_response for SPAs.

resource "cloudflare_ruleset" "spa_rewrite" {
  zone_id = var.cloudflare_zone_id
  name    = "SPA URL Rewrite"
  kind    = "zone"
  phase   = "http_request_transform"

  rules {
    action = "rewrite"
    action_parameters {
      uri {
        path {
          # Rewrite the path to /index.html.
          # The browser URL bar stays at /about — only the origin request changes.
          value = "/index.html"
        }
      }
    }
    # Match requests that do NOT have a file extension.
    # This catches: /about, /contact, /gallery/trip-2024
    # This skips: /app.a1b2c3.js, /style.css, /photo.jpg
    # The regex negative match ensures asset files are served directly from R2.
    expression  = "(not http.request.uri.path.extension in {\"js\" \"css\" \"html\" \"jpg\" \"jpeg\" \"png\" \"gif\" \"svg\" \"webp\" \"avif\" \"woff\" \"woff2\" \"ico\" \"json\" \"xml\" \"txt\" \"map\" \"webmanifest\"})"
    description = "SPA: rewrite non-file paths to /index.html"
    enabled     = true
  }
}
```

**Option 2: Cloudflare Worker (more control)**

For complex routing — e.g., you have API proxy paths that should not be rewritten, or you need to handle multiple SPAs under different path prefixes — a Worker gives full control:

```jsx
// workers/spa-router.js
//
// This Worker intercepts every request before it hits R2.
// If the request is for a path without a file extension,
// it rewrites the path to /index.html before fetching from R2.
// If the request has a file extension, it passes through unchanged.
//
//NOTE ON INFINITE LOOPS: Workers bound to a route via cloudflare_worker_route
// do NOT re-trigger themselves on subrequests. When this Worker calls
// fetch(rewritten), the request goes directly to the origin (R2), not back
// through this Worker. This is a Cloudflare Workers platform guarantee.
// See: https://developers.cloudflare.com/workers/runtime-apis/fetch/#worker-to-worker

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;

    // Check if the path has a file extension (last segment contains a dot).
    const hasExtension = path.split("/").pop().includes(".");

    // Skip API paths — forward them to your API without rewriting.
    // Adjust this pattern to match your backend routes.
    const isApiPath = path.startsWith("/api/");

    if (!hasExtension && !isApiPath) {
      // SPA route — serve index.html.
      // Clone the URL and change the pathname.
      const rewritten = new URL(request.url);
      rewritten.pathname = "/index.html";
      return fetch(rewritten.toString(), request);
    }

    // Static asset or API — pass through unchanged.
    return fetch(request);
  },
};
```

**WARNING: Scenario A (static multi-page) sites must NOT use the SPA rewrite rule.** The Transform Rule in Option 1 rewrites any path without a file extension to `/index.html`. On a static site with subdirectory `index.html` files (e.g., `/gallery/index.html`), this would bypass the subdirectory pages and always serve the root `index.html`. Use the Directory + 404 Worker from Section 4.7 for static sites instead.

**SPA cache strategy:**

`index.html` **must** have a short TTL or `no-cache`. It is the only entry point and changes on every deploy. If cached with a long TTL, users see stale content:

```hcl
# This is already handled by Rule 2 in the cache_rules from Section 4.5.
# HTML files get edge TTL = 0 (always revalidate with origin).
# Hashed assets (app.a1b2c3.js) get 1-year TTL.
```

During deployment, set `Cache-Control` headers explicitly:

```bash
# Upload index.html with no-cache.
wrangler r2 object put <YOUR_BUCKET_NAME>/index.html \
  --file ./dist/index.html \
  --content-type "text/html; charset=utf-8" \
  --cache-control "public, max-age=0, must-revalidate"

# Upload hashed assets with immutable cache.
wrangler r2 object put <YOUR_BUCKET_NAME>/_astro/app.a1b2c3.js \
  --file ./dist/_astro/app.a1b2c3.js \
  --content-type "application/javascript" \
  --cache-control "public, max-age=31536000, immutable"
```

For full builds, use the `aws s3 sync --endpoint-url` two-pass approach from Section 5.2 which handles split `Cache-Control` headers automatically. Do NOT use `wrangler r2 object put --directory` — it does not exist (see Section 5.2).

---

### Scenario C: Multi-Environment Setup (Dev / Staging / Production)

**Recommended architecture:**

| Environment | R2 Bucket | Domain | API Token |
| --- | --- | --- | --- |
| dev | `gallery-dev` | `dev.<YOUR_DOMAIN>` | `CLOUDFLARE_API_TOKEN_DEV` |
| staging | `gallery-staging` | `staging.<YOUR_DOMAIN>` | `CLOUDFLARE_API_TOKEN_STAGING` |
| production | `gallery-prod` | `<YOUR_DOMAIN>` | `CLOUDFLARE_API_TOKEN_PROD` |

Each environment has its own R2 bucket, subdomain, and scoped API token. A leaked staging token cannot write to the production bucket.

**Terraform pattern:**

Create a parameterized module:

```hcl
# terraform/modules/r2-site/main.tf
#
# A reusable module for each environment.
# Called once per environment with different var.environment values.

variable "environment" {
  description = "Environment name: dev, staging, or prod"
  type        = string
}

variable "domain_prefix" {
  description = "Subdomain prefix (empty string for production apex)"
  type        = string
  default     = ""
}

locals {
  # Construct bucket name: gallery-dev, gallery-staging, gallery-prod
  bucket_name = "gallery-${var.environment}"
  # Construct domain: dev.<YOUR_DOMAIN>, staging.<YOUR_DOMAIN>, <YOUR_DOMAIN>
  fqdn = var.domain_prefix != "" ? "${var.domain_prefix}.${var.domain_name}" : var.domain_name
}

resource "cloudflare_r2_bucket" "site" {
  account_id = var.cloudflare_account_id
  name       = local.bucket_name
  location   = var.location_hint
}

resource "cloudflare_r2_bucket_domain" "site" {
  account_id = var.cloudflare_account_id
  bucket     = cloudflare_r2_bucket.site.name
  domain     = local.fqdn
  zone_id    = var.cloudflare_zone_id
  enabled    = true
}
```

**Environment isolation:**

Use separate Terraform state files per environment. Do not use Terraform workspaces for environment separation in production — workspaces share the same backend configuration, meaning a `terraform workspace select prod && terraform destroy` typo can wipe production if you are not paying attention.

```
terraform/
  environments/
    dev/
      main.tf         # calls module with environment = "dev"
      terraform.tfvars
      terraform.tfstate (or remote backend key: "gallery/dev/terraform.tfstate")
    staging/
      main.tf
      terraform.tfvars
      terraform.tfstate (key: "gallery/staging/terraform.tfstate")
    prod/
      main.tf
      terraform.tfvars
      terraform.tfstate (key: "gallery/prod/terraform.tfstate")
```

**CI/CD pattern:**

```yaml
# .github/workflows/deploy-site-cloudflare.yml (multi-env)

on:
push:
branches:[main] # Auto-deploy to staging on merge to main
workflow_dispatch:
inputs:
environment:
type: choice
options:[staging, production]

jobs:
deploy:
runs-on: ubuntu-latest
    # GitHub Environment — "production" requires reviewer approval,
    # "staging" deploys automatically.
environment: ${{ github.event.inputs.environment || 'staging' }}
steps:
      # Deploy using aws s3 sync against R2's S3-compatible API.
      # Same approach as Section 5.2 — wrangler r2 object put does not support
      # directory uploads (see Section 5.2 for details).
-name: Deploy to R2
env:
AWS_ACCESS_KEY_ID: ${{ secrets.R2_ACCESS_KEY_ID }}
AWS_SECRET_ACCESS_KEY: ${{ secrets.R2_SECRET_ACCESS_KEY }}
AWS_DEFAULT_REGION: auto
        run:|
          BUCKET="gallery-${{ github.event.inputs.environment || 'staging' }}"

          # Pass 1: Static assets — long cache, immutable.
          aws s3 sync dist/ s3://$BUCKET/ \
            --endpoint-url ${{ secrets.R2_ENDPOINT_URL }} \
            --delete \
            --cache-control "public, max-age=31536000, immutable" \
            --exclude "*.html" \
            --exclude "*.xml" \
            --exclude "*.txt"

          # Pass 2: HTML and mutable files — revalidate on every request.
          aws s3 sync dist/ s3://$BUCKET/ \
            --endpoint-url ${{ secrets.R2_ENDPOINT_URL }} \
            --cache-control "public, max-age=0, must-revalidate" \
            --exclude "*" \
            --include "*.html" \
            --include "*.xml" \
            --include "*.txt"
```

Store `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `R2_ENDPOINT_URL` as **Environment Secrets** (not repository secrets) so each environment resolves its own scoped credentials.

**Migration sequence:** Migrate dev → staging → production. Do not flip production until staging has completed at least one full deploy cycle without issues. The one-time egress per environment is small — dev and staging are typically a fraction of production data.

---

### Scenario D: Large-Asset Migration (100 GB+)

Covered in Section 3.4 above. Key additional points for extremely large migrations:

**One-time egress cost:** S3 data transfer to the internet at ~$0.09/GB.

| Bucket Size | One-Time Egress Cost |
| --- | --- |
| 10 GB | $0.90 |
| 50 GB | $4.50 |
| 100 GB | $9.00 |
| 500 GB | $45.00 |
| 1 TB | $90.00 |

This appears on your last (and final) AWS bill. Factor it into the migration cost. Compare against the annual savings: a 500 GB site paying $0.085/GB × 500 GB/month = $510/year in egress alone. The $45 one-time migration cost pays for itself in the first month.

**Integrity verification script:**

```bash
#!/bin/bash
# verify-migration.sh
#
# Run this after migration to compare S3 source with R2 destination.
# Uses rclone check to verify every object exists in R2 with matching checksums.

set -euo pipefail

SOURCE="aws-s3:<YOUR_BUCKET_NAME>"
DEST="cloudflare-r2:<YOUR_BUCKET_NAME>"
LOG_FILE="migration-verification-$(date +%Y%m%d-%H%M%S).log"

echo "Starting integrity verification:$SOURCE →$DEST"
echo "Logging to:$LOG_FILE"

# --one-way: checks that every object in SOURCE exists in DEST with matching checksum.
# Does NOT check for extra objects in DEST that don't exist in SOURCE.
rclone check "$SOURCE" "$DEST" \
  --one-way \
  --checkers=32 \
  2>&1 | tee "$LOG_FILE"

# Check exit code.
if [ $? -eq 0 ]; then
  echo "PASS: All source objects verified in destination."
else
  echo "FAIL: Some objects are missing or have mismatched checksums. See$LOG_FILE."
  exit 1
fi
```

---

### Scenario E: Sites with Edge Logic (CloudFront Functions or Lambda@Edge)

If your CloudFront distribution has Functions or Lambda@Edge triggers, those need to be ported to Cloudflare Workers before migration. Do not skip this audit — missing edge logic causes silent behavioral changes that are hard to debug in production.

While Cloudflare workers may be seen as non-static per se, they are usually used together with serving static assets to falicitate experience for the users, including geo-based internationalization, A/B testing or image optimization, so they are covered in this article.

**Step 1: Audit existing edge functions.**

```bash
# List all CloudFront behaviors and their function associations.
aws cloudfront get-distribution-config --id <CLOUDFRONT_DISTRIBUTION_ID> \
  --query 'DistributionConfig.DefaultCacheBehavior.FunctionAssociations'

aws cloudfront get-distribution-config --id <CLOUDFRONT_DISTRIBUTION_ID> \
  --query 'DistributionConfig.DefaultCacheBehavior.LambdaFunctionAssociations'

# List all CloudFront Functions in the account.
aws cloudfront list-functions --query 'FunctionList.Items[*].{Name:Name,Runtime:FunctionConfig.Runtime,Stage:Status}'

# List Lambda@Edge functions (they're regular Lambda functions in us-east-1
# with a CloudFront trigger).
aws lambda list-functions --region us-east-1 \
  --query 'Functions[?starts_with(FunctionName, `us-east-1.`)]'
```

For each function, document:

- **What it does** (trailing slash redirect, geo redirect, auth check, A/B test)
- **Event type** (viewer-request, viewer-response, origin-request, origin-response)
- **Dependencies** (DynamoDB, secrets, external APIs)

**Step 2: Map to Cloudflare equivalents.**

| CloudFront Function / Lambda@Edge | Cloudflare Equivalent | Code Required? |
| --- | --- | --- |
| Trailing slash normalization (add/remove `/`) | Cloudflare Transform Rule → URL Normalize | No (UI toggle or Terraform `cloudflare_ruleset`) |
| `.html` extension stripping (`/about.html` → `/about`) | Cloudflare Transform Rule | No |
| Geo-based redirect (`US → /en`, `DE → /de`) | Cloudflare Transform Rule using `ip.geoip.country` | No |
| A/B testing / feature flags | Cloudflare Worker with `Math.random()` | Yes |
| Image optimization / resize | Cloudflare Image Resizing (paid add-on) or Worker | Depends |

**Example: Trailing slash normalization via Terraform**

```hcl
# Automatically redirect /about to /about/ (or vice versa).
# No Worker needed — this is a native Cloudflare feature.

resource "cloudflare_ruleset" "trailing_slash" {
  zone_id = var.cloudflare_zone_id
  name    = "Normalize trailing slashes"
  kind    = "zone"
  phase   = "http_request_transform"

  rules {
    action = "rewrite"
    action_parameters {
      uri {
        path {
          # Add trailing slash to all paths without a file extension.
          expression = "regex_replace(http.request.uri.path, \"^(/[^.]*[^/])$\", \"\\1/\")"
        }
      }
    }
    expression  = "(not http.request.uri.path.extension in {\"js\" \"css\" \"html\" \"jpg\" \"jpeg\" \"png\" \"gif\" \"svg\" \"webp\" \"woff\" \"woff2\" \"ico\" \"json\" \"xml\"})"
    description = "Add trailing slash to non-file paths"
    enabled     = true
  }
}
```

**Example: Geo-based redirect via Terraform**

```hcl
# Redirect users based on country.
# ip.geoip.country is available on all Cloudflare plans (including free).
# No Worker needed.

resource "cloudflare_ruleset" "geo_redirect" {
  zone_id = var.cloudflare_zone_id
  name    = "Geo-based redirects"
  kind    = "zone"
  phase   = "http_request_dynamic_redirect"

  rules {
    action = "redirect"
    action_parameters {
      from_value {
        target_url {
          value = "https://de.<YOUR_DOMAIN>"
        }
        status_code = 302
      }
    }
    expression  = "(ip.geoip.country eq \"DE\" and http.host eq \"<YOUR_DOMAIN>\")"
    description = "Redirect German users to German subdomain"
    enabled     = true
  }
}
```

**When to consider Cloudflare Pages instead of R2 direct:**

If your edge logic is extensive (more than 2-3 Workers), or you need:

- Per-branch preview URLs (PR previews)
- `_redirects` and `_headers` files (Netlify/Vercel convention)
- Built-in build pipeline (no separate CI/CD needed)
- Framework-specific features (SSR, server-side rendering)

…then Cloudflare Pages is a better migration target. Pages runs on top of R2 + Workers internally but adds a developer-experience layer. R2 direct is slightly cheaper and simpler; Pages trades that for convenience.

Both can be managed with Terraform (`cloudflare_pages_project` resource).

Overall, at this stage you should consider if your website is even static, and explore how dynamic websites are usually being deployed to Cloudflare in other articles…

---

## 9. Conclusion

**The billing math:**

- AWS S3 + CloudFront: ~$4.50/month at low traffic, scaling linearly with egress. No upper bound. A traffic spike is a billing event.
- Cloudflare R2: $0.00/month for a small site within the free tier (10 GB storage, 10M reads). Even sites exceeding the free tier pay a fraction of the AWS bill. Egress is always free.

Annual savings range from $50 (low-traffic personal site) to $500+ (medium-traffic production site). For high-traffic sites serving terabytes of egress, the savings are in the thousands.

**Operational simplification (the hidden benefit):**

Things you no longer manage after migration:

- CloudFront distribution configuration (origins, behaviors, error pages, cache policies)
- ACM certificate provisioning, DNS validation, and renewal
- CloudFront invalidations as a deploy step (and their cost)
- IAM OIDC federation for CI/CD (replaced by a simple API token)
- Multi-region certificate constraints (ACM must be in us-east-1 for CloudFront)
- CloudFront price class decisions (PriceClass_100, PriceClass_200, PriceClass_All)

**Reversibility:**

The migration is fully reversible at every stage:

- Before Phase 5 (cleanup): DNS flip back to CloudFront. 60-second rollback.
- After Phase 5: Re-create the AWS stack from the Terraform configs (which you still have in version control). Longer, but possible.

**S3 API compatibility:**

Cloudflare R2 speaks the S3 API. Every tool that works with S3 continues to work with R2:

- AWS CLI (`aws s3` with `-endpoint-url`)
- rclone
- Any S3 SDK (boto3, aws-sdk-js, etc.)
- GitHub Actions that use S3 upload actions
- Terraform with the AWS provider’s S3 resources (with endpoint override)

There is no tooling lock-in. If you ever need to migrate away from R2 back to S3 or to another S3-compatible provider (MinIO, Backblaze B2, Google Cloud Storage with S3 interop), the same tools work in reverse.

**Next step:** Clone the companion Terraform configuration from the article’s repository:

```bash
git clone https://github.com/ivan-dutov-work/migrate-from-aws-to-cloudflare
cd migrate-from-aws-to-cloudflare/terraform/environments/prod
terraform plan
```

The infrastructure code is production-ready and validated against the `thrigma.org` deployment documented throughout this guide.

[Insert final architecture diagram: side-by-side “Before” (S3 → CloudFront → Route53/Cloudflare DNS → User) and “After” (R2 → Cloudflare CDN/DNS/TLS → User)]

![architecture-diagram.png](architecture-diagram.png)