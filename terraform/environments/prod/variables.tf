variable "domain_name" {
  description = "The custom domain for the website (e.g. gallery.example.com)"
  type        = string
}

variable "cloudflare_account_id" {
  description = "Cloudflare Account ID (Dashboard → right sidebar on any zone page)"
  type        = string
}

variable "cloudflare_zone_id" {
  description = "Cloudflare Zone ID for the domain"
  type        = string
}

variable "bucket_name" {
  description = "R2 bucket name"
  type        = string
}

variable "r2_location_hint" {
  description = "Cloudflare R2 Location Hint (e.g., 'auto' or 'ENAM')"
  type        = string
  default     = "ENAM"
}
