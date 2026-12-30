#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
deploy_dir="$project_root/deploy/gcp-proxy"
fleet_example="$deploy_dir/fleet.example.conf"
fleet_conf="$deploy_dir/fleet.conf"
runtime_dir="$deploy_dir/runtime"
fleet_runtime="$runtime_dir/fleet"
nodes_dir="$fleet_runtime/nodes"
extra_nodes_dir="$fleet_runtime/extra-nodes"
merged_clash_file="$fleet_runtime/clash-verge.yaml"
merged_uris_file="$fleet_runtime/vless-uris.txt"
merged_all_uris_file="$fleet_runtime/share-uris.txt"

REPO_URL="${CVPN_REPO_URL:-https://github.com/yuweiran/cvpn.git}"
TCP_FIREWALL_RULE_NAME="${CVPN_FIREWALL_RULE:-allow-cvpn-reality-443}"
UDP_FIREWALL_RULE_NAME="${CVPN_HY2_FIREWALL_RULE:-allow-cvpn-hy2-443}"
NETWORK_TAG="${CVPN_NETWORK_TAG:-cvpn-proxy}"

action="${1:-status}"
shift || true

usage() {
  cat >&2 <<'EOF'
Usage: bash scripts/gcp-fleet.sh <action> [options]

Run from Google Cloud Shell (or any host with gcloud CLI authenticated).

Actions:
  init [--force]             Create deploy/gcp-proxy/fleet.conf from fleet.example.conf (--force overwrites)
  provision [vm-name]        Ensure TCP/UDP 443 firewall rules exist and create missing VMs + static IPs
  deploy [vm-name]           Install Docker, enable BBR + ip_forward + QUIC buffers + Swap, deploy dual protocols
  build-sub [--from-cache] [--copy-home]
                             Fetch all nodes and merge into one multi-node dual-protocol clash-verge.yaml
  status                     Show status of all fleet VMs and check for idle external IPs
  teardown <vm-name> [--zone <zone>] --yes
                             Delete a VM and automatically release its static external IP
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

require_gcloud() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud CLI is required. Run this script in Google Cloud Shell or install Google Cloud CLI."
  local proj
  proj="$(gcloud config get-value project 2>/dev/null || true)"
  [[ -n "$proj" && "$proj" != "(unset)" ]] || die "No active GCP project configured. Run: gcloud config set project <PROJECT_ID>"
}

ensure_fleet_dirs() {
  (
    umask 077
    mkdir -p "$runtime_dir" "$fleet_runtime" "$nodes_dir" "$extra_nodes_dir"
  )
}

# Arrays populated by load_fleet()
FLEET_VMS=()
FLEET_ZONES=()
FLEET_NODE_NAMES=()
FLEET_SNIS=()
FLEET_MACHINES=()
FLEET_TIERS=()
FLEET_GROUPS=()

load_fleet() {
  [[ -f "$fleet_conf" ]] || die "Missing deploy/gcp-proxy/fleet.conf. Run: bash scripts/gcp-fleet.sh init"

  FLEET_VMS=()
  FLEET_ZONES=()
  FLEET_NODE_NAMES=()
  FLEET_SNIS=()
  FLEET_MACHINES=()
  FLEET_TIERS=()
  FLEET_GROUPS=()

  local line vm zone node_name sni machine tier group extra
  local seen_vms="|" seen_names="|"
  local lineno=0

  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue

    IFS='|' read -r vm zone node_name sni machine tier group extra <<< "$line"
    [[ -z "${extra:-}" ]] || die "fleet.conf line $lineno has too many columns (expected 7)."
    [[ -n "${vm:-}" && -n "${zone:-}" && -n "${node_name:-}" && -n "${sni:-}" && -n "${machine:-}" && -n "${tier:-}" && -n "${group:-}" ]] || \
      die "fleet.conf line $lineno is incomplete (expected 7 pipe-separated columns)."

    [[ "$vm" =~ ^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "fleet.conf line $lineno invalid VM_NAME: $vm"
    [[ "$zone" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "fleet.conf line $lineno invalid ZONE: $zone"
    if [[ "$node_name" == *\"* || "$node_name" == *\'* || "$node_name" == *\\* ]]; then
      die "fleet.conf line $lineno NODE_NAME must not contain quotes or backslashes: $node_name"
    fi
    [[ "$sni" =~ ^[A-Za-z0-9.-]+$ && "$sni" == *.* ]] || die "fleet.conf line $lineno invalid REALITY_SNI: $sni"
    [[ "$machine" =~ ^[a-z0-9-]+$ ]] || die "fleet.conf line $lineno invalid MACHINE_TYPE: $machine"
    case "$tier" in
      STANDARD|PREMIUM) ;;
      *) die "fleet.conf line $lineno NETWORK_TIER must be STANDARD or PREMIUM, got: $tier" ;;
    esac
    case "$group" in
      US|JP|OTHER) ;;
      *) die "fleet.conf line $lineno REGION_GROUP must be US, JP, or OTHER, got: $group" ;;
    esac

    if [[ "$seen_vms" == *"|${vm}|"* ]]; then
      die "Duplicate VM_NAME in fleet.conf: $vm"
    fi
    if [[ "$seen_names" == *"|${node_name}|"* ]]; then
      die "Duplicate NODE_NAME in fleet.conf: $node_name"
    fi
    seen_vms+="${vm}|"
    seen_names+="${node_name}|"

    FLEET_VMS+=("$vm")
    FLEET_ZONES+=("$zone")
    FLEET_NODE_NAMES+=("$node_name")
    FLEET_SNIS+=("$sni")
    FLEET_MACHINES+=("$machine")
    FLEET_TIERS+=("$tier")
    FLEET_GROUPS+=("$group")
  done < "$fleet_conf"

  (( ${#FLEET_VMS[@]} > 0 )) || die "No active node entries found in deploy/gcp-proxy/fleet.conf."
}

url_encode() {
  local raw="$1"
  local i char hex out=""
  local LC_ALL=C
  for (( i = 0; i < ${#raw}; i++ )); do
    char="${raw:i:1}"
    case "$char" in
      [a-zA-Z0-9.~_-]) out+="$char" ;;
      *)
        printf -v hex '%%%02X' "'$char"
        out+="$hex"
        ;;
    esac
  done
  printf '%s' "$out"
}

strip_quotes() {
  local val="$1"
  if [[ "$val" =~ ^\'(.*)\'$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ "$val" =~ ^\"(.*)\"$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$val"
  fi
}

load_node_env_file() {
  local file="$1"
  NODE_NAME=""
  SERVER_HOST=""
  PROXY_PORT=""
  UUID=""
  REALITY_SNI=""
  REALITY_PUBLIC_KEY=""
  REALITY_SHORT_ID=""
  HY2_ENABLED="false"
  HY2_PORT="443"
  HY2_SNI=""
  HY2_PASSWORD=""
  HY2_UP_MBPS="50"
  HY2_DOWN_MBPS="200"
  REGION_GROUP="OTHER"

  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" =~ ^[[:space:]]*([A-Z0-9_]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="$(strip_quotes "${BASH_REMATCH[2]}")"
      case "$key" in
        NODE_NAME|SERVER_HOST|PROXY_PORT|UUID|REALITY_SNI|REALITY_PUBLIC_KEY|REALITY_SHORT_ID|\
        HY2_ENABLED|HY2_PORT|HY2_SNI|HY2_PASSWORD|HY2_UP_MBPS|HY2_DOWN_MBPS|REGION_GROUP)
          printf -v "$key" '%s' "$val"
          ;;
      esac
    fi
  done < "$file"
  HY2_SNI="${HY2_SNI:-$REALITY_SNI}"
}

validate_node_fields() {
  local source_label="$1"
  [[ -n "$NODE_NAME" ]] || die "$source_label: missing NODE_NAME"
  [[ "$SERVER_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "$source_label: invalid SERVER_HOST ($SERVER_HOST)"
  [[ "$PROXY_PORT" =~ ^[0-9]+$ ]] && (( PROXY_PORT >= 1 && PROXY_PORT <= 65535 )) || die "$source_label: invalid PROXY_PORT ($PROXY_PORT)"
  [[ "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || die "$source_label: invalid UUID"
  [[ "$REALITY_SNI" =~ ^[A-Za-z0-9.-]+$ && "$REALITY_SNI" == *.* ]] || die "$source_label: invalid REALITY_SNI ($REALITY_SNI)"
  [[ "$REALITY_PUBLIC_KEY" =~ ^[A-Za-z0-9_-]{32,64}$ ]] || die "$source_label: invalid REALITY_PUBLIC_KEY"
  [[ "$REALITY_SHORT_ID" =~ ^[0-9a-fA-F]{2,16}$ ]] || die "$source_label: invalid REALITY_SHORT_ID"
  if [[ "$HY2_ENABLED" == "true" ]]; then
    [[ "$HY2_PORT" =~ ^[0-9]+$ ]] && (( HY2_PORT >= 1 && HY2_PORT <= 65535 )) || die "$source_label: invalid HY2_PORT ($HY2_PORT)"
    [[ "$HY2_SNI" =~ ^[A-Za-z0-9.-]+$ && "$HY2_SNI" == *.* ]] || die "$source_label: invalid HY2_SNI ($HY2_SNI)"
    [[ "$HY2_PASSWORD" =~ ^[A-Za-z0-9_-]{16,128}$ ]] || die "$source_label: invalid HY2_PASSWORD"
    [[ "$HY2_UP_MBPS" =~ ^[0-9]+$ ]] && (( HY2_UP_MBPS >= 1 && HY2_UP_MBPS <= 10000 )) || die "$source_label: invalid HY2_UP_MBPS"
    [[ "$HY2_DOWN_MBPS" =~ ^[0-9]+$ ]] && (( HY2_DOWN_MBPS >= 1 && HY2_DOWN_MBPS <= 10000 )) || die "$source_label: invalid HY2_DOWN_MBPS"
  fi
}

do_init() {
  local force="false"
  if [[ "${1:-}" == "--force" ]]; then
    force="true"
  elif [[ -n "${1:-}" ]]; then
    die "Unknown option for init: $1"
  fi

  ensure_fleet_dirs
  if [[ -e "$fleet_conf" && "$force" != "true" ]]; then
    printf '%s\n' 'deploy/gcp-proxy/fleet.conf already exists; left unchanged (pass --force to overwrite with default 4 US nodes).'
  else
    cp -- "$fleet_example" "$fleet_conf"
    printf '%s\n' 'Wrote deploy/gcp-proxy/fleet.conf (4 US nodes: LA, Oregon, Las Vegas, US-East).'
    printf '%s\n' 'Next: bash scripts/gcp-fleet.sh provision'
  fi
}

ensure_firewall() {
  if gcloud compute firewall-rules describe "$TCP_FIREWALL_RULE_NAME" >/dev/null 2>&1; then
    printf '[OK] Firewall rule %s (tcp:443) already exists.\n' "$TCP_FIREWALL_RULE_NAME"
  else
    printf '[INFO] Creating firewall rule %s (tcp:443 -> tag %s)...\n' "$TCP_FIREWALL_RULE_NAME" "$NETWORK_TAG"
    gcloud compute firewall-rules create "$TCP_FIREWALL_RULE_NAME" \
      --direction=INGRESS \
      --priority=1000 \
      --network=default \
      --action=ALLOW \
      --rules=tcp:443 \
      --source-ranges=0.0.0.0/0 \
      --target-tags="$NETWORK_TAG"
  fi

  if gcloud compute firewall-rules describe "$UDP_FIREWALL_RULE_NAME" >/dev/null 2>&1; then
    printf '[OK] Firewall rule %s (udp:443) already exists.\n' "$UDP_FIREWALL_RULE_NAME"
  else
    printf '[INFO] Creating firewall rule %s (udp:443 -> tag %s)...\n' "$UDP_FIREWALL_RULE_NAME" "$NETWORK_TAG"
    gcloud compute firewall-rules create "$UDP_FIREWALL_RULE_NAME" \
      --direction=INGRESS \
      --priority=1000 \
      --network=default \
      --action=ALLOW \
      --rules=udp:443 \
      --source-ranges=0.0.0.0/0 \
      --target-tags="$NETWORK_TAG"
  fi
}

do_provision() {
  local target_vm="${1:-}"
  require_gcloud
  load_fleet
  ensure_firewall

  local matched=0
  local i vm zone region node_name machine tier status tags addr_name ext_ip created_addr

  for (( i = 0; i < ${#FLEET_VMS[@]}; i++ )); do
    vm="${FLEET_VMS[$i]}"
    [[ -z "$target_vm" || "$target_vm" == "$vm" ]] || continue
    matched=1

    zone="${FLEET_ZONES[$i]}"
    region="${zone%-*}"
    node_name="${FLEET_NODE_NAMES[$i]}"
    machine="${FLEET_MACHINES[$i]}"
    tier="${FLEET_TIERS[$i]}"

    printf '\n=== Provision: %s (%s / %s) ===\n' "$vm" "$zone" "$node_name"
    status="$(gcloud compute instances describe "$vm" --zone="$zone" --format='value(status)' 2>/dev/null || true)"

    if [[ -n "$status" ]]; then
      ext_ip="$(gcloud compute instances describe "$vm" --zone="$zone" --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
      tags="$(gcloud compute instances describe "$vm" --zone="$zone" --format='value(tags.items)' 2>/dev/null || true)"
      printf '[SKIP] VM %s already exists (status=%s, ip=%s).\n' "$vm" "$status" "${ext_ip:-none}"

      if [[ ",${tags}," != *",${NETWORK_TAG},"* && ";${tags};" != *";${NETWORK_TAG};"* ]]; then
        printf '[INFO] Adding missing network tag %s to %s...\n' "$NETWORK_TAG" "$vm"
        gcloud compute instances add-tags "$vm" --zone="$zone" --tags="$NETWORK_TAG"
      fi
      if [[ "$status" == "TERMINATED" || "$status" == "STOPPED" ]]; then
        printf '[INFO] Starting stopped VM %s...\n' "$vm"
        gcloud compute instances start "$vm" --zone="$zone"
      fi
      continue
    fi

    addr_name="${vm}-ip"
    created_addr="false"
    if gcloud compute addresses describe "$addr_name" --region="$region" >/dev/null 2>&1; then
      printf '[INFO] Reusing existing static IP %s in %s.\n' "$addr_name" "$region"
    else
      printf '[INFO] Reserving %s static IP %s in %s...\n' "$tier" "$addr_name" "$region"
      gcloud compute addresses create "$addr_name" \
        --region="$region" \
        --network-tier="$tier"
      created_addr="true"
    fi

    ext_ip="$(gcloud compute addresses describe "$addr_name" --region="$region" --format='value(address)')"
    printf '[INFO] Creating VM %s (%s, 30GB pd-standard, %s, IP=%s)...\n' "$vm" "$machine" "$tier" "$ext_ip"

    if ! gcloud compute instances create "$vm" \
      --zone="$zone" \
      --machine-type="$machine" \
      --image-family=ubuntu-2404-lts-amd64 \
      --image-project=ubuntu-os-cloud \
      --boot-disk-type=pd-standard \
      --boot-disk-size=30GB \
      --network-interface="network-tier=${tier},subnet=default,address=${ext_ip}" \
      --tags="$NETWORK_TAG"; then
      if [[ "$created_addr" == "true" ]]; then
        local addr_status
        addr_status="$(gcloud compute addresses describe "$addr_name" --region="$region" --format='value(status)' 2>/dev/null || true)"
        if [[ "$addr_status" == "RESERVED" ]]; then
          printf '[CLEANUP] Releasing unused static IP %s to avoid idle billing...\n' "$addr_name" >&2
          gcloud compute addresses delete "$addr_name" --region="$region" --quiet || true
        fi
      fi
      die "Failed to create $vm in $zone. If this zone is out of e2-micro stock, change ZONE in deploy/gcp-proxy/fleet.conf (e.g. -b/-c) and re-run provision."
    fi

    printf '[OK] Created %s with IP %s.\n' "$vm" "$ext_ip"
  done

  (( matched == 1 )) || die "VM '$target_vm' not found in deploy/gcp-proxy/fleet.conf."
  printf '\nProvision finished. Next: bash scripts/gcp-fleet.sh deploy\n'
}

wait_for_ssh() {
  local vm="$1"
  local zone="$2"
  local attempt
  for (( attempt = 1; attempt <= 12; attempt++ )); do
    if gcloud compute ssh "$vm" --zone="$zone" --quiet \
      --ssh-flag="-o StrictHostKeyChecking=accept-new" \
      --ssh-flag="-o ConnectTimeout=10" \
      --command "true" </dev/null >/dev/null 2>&1; then
      return 0
    fi
    printf '[WAIT] Waiting for SSH on %s (%s), attempt %d/12...\n' "$vm" "$zone" "$attempt"
    sleep 10
  done
  die "SSH did not become ready on $vm ($zone) in time."
}

do_deploy() {
  local target_vm="${1:-}"
  require_gcloud
  load_fleet
  ensure_firewall

  local matched=0
  local i vm zone node_name sni ext_ip node_name_b64 probe_status

  for (( i = 0; i < ${#FLEET_VMS[@]}; i++ )); do
    vm="${FLEET_VMS[$i]}"
    [[ -z "$target_vm" || "$target_vm" == "$vm" ]] || continue
    matched=1

    zone="${FLEET_ZONES[$i]}"
    node_name="${FLEET_NODE_NAMES[$i]}"
    sni="${FLEET_SNIS[$i]}"

    printf '\n=== Deploy: %s (%s / %s) ===\n' "$vm" "$zone" "$node_name"
    ext_ip="$(gcloud compute instances describe "$vm" --zone="$zone" --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
    [[ -n "$ext_ip" ]] || die "VM $vm ($zone) has no external IP or does not exist. Run: bash scripts/gcp-fleet.sh provision"

    wait_for_ssh "$vm" "$zone"

    node_name_b64="$(printf '%s' "$node_name" | base64 | tr -d '\r\n')"

    gcloud compute ssh "$vm" --zone="$zone" --quiet \
      --ssh-flag="-o StrictHostKeyChecking=accept-new" \
      --ssh-flag="-o ConnectTimeout=15" \
      --command "REPO_URL='${REPO_URL}' SERVER_HOST='${ext_ip}' REALITY_SNI='${sni}' NODE_NAME_B64='${node_name_b64}' bash -s" <<'REMOTE_EOF'
set -euo pipefail

NODE_NAME="$(printf '%s' "$NODE_NAME_B64" | base64 -d)"

if ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  sudo apt-get update -qq
  sudo apt-get install -y -qq ca-certificates curl git openssl
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "[REMOTE] Installing Docker Engine..."
  curl -fsSL https://get.docker.com | sudo sh
  sudo usermod -aG docker "$USER" || true
fi

sudo tee /etc/sysctl.d/99-cvpn-bbr.conf >/dev/null <<'SYSCTL_EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.ip_forward = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
SYSCTL_EOF
sudo sysctl --system >/dev/null

if [[ ! -f /swapfile ]]; then
  echo "[REMOTE] Creating 1G swapfile..."
  sudo fallocate -l 1G /swapfile
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile >/dev/null
  sudo swapon /swapfile
  if ! grep -q '^/swapfile ' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
  fi
fi

if [[ ! -d "$HOME/cvpn/.git" ]]; then
  git clone "$REPO_URL" "$HOME/cvpn"
else
  git -C "$HOME/cvpn" pull --ff-only
fi

cd "$HOME/cvpn"
bash scripts/gcp-proxy.sh init

set_env_kv() {
  local file="$1"
  local key="$2"
  local val="$3"
  local tmp
  tmp="$(mktemp)"
  awk -v k="$key" -v v="$val" '
    BEGIN { found = 0 }
    index($0, k "=") == 1 { print k "=" v; found = 1; next }
    { print }
    END { if (!found) print k "=" v }
  ' "$file" > "$tmp"
  (umask 077; cp -- "$tmp" "$file")
  rm -f -- "$tmp"
}

set_env_kv "deploy/gcp-proxy/.env" "SERVER_HOST" "$SERVER_HOST"
set_env_kv "deploy/gcp-proxy/.env" "NODE_NAME" "$NODE_NAME"
set_env_kv "deploy/gcp-proxy/.env" "REALITY_SNI" "$REALITY_SNI"
set_env_kv "deploy/gcp-proxy/.env" "HY2_ENABLED" "true"
set_env_kv "deploy/gcp-proxy/.env" "HY2_SNI" "$REALITY_SNI"

dcmd=()
if ! docker info >/dev/null 2>&1; then
  dcmd=(sudo)
fi

"${dcmd[@]}" bash scripts/gcp-proxy.sh pull
"${dcmd[@]}" bash scripts/gcp-proxy.sh gen-keys
"${dcmd[@]}" bash scripts/gcp-proxy.sh up

if (( ${#dcmd[@]} > 0 )); then
  sudo chown -R "$(id -un):$(id -gn)" deploy/gcp-proxy/runtime
fi

"${dcmd[@]}" bash scripts/gcp-proxy.sh status
echo "[REMOTE] Listening 443 sockets (TCP + UDP):"
sudo ss -tulnp | grep ':443 ' || true
REMOTE_EOF

    probe_status="$(curl -sI -k --max-time 8 --resolve "${sni}:443:${ext_ip}" "https://${sni}" | head -n 1 | tr -d '\r' || true)"
    if [[ -n "$probe_status" ]]; then
      printf '[OK] External TCP 443 REALITY probe (%s -> %s): %s\n' "$ext_ip" "$sni" "$probe_status"
    else
      printf '[WARN] External TCP 443 probe to %s timed out; check VM firewall/container logs.\n' "$ext_ip" >&2
    fi
  done

  (( matched == 1 )) || die "VM '$target_vm' not found in deploy/gcp-proxy/fleet.conf."
  printf '\nDeploy finished. Next: bash scripts/gcp-fleet.sh build-sub\n'
}

render_merged_sub() {
  local copy_home="${1:-false}"
  ensure_fleet_dirs

  local all_files=()
  local i vm file

  for (( i = 0; i < ${#FLEET_VMS[@]}; i++ )); do
    vm="${FLEET_VMS[$i]}"
    file="$nodes_dir/${vm}.env"
    [[ -f "$file" ]] || die "Missing cached node file $file. Run: bash scripts/gcp-fleet.sh build-sub"
    all_files+=("$file")
  done

  shopt -s nullglob
  for file in "$extra_nodes_dir"/*.env; do
    all_files+=("$file")
  done
  shopt -u nullglob

  (( ${#all_files[@]} > 0 )) || die "No node files available to merge."

  local all_names=()
  local reality_names=()
  local hy2_names=()
  local us_names=()
  local proxies_block=""
  local vless_uris_block=""
  local all_uris_block=""
  local seen_names="|"
  local uri_host reality_display hy2_display encoded_name encoded_hy2_name vless_line hy2_line

  for file in "${all_files[@]}"; do
    load_node_env_file "$file"
    validate_node_fields "$file"

    if [[ "$SERVER_HOST" == *:* ]]; then
      uri_host="[$SERVER_HOST]"
    else
      uri_host="$SERVER_HOST"
    fi

    if [[ "$HY2_ENABLED" == "true" ]]; then
      reality_display="${NODE_NAME}-REALITY"
      hy2_display="${NODE_NAME}-Hy2"
    else
      reality_display="$NODE_NAME"
      hy2_display=""
    fi

    if [[ "$seen_names" == *"|${reality_display}|"* ]]; then
      die "Duplicate proxy name across merged nodes: $reality_display"
    fi
    seen_names+="${reality_display}|"

    all_names+=("$reality_display")
    reality_names+=("$reality_display")
    if [[ "$REGION_GROUP" == "US" ]]; then
      us_names+=("$reality_display")
    fi

    proxies_block+=$(cat <<EOF
  - name: "${reality_display}"
    type: vless
    server: "${SERVER_HOST}"
    port: ${PROXY_PORT}
    uuid: "${UUID}"
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: "${REALITY_SNI}"
    client-fingerprint: chrome
    reality-opts:
      public-key: "${REALITY_PUBLIC_KEY}"
      short-id: "${REALITY_SHORT_ID}"
EOF
)
    proxies_block+=$'\n'

    encoded_name="$(url_encode "$reality_display")"
    vless_line="vless://${UUID}@${uri_host}:${PROXY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#${encoded_name}"
    vless_uris_block+="${vless_line}"$'\n'
    all_uris_block+="${vless_line}"$'\n'

    if [[ "$HY2_ENABLED" == "true" ]]; then
      if [[ "$seen_names" == *"|${hy2_display}|"* ]]; then
        die "Duplicate proxy name across merged nodes: $hy2_display"
      fi
      seen_names+="${hy2_display}|"

      all_names+=("$hy2_display")
      hy2_names+=("$hy2_display")
      if [[ "$REGION_GROUP" == "US" ]]; then
        us_names+=("$hy2_display")
      fi

      proxies_block+=$(cat <<EOF
  - name: "${hy2_display}"
    type: hysteria2
    server: "${SERVER_HOST}"
    port: ${HY2_PORT}
    password: "${HY2_PASSWORD}"
    sni: "${HY2_SNI}"
    alpn:
      - h3
    skip-cert-verify: true
    up: "${HY2_UP_MBPS} Mbps"
    down: "${HY2_DOWN_MBPS} Mbps"
EOF
)
      proxies_block+=$'\n'

      encoded_hy2_name="$(url_encode "$hy2_display")"
      hy2_line="hysteria2://${HY2_PASSWORD}@${uri_host}:${HY2_PORT}/?insecure=1&sni=${HY2_SNI}#${encoded_hy2_name}"
      all_uris_block+="${hy2_line}"$'\n'
    fi
  done

  local has_us="false"
  local has_hy2="false"
  local all_us="false"
  (( ${#us_names[@]} > 0 )) && has_us="true"
  (( ${#hy2_names[@]} > 0 )) && has_hy2="true"
  if [[ "$has_us" == "true" ]] && (( ${#us_names[@]} == ${#all_names[@]} )); then
    all_us="true"
  fi

  (
    umask 077
    {
      cat <<'EOF'
# Generated by cvpn scripts/gcp-fleet.sh (Multi-Node Dual-Protocol Clash Verge Profile)
# Compatible with Clash Verge Rev (Mihomo / Clash Meta kernel)
mixed-port: 7890
allow-lan: false
mode: rule
log-level: warning
ipv6: false
unified-delay: true
tcp-concurrent: true
find-process-mode: strict
global-client-fingerprint: chrome

geodata-mode: true
geodata-loader: standard
geo-auto-update: true
geo-update-interval: 24
geox-url:
  geoip: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat"
  geosite: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat"
  mmdb: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb"

sniffer:
  enable: true
  force-dns-mapping: true
  parse-pure-ip: true
  sniff:
    HTTP:
      ports: [80, 8080-8880]
      override-destination: true
    TLS:
      ports: [443, 8443]
    QUIC:
      ports: [443, 8443]

dns:
  enable: true
  ipv6: false
  respect-rules: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "localhost.ptlogin2.qq.com"
    - "+.msftconnecttest.com"
    - "+.msftncsi.com"
    - "time.*.com"
    - "ntp.*.com"
    - "+.stun.*.*"
    - "+.stun.*.*.*"
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  proxy-server-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  nameserver-policy:
    "geosite:cn,private":
      - https://dns.alidns.com/dns-query
      - https://doh.pub/dns-query
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query

proxies:
EOF
      printf '%s\n' "$proxies_block"
      printf 'proxy-groups:\n'

      # 1. Primary select group
      printf '  - name: "节点选择"\n'
      printf '    type: select\n'
      printf '    proxies:\n'
      printf '      - "自动选择"\n'
      if [[ "$has_hy2" == "true" ]]; then
        printf '      - "Hy2 晚高峰加速"\n'
      fi
      printf '      - "REALITY 稳定"\n'
      if [[ "$has_us" == "true" ]]; then
        printf '      - "美国节点"\n'
      fi
      for name in "${all_names[@]}"; do
        printf '      - "%s"\n' "$name"
      done
      printf '      - DIRECT\n'

      # 2. Global url-test group
      printf '  - name: "自动选择"\n'
      printf '    type: url-test\n'
      printf '    url: "https://www.gstatic.com/generate_204"\n'
      printf '    interval: 300\n'
      printf '    tolerance: 50\n'
      printf '    proxies:\n'
      for name in "${all_names[@]}"; do
        printf '      - "%s"\n' "$name"
      done

      # 3. Hysteria2 UDP acceleration group (when enabled)
      if [[ "$has_hy2" == "true" ]]; then
        printf '  - name: "Hy2 晚高峰加速"\n'
        printf '    type: url-test\n'
        printf '    url: "https://www.gstatic.com/generate_204"\n'
        printf '    interval: 300\n'
        printf '    tolerance: 50\n'
        printf '    proxies:\n'
        for name in "${hy2_names[@]}"; do
          printf '      - "%s"\n' "$name"
        done
      fi

      # 4. VLESS + REALITY TCP stability group
      printf '  - name: "REALITY 稳定"\n'
      printf '    type: url-test\n'
      printf '    url: "https://www.gstatic.com/generate_204"\n'
      printf '    interval: 300\n'
      printf '    tolerance: 50\n'
      printf '    proxies:\n'
      for name in "${reality_names[@]}"; do
        printf '      - "%s"\n' "$name"
      done

      # 5 & 6. US groups (when US nodes exist)
      if [[ "$has_us" == "true" ]]; then
        printf '  - name: "美国节点"\n'
        printf '    type: select\n'
        printf '    proxies:\n'
        printf '      - "美国自动"\n'
        if [[ "$has_hy2" == "true" ]]; then
          printf '      - "Hy2 晚高峰加速"\n'
        fi
        printf '      - "REALITY 稳定"\n'
        for name in "${us_names[@]}"; do
          printf '      - "%s"\n' "$name"
        done

        printf '  - name: "美国自动"\n'
        printf '    type: url-test\n'
        printf '    url: "https://www.gstatic.com/generate_204"\n'
        printf '    interval: 300\n'
        printf '    tolerance: 50\n'
        printf '    proxies:\n'
        for name in "${us_names[@]}"; do
          printf '      - "%s"\n' "$name"
        done
      fi

      # 7. AI dedicated group
      printf '  - name: "AI 专用"\n'
      printf '    type: select\n'
      printf '    proxies:\n'
      if [[ "$all_us" == "true" ]]; then
        printf '      - "REALITY 稳定"\n'
        if [[ "$has_hy2" == "true" ]]; then
          printf '      - "Hy2 晚高峰加速"\n'
        fi
        printf '      - "美国节点"\n'
      elif [[ "$has_us" == "true" ]]; then
        printf '      - "美国节点"\n'
        printf '      - "美国自动"\n'
        printf '      - "REALITY 稳定"\n'
        if [[ "$has_hy2" == "true" ]]; then
          printf '      - "Hy2 晚高峰加速"\n'
        fi
      else
        printf '      - "REALITY 稳定"\n'
        if [[ "$has_hy2" == "true" ]]; then
          printf '      - "Hy2 晚高峰加速"\n'
        fi
      fi
      for name in "${all_names[@]}"; do
        printf '      - "%s"\n' "$name"
      done
      printf '      - "节点选择"\n'
      printf '      - DIRECT\n'

      # 8. Fallback group
      printf '  - name: "漏网之鱼"\n'
      printf '    type: select\n'
      printf '    proxies:\n'
      printf '      - "节点选择"\n'
      printf '      - DIRECT\n\n'

      cat <<'EOF'
rules:
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - GEOSITE,private,DIRECT
  - GEOIP,private,DIRECT,no-resolve
  - GEOSITE,cn,DIRECT
  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT
  - DOMAIN-SUFFIX,chatgpt.com,AI 专用
  - DOMAIN-SUFFIX,openai.com,AI 专用
  - DOMAIN-SUFFIX,oaistatic.com,AI 专用
  - DOMAIN-SUFFIX,oaiusercontent.com,AI 专用
  - DOMAIN-SUFFIX,claude.ai,AI 专用
  - DOMAIN-SUFFIX,anthropic.com,AI 专用
  - DOMAIN-SUFFIX,gemini.google.com,AI 专用
  - GEOSITE,openai,AI 专用
  - GEOSITE,geolocation-!cn,节点选择
  - GEOIP,CN,DIRECT
  - MATCH,漏网之鱼
EOF
    } > "$merged_clash_file"

    printf '%s' "$vless_uris_block" > "$merged_uris_file"
    printf '%s' "$all_uris_block" > "$merged_all_uris_file"
  )

  chmod 700 "$runtime_dir" "$fleet_runtime" "$nodes_dir" "$extra_nodes_dir"
  chmod 600 "$merged_clash_file" "$merged_uris_file" "$merged_all_uris_file"

  printf '[OK] Merged %d proxies (%d REALITY + %d Hysteria2) into: %s\n' \
    "${#all_names[@]}" "${#reality_names[@]}" "${#hy2_names[@]}" "$merged_clash_file"
  printf '[OK] Exported share URIs to: %s\n' "$merged_all_uris_file"

  if [[ "$copy_home" == "true" || "${CLOUD_SHELL:-}" == "true" ]]; then
    (
      umask 077
      cp -- "$merged_clash_file" "$HOME/clash-verge.yaml"
    )
    printf '[OK] Copied to %s for Cloud Shell download.\n' "$HOME/clash-verge.yaml"
    printf '     在 Cloud Shell 右上角点 ⋮ -> 下载，文件名输入 clash-verge.yaml 即可。\n'
  fi
}

do_build_sub() {
  local from_cache="false"
  local copy_home="false"
  while (( $# > 0 )); do
    case "$1" in
      --from-cache) from_cache="true" ;;
      --copy-home)  copy_home="true" ;;
      *) die "Unknown option for build-sub: $1" ;;
    esac
    shift
  done

  load_fleet
  ensure_fleet_dirs

  if [[ "$from_cache" != "true" ]]; then
    require_gcloud
    local i vm zone group out_file
    for (( i = 0; i < ${#FLEET_VMS[@]}; i++ )); do
      vm="${FLEET_VMS[$i]}"
      zone="${FLEET_ZONES[$i]}"
      group="${FLEET_GROUPS[$i]}"
      out_file="$nodes_dir/${vm}.env"

      printf '[INFO] Fetching node config from %s (%s)...\n' "$vm" "$zone"
      (
        umask 077
        gcloud compute ssh "$vm" --zone="$zone" --quiet \
          --ssh-flag="-o StrictHostKeyChecking=accept-new" \
          --ssh-flag="-o ConnectTimeout=15" \
          --command 'cd ~/cvpn && bash scripts/gcp-proxy.sh export-node' </dev/null > "$out_file"
        printf 'REGION_GROUP=%s\n' "$group" >> "$out_file"
      )
    done
  fi

  render_merged_sub "$copy_home"
}

do_status() {
  require_gcloud
  load_fleet

  printf '=== Fleet VM Status ===\n'
  printf '%-16s %-20s %-10s %-16s %-10s %s\n' "VM" "ZONE" "STATUS" "EXTERNAL_IP" "TIER" "NODE_NAME"

  local i vm zone node_name info status ip tier
  for (( i = 0; i < ${#FLEET_VMS[@]}; i++ )); do
    vm="${FLEET_VMS[$i]}"
    zone="${FLEET_ZONES[$i]}"
    node_name="${FLEET_NODE_NAMES[$i]}"
    info="$(gcloud compute instances describe "$vm" --zone="$zone" \
      --format='value[separator=|](status,networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].accessConfigs[0].networkTier)' 2>/dev/null || true)"
    if [[ -z "$info" ]]; then
      printf '%-16s %-20s %-10s %-16s %-10s %s\n' "$vm" "$zone" "MISSING" "-" "-" "$node_name"
    else
      IFS='|' read -r status ip tier <<< "$info"
      printf '%-16s %-20s %-10s %-16s %-10s %s\n' "$vm" "$zone" "${status:--}" "${ip:--}" "${tier:--}" "$node_name"
    fi
  done

  printf '\n=== Firewall Rules Check (TCP + UDP 443) ===\n'
  gcloud compute firewall-rules list \
    --filter="name=(${TCP_FIREWALL_RULE_NAME},${UDP_FIREWALL_RULE_NAME})" \
    --format='table(name,allowed,targetTags)' 2>/dev/null || true

  printf '\n=== External Static IP Billing Check ===\n'
  local reserved
  reserved="$(gcloud compute addresses list --filter='addressType=EXTERNAL AND status=RESERVED' --format='table(name,region,address,status)' 2>/dev/null || true)"
  if [[ -n "$reserved" && "$reserved" != *"Listed 0 items."* ]]; then
    printf '[WARN] Found UNATTACHED (idle-billing!) external static IPs:\n%s\n' "$reserved" >&2
  else
    printf '[OK] No idle unattached external static IPs found.\n'
  fi
}

do_teardown() {
  local target_vm=""
  local explicit_zone=""
  local confirm="false"

  while (( $# > 0 )); do
    case "$1" in
      --yes)
        confirm="true"
        ;;
      --zone)
        shift
        [[ -n "${1:-}" ]] || die "Missing value after --zone"
        explicit_zone="$1"
        ;;
      --zone=*)
        explicit_zone="${1#--zone=}"
        ;;
      -*)
        die "Unknown option for teardown: $1"
        ;;
      *)
        [[ -z "$target_vm" ]] || die "Unexpected extra argument for teardown: $1"
        target_vm="$1"
        ;;
    esac
    shift
  done

  [[ -n "$target_vm" ]] || die "Usage: bash scripts/gcp-fleet.sh teardown <vm-name> [--zone <zone>] --yes"
  [[ "$confirm" == "true" ]] || die "Pass --yes to confirm deleting VM '$target_vm' and releasing its static external IP."

  require_gcloud

  local zone="" region=""
  if [[ -n "$explicit_zone" ]]; then
    [[ "$explicit_zone" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid --zone: $explicit_zone"
    zone="$explicit_zone"
  else
    load_fleet
    local i
    for (( i = 0; i < ${#FLEET_VMS[@]}; i++ )); do
      if [[ "${FLEET_VMS[$i]}" == "$target_vm" ]]; then
        zone="${FLEET_ZONES[$i]}"
        break
      fi
    done
    [[ -n "$zone" ]] || die "VM '$target_vm' not found in fleet.conf. Pass --zone <zone> explicitly (e.g. --zone asia-northeast1-b)."
  fi
  region="${zone%-*}"

  local ext_ip=""
  ext_ip="$(gcloud compute instances describe "$target_vm" --zone="$zone" --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"

  if gcloud compute instances describe "$target_vm" --zone="$zone" >/dev/null 2>&1; then
    printf '[INFO] Deleting VM %s in %s...\n' "$target_vm" "$zone"
    gcloud compute instances delete "$target_vm" --zone="$zone" --quiet
  else
    printf '[SKIP] VM %s does not exist in %s.\n' "$target_vm" "$zone"
  fi

  local addr_lines line addr_name addr_ip
  addr_lines="$(gcloud compute addresses list --filter="region:(${region}) AND addressType=EXTERNAL" --format='value[separator=|](name,address)' 2>/dev/null || true)"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    IFS='|' read -r addr_name addr_ip <<< "$line"
    if [[ "$addr_name" == "${target_vm}-ip" || ( -n "$ext_ip" && "$addr_ip" == "$ext_ip" ) ]]; then
      printf '[INFO] Releasing static external IP %s (%s) in %s...\n' "$addr_name" "$addr_ip" "$region"
      gcloud compute addresses delete "$addr_name" --region="$region" --quiet
    fi
  done <<< "$addr_lines"

  rm -f -- "$nodes_dir/${target_vm}.env"
  printf '[OK] Teardown complete for %s (%s).\n' "$target_vm" "$zone"
}

case "$action" in
  init)
    do_init "$@"
    ;;
  provision)
    do_provision "$@"
    ;;
  deploy)
    do_deploy "$@"
    ;;
  build-sub)
    do_build_sub "$@"
    ;;
  status)
    do_status
    ;;
  teardown)
    do_teardown "$@"
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage
    exit 2
    ;;
esac
