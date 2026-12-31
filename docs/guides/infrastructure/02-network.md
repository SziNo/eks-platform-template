# 02. The network: VPC, subnets, NAT gateways

## The problem

Before a single node can start, the cluster needs a network that answers md chapter 2's first gate: **can a packet get
from A to B at all?** Nodes must not be reachable from the internet, but they must reach it (to pull images and call
AWS APIs). Load balancers must be public. And two controllers that come much later (the LB Controller and Karpenter)
must be able to **find** the right subnets by themselves.

## The pieces

| Piece                             | Where                                     | Role                                                 |
| --------------------------------- | ----------------------------------------- | ---------------------------------------------------- |
| VPC                               | `terraform/infra/modules/network/main.tf` | the private address space, `10.0.0.0/16`             |
| Internet Gateway                  | same                                      | the door to the internet                             |
| public subnets (one per AZ, /24)  | same                                      | NAT gateways and internet-facing load balancers      |
| private subnets (one per AZ, /20) | same                                      | nodes and pods                                       |
| NAT gateways + Elastic IPs        | same                                      | outgoing traffic of the private subnets              |
| route tables                      | same                                      | where `0.0.0.0/0` goes from each subnet              |
| the subnet tags                   | same                                      | how the LB Controller and Karpenter find the subnets |
| the inputs                        | `terraform/infra/terraform.tfvars`        | `vpc_cidr`, `az_count`, `single_nat_gateway`         |

## The picture

```mermaid
flowchart TB
    INET((internet))
    IGW[Internet Gateway]
    subgraph VPC["VPC 10.0.0.0/16"]
        subgraph AZA["AZ a"]
            PUBA["public 10.0.0.0/24<br/>NAT a · NLB"]
            PRIA["private 10.0.16.0/20<br/>nodes · pods"]
        end
        subgraph AZB["AZ b"]
            PUBB["public 10.0.1.0/24<br/>NAT b"]
            PRIB["private 10.0.32.0/20"]
        end
        subgraph AZC["AZ c"]
            PUBC["public 10.0.2.0/24<br/>NAT c"]
            PRIC["private 10.0.48.0/20"]
        end
    end
    INET <--> IGW
    IGW <--> PUBA & PUBB & PUBC
    PRIA -- "0.0.0.0/0" --> PUBA
    PRIB -- "0.0.0.0/0" --> PUBB
    PRIC -- "0.0.0.0/0" --> PUBC
```

Traffic **in** comes only through a load balancer in a public subnet; traffic **out** from a node goes to the NAT of
its own AZ, then the Internet Gateway.

## The code

### The AZs and the address plan

`terraform/infra/modules/network/main.tf`

```hcl
data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  # AZ name => CIDR. Map keys = AZ names: stable for for_each
  public_subnets  = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 8, i) }     # /24: 10.0.0.0/24, 10.0.1.0/24 ...
  private_subnets = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 4, i + 1) } # /20: 10.0.16.0/20, 10.0.32.0/20 ...

  nat_azs = var.single_nat_gateway ? [local.azs[0]] : local.azs
}
```

- **No hard-coded AZ names:** the data source lists the region's AZs, `slice` takes the first `az_count` (2 or 3; EKS
  needs at least 2). The template works in any region.
- **`cidrsubnet(prefix, newbits, netnum)`** adds `newbits` bits to the prefix and returns block number `netnum`.
  `/16 + 8 = /24` (256 addresses) for the public ones, `/16 + 4 = /20` (4096) for the private ones.
- **The `+ 1`** keeps the two kinds apart: block 0 of the `/20`s (`10.0.0.0/20`) holds all the small public subnets,
  the private ones start at block 1.
- **Why the private subnets are big:** with the VPC CNI, **every pod gets a real VPC IP address** (md 8.1). A small
  subnet runs out of addresses long before the nodes run out of CPU.
- **A map keyed by AZ name, not a list:** with `count` the subnets would be `[0]`, `[1]`, `[2]`; removing one from the
  middle would shift the others and Terraform would destroy and recreate them. With keys, `aws_subnet.private["eu-west-1b"]`
  has a stable address forever.

### The subnets and their tags

```hcl
resource "aws_subnet" "public" {
  for_each          = local.public_subnets
  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value
  tags = {
    Name                     = "${var.name}-public-${each.key}"
    "kubernetes.io/role/elb" = "1"                       # internet-facing load balancers go here
  }
}

resource "aws_subnet" "private" {
  for_each          = local.private_subnets
  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value
  tags = {
    Name                              = "${var.name}-private-${each.key}"
    "kubernetes.io/role/internal-elb" = "1"              # internal load balancers go here
    "karpenter.sh/discovery"          = var.cluster_name # Karpenter launches nodes here
  }
}
```

- **The tags are an interface.** Nobody tells the LB Controller "use subnet X": it searches for subnets with
  `kubernetes.io/role/elb` when it builds an internet-facing NLB (guide 06). Karpenter searches for
  `karpenter.sh/discovery = <cluster>` (the EC2NodeClass, guide 07). This is why the network module needs the
  cluster's **name** before the cluster exists: `local.cluster_name` in the infra root.
- `map_public_ip_on_launch` is not set (default `false`): an instance placed in a public subnet by mistake still gets
  no public IP.

### Public routing

```hcl
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }
}

resource "aws_route_table_association" "public" {
  for_each       = aws_subnet.public          # a for_each resource is itself a map: loop over it
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}
```

One route table for every public subnet: everything outside the VPC goes to the Internet Gateway.

### NAT gateways and private routing

```hcl
resource "aws_eip" "nat" {
  for_each = toset(local.nat_azs)            # for_each needs a map or a set; in a set key == value
  domain   = "vpc"
}

resource "aws_nat_gateway" "this" {
  for_each      = toset(local.nat_azs)
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id   # a NAT lives in a PUBLIC subnet
  depends_on    = [aws_internet_gateway.this]      # needs the IGW, but does not reference it
}

resource "aws_route_table" "private" {
  for_each = local.private_subnets                 # one per AZ, in both modes
  vpc_id   = aws_vpc.this.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = var.single_nat_gateway ? aws_nat_gateway.this[local.azs[0]].id : aws_nat_gateway.this[each.key].id
  }
}

resource "aws_route_table_association" "private" {
  for_each       = aws_subnet.private
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id   # the shared key: "the route table of THIS AZ"
}
```

- **The shared key is the glue.** Subnets, route tables and associations all loop over AZ names, so
  `aws_route_table.private[each.key]` means "the route table in the same AZ as this subnet".
- **`depends_on` only for a hidden dependency:** Terraform orders resources by their references. The NAT gateway does
  not reference the Internet Gateway, but it does not work without one.
- **`single_nat_gateway`:** one shared NAT (cheaper) or one per AZ (production). The private route tables stay one per
  AZ in both modes: switching changes only the route **target**, nothing is destroyed and recreated.

| Setting                      | Cost                                      | Risk                                                        |
| ---------------------------- | ----------------------------------------- | ----------------------------------------------------------- |
| one NAT per AZ (the default) | 3 NATs ≈ two thirds of a test hour's bill | an AZ failure affects only that AZ                          |
| `single_nat_gateway = true`  | 1 NAT                                     | if its AZ fails, **no** private subnet reaches the internet |

## Permissions in this part

The network has **no IAM identities**. It is the first of md 2's gates: if the network says no, IAM is never asked.

| Symptom                                | Gate    | Why                                                        |
| -------------------------------------- | ------- | ---------------------------------------------------------- |
| `ImagePullBackOff` with a **timeout**  | network | no route to the internet (NAT missing) or a security group |
| `ImagePullBackOff` with `AccessDenied` | IAM     | the node role lacks ECR pull (guide 03)                    |

The tags in this guide look like a permission but are not: they are a **discovery** mechanism. The permission side
(may the LB Controller create a load balancer at all) is in its IAM policy (guide 06).

## Check it

```bash
cd terraform/infra
terraform console <<< 'cidrsubnet("10.0.0.0/16", 4, 1)'          # "10.0.16.0/20"
terraform plan -no-color | grep -E '^\s+# module.network|Plan:'   # 3 public + 3 private subnets, 3 NATs, ...

# after apply
VPC=$(terraform output -raw vpc_id)
aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC \
  --query 'Subnets[].[AvailabilityZone,CidrBlock,Tags[?Key==`Name`]|[0].Value]' --output table
aws ec2 describe-nat-gateways --filter Name=vpc-id,Values=$VPC --query 'NatGateways[].[SubnetId,State]' --output table
aws ec2 describe-subnets --filters Name=tag:karpenter.sh/discovery,Values=<cluster> --query 'Subnets[].SubnetId'   # the private ones
```

## When it fails

| Symptom                                                    | Meaning                                                                                          |
| ---------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| apply: `AddressLimitExceeded` (Elastic IPs)                | 5 Elastic IPs per region by default, shared by the whole account: `apply-all.sh` checks it first |
| the LB Controller: "unable to resolve at least one subnet" | the subnet tags are missing or wrong                                                             |
| Karpenter launches nothing, "no subnets found"             | `karpenter.sh/discovery` does not equal the cluster name                                         |
| the VPC delete hangs at destroy                            | something not in the state still uses the VPC (load balancer security groups: guide 06)          |

## More

- `docs/notes.md`: "Phase 1: Network".
- `docs/eks-jogosultsagok.md`: 2 (the four gates), 8.1 (pod IPs), 11.1 (LB Controller subnets), 13.4 (Karpenter discovery).
- **In the projects** (what the four applications did with it, what their live tests found):
  [the way in](../the-projects-as-examples.md#the-way-in-guides-02-06-08).
