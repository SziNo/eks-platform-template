# ---------- Availability Zones ----------
# The AZ names of the region (e.g. eu-west-1a, eu-west-1b ...), not hard-coded: the template works in any region
data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  # The first az_count AZs, e.g. ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  # AZ name => CIDR. Map keys = AZ names: stable for for_each (see notes: for_each vs count)
  public_subnets  = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 8, i) }     # /24 each: 10.0.0.0/24, 10.0.1.0/24 ...
  private_subnets = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 4, i + 1) } # /20 each: 10.0.16.0/20, 10.0.32.0/20 ...

  # Which AZs get a NAT gateway: only the first one (single), or every AZ (one per AZ)
  nat_azs = var.single_nat_gateway ? [local.azs[0]] : local.azs
}

# ---------- VPC ----------
resource "aws_vpc" "this" {
  cidr_block = var.vpc_cidr

  # EKS needs both: nodes and endpoints are found by DNS names inside the VPC
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.name}-vpc"
  }
}

# ---------- Public side: Internet Gateway, public subnets, public route table ----------
resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${var.name}-igw"
  }
}

# Public subnets: only the NAT gateways and internet-facing load balancers live here, never the nodes
resource "aws_subnet" "public" {
  for_each = local.public_subnets

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value

  tags = {
    Name = "${var.name}-public-${each.key}"
    # The AWS Load Balancer Controller puts internet-facing load balancers into subnets with this tag (md 11.1)
    "kubernetes.io/role/elb" = "1"
  }
}

# Private subnets: nodes and pods. Large (/20) because with the VPC CNI every pod gets a VPC IP (md 8.1)
resource "aws_subnet" "private" {
  for_each = local.private_subnets

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value

  tags = {
    Name = "${var.name}-private-${each.key}"
    # The LB Controller puts internal load balancers here (md 11.1)
    "kubernetes.io/role/internal-elb" = "1"
    # Karpenter launches nodes into subnets with this tag (EC2NodeClass subnetSelectorTerms, md 13.4)
    "karpenter.sh/discovery" = var.cluster_name
  }
}

# One public route table for all public subnets: everything outside the VPC goes to the Internet Gateway
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = {
    Name = "${var.name}-public"
  }
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# ---------- Private side: NAT gateways, private route tables ----------
# A fixed public IP (Elastic IP) for each NAT gateway: outgoing traffic from the nodes leaves with this IP
resource "aws_eip" "nat" {
  for_each = toset(local.nat_azs)

  domain = "vpc"

  tags = {
    Name = "${var.name}-nat-${each.key}"
  }
}

# The NAT gateway sits in a PUBLIC subnet and lets the PRIVATE subnets reach the internet (ECR pull, AWS APIs).
# Without it the nodes cannot pull images: ImagePullBackOff with a timeout, not AccessDenied (md 2, md 14.1)
resource "aws_nat_gateway" "this" {
  for_each = toset(local.nat_azs)

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id

  tags = {
    Name = "${var.name}-nat-${each.key}"
  }

  # Not referenced directly, but the NAT gateway only works once the VPC has an Internet Gateway
  depends_on = [aws_internet_gateway.this]
}

# One private route table PER AZ in both modes: switching single_nat_gateway only changes the route target,
# the route tables themselves are not destroyed and re-created
resource "aws_route_table" "private" {
  for_each = local.private_subnets

  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    # Single mode: every AZ uses the NAT in the first AZ; otherwise each AZ uses its own NAT
    nat_gateway_id = var.single_nat_gateway ? aws_nat_gateway.this[local.azs[0]].id : aws_nat_gateway.this[each.key].id
  }

  tags = {
    Name = "${var.name}-private-${each.key}"
  }
}

resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}