#!/usr/bin/env bash
# Deploys SearchForge to AWS so it only runs (and costs) while people use it:
#   UI  -> private S3 bucket behind CloudFront (static files, no server)
#   API -> Lambda + Web Adapter + SnapStart, reached through CloudFront at /api/*
# Re-run it to ship an update. Needs: AWS CLI v2 with working credentials, Docker, Python.
#   bash scripts/aws/deploy.sh                    # region from `aws configure` (or ap-south-1)
#   AWS_REGION=us-east-1 BRAVE_API_KEY=... bash scripts/aws/deploy.sh
set -euo pipefail
export MSYS_NO_PATHCONV=1 AWS_PAGER=""   # Git Bash on Windows: keep "/opt/..." and "/*" as typed

cd "$(dirname "$0")/../.."
REGION=${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}
REGION=${REGION:-ap-south-1}
export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
FN=searchforge-api
ROLE=searchforge-lambda
UI_BUCKET=searchforge-ui-$ACCOUNT-$REGION
ART_BUCKET=searchforge-artifacts-$ACCOUNT-$REGION
LAYER=arn:aws:lambda:$REGION:753240598075:layer:LambdaAdapterLayerX86:30
OUT=build/aws
TAG=$(git rev-parse --short HEAD)
say() { printf '\n==> %s\n' "$*"; }
none() { [ -z "$1" ] || [ "$1" = "None" ]; }

say "Account $ACCOUNT, region $REGION, commit $TAG"

# ---- 1. Build: the same Docker image as Render, then take the jar, index and UI out of it
say "Building"
docker build -q -t searchforge:aws . >/dev/null
rm -rf "$OUT" && mkdir -p "$OUT/pkg"
cid=$(docker create searchforge:aws)
docker cp "$cid:/app/app.jar" "$OUT/pkg/app.jar"
docker cp "$cid:/app/index" "$OUT/pkg/index"
docker rm "$cid" >/dev/null
cp scripts/aws/run.sh "$OUT/pkg/run.sh"
python scripts/aws/package.py "$OUT"
test -f "$OUT/ui/index.html"

# ---- 2. Buckets (private; all public access blocked)
for b in "$UI_BUCKET" "$ART_BUCKET"; do
  if ! aws s3api head-bucket --bucket "$b" 2>/dev/null; then
    say "Creating bucket $b"
    aws s3 mb "s3://$b" >/dev/null
    aws s3api put-public-access-block --bucket "$b" --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  fi
done
aws s3 cp "$OUT/lambda.zip" "s3://$ART_BUCKET/lambda-$TAG.zip" --only-show-errors

# ---- 3. IAM role: write logs, nothing else
if ! ROLE_ARN=$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text 2>/dev/null); then
  say "Creating IAM role $ROLE"
  ROLE_ARN=$(aws iam create-role --role-name "$ROLE" --query Role.Arn --output text \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}')
  aws iam attach-role-policy --role-name "$ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  sleep 12   # a new role takes a few seconds before Lambda may use it
fi

# ---- 4. Lambda (SnapStart: boots once when a version is published, restores in ~1 s)
python scripts/aws/package.py --env "$OUT/env.json"
if aws lambda get-function --function-name "$FN" >/dev/null 2>&1; then
  say "Updating Lambda $FN"
  aws lambda update-function-code --function-name "$FN" --s3-bucket "$ART_BUCKET" \
    --s3-key "lambda-$TAG.zip" >/dev/null
  aws lambda wait function-updated-v2 --function-name "$FN"
  aws lambda update-function-configuration --function-name "$FN" --layers "$LAYER" \
    --environment "file://$OUT/env.json" --memory-size 2048 --timeout 30 >/dev/null
else
  say "Creating Lambda $FN"
  aws lambda create-function --function-name "$FN" --runtime java21 --handler run.sh \
    --role "$ROLE_ARN" --code "S3Bucket=$ART_BUCKET,S3Key=lambda-$TAG.zip" \
    --memory-size 2048 --timeout 30 --architectures x86_64 --layers "$LAYER" \
    --environment "file://$OUT/env.json" --snap-start ApplyOn=PublishedVersions >/dev/null
fi
aws lambda wait function-updated-v2 --function-name "$FN"
say "Publishing a version (SnapStart takes its snapshot now: 1-3 minutes)"
VER=$(aws lambda publish-version --function-name "$FN" --description "$TAG" \
  --query Version --output text)
aws lambda wait published-version-active --function-name "$FN" --qualifier "$VER"
if aws lambda get-alias --function-name "$FN" --name live >/dev/null 2>&1; then
  aws lambda update-alias --function-name "$FN" --name live --function-version "$VER" >/dev/null
else
  aws lambda create-alias --function-name "$FN" --name live --function-version "$VER" >/dev/null
fi
# Cost guard: at most 10 copies run at once, whatever the traffic.
aws lambda put-function-concurrency --function-name "$FN" \
  --reserved-concurrent-executions 10 >/dev/null 2>&1 \
  || echo "   (account concurrency limit too low to reserve 10; cap skipped)"

# Function URL with IAM auth: the only way in is through CloudFront.
if ! FN_URL=$(aws lambda get-function-url-config --function-name "$FN" --qualifier live \
    --query FunctionUrl --output text 2>/dev/null); then
  FN_URL=$(aws lambda create-function-url-config --function-name "$FN" --qualifier live \
    --auth-type AWS_IAM --query FunctionUrl --output text)
fi
FN_HOST=$(echo "$FN_URL" | sed -E 's|https://([^/]+)/?|\1|')

# ---- 5. CloudFront: S3 for the page, Lambda for /api/*, security headers on both
oac() { # name type -> id
  local id
  id=$(aws cloudfront list-origin-access-controls \
    --query "OriginAccessControlList.Items[?Name=='$1'].Id | [0]" --output text)
  if none "$id"; then
    id=$(aws cloudfront create-origin-access-control --query OriginAccessControl.Id --output text \
      --origin-access-control-config "Name=$1,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=$2")
  fi
  echo "$id"
}
S3_OAC=$(oac searchforge-s3 s3)
FN_OAC=$(oac searchforge-lambda lambda)

HP=$(aws cloudfront list-response-headers-policies --type custom \
  --query "ResponseHeadersPolicyList.Items[?ResponseHeadersPolicy.ResponseHeadersPolicyConfig.Name=='searchforge-security'].ResponseHeadersPolicy.Id | [0]" \
  --output text)
if none "$HP"; then
  python scripts/aws/package.py --headers "$OUT/headers.json"
  HP=$(aws cloudfront create-response-headers-policy --query ResponseHeadersPolicy.Id \
    --output text --response-headers-policy-config "file://$OUT/headers.json")
fi

DIST=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Comment=='searchforge'].Id | [0]" --output text)
if none "$DIST"; then
  say "Creating CloudFront distribution (the first time takes ~5 minutes to reach every edge)"
  python scripts/aws/package.py --distribution "$OUT/dist.json" \
    "$UI_BUCKET.s3.$REGION.amazonaws.com" "$S3_OAC" "$FN_HOST" "$FN_OAC" "$HP" "$TAG"
  DIST=$(aws cloudfront create-distribution --distribution-config "file://$OUT/dist.json" \
    --query Distribution.Id --output text)
fi
DIST_ARN=arn:aws:cloudfront::$ACCOUNT:distribution/$DIST
DOMAIN=$(aws cloudfront get-distribution --id "$DIST" --query Distribution.DomainName --output text)

# Only this distribution may read the bucket or call the function.
aws s3api put-bucket-policy --bucket "$UI_BUCKET" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"cloudfront.amazonaws.com\"},\"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::$UI_BUCKET/*\",\"Condition\":{\"StringEquals\":{\"AWS:SourceArn\":\"$DIST_ARN\"}}}]}"
for action in InvokeFunctionUrl InvokeFunction; do
  aws lambda add-permission --function-name "$FN" --qualifier live --statement-id "cf-$action" \
    --action "lambda:$action" --principal cloudfront.amazonaws.com --source-arn "$DIST_ARN" \
    >/dev/null 2>&1 || true   # already present on later runs
done

# ---- 6. Upload the UI: hashed assets cached forever, the page itself always revalidated
say "Uploading UI"
aws s3 sync "$OUT/ui/assets" "s3://$UI_BUCKET/assets" --only-show-errors \
  --cache-control "public, max-age=31536000, immutable"
aws s3 sync "$OUT/ui" "s3://$UI_BUCKET" --exclude "assets/*" --delete --only-show-errors \
  --cache-control "public, max-age=86400"
aws s3 cp "$OUT/ui/index.html" "s3://$UI_BUCKET/index.html" --only-show-errors \
  --cache-control "no-cache" --content-type "text/html; charset=utf-8"
aws cloudfront create-invalidation --distribution-id "$DIST" --paths "/index.html" "/" >/dev/null

say "Done: https://$DOMAIN   (Lambda version $VER)"
echo "   Check: curl https://$DOMAIN/api/web/info"
