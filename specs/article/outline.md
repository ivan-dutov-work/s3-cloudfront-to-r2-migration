Topic of the article -- Migrating a static website from S3+CloudFront to Cloudflare R2 to reduce costs

**1. Introduction & The Math (The "Why")** — _(Already written. See `# Article` section below.)_

---

**2. Prerequisites: Preparing for the Move**

- Active Cloudflare account with the target domain's DNS managed by Cloudflare (or migrated as part of this guide using Cloudflare's nameserver change flow).
- AWS credentials with read access to S3 and CloudFront for the migration step only. The narrowed IAM policy is in `terraform/minimal-user-permissions.json`.
- Terraform >= 1.5 installed locally.
- `wrangler` CLI installed (`npm install -g wrangler`) and authenticated (`wrangler login`).
- `aws` CLI configured for the source account.
- Access to the GitHub repository's Settings → Secrets and Actions to update CI/CD credentials after the migration.

---

**3. Phase 1: Moving the Data to Cloudflare R2**

- **Create the R2 bucket** — via Terraform (`cloudflare_r2_bucket`) or the dashboard. Choose a [location hint](https://developers.cloudflare.com/r2/reference/data-location/) (`ENAM`, `WNAM`, `EEUR`, `APAC`) matching your primary audience.
- **The Easy Way — R2 Migrator (Super Slurper):** Paste S3 credentials and bucket name into the Cloudflare dashboard. Super Slurper pulls objects directly from S3 to R2 without passing through your local machine. Suitable for buckets up to ~50 GB with a stable network.
- **The CLI Way — `aws s3 sync` to R2:** Configure the AWS CLI with an R2-compatible profile (S3-compatible endpoint `https://<account_id>.r2.cloudflarestorage.com`). Run `aws s3 sync s3://source s3://dest --endpoint-url ...`. Gives per-file progress and scripting control.
- **Large-asset addendum (see Scenario D):** For 100 GB+, use `rclone --checksum` with parallel transfers. Covered specifically in Scenario D below.
- **Preserving `Content-Type` headers:** After migration, verify that objects have correct MIME types (`image/jpeg`, not `application/octet-stream`). Spot-check with `curl -I` on a few assets — browsers will download images rather than render them if the `Content-Type` is wrong.

---

**4. Phase 2: The Cloudflare R2 Terraform Config (Migration Target)**

This section presents the "after" Terraform state: the full Cloudflare destination config. Show the complete code before applying it.

- **`cloudflare_r2_bucket`** with a `location` hint. No region in the AWS sense — the hint guides physical placement, but R2's CDN serves globally regardless.
- **`cloudflare_r2_bucket_cors_configuration`** — include this if the site serves assets to other origins (embedded galleries, cross-origin image loads). Omit for a straightforward public-read site.
- **`cloudflare_r2_bucket_domain`** — maps the custom domain to the R2 bucket. Automatically enables the Cloudflare proxy (`proxied = true`), which gives CDN, DDoS protection, and Cloudflare Analytics at no extra charge. This is what replaces CloudFront in the stack — and the key reason there is no egress fee.
  - _Note on provider version:_ `providers.tf` pins to `cloudflare/cloudflare ~> 4.0`. The `cloudflare_r2_bucket_domain` resource was introduced in the v4 series — verify your exact minor version supports it via the provider changelog.
- **Cache Rules (`cloudflare_ruleset`)** — Replace CloudFront's managed cache policy. Show: "Cache Everything" for static assets with a long TTL, and a separate "Bypass Cache" rule for `index.html` so fresh deployments are immediately visible without explicit purge.
- **Security headers via Transform Rules** — Cloudflare Managed Transform Rules or a `cloudflare_ruleset` response header modification mirrors the AWS CloudFront Response Headers Policy that we added in Section 0. Show the Terraform equivalent so the security posture is maintained post-migration.

---

**5. Phase 3: Updating Your CI/CD Deployment**

- **Before (AWS):** `aws-actions/configure-aws-credentials` (OIDC role swap) → `aws s3 sync dist/ s3://bucket` → `aws cloudfront create-invalidation`. Two AWS API surfaces and a CloudFront-specific step.
- **After (Cloudflare):** A `CLOUDFLARE_API_TOKEN` secret (scoped to R2 Object Read+Write on the specific bucket) → `wrangler r2 object put` or the `cloudflare/wrangler-action` GitHub Action for full directory deploys. No cache invalidation step — Cloudflare serves fresh content on the next request after a PUT, or you trigger a free cache purge via the Cloudflare API if you need immediate edge expiry.
- **API token scoping:** The token must have `Account: R2 Storage Object Read and Write` (scoped to the specific bucket only) and optionally `Zone: Cache Purge (Edit)` for programmatic purge. Never use an account-level API key in CI/CD.
- **Show the workflow YAML diff:** A side-by-side before/after GitHub Actions workflow highlighting: the replaced `configure-aws-credentials` step, the `aws s3 sync + create-invalidation` commands becoming `wrangler`, and where the new secret is stored.
- **Remark (cost):** CloudFront invalidations are free up to 1,000 paths/month, then $0.005/path. On a site that deploys frequently (e.g., every push to `main`), this adds up. Cloudflare cache purge is free and unlimited — another line item eliminated.

---

**6. Phase 4: Zero-Downtime DNS Cutover**

- **Pre-cutover TTL reduction (48 hours before):** Lower the DNS TTL for the site CNAME to 60 seconds. A missed DNS TTL that is still at 86,400s means a failed cutover takes up to 24 hours to roll back. 60 seconds means you can recover in under a minute.
- **Parallel stack operation:** At cutover time, both stacks are live. S3 is frozen (new deploys only go to R2 from this point). Users still receive AWS-served content until the DNS record changes.
- **The Terraform flip:** In `main.tf`, update `cloudflare_record.site_routing`: change `content` from the CloudFront distribution domain to the R2 custom domain endpoint, and flip `proxied` from `false` to `true`. Run `terraform apply`. DNS propagates globally within ~60 seconds.
- **Verification:** `curl -I https://your-domain.com` — look for `server: cloudflare` and a `cf-ray:` response header. CloudFront-served responses have neither. Cloudflare Analytics should show rising request counts.
- **Rollback:** Change the DNS record back (via Terraform or the Cloudflare dashboard). Because the TTL is now 60 seconds, users are on the old stack within 1–2 minutes.

---

**7. Phase 5: Cleanup (Stopping the AWS Billing)**

- **Wait at least 1–2 hours** after the DNS flip before touching AWS. Monitor CloudFront metrics — traffic should decline to near zero as DNS propagates.
- **Verify** with Cloudflare Analytics showing incoming requests and CloudFront showing outgoing requests dropping.
- **Empty the S3 bucket** before Terraform can delete it (set `force_destroy = true` on `aws_s3_bucket` if you want Terraform to handle this automatically, with the understanding that the flag only takes effect on destroy).
- **`terraform destroy`** in order: CloudFront distribution (Terraform disables it automatically before deletion — this takes 15–20 minutes), ACM certificate, S3 bucket policy, bucket, lifecycle configuration, IAM role and policy, OIDC provider.
- **What to preserve:** If other repositories or workflows use the `aws_iam_openid_connect_provider.github` OIDC provider, remove it from the destroy scope or move it to a shared infrastructure stack first.

---

**8. Migration Scenarios**

The preceding phases cover Scenario A. The following sections address common production configurations that require adjusted procedures. Identify which scenario matches your setup before starting the migration.

**Scenario A: Simple Static Site (Baseline)**

Covered by the main article flow. HTML/CSS/JS files with a 1:1 URL-to-file mapping. No client-side routing, no edge logic. The migration is a straightforward data move.

---

**Scenario B: SPA with Client-Side Routing (React, Vue, Svelte, Angular, Astro SPA)**

SPAs use a single `index.html` and the browser History API for routing. A direct URL hit to `/about` returns a 404/403 from the bucket because `/about/index.html` does not exist as a file.

- **On AWS (current config):** The `custom_error_response` blocks added to `main.tf` need a small adjustment for SPAs: change both `response_code` values from `404` to `200` and both `response_page_path` values to `/index.html`. This tells CloudFront to serve `index.html` with a `200 OK` so the JavaScript router can interpret the URL and render the right view. Do _not_ use `404` + `/index.html` for a SPA — users and search engines will see a "Not Found" status on every deep link.
- **On Cloudflare R2:** A `cloudflare_ruleset` with a URL rewrite action rewrites all non-file-extension paths to `/index.html`. A Cloudflare Worker provides more precision for complex routing (e.g., skip API proxy paths).
- **Caching for SPAs:** `index.html` must be `Cache-Control: no-cache` (or very short TTL) — it changes on every deploy and must be fresh. Hashed asset files (`app.abc123.js`) can be `Cache-Control: max-age=31536000, immutable`. Show the Cloudflare Cache Rule that implements this split by file extension or naming pattern, mirroring what a CloudFront cache behavior with path patterns previously handled.
- **Deployment:** Include correct `Content-Type` and `Cache-Control` headers when uploading to R2. `wrangler r2 object put` accepts `--content-type` and `--cache-control` flags per object. For full builds, a `wrangler.toml` with `[vars]` header configuration or a small upload script handles bulk header assignment.

---

**Scenario C: Multi-Environment Setup (Dev / Staging / Production)**

- **Recommended pattern:** Separate R2 buckets (`gallery-dev`, `gallery-staging`, `gallery-prod`), separate subdomains, separate API tokens. Each token is scoped to its bucket only — a leaked staging token cannot affect production.
- **Terraform pattern:** A `modules/cloudflare-r2-site` module parameterized by `var.environment`. Use separate state files per environment (separate S3 backend keys or separate Terraform workspaces — prefer separate state files for true blast-radius isolation).
- **CI/CD pattern:** Store `CLOUDFLARE_API_TOKEN_STAGING` and `CLOUDFLARE_API_TOKEN_PROD` as separate GitHub Environment Secrets. Staging deploys automatically on push to `main`. Production deploys require a manual `workflow_dispatch` trigger or a release tag, protected by a GitHub Environment with required reviewer approval.
- **Migration sequence:** Migrate dev → staging → production in order. Do not flip production until staging has completed at least one full deployment cycle without issues. The one-time egress per environment is small (dev and staging are typically a fraction of production size).

---

**Scenario D: Large-Asset Migration (100 GB+)**

Super Slurper and bare `aws s3 sync` can time out or stall on very large buckets.

- **Use rclone:** Configure two rclone remotes — `aws-s3` (source) and `cloudflare-r2` (destination, using R2's S3-compatible API). Run `rclone sync --checksum --progress --transfers=32`. The `--checksum` flag verifies each object by MD5 rather than just comparing size and modification time, catching silent corruption. `--transfers=32` parallelizes across 32 concurrent streams.
- **Phased migration for >500 GB:** Perform an initial bulk copy while S3 is still live (takes hours). Immediately before the DNS cutover, run a fast incremental sync to catch any objects uploaded during the migration window. The S3 bucket should be frozen (no new writes) for the duration of the incremental sync.
- **One-time egress cost:** S3 data transfer to the internet is billed at ~$0.09/GB. A 500 GB migration costs ~$45 in one-time egress from AWS. Factor this into the total migration cost — it appears on the first (and last) AWS bill alongside the month's normal charges.
- **Integrity verification:** After migration completes, run `rclone check --one-way` comparing S3 source to R2 destination. Log the output. This command reports any files present in the source but absent from the destination, or with mismatched checksums. Document the verification output in your migration runbook.

---

**Scenario E: Sites with Edge Logic (CloudFront Functions or Lambda@Edge)**

Some production sites attach logic at the CDN edge: URL normalization (trailing slashes, `.html` stripping), geolocation-based redirects, A/B testing, or token-based authentication.

- **Audit first:** List every CloudFront behavior with a Function Association or Lambda@Edge trigger. Note what each function does, its event type (viewer-request, origin-request, etc.), and its dependencies.
- **Cloudflare equivalents:**
  - Trailing slash normalization / `.html` extension stripping → Cloudflare Transform Rule (no code required, pure UI or Terraform config).
  - Geolocation-based redirects → Cloudflare Transform Rule using the `ip.geoip.country` field.
  - JWT / cookie-based edge auth → Cloudflare Worker with Workers KV for key/secret storage.
  - A/B testing / feature flags → Cloudflare Worker with `Math.random()` and `cf-cache-status: BYPASS` for the variant bucket.
- **Migration path:** Port each CloudFront Function or Lambda@Edge to a Cloudflare Worker. Workers run V8 isolates on Cloudflare's full global network (not just regional edge nodes like Lambda@Edge). The Workers runtime is Web-standard (Fetch API, `Request`/`Response`, `crypto`) — most CloudFront Function logic translates directly with minimal changes.
- **When to consider Cloudflare Pages instead:** If edge logic is extensive or you rely on preview deployments, consider Cloudflare Pages as the migration target instead of R2 direct. Pages natively supports Workers-based routing, `_redirects` and `_headers` files (like Netlify/Vercel conventions), and per-branch preview URLs. R2 direct is slightly cheaper and simpler; Pages adds a developer-experience layer on top of it. Both can be managed with Terraform.

---

**9. Conclusion**

- Recap the cost case — the billing math is the headline, but the operational simplification (no CloudFront distribution management, no invalidation budget, no multi-region certificate complexity) is the long-term benefit.
- Emphasize that the migration is fully reversible: the AWS stack remains functional until explicitly destroyed in Phase 5. The worst-case recovery is a DNS record change and a 60-second wait.
- Note Cloudflare R2's S3 API compatibility: every existing tool — rclone, the AWS CLI, S3 SDKs, GitHub Actions S3 upload actions — continues to work without modification. There is no tooling lock-in on the Cloudflare side.
- Point to the companion Terraform configuration as a production-ready starting point for readers who want to skip straight to deploying infrastructure rather than building it from scratch.
