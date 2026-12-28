# OCI Deployment Implementation Plan

**Goal:** Provision a zero-cost, always-on Oracle Cloud (OCI) host in `uk-london-1` via the sibling `oci` OpenTofu repository, and update `portfolio` (Docker, Compose, GitHub Actions, backup scripts, tests, and docs) so Portfolio Guard builds for ARM64 and deploys cleanly over Tailscale with zero public inbound ports.

**Target architecture:**
- **Infrastructure (`oci` repo):** New OpenTofu stack `projects/portfolio/` deploying into the existing `projects` compartment (`uk-london-1`), guarded by `foundation/` quotas (2 OCPU / 12 GB A1, 200 GB block storage) and tenancy budget alerts.
- **Compute (Ampere ARM64 — decided):** One `VM.Standard.A1.Flex` (Ampere ARM64, 1 OCPU, 4 GB RAM, Ubuntu 24.04 LTS) with a 50 GB boot volume and a separate 50 GB persistent block volume for `/data`.
- **Runtime (Python 3.15 — decided):** Upgrade `portfolio` from Python 3.14 to Python 3.15 (`python:3.15-slim` on `linux/arm64`).
- **Network:** VCN + public subnet + Internet Gateway + **reserved static public IPv4** (for Trading212 API IP allowlisting) + Security List with **zero inbound rules** (all access via Tailscale).
- **Delivery (`portfolio` repo):** GitHub Actions builds and verifies `linux/arm64` images on every PR, publishes immutable SHA-tagged images to GHCR on manual deploy (`workflow_dispatch` on `main`), connects to the VM over Tailscale SSH, takes a pre-deploy backup, updates the stack, and verifies healthchecks + loopback-only ports.

---

## 1. Prerequisites (Manual, One-Off)

Complete these before provisioning resources:

1. **OCI tenancy on Pay As You Go (PAYG) — *Verified via OCI CLI (2026-12-28)*:**
   - Tenancy `babak` (`uk-london-1`) is already `ACTIVE` on `payment-model: PAYG` (`CLOUDCM`), with PAYG compute limits (`standard-a1-core-count = 250` per AD, `standard-e4-core-count = 100` per AD).
   - Always Free resources remain £0, 7-day idle reclamation does not apply, and `oci/foundation/` enforces compute/storage quotas and emails on 1% actual spend of the £3 monthly budget.
2. **Tailscale setup (owner + CI deployer):**
   - Define two tags in the Tailscale ACL policy:
     - `tag:portfolio-guard`: the OCI host.
     - `tag:ci-deployer`: ephemeral GitHub Actions runners during deploys.
   - Configure Tailscale ACLs and SSH rules:
     - Owner can access `tag:portfolio-guard` on HTTPS (via `tailscale serve`) and Tailscale SSH.
     - `tag:ci-deployer` can Tailscale SSH to `tag:portfolio-guard` **only** as the non-root `deploy` user.
   - Create:
     - A one-off or short-lived reusable Tailscale auth key (tagged `tag:portfolio-guard`) for VM bootstrap.
     - A Tailscale OAuth client (`devices:core` write + `auth_keys` write, scoped to `tag:ci-deployer`) for GitHub Actions.
3. **External monitoring & off-host backup target:**
   - Create two healthchecks.io checks: one for the worker heartbeat (`GUARD_PING_URL`, 1-day period) and one for the nightly backup cron (`GUARD_BACKUP_PING_URL`, 1-day period).
   - Generate an `age` keypair (public key goes on the VM to encrypt backups; private key stays in the owner's password manager).
   - Provision an off-host encrypted backup destination outside the OCI tenancy (recommended: Cloudflare R2 or Backblaze B2 free 10 GB tier) to avoid single-account failure.

---

## 2. Resources to Create in the `oci` Repository

All resources live in a new stack `oci/projects/portfolio/`, deploying into the `projects` compartment (`uk-london-1`) using the existing `tofu` IAM user (`tofu-admins-policy` already grants `manage all-resources` in `projects`).

### 2.1 OpenTofu Stack Files (`oci/projects/portfolio/`)

| File | Purpose |
|---|---|
| `versions.tf` | OpenTofu `>= 1.8.0`, `oracle/oci ~> 10.0`, `s3` backend pointed at `tofu-state` bucket with unique key `projects/portfolio/terraform.tfstate`. |
| `variables.tf` | Inputs: `oci_profile` (`TOFU`), `region` (`uk-london-1`), `tenancy_ocid`, `availability_domain_index` (`0`), `instance_ocpus` (`1`), `instance_memory_in_gbs` (`4`), `data_volume_size_in_gbs` (`50`), `ssh_public_key`, `tailscale_auth_key` (sensitive, optional if enrolling manually), `enable_oci_backup_bucket` (`false` by default). |
| `data.tf` | Remote state + lookups (listed below). |
| `network.tf` | VCN, IGW, route table, zero-ingress security list, public subnet, reserved static public IPv4. |
| `compute.tf` | Ubuntu 24.04 ARM64 `VM.Standard.A1.Flex` instance, persistent data block volume + attachment, cloud-init user data. |
| `storage.tf` | Optional private OCI Object Storage bucket for backups (if `enable_oci_backup_bucket = true`). |
| `outputs.tf` | Outputs: `public_ip` (for Trading212 allowlist), `instance_ocid`, `data_volume_ocid`, `vcn_ocid`, `availability_domain`. |
| `cloud-init.yaml.tftpl` | Host bootstrap template (Docker, Compose, Tailscale, `age`, `unattended-upgrades`, persistent volume mount, host firewall). |
| `terraform.tfvars.example` | Non-sensitive example inputs for local `plan`. |

### 2.2 Complete OCI Resource Inventory

#### Data sources (read-only)
1. `terraform_remote_state.foundation` — reads `compartment_id` from `foundation/terraform.tfstate` in the `tofu-state` bucket.
2. `data.oci_identity_availability_domains.ads` — lists ADs in `uk-london-1`.
3. `data.oci_core_images.ubuntu_arm` — latest Canonical Ubuntu 24.04 Minimal `aarch64` image for `VM.Standard.A1.Flex`.
4. `data.oci_core_vnic_attachments.portfolio` — locates the instance's primary VNIC.
5. `data.oci_core_private_ips.portfolio` — locates the VNIC's primary private IP so the reserved public IP can attach to it.

#### Managed resources (all Always Free / £0)
| Resource | Type | Configuration & Cost Notes |
|---|---|---|
| VCN | `oci_core_vcn.portfolio` | `10.10.0.0/16`, DNS label `portfolio`. Free (within 2-VCN Always Free limit). |
| Internet Gateway | `oci_core_internet_gateway.portfolio` | Enabled, for outbound internet access. Free. |
| Route Table | `oci_core_route_table.portfolio` | Default route `0.0.0.0/0` → Internet Gateway. Free. |
| Security List | `oci_core_security_list.portfolio` | **Egress:** allow all outbound (`0.0.0.0/0`, protocol `all`). **Ingress:** empty (zero inbound rules; Tailscale dials out). Free. |
| Public Subnet | `oci_core_subnet.portfolio_public` | Regional subnet `10.10.1.0/24`, `prohibit_public_ip_on_vnic = false`, attached to route table and zero-ingress security list. Free. |
| Reserved Public IP | `oci_core_public_ip.portfolio` | `lifetime = "RESERVED"`, attached to the VM's primary private IP (`private_ip_id`). Provides a permanent static IPv4 for Trading212 API key restriction. Free (1 reserved IP included). |
| Compute Instance | `oci_core_instance.portfolio` | Shape `VM.Standard.A1.Flex`, `1 OCPU`, `4 GB RAM` (uses 50% of 2 OCPU / 33% of 12 GB quota), 50 GB boot volume, `assign_public_ip = false` on VNIC (uses the reserved IP instead), `metadata.user_data` = `cloud-init.yaml.tftpl`, `lifecycle { ignore_changes = [source_details[0].source_id, metadata] }` to prevent unintended VM rebuilds on new OS images. Free. |
| Persistent Data Volume | `oci_core_volume.portfolio_data` | `50 GB` block volume in the same AD as the instance (50 GB boot + 50 GB data = 100 GB, half of the 200 GB Always Free quota). `lifecycle { prevent_destroy = true }` so VM replacement never destroys SQLite/DuckDB data. Free. |
| Volume Attachment | `oci_core_volume_attachment.portfolio_data` | Paravirtualized attachment to `oci_core_instance.portfolio`, `device = "/dev/oracleoci/oraclevdb"`. Free. |
| Backup Bucket *(optional)* | `oci_objectstorage_bucket.portfolio_backups` | Created only if `enable_oci_backup_bucket = true`; private, `Standard` tier, versioning enabled. Free within 10–20 GB allowance. |

### 2.3 Cloud-Init Host Configuration (`cloud-init.yaml.tftpl`)

Runs once on first boot to make the host ready for `portfolio` deploys:
- Create non-root user `deploy` (in `docker` group) and directories `/srv/guard/app` and `/srv/guard/data` (owned by `10001:10001` to match the container `guard` user UID `10001`).
- Format `/dev/oracleoci/oraclevdb` as `ext4` (only if unformatted — idempotent on VM rebuilds) and add a `nofail` UUID entry to `/etc/fstab` mounting it at `/srv/guard/data`.
- Install Docker Engine + Docker Compose plugin, `tailscale`, `age`, `unattended-upgrades`, and `curl`.
- Enable `unattended-upgrades` for automatic OS security patches.
- Harden SSH: disable password authentication and root login; once Tailscale SSH is active (`tailscale up --ssh --advertise-tags=tag:portfolio-guard`), no public SSH is needed.
- Configure `ufw`: default deny incoming, allow outgoing, allow in on `tailscale0`.
- Configure `tailscale serve --bg 8501` (tailnet-only HTTPS proxy to `127.0.0.1:8501`; never `tailscale funnel`).
- Keep host timezone on UTC (containers already set `TZ=Europe/London`) and verify NTP (`systemd-timesyncd`).

### 2.4 CI/CD & Docs Changes in `oci`

1. **Add `oci/.github/workflows/portfolio.yml`** (copied from `foundation.yml`):
   - `paths`: `projects/portfolio/**`, `.github/workflows/portfolio.yml`, `.github/actions/tofu-setup/**`.
   - `concurrency.group`: `tofu-portfolio` (`cancel-in-progress: false`).
   - `TOFU_DIR: projects/portfolio`.
   - PR runs `fmt`, `init`, `validate`, `plan`; manual `workflow_dispatch` on `main` runs `plan -out=tfplan` + `apply`.
   - Pass stack-specific secrets (`TF_VAR_ssh_public_key`, `TF_VAR_tailscale_auth_key`).
2. **Update `oci/README.md` and `oci/docs/github-setup.md`:**
   - Document the `projects/portfolio/` stack, its state key, and the new GitHub Actions secrets.
   - Verify `scripts/tofu-validate.sh` picks up `projects/portfolio/` automatically (it scans all tracked `*.tf` directories).

---

## 3. Changes Needed in the `portfolio` Repository

### 3.1 Python 3.15 Upgrade & Container Build Configuration

1. **Upgrade `portfolio` to Python 3.15:**
   - `.python-version`: `3.14` → `3.15`.
   - `pyproject.toml`:
     - `requires-python = ">=3.15,<3.16"`
     - `[tool.ruff] target-version = "py315"`
     - `[tool.mypy] python_version = "3.15"`
   - `Dockerfile`: `FROM python:3.14-slim` → `FROM python:3.15-slim` (and bump `ghcr.io/astral-sh/uv:<version>` if needed for Python 3.15 support).
   - Regenerate `uv.lock` (`uv lock`) and verify `make check` (`lint`, `typecheck`, `test`) passes on Python 3.15.
   - Update `README.md` (`Python 3.14` → `Python 3.15`).
2. **`Dockerfile` — verify Ampere ARM64 (`linux/arm64`) + add `--extra market`:**
   - Currently runs `uv sync --locked --extra dashboard --no-dev`. `YahooProvider` (`src/guard/market/providers/yahoo.py`) requires the `market` extra (`yfinance`).
   - Update both `uv sync` lines in `Dockerfile` to include `--extra market`:
     ```dockerfile
     RUN uv sync --locked --extra dashboard --extra market --no-dev --no-install-project
     COPY src ./src
     RUN uv sync --locked --extra dashboard --extra market --no-dev
     ```
   - Verify all dependencies (`duckdb`, `numpy`, `pandas`, `streamlit`, `yfinance`, `apprise`) have prebuilt `linux/arm64` wheels for **Python 3.15** (bump dependency constraints in `pyproject.toml` if needed, or add minimal build deps in a multi-stage builder if any package compiles from source).
3. **Add `docker-compose.oci.yml` (production Compose override):**
   - Keep `docker-compose.yml` unchanged for local builds and existing unit tests (`test_deploy_files.py`).
   - Add `docker-compose.oci.yml` used on the OCI host (`docker compose -f docker-compose.yml -f docker-compose.oci.yml ...`):
     - Replaces `build: .` with `image: ghcr.io/<owner>/portfolio-guard:${GUARD_IMAGE_TAG}` on both `worker` and `dashboard`.
     - Binds the `guard-data` volume to the persistent OCI block volume mount `/srv/guard/data` (`driver_opts: { type: none, o: bind, device: /srv/guard/data }`).
     - Adds Docker log rotation (`logging: { driver: json-file, options: { max-size: "10m", max-file: "5" } }`) so container logs cannot fill the 50 GB boot volume.
4. **Host backup script (`ops/backup_offhost.sh`):**
   - Executable bash script (validated by `bash -n` in `test_deploy_files.py`) invoked by host cron at `02:15 UTC` daily:
     1. Runs `docker compose -f docker-compose.yml -f docker-compose.oci.yml exec -T worker python -m guard.storage.backup backup --dest /data/backups`.
     2. Runs `prune --dest /data/backups`.
     3. Archives and encrypts the newest verified backup directory using `age -r "$GUARD_AGE_RECIPIENT"` (never touching `.env` or `msci_acwi_nr.csv`).
     4. Uploads the encrypted archive to off-host storage (e.g. `rclone` to R2/B2 or `oci os object put`).
     5. Pings `$GUARD_BACKUP_PING_URL` on success or `$GUARD_BACKUP_PING_URL/fail` on failure.

### 3.2 GitHub Actions Workflows in `portfolio`

#### A. Update `.github/workflows/ci.yml`
Add a `docker-arm64` job alongside `check` so every PR verifies that the ARM64 image builds cleanly and passes basic container smoke checks:
- Runs on `ubuntu-24.04-arm` (GitHub-hosted ARM64 runner; avoids slow QEMU emulation; fallback: `ubuntu-latest` + `docker/setup-qemu-action` + `docker/setup-buildx-action` if on a plan without ARM runners).
- Steps:
  1. `actions/checkout@v4`
  2. Build `Dockerfile` for `linux/arm64` (no push).
  3. Smoke-test the built image:
     - `docker run --rm --read-only --tmpfs /tmp <image> python -m guard.worker --help`
     - `docker run --rm --read-only --tmpfs /tmp <image> python -c "import duckdb, yfinance, streamlit; print('ok')"`
     - Verify non-root UID (`id -u` == `10001`).

#### B. Add `.github/workflows/deploy.yml`
Manual deployment workflow matching `oci`'s deliberate release model (`workflow_dispatch` on `main` only):
- **Inputs:**
  - `image_tag` (optional string, default empty → builds and deploys current `main` SHA; setting a previous `sha-<short>` performs a fast rollback without rebuilding).
  - `allow_wednesday_window` (boolean, default `false` — safety guard that aborts if run within 30 minutes before Wednesday 12:00 `Europe/London`, per `ops/deploy.md` §9).
- **Concurrency:** `group: deploy-oci`, `cancel-in-progress: false`.
- **Permissions:** `contents: read`, `packages: write` (to push to GHCR).
- **Job 1 — `build-and-push`** (skipped if `image_tag` rollback input is provided):
  - Runs on `ubuntu-24.04-arm` (or `buildx` targeting `linux/arm64`).
  - Logs in to `ghcr.io` with `GITHUB_TOKEN`.
  - Builds and pushes `ghcr.io/<owner>/portfolio-guard:sha-<short>` (and updates `:latest`).
- **Job 2 — `deploy`** (`needs: build-and-push`, `environment: production`):
  - Connects to the tailnet using `tailscale/github-action@v3` with `oauth-client-id`, `oauth-secret`, and `tags: tag:ci-deployer`.
  - Syncs deployment files (`docker-compose.yml`, `docker-compose.oci.yml`, `ops/portscan.sh`, `ops/backup_offhost.sh`) to `deploy@portfolio-guard:/srv/guard/app/` over Tailscale SSH (never touches `.env` or `/srv/guard/data`).
  - Runs on the OCI host over Tailscale SSH:
    1. Pre-deploy backup (if `worker` is already running): `docker compose ... exec -T worker python -m guard.storage.backup backup --dest /data/backups`.
    2. `docker login ghcr.io` using a read-only GHCR pull token (or ephemeral `GITHUB_TOKEN` passed via stdin).
    3. `GUARD_IMAGE_TAG=<tag> docker compose -f docker-compose.yml -f docker-compose.oci.yml pull`
    4. `GUARD_IMAGE_TAG=<tag> docker compose -f docker-compose.yml -f docker-compose.oci.yml up -d --remove-orphans`
    5. Poll `docker compose ps` until both `worker` and `dashboard` report `healthy` (timeout 120s).
    6. Run `docker compose ... exec -T worker python -m guard.worker status` and `ops/portscan.sh local`.
    7. Persist deployed tag to `/srv/guard/app/.deployed-tag` for easy rollback reference.
    8. On failure: dump last 50 lines of `worker` and `dashboard` logs (redacted; never print `.env`) and fail the job.

#### C. GitHub Secrets & Variables Required in `portfolio`
| Type | Name | Purpose |
|---|---|---|
| Secret | `TS_OAUTH_CLIENT_ID` | Tailscale OAuth client ID (`tag:ci-deployer`) |
| Secret | `TS_OAUTH_SECRET` | Tailscale OAuth client secret |
| Variable | `OCI_HOST_TAILSCALE_NAME` | Tailscale MagicDNS hostname of the OCI VM (e.g. `portfolio-guard`) |
| Variable | `OCI_DEPLOY_USER` | Non-root SSH user on the VM (`deploy`) |

*(Note: Trading212, Telegram, ntfy, and dashboard password secrets **never** go into GitHub Secrets—they live only in `/srv/guard/app/.env` on the VM and the owner's password manager.)*

### 3.3 Unit Tests & Documentation Changes in `portfolio`

1. **`tests/unit/ops/test_deploy_files.py`:**
   - Add validation tests for `docker-compose.oci.yml`:
     - No published ports wider than `127.0.0.1:` (inherits loopback-only rule).
     - No inline secrets or `env_file` added to `dashboard`.
     - Log rotation (`max-size`, `max-file`) is configured.
     - `guard-data` binds to `/srv/guard/data`.
   - Extend `test_dockerfile_copies_no_secrets_and_runs_non_root` to assert `--extra market` is present alongside `--extra dashboard`.
   - Extend `test_ops_scripts_are_valid_bash_and_executable` to include `backup_offhost.sh`.
   - Once all steps in `ops/deploy.md` and `docs/runbook.md` are verified on the live OCI host, remove the "Unverified" banners and remove `test_runbooks_mark_commands_unverified`.
2. **Documentation updates:**
   - `ops/deploy.md`: record verified OCI steps, Tailscale + GHCR deploy flow, and remove unverified warnings after first live run.
   - `docs/hosting-options.md`: mark **S1 (OCI A1 on PAYG + Tailscale + off-host backups)** as *Decided* and link to this plan.
   - `docs/runbook.md`: add rollback command (`Actions → deploy → Run workflow` with previous `sha-<short>` tag).
   - `Makefile`: add `docker-build-arm64` target for local verification.

---

## 4. Phased Execution Checklist

### Phase 1 — Upgrade to Python 3.15 & Verify Ampere ARM64 Build in `portfolio` (No Cloud Changes Yet)
- [ ] Upgrade Python to `3.15` across `.python-version`, `pyproject.toml`, `Dockerfile` (`python:3.15-slim`), `README.md`, and regenerate `uv.lock`.
- [ ] Update `Dockerfile` to include `--extra market` and verify `linux/arm64` build with Python 3.15 locally or via PR (checking native wheel availability for `duckdb`, `numpy`, `pandas`, `streamlit`, `yfinance`).
- [ ] Add `docker-arm64` job to `portfolio/.github/workflows/ci.yml`.
- [ ] Add `docker-compose.oci.yml` and `ops/backup_offhost.sh`.
- [ ] Update `tests/unit/ops/test_deploy_files.py`; confirm `make check` is green on Python 3.15.

### Phase 2 — Provision Host in `oci`
- [x] Verify OCI tenancy is on PAYG (confirmed `ACTIVE` / `PAYG` via `oci organizations subscription list`, with `foundation/` budget alerts and quotas active).
- [ ] Configure Tailscale ACLs (`tag:portfolio-guard`, `tag:ci-deployer`) and generate auth key / OAuth client.
- [ ] Open PR in `oci` adding `projects/portfolio/`, `.github/workflows/portfolio.yml`, and updated docs.
- [ ] Review `tofu plan` output in PR; merge to `main`; run manual `workflow_dispatch` apply.
- [ ] Record the `public_ip` output from OpenTofu.

### Phase 3 — Bootstrap Secrets, Data & First Deploy
- [ ] Confirm `portfolio-guard` appears in Tailscale admin console and Tailscale SSH works (`ssh deploy@portfolio-guard`).
- [ ] Restrict Trading212 read-only API keys (GIA & ISA) to the reserved `public_ip`.
- [ ] Copy `.env` (`chmod 600`) to `/srv/guard/app/.env` over Tailscale SSH, and seed `/srv/guard/data/inputs/msci_acwi_nr.csv` and `manual_holdings.yaml` (if used).
- [ ] Add `portfolio/.github/workflows/deploy.yml` and configure the Tailscale OAuth secrets in `portfolio`'s GitHub settings.
- [ ] Trigger manual `deploy.yml` on `main`; verify both `worker` and `dashboard` become `healthy`.
- [ ] Configure `tailscale serve --bg 8501` and confirm dashboard loads over Tailscale HTTPS with both `GUARD_ALLOWED_USERS` and `GUARD_DASHBOARD_PASSWORD`.

### Phase 4 — Hardening, Backups & Verification
- [ ] Run `ops/portscan.sh local` on the VM and `ops/portscan.sh remote <public_ip>` from off-tailnet (must show zero open TCP ports).
- [ ] Run `docker compose ... exec worker python -m guard.worker test-alert` and verify Telegram delivery.
- [ ] Configure nightly cron for `ops/backup_offhost.sh` and verify `GUARD_PING_URL` + `GUARD_BACKUP_PING_URL` pings in healthchecks.io.
- [ ] Execute a full restore drill (`make restore-drill`) against a downloaded encrypted backup and log the date in `docs/paper-trading.md`.
- [ ] Remove "Unverified" banners from `ops/deploy.md` and `docs/runbook.md`, update `test_deploy_files.py`, and mark S1 decided in `docs/hosting-options.md`.
