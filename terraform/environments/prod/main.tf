module "storage_r2" {
  source = "../../modules/storage-r2"

  cloudflare_account_id = var.cloudflare_account_id
  cloudflare_zone_id    = var.cloudflare_zone_id
  bucket_name           = var.bucket_name
  domain_name           = var.domain_name
  location_hint         = var.r2_location_hint

  enable_domain = true
}

module "cdn_r2" {
  source = "../../modules/cdn-r2"

  cloudflare_account_id = var.cloudflare_account_id
  cloudflare_zone_id    = var.cloudflare_zone_id
  domain_name           = var.domain_name
}
