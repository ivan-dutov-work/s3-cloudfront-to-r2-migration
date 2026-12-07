output "website_url" {
  description = "Live website URL"
  value       = "https://${var.domain_name}"
}

output "r2_bucket_name" {
  description = "Name of the R2 bucket holding the site assets"
  value       = module.storage_r2.bucket_name
}
