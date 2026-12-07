# Provider v4 has no resource for R2 custom domains, so this calls the API.
# Requires CLOUDFLARE_API_TOKEN. Destroying this resource does not unbind the domain.
resource "terraform_data" "r2_custom_domain" {
  count = var.enable_domain ? 1 : 0

  input = {
    account_id = var.cloudflare_account_id
    bucket     = cloudflare_r2_bucket.site.name
    domain     = var.domain_name
    zone_id    = var.cloudflare_zone_id
  }

  provisioner "local-exec" {
    command = <<-EOT
      curl --fail-with-body --silent --show-error \
        --request POST "https://api.cloudflare.com/client/v4/accounts/${self.input.account_id}/r2/buckets/${self.input.bucket}/domains/custom" \
        --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
        --header "Content-Type: application/json" \
        --data '{"domain":"${self.input.domain}","zoneId":"${self.input.zone_id}","enabled":true}'
    EOT
  }
}
