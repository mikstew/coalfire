variable "aws_region" {
  description = "AWS region to deploy resources into."
  type        = string
  default     = "us-west-2"
}

variable "resource_prefix" {
  description = "Prefix used when naming resources."
  type        = string
  default     = "coalfire"
}
