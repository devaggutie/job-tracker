#!/usr/bin/env bash
set -euo pipefail

# Deploys the API to EC2, and (optionally) the frontend build to S3 + CloudFront.
#
# Usage:
#   EC2_HOST=ec2-3-12-45-6.compute-1.amazonaws.com ./infra/deploy.sh
#
# Required: EC2_HOST
# Optional: EC2_USER    (default: ubuntu)
#           SSH_KEY     (default: first of ~/.ssh/id_ed25519, ~/.ssh/id_rsa)
#           S3_BUCKET   (set to enable the frontend sync step)
#           CF_DIST_ID  (set to invalidate CloudFront after the sync)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

: "${EC2_HOST:?set EC2_HOST to the instance public DNS or IP}"
EC2_USER="${EC2_USER:-ubuntu}"
SSH_KEY="${SSH_KEY:-}"

if [ -z "$SSH_KEY" ]; then
  for candidate in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [ -f "$candidate" ]; then
      SSH_KEY="$candidate"
      break
    fi
  done
fi
: "${SSH_KEY:?set SSH_KEY to the path of your .pem private key}"

REMOTE="$EC2_USER@$EC2_HOST"
SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o BatchMode=yes)

echo "==> building frontend"
(cd "$ROOT/web" && npm ci --silent && npm run build)

echo "==> syncing api/ and compose file to $REMOTE:/opt/job-tracker/"
rsync -az --delete \
  --exclude '.env' --exclude 'vendor' --exclude 'node_modules' \
  -e "ssh ${SSH_OPTS[*]}" \
  "$ROOT/api/" "$REMOTE:/opt/job-tracker/api/"
rsync -az -e "ssh ${SSH_OPTS[*]}" \
  "$ROOT/docker-compose.yml" "$REMOTE:/opt/job-tracker/docker-compose.yml"

echo "==> ensuring remote .env exists (created once, then left untouched)"
ssh "${SSH_OPTS[@]}" "$REMOTE" 'bash -s' <<'REMOTE_SCRIPT'
set -euo pipefail
cd /opt/job-tracker
if [ ! -f .env ]; then
  {
    echo "DB_HOST=db"
    echo "DB_PORT=3306"
    echo "DB_NAME=jobtracker"
    echo "DB_USER=jobtracker"
    echo "DB_PASSWORD=$(openssl rand -hex 16)"
    echo "DB_ROOT_PASSWORD=$(openssl rand -hex 16)"
    echo "API_PORT=80"
    echo "SESSION_SECURE=1"
  } > .env
  chmod 600 .env
  echo "created .env with random DB passwords"
else
  echo ".env already exists, leaving it untouched"
fi
REMOTE_SCRIPT

echo "==> building api image and installing composer dependencies"
ssh "${SSH_OPTS[@]}" "$REMOTE" \
  'cd /opt/job-tracker && docker compose build api && docker compose run --no-deps --rm api composer install --no-interaction --no-progress --no-dev'

echo "==> starting services and running migrations"
ssh "${SSH_OPTS[@]}" "$REMOTE" \
  'cd /opt/job-tracker && docker compose up -d --wait --wait-timeout 120 && docker compose exec -T api php bin/migrate.php'

echo "==> waiting for API health"
for i in $(seq 1 30); do
  if ssh "${SSH_OPTS[@]}" "$REMOTE" "curl -sf http://127.0.0.1/api/health > /dev/null"; then
    echo "API healthy on $EC2_HOST"
    break
  fi
  if [ "$i" -eq 30 ]; then
    echo "API health check failed" >&2
    exit 1
  fi
  sleep 2
done

if [ -n "${S3_BUCKET:-}" ]; then
  command -v aws > /dev/null || { echo "S3_BUCKET is set but the aws CLI is not installed" >&2; exit 1; }

  echo "==> syncing frontend to s3://$S3_BUCKET"
  aws s3 sync "$ROOT/web/dist/assets" "s3://$S3_BUCKET/assets" \
    --cache-control "public, max-age=31536000, immutable" --delete
  aws s3 sync "$ROOT/web/dist" "s3://$S3_BUCKET" \
    --exclude "assets/*" --cache-control "no-cache"

  if [ -n "${CF_DIST_ID:-}" ]; then
    echo "==> invalidating CloudFront"
    aws cloudfront create-invalidation --distribution-id "$CF_DIST_ID" --paths "/*" > /dev/null
    echo "invalidation requested"
  else
    echo "CF_DIST_ID not set — skipped CloudFront invalidation"
  fi
else
  echo "S3_BUCKET not set — skipped frontend upload (API deploy only)"
fi

echo "done"
