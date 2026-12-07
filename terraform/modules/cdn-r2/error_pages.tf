# R2 custom domains neither resolve /dir/ to /dir/index.html nor serve a custom 404.
resource "cloudflare_workers_script" "error_pages" {
  account_id = var.cloudflare_account_id
  name       = "error-pages-${replace(var.domain_name, ".", "-")}"
  module     = true

  compatibility_date = "2024-09-23"

  content = file("${path.module}/src/error_pages.js")
}

resource "cloudflare_workers_route" "error_pages" {
  zone_id     = var.cloudflare_zone_id
  pattern     = "${var.domain_name}/*"
  script_name = cloudflare_workers_script.error_pages.name
}
