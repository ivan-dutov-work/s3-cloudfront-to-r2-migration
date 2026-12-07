resource "cloudflare_ruleset" "security_headers" {
  zone_id = var.cloudflare_zone_id
  name    = "Security Response Headers"
  kind    = "zone"
  phase   = "http_response_headers_transform"

  rules {
    action = "rewrite"
    action_parameters {
      headers {
        name      = "Referrer-Policy"
        operation = "set"
        value     = "strict-origin-when-cross-origin"
      }

      headers {
        name      = "Strict-Transport-Security"
        operation = "set"
        value     = "max-age=31536000"
      }

      headers {
        name      = "X-Content-Type-Options"
        operation = "set"
        value     = "nosniff"
      }

      headers {
        name      = "X-Frame-Options"
        operation = "set"
        value     = "DENY"
      }

      headers {
        name      = "X-XSS-Protection"
        operation = "set"
        value     = "1; mode=block"
      }
    }
    expression  = "(http.host eq \"${var.domain_name}\")"
    description = "Add security response headers to ${var.domain_name}"
    enabled     = true
  }
}
