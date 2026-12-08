#!/usr/bin/env bash
# AI stack deployment v11.0 - based on ai-prod-setup-v10.2.sh
# Ubuntu Server 22.04/24.04, local Docker Engine >=28.0.0, amd64.
# Deploys Lemonade Server, Agent Zero, Prometheus, Grafana and Node Exporter.
# No SSH, DNS, UFW, swap, PKI, sysctl or daemon configuration changes.
set -Eeuo pipefail
umask 077
export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_CONFIG COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES BASH_ENV ENV PYTHONPATH PYTHONHOME PYTHONOPTIMIZE
readonly SCRIPT_VERSION=11.0.0 STACK=/opt/ai-stack-v11 LEGACY=/opt/ai-stack PROJECT=homelab-ai-v11
readonly FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
readonly -a SERVICES=(lemonade prometheus grafana node-exporter agent0)
readonly -a PORTS=(13305 9090 3001 4242)
readonly -a TAGS=(ghcr.io/lemonade-sdk/lemonade-server:latest prom/prometheus:latest grafana/grafana:latest prom/node-exporter:latest agent0ai/agent-zero:latest)
MODE=install; INSTALL_DOCKER=0; MIGRATE=0; AMD=0; RENDER_DIR=; MODEL=; STAGE=; DEPLOY_STARTED=0; SUCCESS=0
GPU_GIDS=(); IMAGES=(); OLD_RUNNING=(); NEW_PREEXISTING=0
LOG_FILE=
log() { local line; line=$(printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*"); printf '%s\n' "$line" >&2; if [[ -n $LOG_FILE ]]; then printf '%s\n' "$line" >> "$LOG_FILE" || printf 'WARNING: log write failed\n' >&2; fi; }
die() { log "ERROR: $*"; exit 1; }
usage() { cat <<'EOF'
Usage:
  sudo bash ai-prod-setup-v11.0.sh [--install-docker] [--migrate-v10] [--amd-rocm]
  sudo bash ai-prod-setup-v11.0.sh --check
  sudo bash ai-prod-setup-v11.0.sh --smoke-model MODEL_ID
  bash ai-prod-setup-v11.0.sh --render-only NEW_DIRECTORY
  bash ai-prod-setup-v11.0.sh --help

--install-docker  Permit installing Docker CE and prerequisites from official apt repos.
--migrate-v10     Stop running legacy /opt/ai-stack Compose containers, retain all
                  legacy containers, images, files and volumes; start a fresh v11 stack.
                  No automatic database/model migration; review a backup first.
--amd-rocm        Optional AMD device passthrough; requires /dev/kfd and /dev/dri.
--check           Read-only deployment checks; never restarts or updates services.
--smoke-model     Download a named registry model and run a local inference test.
                  Does not automatically configure Agent Zero models.
--render-only     Generate an EXAMPLE config (tags, not digests); no host changes,
                  no Docker, no network. Output directory must not exist.

Services bind IPv4 loopback only. Access remotely via an SSH tunnel.
Existing v11 deployment files and image digests are never silently overwritten.
EOF
}
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --install-docker) INSTALL_DOCKER=1 ;;
    --migrate-v10) MIGRATE=1 ;;
    --amd-rocm) AMD=1 ;;
    --check) [[ $MODE == install ]] || die 'Conflicting modes'; MODE=check ;;
    --smoke-model) [[ $MODE == install && $# -ge 2 ]] || die 'Expected model ID'; MODE=smoke; MODEL=$2; shift ;;
    --render-only) [[ $MODE == install && $# -ge 2 ]] || die 'Expected output directory'; MODE=render; RENDER_DIR=$2; shift ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done
if [[ $MODE != install ]] && ((INSTALL_DOCKER || MIGRATE || AMD)); then die 'Installation flags require installation mode'; fi

# Force use of the local rootful engine, never an inherited remote Docker context.
dock() { docker --host unix:///var/run/docker.sock "$@"; }
compose_at() { local dir=$1; shift; dock compose --project-name "$PROJECT" --project-directory "$dir" -f "$dir/compose.yaml" "$@"; }
compose() { compose_at "$STACK" "$@"; }
local_curl() { curl --disable --noproxy '*' --connect-timeout 4 --max-time 10 --silent --show-error "$@"; }
api() { local_curl --config "$STACK/secrets/lemonade.curl" "$@"; }
admin_api() { local_curl --config "$STACK/secrets/lemonade-admin.curl" "$@"; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

# Generate configuration only in a NEW, private directory. No user-controlled
# values are evaluated as shell code. Images must come from TAGS/digest resolver.
render() {
  local dir=$1 key admin grafana_password agent_password
  key=$(openssl rand -hex 32); admin=$(openssl rand -hex 32)
  grafana_password=$(openssl rand -hex 24); agent_password=$(openssl rand -hex 24)
  mkdir -m 700 -- "$dir/secrets" "$dir/grafana"
  printf 'LEMONADE_API_KEY=%s\nLEMONADE_ADMIN_API_KEY=%s\n' "$key" "$admin" > "$dir/secrets/lemonade.env"
  printf 'header = "Authorization: Bearer %s"\n' "$key" > "$dir/secrets/lemonade.curl"
  printf 'header = "Authorization: Bearer %s"\n' "$admin" > "$dir/secrets/lemonade-admin.curl"
  cat > "$dir/secrets/grafana.env" <<EOF
GF_SECURITY_ADMIN_USER=admin
GF_SECURITY_ADMIN_PASSWORD=$grafana_password
GF_AUTH_ANONYMOUS_ENABLED=false
GF_USERS_ALLOW_SIGN_UP=false
GF_SECURITY_COOKIE_SAMESITE=strict
GF_ANALYTICS_REPORTING_ENABLED=false
GF_ANALYTICS_CHECK_FOR_UPDATES=false
GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false
EOF
  cat > "$dir/secrets/agent0.env" <<EOF
AUTH_LOGIN=admin
AUTH_PASSWORD=$agent_password
OTHER_API_KEY=$key
A0_SET_chat_model_provider=other
A0_SET_chat_model_api_base=http://lemonade:13305/v1
A0_SET_chat_model_name=SELECT_LOCAL_MODEL
A0_SET_utility_model_provider=other
A0_SET_utility_model_api_base=http://lemonade:13305/v1
A0_SET_utility_model_name=SELECT_LOCAL_MODEL
A0_SET_embed_model_provider=other
A0_SET_embed_model_api_base=http://lemonade:13305/v1
A0_SET_embed_model_name=SELECT_LOCAL_EMBEDDING_MODEL
A0_SET_browser_model_provider=other
A0_SET_browser_model_api_base=http://lemonade:13305/v1
A0_SET_browser_model_name=SELECT_LOCAL_MODEL
EOF
  # Named volumes allow image-defined UID/GID ownership and preserve data on stop.
  cat > "$dir/compose.yaml" <<EOF
name: $PROJECT
x-common: &common
  restart: unless-stopped
  security_opt: ["no-new-privileges:true"]
  logging:
    driver: json-file
    options: {max-size: "10m", max-file: "3"}
services:
  lemonade:
    <<: *common
    image: ${IMAGES[0]}
    ports: ["127.0.0.1:13305:13305"]
    env_file: [./secrets/lemonade.env]
    networks: [ai]
    volumes:
      - lemonade-cache:/opt/lemonade/.cache/huggingface
      - lemonade-llama:/opt/lemonade/llama
      - lemonade-data:/opt/lemonade/.cache/lemonade
      - lemonade-config:/opt/lemonade/.config/lemonade
EOF
  if ((AMD)); then
    cat >> "$dir/compose.yaml" <<EOF
    devices: ["/dev/kfd:/dev/kfd", "/dev/dri:/dev/dri"]
    group_add:
EOF
    local gid
    for gid in "${GPU_GIDS[@]}"; do printf '      - "%s"\n' "$gid" >> "$dir/compose.yaml"; done
  fi
  cat >> "$dir/compose.yaml" <<EOF
  prometheus:
    <<: *common
    image: ${IMAGES[1]}
    ports: ["127.0.0.1:9090:9090"]
    networks: [monitor]
    volumes:
      - prometheus-data:/prometheus
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
    command:
      - --config.file=/etc/prometheus/prometheus.yml
      - --storage.tsdb.path=/prometheus
      - --storage.tsdb.retention.time=15d
      - --storage.tsdb.retention.size=5GB
  grafana:
    <<: *common
    image: ${IMAGES[2]}
    ports: ["127.0.0.1:3001:3000"]
    env_file: [./secrets/grafana.env]
    networks: [monitor]
    volumes:
      - grafana-data:/var/lib/grafana
      - ./grafana/datasource.yaml:/etc/grafana/provisioning/datasources/homelab.yaml:ro
  node-exporter:
    <<: *common
    image: ${IMAGES[3]}
    networks: [monitor]
    pid: host
    read_only: true
    cap_drop: [ALL]
    volumes:
      - /:/host:ro,rslave
    command:
      - --path.rootfs=/host
      - --path.procfs=/host/proc
      - --path.sysfs=/host/sys
      - --no-collector.netdev
      - --no-collector.netstat
      - --no-collector.sockstat
      - --no-collector.arp
  agent0:
    <<: *common
    image: ${IMAGES[4]}
    ports: ["127.0.0.1:4242:80"]
    env_file: [./secrets/agent0.env]
    networks: [ai]
    volumes:
      - agent0-data:/a0/usr
networks:
  ai: {driver: bridge}
  monitor: {driver: bridge}
volumes:
  lemonade-cache: {}
  lemonade-llama: {}
  lemonade-data: {}
  lemonade-config: {}
  prometheus-data: {}
  grafana-data: {}
  agent0-data: {}
EOF
  cat > "$dir/prometheus.yml" <<'EOF'
global:
  scrape_interval: 15s
  evaluation_interval: 15s
scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ['localhost:9090']
  - job_name: node-exporter
    static_configs:
      - targets: ['node-exporter:9100']
EOF
  cat > "$dir/grafana/datasource.yaml" <<'EOF'
apiVersion: 1
datasources:
  - name: Prometheus
    uid: homelab-prometheus
    type: prometheus
    access: proxy
    url: http://prometheus:9090
    isDefault: true
    editable: false
EOF
  # These non-secret bind-mounted files must be readable by unprivileged containers.
  # The enclosing host directory is mode 0700, and secrets remain mode 0600.
  chmod 644 "$dir/prometheus.yml" "$dir/grafana/datasource.yaml"
  printf '%s\n' "$SCRIPT_VERSION" > "$dir/installer-version"
  printf '%s\n' "${IMAGES[@]}" > "$dir/images.lock"
  printf '%s\n' "$AMD" > "$dir/amd-rocm"
}

if [[ $MODE == render ]]; then
  need openssl
  [[ ! -e $RENDER_DIR && ! -L $RENDER_DIR ]] || die 'Render directory already exists'
  mkdir -m 700 -- "$RENDER_DIR"
  IMAGES=("${TAGS[@]}")
  render "$RENDER_DIR"
  touch "$RENDER_DIR/EXAMPLE-NOT-DEPLOYED"
  log 'Example configuration rendered; tags are intentionally unresolved.'
  exit 0
fi

[[ $(id -u) == 0 ]] || die 'Run with sudo/root'
[[ -r /etc/os-release ]] || die 'Cannot identify OS'
# Local system metadata, not network-supplied content.
# shellcheck disable=SC1091
. /etc/os-release
[[ ${ID:-} == ubuntu && ( ${VERSION_ID:-} == 22.04 || ${VERSION_ID:-} == 24.04 ) ]] || die 'Supported OS: Ubuntu 22.04 or 24.04 LTS'
[[ $(dpkg --print-architecture) == amd64 ]] || die 'This installer is scoped to amd64; other architectures are unverified'
need flock
# Lock file resides in a root-owned runtime directory.
exec 9>/run/lock/homelab-ai-v11.lock
flock -n 9 || die 'Another v11 installer/check is running'
if [[ $MODE == install ]]; then
  logfile=/var/log/ai-prod-setup-v11.log
  [[ ! -L $logfile ]] || die 'Refusing a symlinked log file'
  if [[ ! -e $logfile ]]; then (set -o noclobber; : > "$logfile"); fi
  [[ -f $logfile && $(stat -c '%u:%a:%h' "$logfile") == 0:600:1 ]] || die 'Unsafe installer log file; require root:0600 and one hard link'
  LOG_FILE=$logfile
  log "Installer $SCRIPT_VERSION starting"
fi

# Do not install over a conflicting package or overwrite existing apt sources.
install_docker() {
  local pkg tmp fingerprint codename
  for pkg in docker.io docker-compose docker-compose-v2 podman-docker containerd runc; do
    if [[ $(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || true) == installed ]]; then
      die "Conflicting package $pkg; resolve manually before installing Docker CE"
    fi
  done
  [[ ! -e /etc/apt/sources.list.d/docker.list && ! -e /etc/apt/sources.list.d/docker.sources && ! -e /etc/apt/keyrings/docker.asc ]] || die 'Existing Docker apt configuration detected; review and install Docker manually'
  DEBIAN_FRONTEND=noninteractive apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl gnupg openssl python3 iproute2
  install -d -m 0755 /etc/apt/keyrings
  tmp=$(mktemp /etc/apt/keyrings/.docker.XXXXXX)
  if ! curl --disable --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 120 https://download.docker.com/linux/ubuntu/gpg -o "$tmp"; then rm -f -- "$tmp"; die 'Docker key download failed'; fi
  fingerprint=$(gpg --batch --show-keys --with-colons "$tmp" | awk -F: '$1=="pub"{p=1; next} p && $1=="fpr"{print $10;p=0}') || { rm -f -- "$tmp"; die 'Cannot inspect Docker key'; }
  if [[ $fingerprint != "$FINGERPRINT" ]]; then rm -f -- "$tmp"; die 'Docker signing key fingerprint mismatch'; fi
  install -m 0644 "$tmp" /etc/apt/keyrings/docker.asc
  rm -f -- "$tmp"
  codename=${VERSION_CODENAME:-}
  [[ $codename == jammy || $codename == noble ]] || die 'Unexpected Ubuntu codename'
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' "$codename" > /etc/apt/sources.list.d/docker.list
  chmod 644 /etc/apt/sources.list.d/docker.list
  DEBIAN_FRONTEND=noninteractive apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
}
if ! command -v docker >/dev/null 2>&1; then
  [[ $MODE == install && $INSTALL_DOCKER == 1 ]] || die 'Docker missing; rerun installation with --install-docker or install Docker manually'
  install_docker
fi
for tool in curl openssl python3 ss timeout; do need "$tool"; done
[[ -S /var/run/docker.sock ]] || die 'Local Docker socket is unavailable; start Docker manually'
SERVER_VERSION=$(dock version --format '{{.Server.Version}}')
dpkg --compare-versions "$SERVER_VERSION" ge 28.0.0 || die 'Docker Engine >=28.0.0 required for loopback port isolation; upgrade manually'
dock compose version >/dev/null || die 'Docker Compose plugin is required'

# Health tests use real HTTP endpoints, not image-specific curl/wget assumptions.
agent_login_ok() {
  local response
  response=$(local_curl --dump-header - --output /dev/null http://127.0.0.1:4242/) || return 1
  if grep -Eq '^HTTP/[^ ]+ (401|403)( |\r|$)' <<< "$response"; then return 0; fi
  grep -Eq '^HTTP/[^ ]+ (301|302|303|307|308)( |\r|$)' <<< "$response" && grep -Eiq '^location: .*\/login([?[:space:]]|$)' <<< "$response"
}
health_core() {
  local status service id running
  for service in "${SERVICES[@]}"; do
    id=$(compose ps -q "$service") || return 1
    [[ -n $id && $id != *$'\n'* ]] || return 1
    running=$(dock inspect --format '{{.State.Running}} {{.State.Restarting}}' "$id") || return 1
    [[ $running == 'true false' ]] || return 1
    dock inspect --format '{{json .HostConfig.PortBindings}}' "$id" | python3 -I -c '
import json,sys
bindings=json.load(sys.stdin) or {}; expected={"lemonade":("13305/tcp","13305"),"prometheus":("9090/tcp","9090"),"grafana":("3000/tcp","3001"),"agent0":("80/tcp","4242"),"node-exporter":None}[sys.argv[1]]
if expected is None: assert not bindings
else:
 assert set(bindings)=={expected[0]}
 assert bindings[expected[0]]==[{"HostIp":"127.0.0.1","HostPort":expected[1]}]
' "$service" || return 1
  done
  api --fail http://127.0.0.1:13305/v1/health 2>/dev/null | python3 -I -c 'import json,sys; assert json.load(sys.stdin)["status"] == "ok"' || return 1
  api --fail http://127.0.0.1:13305/v1/models 2>/dev/null | python3 -I -c 'import json,sys; assert isinstance(json.load(sys.stdin)["data"],list)' || return 1
  status=$(local_curl -o /dev/null -w '%{http_code}' http://127.0.0.1:13305/v1/models) || return 1
  [[ $status == 401 ]] || return 1
  status=$(api -o /dev/null -w '%{http_code}' http://127.0.0.1:13305/internal/config) || return 1
  [[ $status == 401 || $status == 403 ]] || return 1
  admin_api --fail -o /dev/null http://127.0.0.1:13305/internal/config || return 1
  local_curl --fail http://127.0.0.1:9090/-/ready >/dev/null || return 1
  local_curl --fail http://127.0.0.1:3001/api/health | python3 -I -c 'import json,sys; assert json.load(sys.stdin)["database"] == "ok"' || return 1
  agent_login_ok || return 1
  local_curl --fail 'http://127.0.0.1:9090/api/v1/targets?state=active' | python3 -I -c 'import json,sys; x=json.load(sys.stdin); t=x["data"]["activeTargets"]; assert x["status"]=="success" and {v["labels"]["job"] for v in t if v["health"]=="up"} >= {"prometheus","node-exporter"}' || return 1
}
wait_healthy() {
  local deadline=$((SECONDS+600))
  until health_core >/dev/null 2>&1; do
    ((SECONDS < deadline)) || { log 'Readiness/authentication/metrics checks timed out'; return 1; }
    sleep 5
  done
  log 'All five services running; Lemonade authentication, Grafana DB, Agent Zero login and Prometheus scrape targets verified.'
}
assert_config() {
  [[ -d $STACK && ! -L $STACK && -f $STACK/compose.yaml && -f $STACK/installer-version && -f $STACK/images.lock ]] || die 'No complete v11 deployment directory'
  [[ $(stat -c '%u:%a' "$STACK") == 0:700 ]] || die 'Stack directory must be root-owned mode 0700'
  [[ $(<"$STACK/installer-version") == "$SCRIPT_VERSION" ]] || die 'Unexpected installer version; review before reuse'
  local f
  for f in lemonade.env lemonade.curl lemonade-admin.curl grafana.env agent0.env; do
    [[ -f $STACK/secrets/$f && ! -L $STACK/secrets/$f && $(stat -c '%u:%a' "$STACK/secrets/$f") == 0:600 ]] || die "Unsafe/missing secret: $f"
  done
  # Validate resolved Compose, including that every image is locked and all ports
  # stay loopback-only. Never print expanded Compose secrets in logs.
  compose config --quiet
  compose config --format json | python3 -I -c '
import sys,json,re,pathlib
c=json.load(sys.stdin); s=c["services"]
expected={"lemonade":(13305,13305),"prometheus":(9090,9090),"grafana":(3001,3000),"agent0":(4242,80),"node-exporter":None}
assert set(s)==set(expected)
locked=pathlib.Path(sys.argv[1]).read_text().splitlines()
assert len(locked)==5 and all(re.fullmatch(r"[^@\s]+@sha256:[0-9a-f]{64}",i) for i in locked)
assert {v["image"] for v in s.values()}==set(locked)
for n,v in s.items():
 p=v.get("ports",[]); e=expected[n]
 assert not v.get("privileged",False) and v.get("network_mode")!="host"
 if e is None: assert not p
 else: assert len(p)==1 and p[0].get("host_ip")=="127.0.0.1" and int(p[0]["published"])==e[0] and int(p[0]["target"])==e[1] and p[0].get("protocol","tcp")=="tcp"
' "$STACK/images.lock" || die 'Resolved Compose configuration has unexpected services, images or published ports'
}
show_access() {
  cat <<EOF

Deployment: $STACK
Installer log: /var/log/ai-prod-setup-v11.log
Lemonade UI/API: http://127.0.0.1:13305/ (API /v1)
Grafana:         http://127.0.0.1:3001/
Prometheus:      http://127.0.0.1:9090/
Agent Zero:      http://127.0.0.1:4242/
Credentials:     sudo ls -l $STACK/secrets (read only the required secret file)

Remote access, run on your workstation:
  ssh -N -L 13305:127.0.0.1:13305 -L 3001:127.0.0.1:3001 -L 9090:127.0.0.1:9090 -L 4242:127.0.0.1:4242 USER@SERVER

In Agent Zero Settings select Other OpenAI compatible, base URL
  http://lemonade:13305/v1
and enter the regular Lemonade key (not the admin key). Choose downloaded chat,
utility, browser and embedding models as appropriate. Confirm actual model calls.
A model is not downloaded by default. Optional smoke test:
  sudo bash ai-prod-setup-v11.0.sh --smoke-model Qwen3-0.6B-GGUF
Monitoring covers real Prometheus and host CPU/memory/filesystem metrics;
no unverified Lemonade Prometheus endpoint is configured.
EOF
}
if [[ $MODE == check || $MODE == smoke ]]; then
  assert_config
  health_core || die 'Deployment failed health/security checks'
  if [[ $MODE == smoke ]]; then
    [[ $MODEL =~ ^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$ ]] || die 'Invalid registry model ID'
    log "Downloading model $MODEL; this may use substantial disk space and network traffic."
    payload=$(python3 -I -c 'import json,sys; print(json.dumps({"model_name":sys.argv[1],"stream":False}))' "$MODEL")
    api --max-time 7200 --fail -H 'Content-Type: application/json' --data "$payload" http://127.0.0.1:13305/v1/pull | python3 -I -c 'import json,sys; assert json.load(sys.stdin)["status"] == "success"' || die 'Model download failed'
    payload=$(python3 -I -c 'import json,sys; print(json.dumps({"model":sys.argv[1],"messages":[{"role":"user","content":"Reply with a short greeting."}],"max_tokens":128,"stream":False}))' "$MODEL")
    api --max-time 600 --fail -H 'Content-Type: application/json' --data "$payload" http://127.0.0.1:13305/v1/chat/completions | python3 -I -c 'import json,sys; r=json.load(sys.stdin); assert isinstance(r["choices"][0]["message"]["content"],str) and r["choices"][0]["message"]["content"].strip()' || die 'Local inference smoke test failed'
    log 'Model download and non-empty chat completion verified.'
  else log 'Read-only health checks passed.'; fi
  show_access
  exit 0
fi

# Never modify an already deployed installation through a rerun.
if [[ -f $STACK/deployment-complete ]]; then
  ((MIGRATE==0 && AMD==0)) || die 'Existing deployment; migration/backend flags cannot be reapplied automatically'
  assert_config
  health_core || die 'Existing deployment is unhealthy; inspect logs, then use --check. No changes made.'
  log 'Existing deployment healthy; nothing changed.'
  show_access; exit 0
fi

# Preflight checks apply before creating containers or stopping legacy services.
if [[ -e $LEGACY/docker-compose.yml || -e $LEGACY/compose.yaml ]]; then
  ((MIGRATE)) || die 'Legacy stack detected. Back up its data and explicitly use --migrate-v10 for a fresh v11 replacement.'
fi
[[ -d /opt && ! -L /opt ]] || die '/opt is not a normal directory'
DOCKER_ROOT=$(dock info --format '{{.DockerRootDir}}')
[[ -d $DOCKER_ROOT ]] || die 'Docker data root not accessible locally'
for path in /opt "$DOCKER_ROOT"; do
  available=$(df -Pk "$path" | awk 'NR==2{print $4}')
  [[ $available =~ ^[0-9]+$ ]] && ((available >= 30*1024*1024)) || die "Need at least 30 GiB free on $path (models may require more)"
done
ram_kib=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
((ram_kib >= 4*1024*1024)) || die 'Less than 4 GiB RAM; do not deploy this combined stack'
((ram_kib >= 8*1024*1024)) || log 'WARNING: Less than 8 GiB RAM; use a very small model or more memory.'
if ((AMD)); then
  [[ -c /dev/kfd && -d /dev/dri ]] || die 'AMD ROCm devices unavailable; install supported host drivers first'
  mapfile -t GPU_GIDS < <(find /dev/dri /dev/kfd -type c -exec stat -c '%g' {} + | sort -un)
  ((${#GPU_GIDS[@]})) || die 'No GPU device groups found'
fi

# Only stop containers from the original installer, identified by both project
# label and working directory. Unknown containers are never touched.
legacy_ids=$(dock ps -q --filter 'label=com.docker.compose.project=ai-stack' --filter 'label=com.docker.compose.project.working_dir=/opt/ai-stack')
if [[ -n $legacy_ids ]] && ((MIGRATE==0)); then die 'Running legacy stack detected; explicit --migrate-v10 required'; fi
if ((MIGRATE)); then
  if [[ -n $legacy_ids ]]; then
    mapfile -t OLD_RUNNING <<< "$legacy_ids"
    for id in "${OLD_RUNNING[@]}"; do
      service=$(dock inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id")
      case "$service" in ollama|openwebui|grafana|prometheus|node-exporter|agent0) ;; *) die "Unexpected legacy service: $service";; esac
    done
  fi
fi

# EXIT, not just ERR, covers explicit errors and interrupts. Do not remove
# volumes, images, packages or host config. Preserve stopped legacy containers.
cleanup() {
  local rc=$? id
  trap - EXIT INT TERM
  if ((rc != 0 && SUCCESS == 0)); then
    log "Deployment failed (exit $rc); generated configs/data retained."
    if ((DEPLOY_STARTED && NEW_PREEXISTING==0)); then
      compose stop --timeout 20 >/dev/null 2>&1 || log 'WARNING: Could not stop all new services; check manually.'
    fi
    if ((LEGACY_STOP_ATTEMPTED)); then
      for id in "${OLD_RUNNING[@]}"; do dock start "$id" >/dev/null 2>&1 || log "WARNING: Could not restart legacy container $id"; done
    fi
  fi
  if [[ -n $STAGE && -d $STAGE && $STAGE == /opt/.ai-stack-v11.* ]]; then rm -rf -- "$STAGE"; fi
  exit "$rc"
}
LEGACY_STOP_ATTEMPTED=0
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'log "Unexpected failure at line $LINENO"' ERR

if [[ -e $STACK || -L $STACK ]]; then
  assert_config
  [[ $(<"$STACK/amd-rocm") == "$AMD" ]] || die 'Resume using the same --amd-rocm selection'
else
  log 'Resolving stable image tags to immutable registry digests.'
  for tag in "${TAGS[@]}"; do
    pulled=0
    for attempt in 1 2 3; do
      if timeout 1800 docker --host unix:///var/run/docker.sock pull "$tag"; then pulled=1; break; fi
      log "Image pull failed ($attempt/3): $tag"; sleep 5
    done
    ((pulled)) || die "Unable to pull $tag"
    # Select the digest belonging to the requested image repository.
    repo=${tag%:*}; digests=$(dock image inspect --format '{{json .RepoDigests}}' "$tag")
    digest=$(python3 -I -c 'import json,re,sys; repo=sys.argv[1]; d=json.loads(sys.argv[2]); normalized=lambda s:s.removeprefix("docker.io/").removeprefix("index.docker.io/"); matches=[x for x in d if normalized(x.split("@")[0])==normalized(repo) and re.fullmatch(r"sha256:[0-9a-f]{64}",x.split("@")[-1])]; assert matches; print(matches[0])' "$repo" "$digests") || die "No matching registry digest for $tag"
    IMAGES+=("$digest")
  done
  STAGE=$(mktemp -d /opt/.ai-stack-v11.XXXXXXXX)
  render "$STAGE"
  compose_at "$STAGE" config --quiet
  mv -T -- "$STAGE" "$STACK"
  STAGE=
  assert_config
fi

# Validate Prometheus configuration using the actual pinned image before cutover.
compose run --rm --no-deps --entrypoint /bin/promtool prometheus check config /etc/prometheus/prometheus.yml
existing=$(compose ps -q)
if [[ -n $existing ]]; then
  NEW_PREEXISTING=1
  die 'An incomplete v11 deployment still has running containers. Review and stop it manually before resuming; no legacy services touched.'
fi
if ((${#OLD_RUNNING[@]})); then
  log "Stopping ${#OLD_RUNNING[@]} legacy containers; all legacy data retained."
  LEGACY_STOP_ATTEMPTED=1
  dock stop --time 30 "${OLD_RUNNING[@]}" >/dev/null
fi
for port in "${PORTS[@]}"; do
  listeners=$(ss -H -ltn "sport = :$port") || die "Cannot inspect TCP port $port"
  [[ -z $listeners ]] || die "TCP port $port already occupied"
done
DEPLOY_STARTED=1
compose up -d --no-build --pull never
wait_healthy || die 'One or more runtime checks failed; inspect Compose logs locally'
if ((AMD)); then
  admin_api --fail -H 'Content-Type: application/json' --data '{"llamacpp":{"backend":"rocm"}}' http://127.0.0.1:13305/internal/set >/dev/null
  log 'ROCm backend selected; actual GPU inference still requires a model smoke test.'
fi
# Complete marker is written only after all essential runtime checks succeed.
touch "$STACK/deployment-complete"
SUCCESS=1
log 'Service deployment complete. Model and Agent Zero end-to-end inference are not yet verified.'
show_access
