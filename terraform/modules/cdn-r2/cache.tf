terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = ">= 4.20, < 5.0"
    }
  }
}

# Cache static assets aggressively, revalidate HTML on every request.
resource "cloudflare_ruleset" "cache_rules" {
  zone_id = var.cloudflare_zone_id
  name    = "R2 Cache Rules"
  kind    = "zone"
  phase   = "http_request_cache_settings"

  # Rule 1: Cache static assets for 1 year.
  # Content-hashed filenames from the Astro build make this safe.
  # CRITICAL: Only cache 200 responses for 1 year. Cache 404s for 60 seconds.
  # Without this, a single missing asset gets cached as 404 at edge for a year.
  rules {
    action = "set_cache_settings"
    action_parameters {
      cache = true
      edge_ttl {
        mode    = "override_origin"
        default = 31536000
        status_code_ttl {
          status_code = 404
          value       = 60
        }
        status_code_ttl {
          status_code_range {
            from = 500
            to   = 599
          }
          value = 0
        }
      }
      browser_ttl {
        mode    = "override_origin"
        default = 31536000
      }
    }
    expression  = "(http.host eq \"${var.domain_name}\" and http.request.uri.path.extension in {\"js\" \"css\" \"jpg\" \"jpeg\" \"png\" \"gif\" \"svg\" \"webp\" \"avif\" \"woff\" \"woff2\" \"ico\"})"
    description = "Cache static assets for 1 year (200s only), 404s for 60s"
    enabled     = true
  }

  # Rule 2: Revalidate HTML on every request.
  # Uses respect_origin mode so Cloudflare honours the Cache-Control headers
  # set during deploy (max-age=0, must-revalidate). Deploys are visible immediately.
  rules {
    action = "set_cache_settings"
    action_parameters {
      cache = true
      edge_ttl {
        mode = "respect_origin"
      }
      browser_ttl {
        mode = "respect_origin"
      }
    }
    expression  = "(http.host eq \"${var.domain_name}\" and (http.request.uri.path.extension eq \"html\" or http.request.uri.path eq \"/\"))"
    description = "Revalidate HTML on every request"
    enabled     = true
  }
}
