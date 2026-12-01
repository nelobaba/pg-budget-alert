#!/usr/bin/env bash
# Tears down the resources created by hand in docs/LAB.md Part 2 (Steps 14–15):
# the RDS instance, parameter group, subnet group, security group, and lab VPC.
# Run `terraform -chdir=infra destroy` first; this script doesn't touch Terraform's resources.
#
# Resources are found by name and tag, so the shell variables from the lab
# (VPC_ID, SG_ID, ...) aren't needed. Missing resources are skipped, so it's
# safe to re-run after a partial failure.
#
# Env:
#   AWS_PROFILE, AWS_REGION   standard AWS CLI variables
#   LAB      lab prefix (default: budget-lab)
#   DB_ID    RDS instance identifier (default: $LAB-db)
# Flags:
#   --yes    don't ask for confirmation
set -euo pipefail

LAB="${LAB:-budget-lab}"
DB_ID="${DB_ID:-$LAB-db}"
PARAM_GROUP="$LAB-pg16"
SUBNET_GROUP="$LAB-subnets"
SG_NAME="$LAB-rds"

q() { aws "$@" --output text 2>/dev/null | grep -v '^None$' || true; }

# Retries a command while AWS reports DependencyViolation (RDS releasing its ENIs).
retry() {
  local out
  for _ in $(seq 1 30); do
    if out=$("$@" 2>&1); then return 0; fi
    if [[ "$out" != *DependencyViolation* ]]; then echo "$out" >&2; return 1; fi
    echo "  dependency still in use, retrying in 20 s..."
    sleep 20
  done
  echo "$out" >&2; return 1
}

VPC_ID=$(q ec2 describe-vpcs --filters "Name=tag:Name,Values=$LAB-vpc" --query 'Vpcs[0].VpcId')
DB_EXISTS=$(q rds describe-db-instances --db-instance-identifier "$DB_ID" --query 'DBInstances[0].DBInstanceIdentifier')
PG_EXISTS=$(q rds describe-db-parameter-groups --db-parameter-group-name "$PARAM_GROUP" --query 'DBParameterGroups[0].DBParameterGroupName')
SNG_EXISTS=$(q rds describe-db-subnet-groups --db-subnet-group-name "$SUBNET_GROUP" --query 'DBSubnetGroups[0].DBSubnetGroupName')

echo "Region:          ${AWS_REGION:-$(aws configure get region)}"
echo "Account:         $(aws sts get-caller-identity --query Account --output text)"
echo "RDS instance:    ${DB_EXISTS:-(not found)}"
echo "Parameter group: ${PG_EXISTS:-(not found)}"
echo "Subnet group:    ${SNG_EXISTS:-(not found)}"
echo "VPC:             ${VPC_ID:-(not found)}  (with its security group, subnets, route table, internet gateway)"

if [[ -z "$DB_EXISTS$PG_EXISTS$SNG_EXISTS$VPC_ID" ]]; then
  echo "Nothing to delete."; exit 0
fi

if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Delete all of the above? Type 'yes' to continue: " answer
  [[ "$answer" == "yes" ]] || { echo "Aborted."; exit 1; }
fi

if [[ -n "$DB_EXISTS" ]]; then
  echo "Deleting RDS instance $DB_ID (~5–10 min)..."
  aws rds delete-db-instance --db-instance-identifier "$DB_ID" \
    --skip-final-snapshot --delete-automated-backups >/dev/null 2>&1 || true  # already deleting is fine
  aws rds wait db-instance-deleted --db-instance-identifier "$DB_ID"
fi

if [[ -n "$PG_EXISTS" ]]; then
  echo "Deleting parameter group $PARAM_GROUP..."
  aws rds delete-db-parameter-group --db-parameter-group-name "$PARAM_GROUP"
fi

if [[ -n "$SNG_EXISTS" ]]; then
  echo "Deleting subnet group $SUBNET_GROUP..."
  aws rds delete-db-subnet-group --db-subnet-group-name "$SUBNET_GROUP"
fi

if [[ -n "$VPC_ID" ]]; then
  for sg in $(q ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
                --query 'SecurityGroups[?GroupName!=`default`].GroupId'); do
    echo "Deleting security group $sg..."
    retry aws ec2 delete-security-group --group-id "$sg"
  done

  for subnet in $(q ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" --query 'Subnets[].SubnetId'); do
    echo "Deleting subnet $subnet..."
    retry aws ec2 delete-subnet --subnet-id "$subnet"
  done

  for rt in $(q ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
                --query 'RouteTables[?!(Associations[?Main])].RouteTableId'); do
    echo "Deleting route table $rt..."
    aws ec2 delete-route-table --route-table-id "$rt"
  done

  for igw in $(q ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
                 --query 'InternetGateways[].InternetGatewayId'); do
    echo "Detaching and deleting internet gateway $igw..."
    aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$VPC_ID"
    aws ec2 delete-internet-gateway --internet-gateway-id "$igw"
  done

  echo "Deleting VPC $VPC_ID..."
  retry aws ec2 delete-vpc --vpc-id "$VPC_ID"
fi

rm -f "$(cd "$(dirname "$0")/.." && pwd)/infra/terraform.tfvars"
echo "Done."
