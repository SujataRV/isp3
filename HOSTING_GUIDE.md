# Hosting Guide — Radar Fall Detection on AWS

The complete process for hosting this project on AWS, start to finish.

| Part | Where it runs | How it gets there |
|---|---|---|
| Backend API (`backend/`) — FastAPI + fall/activity models | **EC2** (Docker container on port 80) | GitHub Actions → SSH → `docker build` |
| Dashboard (`frontend/`) — React/Vite | **S3** static website | GitHub Actions → `npm run build` → `aws s3 sync` |
| Fall records | **DynamoDB** table `radar_events` | Written by the backend |
| Radar + edge pipeline (`edge_reference/`) | Raspberry Pi | Configured by hand (`edge.env`) |

**Region:** `ap-southeast-1` (Singapore). EC2, S3 and DynamoDB **must all be in this same region**.
**Deploy branch:** `staged`. Pushing to it deploys whatever changed.

```
 Raspberry Pi ──HTTP POST /frame──▶  EC2 (Docker: radar-api, port 80) ──PutItem──▶ DynamoDB
                                        ▲          │                                 radar_events
                                        │          └──WebSocket /ws (live alerts)──┐
                         GET /history   │                                          ▼
 Browser ──http──▶ S3 static website (dashboard) ─────────────────────────────────┘
```

---

## Contents

1. [Before you start](#1-before-you-start)
2. [IAM — users and roles](#2-iam--users-and-roles)
3. [DynamoDB](#3-dynamodb)
4. [EC2](#4-ec2)
5. [S3](#5-s3)
6. [GitHub — variables and secrets](#6-github--variables-and-secrets)
7. [First deploy](#7-first-deploy)
8. [Raspberry Pi](#8-raspberry-pi)
9. [Verify everything](#9-verify-everything)
10. [Troubleshooting](#10-troubleshooting)
11. [Day-to-day operations](#11-day-to-day-operations)

Follow the sections **in order**: later steps need values (account ID, Elastic IP,
bucket name) produced by earlier ones. Keep a note of these as you go:

| Value | Produced in | Example |
|---|---|---|
| AWS account ID | §1 | `123456789012` |
| Deploy user access key + secret | §2.1 | `AKIA…` / `wJal…` |
| EC2 instance ID | §4.1 | `i-0abc123…` |
| Elastic IP (`EC2_HOST`) | §4.2 | `13.250.10.20` |
| `.pem` key file | §4.1 | `radar-key.pem` |
| Bucket name | §5 | `radar-dashboard-sv` |

---

## 1. Before you start

- An AWS account. In the console, select **Asia Pacific (Singapore) ap-southeast-1**
  in the region menu (top right) and keep it selected for every step.
- Your **account ID**: click your name (top right); it is the 12-digit number.
- **Set a budget alert first:** *Billing and Cost Management → Budgets → Create budget →
  Monthly cost budget*, e.g. $5, with your email. A t3.small left running costs ≈ $15–20/month.
- Optional, for the CLI commands below: install the AWS CLI and run `aws configure`
  with an admin user's keys, region `ap-southeast-1`. Every step also lists the console way.

---

## 2. IAM — users and roles

Two separate identities, each with only the access it needs:

| Identity | Used by | Can do |
|---|---|---|
| IAM **user** `github-actions-deploy` | GitHub Actions (frontend deploy) | Upload to the dashboard bucket only |
| IAM **role** `radar-ec2-role` | The EC2 instance (backend container) | Read/write the `radar_events` table only |

The backend never gets access keys: it gets temporary credentials from the instance role.

### 2.1 Deploy user for GitHub Actions

Console: *IAM → Users → Create user*
1. Name: `github-actions-deploy`. Do **not** tick console access.
2. Permissions: *Attach policies directly* → skip; create the user.
3. Open the user → *Permissions → Add permissions → Create inline policy → JSON*, paste
   (replace `<BUCKET>` with the bucket name you will create in §5):
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Sid": "DeployDashboard",
       "Effect": "Allow",
       "Action": ["s3:PutObject", "s3:DeleteObject", "s3:GetObject",
                  "s3:ListBucket", "s3:GetBucketLocation"],
       "Resource": ["arn:aws:s3:::<BUCKET>", "arn:aws:s3:::<BUCKET>/*"]
     }]
   }
   ```
   Policy name: `radar-s3-deploy`.
4. *Security credentials → Create access key → Third-party service*. Copy the
   **Access key ID** and **Secret access key** now — the secret is shown only once.
   These become the GitHub secrets `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`.

### 2.2 Role for the EC2 instance

Console: *IAM → Roles → Create role*
1. Trusted entity: *AWS service* → *EC2*. Next.
2. Skip managed policies; name it `radar-ec2-role`; create.
3. Open the role → *Add permissions → Create inline policy → JSON*
   (replace `<ACCOUNT_ID>`):
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Sid": "RadarEventsTable",
       "Effect": "Allow",
       "Action": ["dynamodb:PutItem", "dynamodb:Query", "dynamodb:DescribeTable"],
       "Resource": "arn:aws:dynamodb:ap-southeast-1:<ACCOUNT_ID>:table/radar_events"
     }]
   }
   ```
   Policy name: `radar-dynamodb-access`.

---

## 3. DynamoDB

Console: *DynamoDB → Tables → Create table*

| Setting | Value | Why |
|---|---|---|
| Table name | `radar_events` | Must equal the `DYNAMODB_TABLE` variable (default `radar_events`) |
| Partition key | `device_id` — **String** | The backend writes and queries by this exact name |
| Sort key | `ts` — **String** | ISO-8601 timestamp; newest-first history |
| Table settings | *Customize* → Capacity mode **On-demand** | Pay per request, nothing to tune |

Key names are **case-sensitive**. A table keyed on anything else (e.g. `pk`) makes
every write fail with `ValidationException`.

**Optional — auto-delete old records:** *Table → Additional settings → Time to Live → Turn on*,
attribute name `expire_at`. The backend sets `expire_at` to 24 h after each fall, so
with TTL on, fall history only covers the last day. Leave TTL off to keep everything.

CLI equivalent:
```bash
aws dynamodb create-table --region ap-southeast-1 \
  --table-name radar_events \
  --attribute-definitions AttributeName=device_id,AttributeType=S AttributeName=ts,AttributeType=S \
  --key-schema AttributeName=device_id,KeyType=HASH AttributeName=ts,KeyType=RANGE \
  --billing-mode PAY_PER_REQUEST

# optional TTL
aws dynamodb update-time-to-live --region ap-southeast-1 --table-name radar_events \
  --time-to-live-specification "Enabled=true,AttributeName=expire_at"
```

---

## 4. EC2

### 4.1 Launch the instance

Console: *EC2 → Instances → Launch instances*

| Setting | Value | Why |
|---|---|---|
| Name | `radar-backend` | |
| AMI | **Ubuntu Server 24.04 LTS** (or 22.04), 64-bit x86 | Workflow logs in as `ubuntu` |
| Instance type | **t3.small** (2 GB RAM) or larger | XGBoost + scikit-learn don't fit comfortably in 1 GB |
| Key pair | *Create new key pair* → `radar-key`, RSA, `.pem` | Downloaded once; its contents become `EC2_SSH_KEY` |
| Network → Security group | *Create security group* `radar-sg`, rules below | |
| Storage | **20 GiB** gp3 | Docker image with ML libs is several GB; 8 GiB fills up |
| Advanced → IAM instance profile | `radar-ec2-role` (§2.2) | Gives the backend DynamoDB access |
| Advanced → Metadata version | **V2 only (token required)** | |
| Advanced → Metadata response hop limit | **2** | Lets the Docker container reach the role's credentials (with 1, DynamoDB silently fails) |

**Security group `radar-sg` inbound rules:**

| Type | Port | Source | Purpose |
|---|---|---|---|
| SSH | 22 | `0.0.0.0/0` | GitHub Actions deploys over SSH (runner IPs change) |
| HTTP | 80 | `0.0.0.0/0` | API, WebSocket, Raspberry Pi uploads, dashboard calls |

Outbound: leave the default (all traffic).

Keep the `.pem` file safe and never commit it.

### 4.2 Elastic IP (static address)

Without it the public IP changes every stop/start — and the IP is baked into the dashboard build.

*EC2 → Elastic IPs → Allocate Elastic IP address → Allocate*, then
*Actions → Associate Elastic IP address* → choose the `radar-backend` instance.
This address is your **`EC2_HOST`**.

### 4.3 If the instance already exists

- Attach the role: *Instance → Actions → Security → Modify IAM role* → `radar-ec2-role`.
- Set the hop limit:
  ```bash
  aws ec2 modify-instance-metadata-options --region ap-southeast-1 \
    --instance-id <INSTANCE_ID> --http-tokens required --http-put-response-hop-limit 2
  ```
- Check the security group has ports 22 and 80 open as above.

### 4.4 Install Docker (one time)

```bash
chmod 400 radar-key.pem                       # Windows: use Git Bash, or fix ACLs
ssh -i radar-key.pem ubuntu@<EC2_HOST>

sudo apt update && sudo apt install -y docker.io curl
sudo systemctl enable --now docker
sudo systemctl disable --now nginx 2>/dev/null || true   # nothing else may hold port 80
sudo docker run --rm hello-world                          # sanity check
exit
```

That's all the manual EC2 work. The workflow copies the code, writes the config
file and runs the container on every deploy.

**What the deploy creates on the instance:**

| Path / name | What |
|---|---|
| `~/radar-backend/` | Backend source, recreated on each deploy |
| `~/radar-backend/.env` | Runtime config, generated from the GitHub variables |
| Docker image `radar-api` | Built on the instance |
| Docker container `radar-api` | `--restart=always`, port 80 → 80 |

---

## 5. S3

Bucket names are global across all AWS accounts — pick something unique, lowercase,
no dots (e.g. `radar-dashboard-<yourname>`).

Console: *S3 → Create bucket*

| Setting | Value |
|---|---|
| Bucket name | your name, e.g. `radar-dashboard-sv` → `S3_BUCKET_NAME` |
| Region | ap-southeast-1 |
| Object Ownership | ACLs disabled |
| Block Public Access | **Untick "Block all public access"**, confirm the warning |
| Versioning / encryption | defaults |

Then, in the bucket:

1. *Properties → Static website hosting → Edit → Enable*.
   Index document `index.html`; Error document `index.html`. Save.
   Note the **Bucket website endpoint** shown at the bottom:
   `http://<bucket>.s3-website-ap-southeast-1.amazonaws.com` — this is your dashboard URL.
2. *Permissions → Bucket policy → Edit*, paste (replace `<BUCKET>`):
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Sid": "PublicReadGetObject",
       "Effect": "Allow",
       "Principal": "*",
       "Action": "s3:GetObject",
       "Resource": "arn:aws:s3:::<BUCKET>/*"
     }]
   }
   ```
   If saving fails with *Access denied*, public access is also blocked at the **account**
   level: *S3 → Block Public Access settings for this account → Edit → untick → Save*, then retry.

CLI equivalent:
```bash
B=<BUCKET>
aws s3api create-bucket --bucket $B --region ap-southeast-1 \
  --create-bucket-configuration LocationConstraint=ap-southeast-1
aws s3api put-public-access-block --bucket $B --public-access-block-configuration \
  BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false
aws s3 website s3://$B/ --index-document index.html --error-document index.html
aws s3api put-bucket-policy --bucket $B --policy '{"Version":"2012-10-17","Statement":[{"Sid":"PublicReadGetObject","Effect":"Allow","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::'$B'/*"}]}'
```

> **Open the dashboard over `http://`, not `https://`.** The S3 website endpoint is
> http-only and the backend is plain `http://` / `ws://`. An https page cannot call them
> (browser mixed-content block). Adding HTTPS later needs CloudFront for the dashboard
> **and** a domain + certificate for the backend; then set the `API_URL` / `WS_URL` variables.

---

## 6. GitHub — variables and secrets

Everything the deploy needs is configured in **one place**:
**GitHub → repository → Settings → Secrets and variables → Actions**, at the
**repository level**.

- Do **not** use *Environments*. If any exist (e.g. `staged`, `deployed/staged`), delete
  them under *Settings → Environments* so there is no second, conflicting copy.
- **Variables** are for non-sensitive settings (visible in logs, editable any time).
- **Secrets** are for credentials (write-only, masked in logs).
- The workflows read each setting from the *Variables* tab first and fall back to the
  *Secrets* tab, so a setting saved in the wrong tab still works (values from Secrets are
  shown as `***` in logs). Settings inside an *Environment* are **not** read.

### 6.1 Variables (*Variables* tab → *New repository variable*)

| Name | Required | Default | Example | Description |
|---|---|---|---|---|
| `EC2_HOST` | **Yes** | — | `13.250.10.20` | Elastic IP (or DNS name) of the EC2 instance (§4.2). The backend deploy SSHes here, and the dashboard is built to call `http://EC2_HOST` and `ws://EC2_HOST/ws`. |
| `S3_BUCKET_NAME` | **Yes** | — | `radar-dashboard-sv` | Name of the dashboard bucket (§5). Name only — no `s3://`, no URL. |
| `AWS_REGION` | No | `ap-southeast-1` | `ap-southeast-1` | Region of all resources. Used for the S3 upload and passed to the backend for DynamoDB. |
| `USE_DYNAMODB` | No | `false` | `true` | `true` = backend stores fall events in DynamoDB. `false` = in memory only (lost on restart). Set `true` for real hosting. |
| `DYNAMODB_TABLE` | No | `radar_events` | `radar_events` | Table name from §3. |
| `DEVICE_ID` | No | `rpi-1` | `rpi-1` | Radar unit the dashboard displays, and the backend's default device. Must equal `DEVICE_ID` in the Pi's `edge.env`. |
| `EC2_USER` | No | `ubuntu` | `ubuntu` | SSH login user. `ubuntu` for Ubuntu AMIs, `ec2-user` for Amazon Linux. |
| `SENSOR_ELEV_TILT_DEG` | No | `15` | `15` | Radar mounting tilt in degrees. Must match how the radar is physically mounted, or falls won't be detected. |
| `FALL_METHOD` | No | `velocity` | `velocity` | Fall detection algorithm. Leave as is. |
| `API_URL` | No | `http://<EC2_HOST>` | `https://api.example.com` | Only when the backend gets a domain/HTTPS. Overrides the derived API URL. |
| `WS_URL` | No | `ws://<EC2_HOST>/ws` | `wss://api.example.com/ws` | Same, for the WebSocket. |

### 6.2 Secrets (*Secrets* tab → *New repository secret*)

| Name | Required | Where it comes from | Description |
|---|---|---|---|
| `AWS_ACCESS_KEY_ID` | **Yes** | §2.1, step 4 | Access key ID of the `github-actions-deploy` IAM user. Used only by the frontend workflow to upload to S3. |
| `AWS_SECRET_ACCESS_KEY` | **Yes** | §2.1, step 4 | The matching secret access key. |
| `EC2_SSH_KEY` | **Yes** | §4.1 key pair | Entire contents of the `.pem` file, **including** the `-----BEGIN … PRIVATE KEY-----` and `-----END … PRIVATE KEY-----` lines. Open the file in a text editor and paste everything. Used by the backend workflow to SSH into EC2. |

Old secrets that are **no longer used** (delete them if present): `S3_BUCKET_NAME`,
`EC2_HOST`, `USE_DYNAMODB` *as secrets* (they are variables now), `VITE_API_URL`,
`VITE_WS_URL`, `VITE_DEVICE_ID` (derived automatically).

### 6.3 How the values flow

| Setting | Backend (EC2) receives | Frontend (S3) build receives |
|---|---|---|
| `AWS_REGION` | `AWS_REGION` in `~/radar-backend/.env` | AWS CLI region for the upload |
| `USE_DYNAMODB` | `USE_DYNAMODB` | — |
| `DYNAMODB_TABLE` | `RADAR_EVENTS_TABLE` | — |
| `DEVICE_ID` | `DEFAULT_DEVICE_ID` | `VITE_DEVICE_ID` |
| `EC2_HOST` | SSH target | `VITE_API_URL=http://EC2_HOST`, `VITE_WS_URL=ws://EC2_HOST/ws` |
| `SENSOR_ELEV_TILT_DEG`, `FALL_METHOD` | same names | — |

Both workflows check the required values first and fail with a clear message
(`Repository variable EC2_HOST is not set`, …) instead of failing halfway.

---

## 7. First deploy

Workflows: `.github/workflows/deploy-backend.yml` and `deploy-frontend.yml`.

| Trigger | What runs |
|---|---|
| Push to `staged` changing `backend/**` | Backend deploy |
| Push to `staged` changing `frontend/**` | Frontend deploy |
| *Actions → workflow → Run workflow* (branch `staged`) | That workflow, on demand |

For the first deploy, after §1–§6 are done: *Actions → Deploy Backend to EC2 → Run workflow*,
wait for green, then the same for *Deploy Frontend to S3*.

**Backend workflow steps:** check config → copy `backend/` to `~/radar-backend` →
write `.env` from variables → `docker build` → replace the `radar-api` container →
poll `/health` for up to 60 s (on failure it prints the container logs and fails the job).

**Frontend workflow steps:** check config → AWS login → confirm the bucket is reachable →
`npm ci` → `npm run build` with the backend URL → sync `dist/` to S3
(`index.html` uploaded with no-cache so new deploys show immediately).

---

## 8. Raspberry Pi

In `~/radar_edge/edge.env` on the Pi (template: `edge_reference/edge.env`):

```bash
export CLOUD_API_URL="http://<EC2_HOST>/frame"   # keep the /frame suffix
export DEVICE_ID="rpi-1"                         # same as the DEVICE_ID variable
```

Restart the watcher afterwards (`edge_reference/run_watcher.sh`).

---

## 9. Verify everything

```bash
# Backend is up and using DynamoDB in the right region
curl http://<EC2_HOST>/health
#   → "dynamodb_enabled": true, "table": "radar_events", "region": "ap-southeast-1"

# Container started cleanly
ssh -i radar-key.pem ubuntu@<EC2_HOST> 'sudo docker ps; sudo docker logs radar-api | grep DynamoDB'
#   → [DynamoDB] Enabled — table=radar_events region=ap-southeast-1

# API endpoints answer
./smoke_test.sh <EC2_HOST> rpi-1
```

Then:
1. Open `http://<bucket>.s3-website-ap-southeast-1.amazonaws.com`. The dashboard should show **connected**.
2. Start the Pi; activity should appear live.
3. After a detected fall, check *DynamoDB → radar_events → Explore table items* for the record.
   The backend logs `[DynamoDB] put_item failed …` if a write is rejected.

---

## 10. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Workflow fails at *Check required configuration* | Variable/secret missing or created inside an Environment | Create it at repository level (§6) |
| `Unable to locate credentials` / `InvalidAccessKeyId` in frontend workflow | Wrong or missing deploy keys | Recreate the access key (§2.1) and update both secrets |
| `head-bucket` → `403 Forbidden` | Deploy user's policy names a different bucket | Fix `<BUCKET>` in the policy (§2.1) |
| `head-bucket` → `404 Not Found` | `S3_BUCKET_NAME` typo or bucket in another account | Check the variable — name only, no `s3://` |
| SSH step: `i/o timeout` | Port 22 closed, instance stopped, or wrong `EC2_HOST` | Security group (§4.1), Elastic IP (§4.2) |
| SSH step: `ssh: handshake failed` / `unable to authenticate` | Bad `EC2_SSH_KEY` or wrong user | Paste the full `.pem` including BEGIN/END lines; `EC2_USER` = `ubuntu` |
| `docker: command not found` | Docker not installed | §4.4 |
| `bind: address already in use` on port 80 | nginx or an old container holds port 80 | `sudo systemctl disable --now nginx`; `sudo docker ps -a` and remove stray containers |
| Build fails with `no space left on device` | 8 GiB root disk | Grow the volume to 20 GiB, or `sudo docker system prune -af` |
| Health check fails, logs show `Killed` | Out of memory | Use t3.small or larger |
| `/health` shows `"dynamodb_enabled": false` | `USE_DYNAMODB` not `true`, or setup failed at start | Set the variable, re-run the backend workflow; check `docker logs radar-api` |
| Logs: `NoCredentialsError` / `Unable to locate credentials` | No instance role, or metadata hop limit = 1 | Attach `radar-ec2-role`; set hop limit 2 (§4.3); re-run |
| Logs: `AccessDeniedException` | Role policy has wrong account ID, region or table name | Fix the ARN in §2.2 |
| Logs: `ResourceNotFoundException` | Table missing, or in another region | Create `radar_events` in ap-southeast-1 (§3) |
| Logs: `ValidationException … key` | Table keys aren't `device_id` / `ts` | Recreate the table with the exact keys (§3) |
| Dashboard page shows `403 Forbidden` / `AccessDenied` | Bucket not public | Block Public Access off + bucket policy (§5) |
| Dashboard loads but stays *disconnected* | Opened over https, wrong `EC2_HOST` at build time, or port 80 closed | Use the `http://` website URL; fix `EC2_HOST` and re-run the frontend workflow |
| Dashboard connected but empty | Pi sends a different device id | Make `DEVICE_ID` match on the Pi and in GitHub; re-run frontend |
| Fall history disappears after a day | TTL enabled on `expire_at` | Turn TTL off if you need longer history |

Useful commands on the instance:
```bash
sudo docker ps -a                    # container status
sudo docker logs -f radar-api        # live logs
cat ~/radar-backend/.env             # config the container is running with
sudo docker restart radar-api
df -h /                              # disk space
```

---

## 11. Day-to-day operations

| Task | How |
|---|---|
| Deploy a code change | Push to `staged`; only the changed part redeploys |
| Change a setting (e.g. `SENSOR_ELEV_TILT_DEG`) | Edit the variable in GitHub, then *Run workflow* on the backend |
| Elastic IP / host changed | Update `EC2_HOST`, re-run **both** workflows, update the Pi's `edge.env` |
| Rotate the deploy keys | Create a new access key for `github-actions-deploy`, update both secrets, delete the old key |
| Rotate the SSH key | Add the new public key to `~/.ssh/authorized_keys` on EC2, update `EC2_SSH_KEY`, remove the old key |
| Pause to save money | Stop the instance (Elastic IP keeps its address; AWS charges a small fee for an IP on a stopped instance). Start it again and the container restarts by itself |
| Tear down | Terminate the instance, **release** the Elastic IP, empty and delete the bucket, delete the table, delete the IAM user and role |

### Running without GitHub Actions

`deploy_ec2.sh` is an alternative all-on-EC2 setup (systemd + nginx serving the
dashboard from the instance itself, no S3). Don't mix it with the Docker/S3 deploy
on the same instance — both use port 80.
