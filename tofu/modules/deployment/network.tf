data "aws_availability_zones" "standard" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

resource "aws_vpc" "host" {
  cidr_block           = "10.22.0.0/16"
  enable_dns_hostnames = true
  tags                 = local.tags
}

resource "aws_subnet" "host" {
  vpc_id                  = aws_vpc.host.id
  cidr_block              = "10.22.0.0/24"
  availability_zone       = sort(data.aws_availability_zones.standard.names)[0]
  map_public_ip_on_launch = false
  tags                    = local.tags
}

resource "aws_internet_gateway" "host" {
  vpc_id = aws_vpc.host.id
  tags   = local.tags
}

resource "aws_route" "internet" {
  route_table_id         = aws_vpc.host.main_route_table_id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.host.id
}

resource "aws_security_group" "host" {
  name   = local.name
  vpc_id = aws_vpc.host.id
  tags   = local.tags
}

# https://www.cloudflare.com/ips-v4 . The origin has no IPv6 address.
variable "cloudflare_ipv4" {
  type = set(string)
  validation {
    condition     = length(var.cloudflare_ipv4) > 0 && alltrue([for cidr in var.cloudflare_ipv4 : can(cidrnetmask(cidr)) && try(tonumber(split("/", cidr)[1]), 0) >= 8])
    error_message = "Provide only verified Cloudflare IPv4 ranges."
  }
}

resource "aws_vpc_security_group_ingress_rule" "https" {
  for_each          = local.edge ? var.cloudflare_ipv4 : toset([])
  security_group_id = aws_security_group.host.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "mesh" {
  count             = local.edge ? 1 : 0
  security_group_id = aws_security_group.host.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "udp"
  from_port         = 4242
  to_port           = 4242
}

resource "aws_vpc_security_group_egress_rule" "outbound" {
  for_each          = { https = 443, federation = 8448, mesh = 4242, dns_tcp = 53, dns_udp = 53 }
  security_group_id = aws_security_group.host.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = contains(["mesh", "dns_udp"], each.key) ? "udp" : "tcp"
  from_port         = each.value
  to_port           = each.value
}

resource "cloudflare_dns_record" "origin" {
  for_each = local.edge ? var.dns : {}
  zone_id  = var.cloudflare_zone_id
  name     = each.value
  type     = "A"
  content  = aws_eip.host[0].public_ip
  proxied  = each.key != "mesh"
  ttl      = each.key == "mesh" ? 300 : 1
}
