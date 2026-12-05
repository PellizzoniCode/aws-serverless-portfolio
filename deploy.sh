#!/usr/bin/env bash
#
# Deploys the serverless portfolio:
#   1. Packages the nested CloudFormation templates and deploys the stack
#   2. Generates website/config.js with the API URL from the stack outputs
#   3. Uploads the website to S3 and invalidates the CloudFront cache
#   4. Runs the RSS function once to populate the news table
#
# Usage:
#   ./deploy.sh                      # full deploy, settings from ./config.env
#   ./deploy.sh --site-only          # upload the website only (no infrastructure changes)
#   ./deploy.sh --config prod.env    # use another settings file
#
# Any setting can also be overridden with an environment variable:
#   CONTACT_EMAIL=me@example.com ./deploy.sh
#
# Requirements: bash 3.2+ and AWS CLI v2 with credentials for the target account.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"
SITE_ONLY=false

SETTINGS="STACK_NAME PROJECT_NAME REGION HOSTED_ZONE_ID CONTACT_EMAIL SITE_DOMAIN_NAME API_DOMAIN_NAME CERTIFICATE_ARN"

usage() {
  sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

log()  { printf '\n==> %s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Converts a path for the AWS CLI on Windows (Git Bash / Cygwin); no-op elsewhere
native_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}

# ---------- Arguments ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)    [[ $# -ge 2 ]] || fail "--config needs a file"; CONFIG_FILE="$2"; shift 2 ;;
    --site-only) SITE_ONLY=true; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           usage; fail "unknown option: $1" ;;
  esac
done

# ---------- Settings: defaults < config file < environment variables ----------
for key in $SETTINGS; do
  if [[ -n "${!key:-}" ]]; then printf -v "ENV_$key" '%s' "${!key}"; fi
done

STACK_NAME=portfolio
PROJECT_NAME=portfolio
REGION=us-east-1
HOSTED_ZONE_ID=
CONTACT_EMAIL=
SITE_DOMAIN_NAME=blog.sample-domain.com
API_DOMAIN_NAME=api.sample-domain.com
CERTIFICATE_ARN=

if [[ -f "$CONFIG_FILE" ]]; then
  # Parsed line by line (KEY=value), never executed with "source"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" == *=* ]] || fail "invalid line in $CONFIG_FILE: $line"
    key="${line%%=*}"; key="${key//[[:space:]]/}"
    value="${line#*=}"; value="${value#\"}"; value="${value%\"}"
    [[ " $SETTINGS " == *" $key "* ]] || fail "unknown setting '$key' in $CONFIG_FILE. Valid: $SETTINGS"
    printf -v "$key" '%s' "$value"
  done < "$CONFIG_FILE"
  echo "Settings loaded from $CONFIG_FILE"
elif [[ "$CONFIG_FILE" != "$SCRIPT_DIR/config.env" ]]; then
  fail "config file not found: $CONFIG_FILE"
fi

for key in $SETTINGS; do
  env_key="ENV_$key"
  if [[ -n "${!env_key:-}" ]]; then printf -v "$key" '%s' "${!env_key}"; fi
  [[ "${!key}" =~ ^\<.*\>$ ]] && fail "set $key in $CONFIG_FILE (it still has the example value)"
done

command -v aws >/dev/null 2>&1 || fail "AWS CLI not found"

# ---------- 1. Infrastructure ----------
if [[ "$SITE_ONLY" == false ]]; then
  [[ -n "$HOSTED_ZONE_ID" && -n "$CONTACT_EMAIL" ]] \
    || fail "HOSTED_ZONE_ID and CONTACT_EMAIL are required (or use --site-only)"

  # A given certificate must be ISSUED and cover both domains (exact name or wildcard)
  if [[ -n "$CERTIFICATE_ARN" ]]; then
    cert_status="$(aws acm describe-certificate --region us-east-1 --certificate-arn "$CERTIFICATE_ARN" \
      --query 'Certificate.Status' --output text)" || fail "cannot read certificate $CERTIFICATE_ARN"
    [[ "$cert_status" == ISSUED ]] || fail "certificate $CERTIFICATE_ARN is $cert_status (must be ISSUED)"
    cert_names=" $(aws acm describe-certificate --region us-east-1 --certificate-arn "$CERTIFICATE_ARN" \
      --query 'Certificate.SubjectAlternativeNames' --output text | tr '\t' ' ') "
    for domain in "$SITE_DOMAIN_NAME" "$API_DOMAIN_NAME"; do
      [[ "$cert_names" == *" $domain "* || "$cert_names" == *" *.${domain#*.} "* ]] \
        || fail "certificate $CERTIFICATE_ARN does not cover $domain (it covers:$cert_names). Use one that covers both domains, or leave CERTIFICATE_ARN empty to let the stack create it"
    done
  fi

  # A failed first deploy leaves the stack in ROLLBACK_COMPLETE, which can't be updated, only deleted.
  # In that state it holds no resources, so deleting it is safe.
  stack_status="$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK_NAME" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
  if [[ "$stack_status" == ROLLBACK_COMPLETE ]]; then
    log "Stack $STACK_NAME is in ROLLBACK_COMPLETE (previous first deploy failed). Deleting it before retrying"
    aws cloudformation delete-stack --region "$REGION" --stack-name "$STACK_NAME"
    aws cloudformation wait stack-delete-complete --region "$REGION" --stack-name "$STACK_NAME"
  fi

  account_id="$(aws sts get-caller-identity --query Account --output text)"
  artifacts_bucket="$PROJECT_NAME-cfn-artifacts-$account_id"

  if ! aws s3api head-bucket --bucket "$artifacts_bucket" --region "$REGION" >/dev/null 2>&1; then
    log "Creating artifacts bucket $artifacts_bucket"
    aws s3api create-bucket --bucket "$artifacts_bucket" --region "$REGION" >/dev/null
    aws s3api put-public-access-block --bucket "$artifacts_bucket" --region "$REGION" \
      --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  fi

  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' EXIT

  log "Packaging nested templates"
  aws cloudformation package --region "$REGION" \
    --template-file "$(native_path "$SCRIPT_DIR/infrastructure/main.yaml")" \
    --s3-bucket "$artifacts_bucket" --s3-prefix "$STACK_NAME" \
    --output-template-file "$(native_path "$work_dir/packaged.yaml")" >/dev/null

  params=(
    "ProjectName=$PROJECT_NAME"
    "HostedZoneId=$HOSTED_ZONE_ID"
    "SiteDomainName=$SITE_DOMAIN_NAME"
    "ApiDomainName=$API_DOMAIN_NAME"
    "ContactEmail=$CONTACT_EMAIL"
  )
  [[ -n "$CERTIFICATE_ARN" ]] && params+=("CertificateArn=$CERTIFICATE_ARN")

  # Prints the reasons of failed resources in the stack and its nested stacks
  show_failures() {
    local stack="$1" filter="StackEvents[?ends_with(ResourceStatus,'FAILED') && ResourceStatusReason!='Resource creation cancelled'"
    aws cloudformation describe-stack-events --region "$REGION" --stack-name "$stack" --max-items 100 \
      --query "$filter].[LogicalResourceId,ResourceStatusReason]" --output text 2>/dev/null \
      | grep -vE 'Embedded stack|The following resource\(s\) failed' | sed 's/^/  /' >&2 || true
    aws cloudformation describe-stack-events --region "$REGION" --stack-name "$stack" --max-items 100 \
      --query "$filter && ResourceType=='AWS::CloudFormation::Stack' && PhysicalResourceId!=StackId].PhysicalResourceId" --output text 2>/dev/null \
      | tr '\t' '\n' | grep '^arn:' | sort -u | while read -r nested; do show_failures "$nested"; done
  }

  log "Deploying stack $STACK_NAME (first run takes ~10-20 min: CloudFront + certificate)"
  if ! aws cloudformation deploy --region "$REGION" \
    --template-file "$(native_path "$work_dir/packaged.yaml")" \
    --stack-name "$STACK_NAME" \
    --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
    --no-fail-on-empty-changeset \
    --parameter-overrides "${params[@]}"; then
    printf '\nFailed resources:\n' >&2
    show_failures "$STACK_NAME"
    fail "deploy of stack $STACK_NAME failed (see the reasons above)"
  fi
fi

# ---------- 2. Stack outputs ----------
output() {
  aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
api_url="$(output ApiUrl)"
website_bucket="$(output WebsiteBucketName)"
distribution_id="$(output DistributionId)"
[[ -n "$api_url" && "$api_url" != None ]] || fail "stack $STACK_NAME has no ApiUrl output. Was it deployed?"

# ---------- 3. Website ----------
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir" "${work_dir:-}"' EXIT
cp -R "$SCRIPT_DIR/website/." "$build_dir/"
cat > "$build_dir/config.js" <<EOF
// Generated by deploy.sh from the stack output "ApiUrl"
window.API_BASE_URL = '$api_url';
EOF

log "Uploading website to s3://$website_bucket"
aws s3 sync "$(native_path "$build_dir")" "s3://$website_bucket" --delete --region "$REGION" >/dev/null

log "Invalidating CloudFront cache"
aws cloudfront create-invalidation --distribution-id "$distribution_id" --paths '/*' >/dev/null

# ---------- 4. Populate the news table once (EventBridge runs it daily afterwards) ----------
if [[ "$SITE_ONLY" == false ]]; then
  log "Running the RSS function once"
  aws lambda invoke --region "$REGION" --function-name "$(output FetchNewsFunctionName)" \
    "$(native_path "$build_dir/fetch-news-result.json")" >/dev/null
fi

cat <<EOF

Done!
  Website:      $(output WebsiteUrl)
  API:          $api_url
  CloudFront:   https://$(output DistributionDomainName)
  Blog uploads: s3://$(output BlogUploadBucketName)  (upload .txt files to publish a post)

Reminder: confirm the SNS subscription email to receive contact form messages.
EOF
