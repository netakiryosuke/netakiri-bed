# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudfront_function
resource "aws_cloudfront_function" "url_rewrite" {
  name    = "${var.function_name_prefix}-url-rewrite"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = file("${path.module}/viewer-request.js")
}

# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudfront_distribution
resource "aws_cloudfront_distribution" "main" {
  enabled             = true
  default_root_object = var.default_root_object

  origin {
    domain_name              = var.bucket_regional_domain_name
    origin_id                = var.origin_id
    origin_access_control_id = var.oac_id
  }

  custom_error_response {
    error_code         = 403
    response_code      = 404
    response_page_path = "/404.html"
  }

  custom_error_response {
    error_code         = 404
    response_code      = 404
    response_page_path = "/404.html"
  }

  # ハッシュ付き静的アセットは1年キャッシュ可能
  ordered_cache_behavior {
    path_pattern     = "_next/static/*"
    allowed_methods  = ["GET", "HEAD"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = var.origin_id

    cache_policy_id        = "658327ea-f89d-4fab-a63d-7e88639e58f6" # CachingOptimized
    viewer_protocol_policy = "redirect-to-https"
    compress               = true
  }

  default_cache_behavior {
    allowed_methods  = ["GET", "HEAD"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = var.origin_id

    cache_policy_id        = "658327ea-f89d-4fab-a63d-7e88639e58f6" # CachingOptimized
    viewer_protocol_policy = "redirect-to-https"
    compress               = true

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.url_rewrite.arn
    }
  }

  price_class = "PriceClass_200"

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  aliases = [var.domain_name]

  viewer_certificate {
    acm_certificate_arn      = var.acm_certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group
resource "aws_cloudwatch_log_group" "cloudfront_access" {
  provider = aws.useast1

  name              = var.access_log_group_name
  retention_in_days = var.access_log_retention_in_days
}

# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_delivery_source
resource "aws_cloudwatch_log_delivery_source" "cloudfront_access" {
  provider = aws.useast1

  name         = aws_cloudwatch_log_group.cloudfront_access.name
  resource_arn = aws_cloudfront_distribution.main.arn
  log_type     = "ACCESS_LOGS"
}

# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_delivery_destination
resource "aws_cloudwatch_log_delivery_destination" "cloudfront_access" {
  provider = aws.useast1

  name          = aws_cloudwatch_log_group.cloudfront_access.name
  output_format = "json"

  delivery_destination_configuration {
    destination_resource_arn = aws_cloudwatch_log_group.cloudfront_access.arn
  }
}

# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_delivery
resource "aws_cloudwatch_log_delivery" "cloudfront_access" {
  provider = aws.useast1

  delivery_source_name     = aws_cloudwatch_log_delivery_source.cloudfront_access.name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.cloudfront_access.arn

  # クエリ文字列と Referer は、CloudFront Function で選んだ項目だけを記録する。
  record_fields = [
    "date",
    "time",
    "c-ip",
    "c-country",
    "asn",
    "cs-method",
    "cs-uri-stem",
    "sc-status",
    "cs(User-Agent)",
    "cs-protocol-version",
    "time-taken",
    "x-edge-result-type",
    "x-edge-detailed-result-type",
    "x-edge-request-id",
    "viewer-request-log-data",
  ]
}

# https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_query_definition
resource "aws_cloudwatch_query_definition" "cloudfront_attribution" {
  provider = aws.useast1

  name            = "${var.access_log_query_name_prefix}/Attribution and AI bots"
  log_group_names = [aws_cloudwatch_log_group.cloudfront_access.name]
  query_string    = <<-EOT
    fields jsonParse(urldecode(`viewer-request-log-data`)) as viewer
    | fields viewer.utm_source as source, viewer.utm_medium as medium,
        viewer.utm_campaign as campaign, viewer.referrer_host as referrer_host,
        `cs(User-Agent)` as user_agent, `cs-uri-stem` as path
    | filter ispresent(source) or ispresent(medium) or ispresent(campaign)
        or referrer_host like /(^|\.)(chatgpt\.com|claude\.ai|perplexity\.ai|gemini\.google\.com|copilot\.microsoft\.com)$/
        or user_agent like /OAI-SearchBot|ChatGPT-User|GPTBot|ClaudeBot|Claude-SearchBot|Claude-User|PerplexityBot|Perplexity-User/
    | display @timestamp, path, source, medium, campaign, referrer_host, user_agent
    | sort @timestamp desc
    | limit 100
  EOT
}

resource "aws_cloudwatch_query_definition" "cloudfront_request_bursts" {
  provider = aws.useast1

  name            = "${var.access_log_query_name_prefix}/Request volume by IP"
  log_group_names = [aws_cloudwatch_log_group.cloudfront_access.name]
  query_string    = <<-EOT
    fields `c-ip` as client_ip, toInt(`sc-status`) as status, `cs-uri-stem` as path
    | stats count(*) as requests, count_distinct(path) as distinct_paths,
        sum(if(status >= 400 and status < 600, 1, 0)) as http_errors
        by bin(5m) as period, client_ip
    | sort requests desc
    | limit 100
  EOT
}

resource "aws_cloudwatch_query_definition" "cloudfront_request_errors" {
  provider = aws.useast1

  name            = "${var.access_log_query_name_prefix}/HTTP errors and unexpected methods"
  log_group_names = [aws_cloudwatch_log_group.cloudfront_access.name]
  query_string    = <<-EOT
    fields @timestamp, `c-ip` as client_ip, `cs-method` as method,
        `cs-uri-stem` as path, toInt(`sc-status`) as status, `cs(User-Agent)` as user_agent,
        `x-edge-detailed-result-type` as result, `x-edge-request-id` as request_id
    | filter (status >= 400 and status < 600) or (method != "GET" and method != "HEAD")
    | sort @timestamp desc
    | limit 100
  EOT
}
