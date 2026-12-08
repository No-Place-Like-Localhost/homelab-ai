# Homelab AI Stack

Self-hosted AI and infrastructure monitoring for Ubuntu Server, powered by **Lemonade Server**, **Agent Zero**, **Prometheus**, **Grafana** and **Node Exporter**.

![Installer](https://img.shields.io/badge/installer-v11.0.0-blue)
![Ubuntu](https://img.shields.io/badge/Ubuntu-22.04%20%7C%2024.04-E95420)
![Architecture](https://img.shields.io/badge/architecture-amd64-lightgrey)
![Docker](https://img.shields.io/badge/Docker%20Engine-%E2%89%A528.0.0-2496ED)
![Validation](https://img.shields.io/badge/offline%20tests-12%20passed-brightgreen)

Version 11.0 replaces Ollama and OpenWebUI with Lemonade Server, which provides a built-in AI interface and an OpenAI-compatible API. The installer deploys the remaining services using Docker Compose, retains persistent data and avoids unnecessary changes to the host operating system.

> [!IMPORTANT]
> **Release status: deployment candidate.** Bash syntax and 12 offline regression tests have passed. A live Docker deployment, model inference, AMD GPU acceleration, legacy migration and end-to-end Agent Zero integration have not been independently validated. Test on a disposable Ubuntu VM before deploying to a production system.

## Contents

- [Architecture](#architecture)
- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Accessing the services](#accessing-the-services)
- [Local models and Agent Zero](#local-models-and-agent-zero)
- [Configuration and persistent storage](#configuration-and-persistent-storage)
- [Migration from v10.2](#migration-from-v102)
- [Operations and troubleshooting](#operations-and-troubleshooting)
- [Security and limitations](#security-and-limitations)
- [Validation](#validation)
- [Repository files](#repository-files)

# Download and run on fresh Ubuntu installation
---

wget [https://github.com/No-Place-Like-Localhost/homelab-ai/ai-prod-setup-v11.0.sh](https://github.com/No-Place-Like-Localhost/homelab-ai/blob/main/ai-prod-setup-v11.0.sh)

---

chmod +x ai-prod-setup-v11.0.sh

---

sudo ./ai-prod-setup-v11.0.sh

---


## Architecture

```mermaid
flowchart TD
    User[Administrator workstation] -->|SSH port forwarding| Host[Ubuntu Server / loopback ports]
    Host -->|13305| Lemonade[Lemonade Server]
    Host -->|4242| Agent[Agent Zero]
    Host -->|3001| Grafana[Grafana]
    Host -->|9090| Prometheus[Prometheus]
    subgraph AI[AI Docker network]
        Agent -->|OpenAI-compatible API| Lemonade
        Lemonade --> Models[(Model and configuration volumes)]
        Agent --> AgentData[(Agent data volume)]
    end
    subgraph Monitoring[Monitoring Docker network]
        Grafana -->|Prometheus data source| Prometheus
        Prometheus -->|Scrape port 9100| Exporter[Node Exporter]
        Prometheus --> Metrics[(Metrics volume)]
        Grafana --> Dashboards[(Grafana data volume)]
    end
    Exporter -->|Read-only host filesystem / host PID namespace| System[Host metrics]
```

All published application ports bind to `127.0.0.1`. Node Exporter is not published to the host. The AI and monitoring services use separate Docker bridge networks.

| Service | Purpose | Host port |
| --- | --- | ---: |
| Lemonade Server | Local inference, model management, built-in UI and OpenAI-compatible API | 13305 |
| Agent Zero | AI agent framework | 4242 |
| Grafana | Infrastructure dashboards and visualization | 3001 |
| Prometheus | Metrics collection and storage | 9090 |
| Node Exporter | Host CPU, memory and filesystem metrics | Internal only (9100) |

## Features

- Local AI inference through Lemonade Server; no Ollama or OpenWebUI dependency in the new stack.
- Optional AMD ROCm device passthrough.
- Separate regular and administrative Lemonade API keys, generated Grafana and Agent Zero credentials.
- Image digests locked on initial deployment and reused on subsequent runs.
- Automatic Grafana provisioning of the Prometheus data source.
- Prometheus retention configured for 15 days and a 5 GB storage target.
- Persistent Docker volumes, container restart policies and bounded container log rotation (10 MB, three files).
- Local Docker socket enforcement, deployment locking and configuration validation.
- Readiness, authentication, published-port and monitoring checks before deployment is marked complete.
- Non-destructive legacy migration and best-effort recovery of previously running legacy containers after a failed cutover.
- Offline configuration rendering, without installing software, starting Docker or accessing the network.

## Requirements

| Requirement | Minimum / supported configuration |
| --- | --- |
| Operating system | Ubuntu Server 22.04 LTS or 24.04 LTS |
| Architecture | `amd64` (x86-64) |
| Docker Engine | 28.0.0 or newer, local rootful engine |
| Docker Compose | Docker Compose plugin (`docker compose`) |
| RAM | 4 GiB minimum; at least 8 GiB recommended for the combined stack |
| Disk space | At least 30 GiB free on the filesystems containing `/opt` and the Docker data root |
| Privileges | Root or `sudo` for installation, deployment checks and model smoke tests |
| Network | Access to container registries and model repositories; Ubuntu/Docker apt repositories if installing Docker |
| Host utilities | Bash, `curl`, `openssl`, `python3`, `ss`, `timeout`, `flock`, standard Ubuntu system utilities |
| Optional AMD acceleration | Compatible AMD GPU, installed host drivers, `/dev/kfd` and `/dev/dri` |

The memory and disk checks are installation thresholds, not guarantees that a particular model will run. Larger models require substantially more storage, RAM and/or VRAM. Ensure the intended models are compatible with the target hardware.

Ports `13305`, `9090`, `3001` and `4242` must be available before a new deployment starts.

## Installation

Download or clone this repository and run the commands from its root directory. Review the installer before executing it with root privileges.

### 1. Inspect the installer

```bash
bash -n ai-prod-setup-v11.0.sh
bash ai-prod-setup-v11.0.sh --help
```

To preview the generated configuration without changing the host:

```bash
bash ai-prod-setup-v11.0.sh --render-only ./preview
```

The output directory must not already exist. This mode requires OpenSSL and generates example credentials and configuration with unresolved image tags. It is not a deployed stack. Do not commit the generated directory or its credentials.

### 2. Deploy with an existing Docker installation

Make sure Docker Engine is running and meets the minimum version requirement. Install any missing host utilities if necessary:

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl openssl python3 iproute2 util-linux coreutils
sudo bash ai-prod-setup-v11.0.sh
```

### 3. Deploy on a host without Docker

```bash
sudo bash ai-prod-setup-v11.0.sh --install-docker
```

This explicitly permits installation of prerequisites, Docker CE and the Compose plugin from the official Docker apt repository. The installer verifies the Docker signing-key fingerprint. Conflicting packages and existing Docker repository configurations require manual review; they are not automatically removed or overwritten.

### 4. Optional: AMD ROCm acceleration

With Docker already installed:

```bash
sudo bash ai-prod-setup-v11.0.sh --amd-rocm
```

Without Docker installed:

```bash
sudo bash ai-prod-setup-v11.0.sh --install-docker --amd-rocm
```

The installer checks AMD device availability, passes the devices and relevant host group IDs to the Lemonade container, and selects the ROCm backend through the administrative API. It does not install GPU drivers or verify successful GPU inference automatically. Choose this option during initial deployment; backend changes are not automatically applied to a completed installation.

### Command-line reference

| Option | Behaviour |
| --- | --- |
| No options | Deploy a new stack, or verify an existing completed deployment without updating it |
| `--install-docker` | Permit Docker installation when the Docker CLI is absent |
| `--migrate-v10` | Stop identified running v10 containers and create a fresh v11 stack |
| `--amd-rocm` | Enable AMD ROCm device passthrough during deployment |
| `--check` | Validate existing configuration, service readiness, authentication, port bindings and monitoring targets |
| `--smoke-model MODEL_ID` | Download a named registry model and test a local chat completion |
| `--render-only NEW_DIRECTORY` | Generate offline example configuration |
| `--help` | Display usage information |

Installation flags cannot be combined with `--check`, `--smoke-model` or `--render-only`.

## Accessing the services

On the server itself, or on a workstation with an active SSH tunnel:

| Service | URL |
| --- | --- |
| Lemonade Web UI | http://127.0.0.1:13305/ |
| Lemonade API base URL | http://127.0.0.1:13305/v1 |
| Grafana | http://127.0.0.1:3001/ |
| Prometheus | http://127.0.0.1:9090/ |
| Agent Zero | http://127.0.0.1:4242/ |

### Remote access

Run this on your workstation, replacing `USER@SERVER` with your SSH username and server address:

```bash
ssh -N -o ExitOnForwardFailure=yes \
  -L 13305:127.0.0.1:13305 \
  -L 3001:127.0.0.1:3001 \
  -L 9090:127.0.0.1:9090 \
  -L 4242:127.0.0.1:4242 \
  USER@SERVER
```

Leave the SSH session running while using the services. The installer does not configure SSH itself, a public reverse proxy or application TLS certificates.

### Credentials

Credentials are generated during configuration creation. The deployment's secret directory is root-owned; secret files use mode `0600`.

```bash
sudo ls -l /opt/ai-stack-v11/secrets
```

| File | Contents |
| --- | --- |
| `lemonade.env` | Regular and administrative Lemonade API keys |
| `lemonade.curl` | Regular API authorization header for curl |
| `lemonade-admin.curl` | Administrative API authorization header for curl |
| `grafana.env` | Grafana admin username (`admin`) and generated password |
| `agent0.env` | Agent Zero login (`admin`), generated password and model configuration |

Read only the credential file required for the service you are configuring. Do not publish these files, paste their contents into tickets or expose them in logs. The administrative Lemonade key is not required for normal inference or Agent Zero.

## Local models and Agent Zero

No model is downloaded automatically during installation.

### Download a model and test inference

```bash
sudo bash ai-prod-setup-v11.0.sh --smoke-model Qwen3-0.6B-GGUF
```

The model name is an example; it must exist in the model registry of the deployed Lemonade version. Model downloads require storage and network bandwidth. The smoke test checks that the pull succeeds and that the chat-completion API returns non-empty text. It does not establish model quality, GPU utilization or Agent Zero functionality.

### Query the model API

Run on the Ubuntu host. This reads the authorization header from the protected curl configuration instead of including the secret on the command line.

```bash
sudo curl --disable --noproxy '*' --fail --silent --show-error \
  --config /opt/ai-stack-v11/secrets/lemonade.curl \
  http://127.0.0.1:13305/v1/models
```

### Configure Agent Zero

Open Agent Zero at `http://127.0.0.1:4242/`, authenticate using its generated credentials and configure the model providers in Settings:

| Setting | Value |
| --- | --- |
| Provider | Other OpenAI compatible |
| API base URL | `http://lemonade:13305/v1` |
| API key | Regular Lemonade API key |
| Chat model | Exact ID of a compatible downloaded model |
| Utility model | Compatible downloaded model |
| Browser model | Compatible downloaded model |
| Embedding model | Compatible embedding model |

The internal hostname `lemonade` is resolvable inside the AI Docker network. Do not use `localhost` as the API hostname inside the Agent Zero container.

The generated Agent Zero environment contains `SELECT_LOCAL_MODEL` and `SELECT_LOCAL_EMBEDDING_MODEL` placeholders. Review these settings in `/opt/ai-stack-v11/secrets/agent0.env` if environment overrides prevent changes made through the UI from persisting. Replace them with actual model IDs as appropriate. Recreate the Agent Zero container after editing its environment (a simple restart does not reload an env file):

The deployment directory is root-only. Use an absolute-path Compose command so you do not need to change directories:

```bash
sudo docker --host unix:///var/run/docker.sock compose \
  --project-name homelab-ai-v11 \
  --project-directory /opt/ai-stack-v11 \
  -f /opt/ai-stack-v11/compose.yaml up -d --no-deps --force-recreate agent0
```

Verify actual agent chat, utility and embedding calls before relying on the integration. A successful service readiness check does not verify that all agent functions work with a selected model.

## Configuration and persistent storage

The installer uses Compose project `homelab-ai-v11` and deployment directory `/opt/ai-stack-v11`.

```text
/opt/ai-stack-v11/
├── compose.yaml
├── prometheus.yml
├── grafana/
│   └── datasource.yaml
├── secrets/
│   ├── lemonade.env
│   ├── lemonade.curl
│   ├── lemonade-admin.curl
│   ├── grafana.env
│   └── agent0.env
├── images.lock
├── installer-version
├── amd-rocm
└── deployment-complete
```

`deployment-complete` is created only after the required runtime checks succeed. The installer log is stored at `/var/log/ai-prod-setup-v11.log`.

### Named Docker volumes

| Compose volume | Data |
| --- | --- |
| `lemonade-cache` | Hugging Face model cache |
| `lemonade-llama` | Lemonade llama.cpp storage |
| `lemonade-data` | Lemonade cached application data |
| `lemonade-config` | Lemonade configuration |
| `agent0-data` | Agent Zero user data (`/a0/usr`) |
| `prometheus-data` | Prometheus time-series database |
| `grafana-data` | Grafana database and persistent application data |

Docker manages the actual volume locations. Compose normally prefixes volume names with the project name. Use `docker volume ls` and `docker volume inspect` to identify them.

Back up the deployment directory (including protected secrets), image lock and all named volumes. Use application-consistent backups or stop services before copying databases and other actively written data. Treat backups containing credentials or agent data as sensitive.

## Migration from v10.2

Version 11.0 deliberately creates a new deployment in `/opt/ai-stack-v11`; it does not overwrite the original `/opt/ai-stack` directory.

1. Back up the legacy configuration, data, models and credentials. Inspect the running services and record their state.
2. Review v11 requirements and run the offline preview.
3. Execute the explicit migration command:

   ```bash
   sudo bash ai-prod-setup-v11.0.sh --migrate-v10
   ```

   Add `--amd-rocm` if required for a new AMD-enabled deployment.
4. Check the new services, configure models and Agent Zero, and validate actual inference.
5. Retain the old stack until the new deployment and recovery procedure have been verified.

The installer identifies running legacy containers using both the Compose project label `ai-stack` and working-directory label `/opt/ai-stack`. Unexpected service names abort the migration. Customized project names, paths and standalone containers are not automatically detected as migratable.

> [!WARNING]
> Migration is a fresh deployment, not an in-place data conversion. Existing Ollama models, OpenWebUI history, Grafana databases, Agent Zero settings and other legacy data are not imported automatically. Legacy containers, images, files and volumes are retained, so Ollama and OpenWebUI may remain on disk as stopped containers.

If installation fails after cutover begins, the installer attempts to stop the new services and restart the identified legacy containers that were previously running. This is best-effort recovery, not a transactional rollback. Docker package changes, downloaded images and generated v11 files remain. Always check the actual state of both stacks after a failure.

Previously applied v10 SSH, DNS, firewall, swap, PKI, sysctl and Docker daemon changes are **not reverted** by v11. Review them separately.

## Operations and troubleshooting

### Verify service health

```bash
sudo bash ai-prod-setup-v11.0.sh --check
```

Checks include the five container states, exact loopback port bindings, Lemonade health and model APIs, rejection of unauthenticated and insufficiently privileged requests, Grafana database health, Agent Zero login protection, Prometheus readiness and active scrape targets.

### Inspect containers and logs

Use the explicit Compose project and file to avoid operating on an unrelated stack:

```bash
sudo docker --host unix:///var/run/docker.sock compose \
  -p homelab-ai-v11 --project-directory /opt/ai-stack-v11 \
  -f /opt/ai-stack-v11/compose.yaml ps
```

```bash
sudo docker --host unix:///var/run/docker.sock compose \
  -p homelab-ai-v11 --project-directory /opt/ai-stack-v11 \
  -f /opt/ai-stack-v11/compose.yaml logs --tail=100
```

```bash
sudo tail -n 100 /var/log/ai-prod-setup-v11.log
```

Service logs may contain sensitive information; review and redact them before sharing.

| Symptom | Action |
| --- | --- |
| Unsupported OS or architecture | Use an amd64 Ubuntu 22.04/24.04 LTS host. |
| Docker version too old | Upgrade Docker manually to at least 28.0.0. |
| TCP port already occupied | Inspect listeners with `sudo ss -ltnp`; do not terminate unknown processes blindly. |
| Image pull fails | Check registry access, DNS, disk space and image availability. |
| Readiness or authentication check fails | Inspect service logs and verify the installed image versions and API compatibility. |
| Existing incomplete deployment is running | Inspect and stop its containers manually before retrying. Preserve its volumes and use the same ROCm selection. |
| AMD devices unavailable | Verify host drivers, `/dev/kfd`, `/dev/dri` and hardware compatibility. |
| Agent Zero cannot infer | Verify model IDs, provider, API base URL, regular API key and environment overrides. |
| Prometheus target is down | Inspect the Prometheus `/targets` page and Node Exporter logs. |

### Stop or start the stack

Stop without deleting containers or data volumes:

```bash
sudo docker --host unix:///var/run/docker.sock compose \
  -p homelab-ai-v11 --project-directory /opt/ai-stack-v11 \
  -f /opt/ai-stack-v11/compose.yaml stop
```

Start the existing containers again:

```bash
sudo docker --host unix:///var/run/docker.sock compose \
  -p homelab-ai-v11 --project-directory /opt/ai-stack-v11 \
  -f /opt/ai-stack-v11/compose.yaml start
sudo bash ai-prod-setup-v11.0.sh --check
```

Do not use `docker compose down -v`, `docker volume prune` or other volume-removal commands unless you intend to delete data and have verified backups.

### Updates

The initial installation resolves each upstream `latest` tag to a repository-specific SHA-256 digest and records the result in `images.lock`. A successful rerun verifies the completed deployment rather than pulling updated images or replacing its configuration.

Digest locking improves repeatability after installation but is not equivalent to a curated set of release versions, signed-image verification or vulnerability scanning. Different fresh installations can resolve different versions. There is no automated update or data-migration mechanism; review upstream changes, test new versions, back up data and plan recovery before changing the lock and Compose configuration.

## Security and limitations

The installer is designed to minimize host-wide changes and accidental public exposure. It does not make the entire system secure by itself.

- Published application ports use IPv4 loopback; Docker Engine 28.0.0 or newer is required. Remote access is intended through SSH. Processes and users on the host may still be able to reach loopback services.
- Lemonade regular/admin key separation, Grafana authentication and Agent Zero login protection are checked during deployment. Docker environment variables remain accessible to sufficiently privileged Docker users.
- Containers use `no-new-privileges`; the installer does not grant Docker group membership automatically.
- Node Exporter uses the host PID namespace and a read-only host filesystem mount. This is a deliberate monitoring trust boundary. Several network collectors are disabled because it does not use host networking.
- Docker bridge networks separate AI and monitoring services but do not prevent outbound traffic. Agent Zero, model downloads and other components may access external resources. Local inference does not imply an air-gapped or fully private deployment.
- Prometheus is loopback-only and has no separate application-level authentication configured. Do not expose it directly to the network.
- The installer does not overwrite SSH, DNS, UFW, swap, kernel, PKI or Docker daemon settings, or disable unattended updates. When `--install-docker` is used, apt packages/repository configuration and Docker service state are changed. Docker itself may manage host networking and firewall rules.
- No public HTTPS reverse proxy, automatic certificate renewal, centralized secrets manager or automated backup system is included.
- The monitoring stack scrapes Prometheus and Node Exporter only. Lemonade-specific time-series metrics, alerting rules and ready-made Grafana dashboards are not included.
- AMD ROCm is the only explicit accelerator configuration in this installer. NVIDIA, Intel and NPU integration are not implemented or validated here.

Restrict SSH and Docker access, maintain host security updates, review image provenance and scan images for vulnerabilities before deploying to a sensitive environment.

## Validation

The supplied offline test suite passed all 12 tests in the recorded validation run. It exercises Bash syntax, arguments, YAML generation, network separation, port bindings, secret permissions, persistent storage, monitoring configuration, existing-directory protection, an OS-version regression, mocked health responses and mocked rollback.

Run the tests from the repository root with Python 3 and PyYAML installed:

```bash
sudo apt-get install -y python3-yaml
python3 test_ai_prod_setup_v11.py
```

The test suite does not require root, Docker or internet access. Installing the test dependency is a separate step.

| Verification | Status |
| --- | --- |
| Bash syntax | Passed |
| Offline regression tests | 12/12 passed |
| Live Docker deployment | Not tested |
| Actual CPU model inference | Not tested |
| AMD ROCm inference | Not tested |
| End-to-end Agent Zero inference | Not tested |
| Live v10 migration and recovery | Not tested |
| ShellCheck | Not performed |
| Container vulnerability scanning | Not performed |

Before production use, perform a complete clean-host deployment, model smoke test, Agent Zero inference and backup/restore test. Test migration and failure recovery separately if upgrading from v10.2.

## Repository files

| File | Purpose |
| --- | --- |
| `README.md` | Installation, configuration, operation and validation documentation |
| `ai-prod-setup-v11.0.sh` | Current installer |
| `ai-prod-setup-v10.2.sh` | Original legacy installer, if retained for reference |
| `test_ai_prod_setup_v11.py` | Offline regression test suite |
| `ai-prod-v11-test-results.txt` | Recorded offline test results |

Never commit generated deployment directories, credentials, downloaded models, Docker volume backups or unredacted logs to Git. Keep any existing repository license and upstream attribution intact.
