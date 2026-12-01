# AWS deployment (M7)

Deploys the app to AWS free-tier resources: a static React build on **S3 + CloudFront**, and the API + MySQL on a single **EC2** instance.

This is a step-by-step runbook. Expect ~45–60 minutes for the first deployment. Costs are covered in [Costs and teardown](#costs-and-teardown) — read it before you start.

## Architecture

```
                      ┌─────────────────────────────────────────────┐
   Browser ──HTTPS──▶ │ CloudFront (dxxxxxxxx.cloudfront.net)        │
                      │                                             │
                      │   /api*  ──────────▶ EC2 origin (HTTP :80)  │
                      │   everything else ─▶ S3 (private, OAC)      │
                      └─────────────────────────────────────────────┘
                                                                    │
                                              EC2 t2.micro (SG: 22, 80)
                                              └─ docker compose
                                                   ├─ api  (PHP 8.3 + Apache)
                                                   └─ db   (MySQL 8, EBS-backed volume)
```

**Why an `/api` prefix:** the SPA routes (`/applications`, `/dashboard`, …) and the API routes share path space. Routing every API call through `/api/*` lets CloudFront split traffic with a single behavior (`*api*`) while SPA deep links fall through to S3. It also means the browser only ever talks to **one origin** (CloudFront), so session cookies, CSRF, and relative `fetch` URLs work with no CORS and no code changes at deploy time. The backend accepts both prefixed and unprefixed paths, so direct tests and curls keep working.

## What's in this folder

| File            | Purpose                                                        |
| --------------- | -------------------------------------------------------------- |
| `user-data.sh`  | Pasted into the EC2 launch wizard — installs Docker, clones the repo |
| `deploy.sh`     | Run from your machine: builds the frontend, syncs code to EC2, migrates the DB, optionally syncs S3 + invalidates CloudFront |
| `README.md`     | This runbook                                                   |

## Prerequisites

- An AWS account (free tier is enough)
- Local tools: `ssh`, `rsync`, Node 20+, and the [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) (needed for the S3/CloudFront steps and for `deploy.sh`'s frontend upload)
- ~1 hour of time and a credit card on the account (free tier still requires one)

## Step 1 — Launch the EC2 instance

1. EC2 console → **Launch instances**:
   - **Name:** `job-tracker`
   - **AMI:** Ubuntu Server 24.04 LTS
   - **Instance type:** `t2.micro` (free tier)
   - **Key pair:** create a new one, e.g. `job-tracker`, and download the `.pem`
   - **Network settings → Edit:** create a new security group `job-tracker-sg` with:
     - SSH (22): source **My IP**
     - HTTP (80): source **0.0.0.0/0** — *temporary; step 5 tightens this to CloudFront only*
   - **Advanced details → User data:** paste the entire contents of `user-data.sh`
2. Launch, wait until **Status checks** pass (~1 min), and note the **Public IPv4 DNS** (e.g. `ec2-3-12-45-6.compute-1.amazonaws.com`).

Sanity check:

```bash
ssh -i job-tracker.pem ubuntu@<EC2_DNS> 'docker --version && curl -s localhost/health'
```

(`curl localhost/health` may 404 until the first deploy — Docker reporting its version is enough at this stage.)

## Step 2 — Create the S3 bucket

1. S3 → **Create bucket**:
   - **Name:** globally unique, e.g. `jobtracker-static-<yourname>`
   - **Region:** same region you launched EC2 in
   - Keep **Block all public access: ON** (required — access goes through CloudFront only)
2. Leave everything else at defaults (encryption on by default is fine).

## Step 3 — Create the CloudFront distribution

CloudFront → **Create distribution**.

**Origins** (create both):

| # | Setting | Value |
|---|---------|-------|
| 1 | **Origin domain** | your bucket (select it from the list) |
| 1 | **Origin access** | Origin access control settings → **Create new OAC** (recommended, SigV4) |
| 1 | **Origin protocol** | HTTPS only |
| 2 | **Origin domain** | EC2 public DNS |
| 2 | **Name** | `ec2-api` |
| 2 | **Origin protocol** | HTTP, port **80** |

**Behaviors:**

1. **Create behavior** for the API:
   - **Path pattern:** `*api*` (matches `/api/...`; no SPA route contains "api")
   - **Origin:** `ec2-api`
   - **Viewer protocol policy:** Redirect HTTP to HTTPS
   - **Cache policy:** CachingDisabled (managed)
   - **Origin request policy:** AllViewer (managed — forwards all cookies, headers, query strings)
2. Leave the **default (`*`)** behavior pointing at the S3 origin: Redirect HTTP to HTTPS, CachingOptimized (defaults), origin request policy not required.

**Other settings:**

- **Default root object:** `index.html`
- **Custom error responses** (required for SPA deep links like `/board`):

  | HTTP error | Response path | Response code | Error caching min TTL |
  |-----------|---------------|---------------|----------------------|
  | 403 | `/index.html` | 200 | 0 |
  | 404 | `/index.html` | 200 | 0 |

- **Price class:** Use only North America and Europe
- Everything else: defaults. Create the distribution and wait for it to deploy (the domain `dxxxxxxxxxxxx.cloudfront.net` appears when done).

## Step 4 — Allow CloudFront to read the S3 bucket

The bucket stays private; CloudFront reads it with a bucket policy. S3 → bucket → **Permissions → Bucket policy → Edit**, and paste (fill in the three placeholders):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowCloudFrontReadOnly",
      "Effect": "Allow",
      "Principal": { "Service": "cloudfront.amazonaws.com" },
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::BUCKET_NAME/*",
      "Condition": {
        "StringEquals": {
          "AWS:SourceArn": "arn:aws:cloudfront::ACCOUNT_ID:distribution/DISTRIBUTION_ID"
        }
      }
    }
  ]
}
```

- `ACCOUNT_ID`: your account id (top-right menu in the console, or `aws sts get-caller-identity`)
- `DISTRIBUTION_ID`: starts with `E` (CloudFront → Distributions)

Alternatively, after creating the origin the distribution's origin panel offers a ready-made policy to copy.

## Step 5 — Tighten the security group

Port 80 should only accept traffic from CloudFront, not the whole internet. Get CloudFront's origin-facing prefix list and swap the rule:

```bash
PL_ID=$(aws ec2 describe-managed-prefix-lists \
  --filters Name=name,Values=com.amazonaws.global.cloudfront.origin-facing \
  --query 'ManagedPrefixLists[0].PrefixListId' --output text)

aws ec2 revoke-security-group-ingress --group-id <SG_ID> --protocol tcp --port 80 --cidr 0.0.0.0/0

aws ec2 authorize-security-group-ingress --group-id <SG_ID> \
  --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,PrefixListIds=[{PrefixListId=$PL_ID}]"
```

Console equivalent: EC2 → Security Groups → `job-tracker-sg` → edit inbound port 80 → Source type **Prefix list** → search `com.amazonaws.global.cloudfront.origin-facing`.

> Do this **after** the distribution exists (its origin must be reachable while CloudFront first deploys).

## Step 6 — First deploy

From your machine, in the repo root:

```bash
EC2_HOST=<EC2_DNS> SSH_KEY=~/.ssh/job-tracker.pem ./infra/deploy.sh
```

That builds the frontend, rsyncs `api/` + `docker-compose.yml`, creates a remote `.env` **once** (random DB passwords, `API_PORT=80`, `SESSION_SECURE=1`), builds the image, installs composer deps, starts the stack, and runs migrations.

To also upload the frontend and invalidate CloudFront (recommended):

```bash
EC2_HOST=<EC2_DNS> SSH_KEY=~/.ssh/job-tracker.pem \
S3_BUCKET=jobtracker-static-<yourname> CF_DIST_ID=<DIST_ID> \
./infra/deploy.sh
```

The S3 step needs the AWS CLI configured (`aws configure`) — see [Deploy user credentials](#deploy-user-credentials).

## Step 7 — Verify

```bash
curl https://<DIST_ID>.cloudfront.net/api/health
# {"data":{"status":"ok","service":"job-tracker-api","db":"ok",...}}
```

Then open `https://<DIST_ID>.cloudfront.net` in a browser: register, add an application, open the board and dashboard. If that single `curl` works, the whole chain (CloudFront → behavior → EC2 → compose → MySQL → prefix handling) works.

## Ongoing deployments

```bash
EC2_HOST=... S3_BUCKET=... CF_DIST_ID=... ./infra/deploy.sh
```

| Variable     | Required | Purpose                                   |
| ------------ | -------- | ----------------------------------------- |
| `EC2_HOST`   | yes      | instance public DNS or IP                 |
| `SSH_KEY`    | no       | key path (auto-detects `~/.ssh/id_ed25519` / `id_rsa`) |
| `EC2_USER`   | no       | default `ubuntu`                          |
| `S3_BUCKET`  | no       | enables frontend sync                     |
| `CF_DIST_ID` | no       | enables CloudFront invalidation after sync |

The remote `.env` is created once and never overwritten — edit it on the instance if you ever need to change DB credentials or `SESSION_SECURE`.

## Backing up data

MySQL data lives in the `mysql_data` Docker volume on the instance's EBS root volume — it survives reboots and `docker compose down`, but **not instance termination**. Before terminating anything:

```bash
ssh -i job-tracker.pem ubuntu@<EC2_DNS> \
  'cd /opt/job-tracker && docker compose exec -T db sh -c "exec mysqldump -uroot -p\"\$MYSQL_ROOT_PASSWORD\" jobtracker"' \
  > backup-$(date +%F).sql
```

## Deploy user credentials (least privilege)

For the S3/CloudFront steps in `deploy.sh`, create an IAM user with programmatic access and this policy (fill in bucket/account/distribution):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::BUCKET_NAME" },
    { "Effect": "Allow", "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::BUCKET_NAME/*" },
    { "Effect": "Allow", "Action": "cloudfront:CreateInvalidation",
      "Resource": "arn:aws:cloudfront::ACCOUNT_ID:distribution/DISTRIBUTION_ID" }
  ]
}
```

Then `aws configure` with that user's keys. Never commit these keys — they live only in `~/.aws/credentials` on your machine.

## Costs and teardown

**Within free tier** (verify current terms on the [AWS Free Tier page](https://aws.amazon.com/free/)):

- EC2 `t2.micro`: 750 hrs/month
- S3: 5 GB standard storage
- CloudFront: free-tier data transfer allowance (far above portfolio traffic)

**Still billed:** anything outside the free tier, data transfer beyond allowances, and resources you forget to delete. A forgotten distribution or bucket will show up on the bill even if traffic is zero.

**Teardown (in this order):**

1. CloudFront → distribution → **Delete** (takes ~15 min)
2. S3 → bucket → empty it, then **Delete**
3. EC2 → instance → **Terminate**
4. EC2 → Security Groups → delete `job-tracker-sg` (after the instance is gone)
5. Optional: IAM user, key pair, `~/.aws` credentials

## Troubleshooting

| Symptom | Likely cause | Fix |
| ------- | ------------ | --- |
| `403 AccessDenied` XML from S3 on `/` | bucket policy missing / OAC not attached to origin / wrong `SourceArn` | re-check step 4 JSON; confirm the origin has an OAC (not public) |
| SPA deep link (e.g. `/board`) returns a JSON 404 | CloudFront routed it to the API (behavior pattern too broad) or custom error responses missing | only `*api*` should hit `ec2-api`; verify error responses 403/404 → `/index.html` 200 |
| `502/504` from CloudFront on `/api/*` | API origin down, or security group no longer allows the CloudFront prefix list | `ssh … 'docker compose ps'`; redo step 5 |
| Login works then immediately logs out | `SESSION_SECURE=0` on the instance, or origin request policy not `AllViewer` (cookies not forwarded) | check remote `.env`; check the `*api*` behavior's origin request policy |
| Frontend changes don't appear after deploy | CloudFront cached old files | invalidation ran only if `CF_DIST_ID` was set; run it manually (command below) |
| SSH connection timed out | security group source is not your current IP | edit the 22 rule to **My IP** |
| Rate limiting feels off | behind CloudFront, `REMOTE_ADDR` is an edge IP (see limitations) | acceptable for a portfolio; see below |

Manual invalidation:

```bash
aws cloudfront create-invalidation --distribution-id <DIST_ID> --paths "/*"
```

## Known limitations

- **Rate limiting keys on the CloudFront edge IP**, not the end user (PHP sees the edge as `REMOTE_ADDR`). Good enough for a portfolio; a future improvement is trusted-proxy handling of `X-Forwarded-For`.
- **No automated DB backups** — use the `mysqldump` command above (or add a cron job later).
- **Default `dxxxx.cloudfront.net` domain** — fine for a portfolio. A custom domain needs a hosted zone, an ACM certificate **in `us-east-1`** (CloudFront requirement), and an alternate domain name on the distribution.
- **Single instance, single region** — no HA. That's the free-tier trade-off.
