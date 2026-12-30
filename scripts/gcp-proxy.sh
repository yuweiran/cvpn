#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
deploy_dir="$project_root/deploy/gcp-proxy"
env_file="$deploy_dir/.env"
compose_file="$deploy_dir/compose.yaml"
runtime_dir="$deploy_dir/runtime"
secrets_file="$runtime_dir/secrets.env"
singbox_dir="$runtime_dir/sing-box"
singbox_config="$singbox_dir/config.json"
hy2_cert="$singbox_dir/hy2-cert.pem"
hy2_key="$singbox_dir/hy2-key.pem"
caddy_dir="$runtime_dir/caddy"
caddy_file="$caddy_dir/Caddyfile"
sub_dir="$runtime_dir/sub"
clash_file="$sub_dir/clash-verge.yaml"
uri_file="$runtime_dir/vless-uri.txt"
hy2_uri_file="$runtime_dir/hy2-uri.txt"

action="${1:-status}"
shift || true

usage() {
  cat >&2 <<'EOF'
Usage: bash scripts/gcp-proxy.sh <action> [options]

Actions:
  init                       Create deploy/gcp-proxy/.env from template if missing
  pull                       Pull Docker images (includes Caddy when SUB_DOMAIN is set)
  gen-keys [--force]         Generate VLESS+REALITY and Hysteria2 credentials/certs (backfills missing HY2 keys)
  render                     Generate sing-box config, Clash Verge YAML, share URIs, and optional Caddyfile
  check                      Validate .env, Compose config, and sing-box config (without printing secrets)
  up                         Render configs, validate, and start containers
  down                       Stop and remove containers (preserves runtime keys and certificates)
  status                     Show running container status
  logs                       Follow container logs
  export-info [--show-secrets]
                             Show Clash Verge import commands and subscription details
  export-node                Print client-only node fields (no private keys) for multi-node merging
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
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

load_kv_file() {
  local file="$1"
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" =~ ^[[:space:]]*([A-Z0-9_]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="$(strip_quotes "${BASH_REMATCH[2]}")"
      case "$key" in
        COMPOSE_PROJECT_NAME|SING_BOX_IMAGE|SERVER_HOST|PROXY_LISTEN_IP|PROXY_PORT|\
        REALITY_SNI|REALITY_HANDSHAKE_PORT|NODE_NAME|LOG_LEVEL|\
        HY2_ENABLED|HY2_PORT|HY2_SNI|HY2_UP_MBPS|HY2_DOWN_MBPS|\
        SUB_DOMAIN|SUB_EMAIL|CADDY_IMAGE|SUB_HTTP_PORT|SUB_HTTPS_PORT|\
        UUID|REALITY_PRIVATE_KEY|REALITY_PUBLIC_KEY|REALITY_SHORT_ID|SUB_TOKEN|HY2_PASSWORD)
          printf -v "$key" '%s' "$val"
          ;;
      esac
    fi
  done < "$file"
}

load_env() {
  COMPOSE_PROJECT_NAME="cvpn-gcp"
  SING_BOX_IMAGE="ghcr.io/sagernet/sing-box:latest"
  SERVER_HOST=""
  PROXY_LISTEN_IP="0.0.0.0"
  PROXY_PORT="443"
  REALITY_SNI="www.apple.com"
  REALITY_HANDSHAKE_PORT="443"
  NODE_NAME="GCP-REALITY"
  LOG_LEVEL="warn"
  HY2_ENABLED="true"
  HY2_PORT="443"
  HY2_SNI=""
  HY2_UP_MBPS="50"
  HY2_DOWN_MBPS="200"
  SUB_DOMAIN=""
  SUB_EMAIL=""
  CADDY_IMAGE="caddy:2-alpine"
  SUB_HTTP_PORT="80"
  SUB_HTTPS_PORT="8443"

  [[ -f "$env_file" ]] || die "Missing deploy/gcp-proxy/.env. Run: bash scripts/gcp-proxy.sh init"
  load_kv_file "$env_file"
  HY2_SNI="${HY2_SNI:-$REALITY_SNI}"
}

load_secrets() {
  UUID=""
  REALITY_PRIVATE_KEY=""
  REALITY_PUBLIC_KEY=""
  REALITY_SHORT_ID=""
  SUB_TOKEN=""
  HY2_PASSWORD=""

  [[ -f "$secrets_file" ]] || die "Missing deploy/gcp-proxy/runtime/secrets.env. Run: bash scripts/gcp-proxy.sh gen-keys"
  load_kv_file "$secrets_file"
}

require_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker with Compose v2 is required. See docs/gcp-clash-deploy.md."
}

validate_port() {
  local name="$1"
  local val="$2"
  [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 )) || die "$name must be a valid port (1-65535), got: $val"
}

validate_positive_int() {
  local name="$1"
  local val="$2"
  [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 10000 )) || die "$name must be a positive integer (1-10000), got: $val"
}

validate_env() {
  local require_host="${1:-true}"
  if [[ "$require_host" == "true" ]]; then
    [[ -n "$SERVER_HOST" ]] || die "SERVER_HOST is empty in deploy/gcp-proxy/.env. Set it to your GCP VM public IP or domain."
  fi
  if [[ -n "$SERVER_HOST" ]]; then
    [[ "$SERVER_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "SERVER_HOST contains invalid characters: $SERVER_HOST"
  fi
  [[ "$PROXY_LISTEN_IP" =~ ^[0-9a-fA-F.:]+$ ]] || die "PROXY_LISTEN_IP is invalid: $PROXY_LISTEN_IP"
  validate_port "PROXY_PORT" "$PROXY_PORT"
  validate_port "REALITY_HANDSHAKE_PORT" "$REALITY_HANDSHAKE_PORT"
  [[ "$REALITY_SNI" =~ ^[A-Za-z0-9.-]+$ && "$REALITY_SNI" == *.* ]] || die "REALITY_SNI must be a valid domain name (e.g. www.apple.com), got: $REALITY_SNI"
  [[ -n "$NODE_NAME" ]] || die "NODE_NAME must not be empty."
  if [[ "$NODE_NAME" == *\"* || "$NODE_NAME" == *\'* || "$NODE_NAME" == *\\* || "$NODE_NAME" == *$'\n'* ]]; then
    die "NODE_NAME must not contain quotes, backslashes, or newlines."
  fi
  case "$LOG_LEVEL" in
    trace|debug|info|warn|error|fatal|panic) ;;
    *) die "LOG_LEVEL must be one of trace|debug|info|warn|error|fatal|panic, got: $LOG_LEVEL" ;;
  esac
  case "$HY2_ENABLED" in
    true|false) ;;
    *) die "HY2_ENABLED must be true or false, got: $HY2_ENABLED" ;;
  esac
  if [[ "$HY2_ENABLED" == "true" ]]; then
    validate_port "HY2_PORT" "$HY2_PORT"
    [[ "$HY2_SNI" =~ ^[A-Za-z0-9.-]+$ && "$HY2_SNI" == *.* ]] || die "HY2_SNI must be a valid domain name, got: $HY2_SNI"
    validate_positive_int "HY2_UP_MBPS" "$HY2_UP_MBPS"
    validate_positive_int "HY2_DOWN_MBPS" "$HY2_DOWN_MBPS"
  fi

  if [[ -n "$SUB_DOMAIN" ]]; then
    [[ "$SUB_DOMAIN" =~ ^[A-Za-z0-9.-]+$ && "$SUB_DOMAIN" == *.* ]] || die "SUB_DOMAIN must be a valid domain name without scheme/path, got: $SUB_DOMAIN"
    validate_port "SUB_HTTP_PORT" "$SUB_HTTP_PORT"
    validate_port "SUB_HTTPS_PORT" "$SUB_HTTPS_PORT"
    if [[ "$SUB_HTTPS_PORT" == "$PROXY_PORT" ]]; then
      die "SUB_HTTPS_PORT ($SUB_HTTPS_PORT) cannot equal PROXY_PORT ($PROXY_PORT). Keep TCP 443 for sing-box REALITY and use e.g. 8443 for Caddy."
    fi
    if [[ "$SUB_HTTP_PORT" == "$PROXY_PORT" || "$SUB_HTTP_PORT" == "$SUB_HTTPS_PORT" ]]; then
      die "SUB_HTTP_PORT ($SUB_HTTP_PORT) conflicts with PROXY_PORT or SUB_HTTPS_PORT."
    fi
    if [[ -n "$SUB_EMAIL" ]]; then
      [[ "$SUB_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "SUB_EMAIL is not a valid email address: $SUB_EMAIL"
    fi
  fi
}

validate_secrets() {
  [[ "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || die "Invalid UUID in runtime/secrets.env"
  [[ "$REALITY_PRIVATE_KEY" =~ ^[A-Za-z0-9_-]{32,64}$ ]] || die "Invalid REALITY_PRIVATE_KEY in runtime/secrets.env"
  [[ "$REALITY_PUBLIC_KEY" =~ ^[A-Za-z0-9_-]{32,64}$ ]] || die "Invalid REALITY_PUBLIC_KEY in runtime/secrets.env"
  [[ "$REALITY_SHORT_ID" =~ ^[0-9a-fA-F]{2,16}$ ]] || die "Invalid REALITY_SHORT_ID in runtime/secrets.env"
  [[ "$SUB_TOKEN" =~ ^[0-9a-fA-F]{32,128}$ ]] || die "Invalid SUB_TOKEN in runtime/secrets.env"
  if [[ "$HY2_ENABLED" == "true" ]]; then
    [[ "$HY2_PASSWORD" =~ ^[A-Za-z0-9_-]{16,128}$ ]] || die "Missing or invalid HY2_PASSWORD in runtime/secrets.env. Run: bash scripts/gcp-proxy.sh gen-keys"
  fi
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

compose_cmd() {
  local args=(docker compose --env-file "$env_file" -f "$compose_file")
  if [[ -n "$SUB_DOMAIN" ]]; then
    args+=(--profile sub-https)
  fi
  "${args[@]}" "$@"
}

ensure_runtime_dirs() {
  (
    umask 077
    mkdir -p "$runtime_dir" "$singbox_dir" "$caddy_dir" "$sub_dir"
  )
}

generate_hy2_cert() {
  local sni="$1"
  ensure_runtime_dirs
  if command -v openssl >/dev/null 2>&1; then
    (
      umask 077
      openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "$hy2_key" -out "$hy2_cert" -days 3650 -subj "/CN=${sni}" >/dev/null 2>&1
    )
  else
    require_docker
    local raw
    raw="$(docker run --rm "$SING_BOX_IMAGE" generate tls-keypair "$sni" -m 120 | tr -d '\r')"
    (
      umask 077
      printf '%s\n' "$raw" | awk '/-----BEGIN .*PRIVATE KEY-----/,/-----END .*PRIVATE KEY-----/' > "$hy2_key"
      printf '%s\n' "$raw" | awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' > "$hy2_cert"
    )
  fi
  [[ -s "$hy2_cert" && -s "$hy2_key" ]] || die "Failed to generate Hysteria2 self-signed TLS certificate."
  chmod 700 "$runtime_dir"
  chmod 755 "$singbox_dir"
  chmod 644 "$hy2_cert" "$hy2_key"
  printf '%s\n' "Generated Hysteria2 self-signed certificate for CN=${sni}."
}

do_init() {
  ensure_runtime_dirs
  if [[ -e "$env_file" ]]; then
    printf '%s\n' 'deploy/gcp-proxy/.env already exists; left unchanged.'
  else
    (
      umask 077
      cp -- "$deploy_dir/.env.example" "$env_file"
    )
    printf '%s\n' 'Created deploy/gcp-proxy/.env. Fill in SERVER_HOST before running render/up.'
  fi
}

do_gen_keys() {
  local force="false"
  if [[ "${1:-}" == "--force" ]]; then
    force="true"
  elif [[ -n "${1:-}" ]]; then
    die "Unknown option for gen-keys: $1"
  fi

  load_env
  validate_env "false"
  require_docker
  ensure_runtime_dirs

  if [[ -f "$secrets_file" && "$force" != "true" ]]; then
    load_secrets
    local updated="false"
    if [[ "$HY2_ENABLED" == "true" && -z "$HY2_PASSWORD" ]]; then
      local hy2_pass
      hy2_pass="$(docker run --rm "$SING_BOX_IMAGE" generate rand --hex 24 | tr -d '\r\n')"
      [[ -n "$hy2_pass" ]] || die "Failed to generate HY2_PASSWORD from $SING_BOX_IMAGE."
      (
        umask 077
        printf 'HY2_PASSWORD=%s\n' "$hy2_pass" >> "$secrets_file"
      )
      printf '%s\n' 'Backfilled HY2_PASSWORD in deploy/gcp-proxy/runtime/secrets.env (existing VLESS keys preserved).'
      updated="true"
    fi
    if [[ "$HY2_ENABLED" == "true" && ( ! -s "$hy2_cert" || ! -s "$hy2_key" ) ]]; then
      generate_hy2_cert "$HY2_SNI"
      updated="true"
    fi
    if [[ "$updated" == "false" ]]; then
      printf '%s\n' 'deploy/gcp-proxy/runtime/secrets.env already exists; left unchanged.'
      printf '%s\n' 'Pass --force to rotate credentials (existing clients will need updated configs).'
    fi
    return 0
  fi

  local uuid keypair priv_key pub_key short_id sub_token hy2_pass
  uuid="$(docker run --rm "$SING_BOX_IMAGE" generate uuid | tr -d '\r\n')"
  keypair="$(docker run --rm "$SING_BOX_IMAGE" generate reality-keypair | tr -d '\r')"
  priv_key="$(printf '%s\n' "$keypair" | awk -F': *' '$1 == "PrivateKey" { print $2; exit }')"
  pub_key="$(printf '%s\n' "$keypair" | awk -F': *' '$1 == "PublicKey" { print $2; exit }')"
  short_id="$(docker run --rm "$SING_BOX_IMAGE" generate rand --hex 8 | tr -d '\r\n')"
  sub_token="$(docker run --rm "$SING_BOX_IMAGE" generate rand --hex 32 | tr -d '\r\n')"
  hy2_pass="$(docker run --rm "$SING_BOX_IMAGE" generate rand --hex 24 | tr -d '\r\n')"

  [[ -n "$uuid" && -n "$priv_key" && -n "$pub_key" && -n "$short_id" && -n "$sub_token" && -n "$hy2_pass" ]] || \
    die "Failed to generate credentials from $SING_BOX_IMAGE."

  (
    umask 077
    cat > "$secrets_file" <<EOF
# Auto-generated runtime credentials. Never commit this file.
UUID=$uuid
REALITY_PRIVATE_KEY=$priv_key
REALITY_PUBLIC_KEY=$pub_key
REALITY_SHORT_ID=$short_id
SUB_TOKEN=$sub_token
HY2_PASSWORD=$hy2_pass
EOF
  )
  printf '%s\n' 'Generated credentials in deploy/gcp-proxy/runtime/secrets.env (mode 600).'

  if [[ "$HY2_ENABLED" == "true" ]]; then
    generate_hy2_cert "$HY2_SNI"
  fi
}

do_render() {
  load_env
  validate_env "true"
  load_secrets
  validate_secrets
  ensure_runtime_dirs

  if [[ "$HY2_ENABLED" == "true" && ( ! -s "$hy2_cert" || ! -s "$hy2_key" ) ]]; then
    generate_hy2_cert "$HY2_SNI"
  fi

  local uri_host encoded_name vless_uri hy2_uri=""
  local reality_node_name="$NODE_NAME"
  local hy2_node_name="${NODE_NAME}-Hy2"
  local hy2_inbound_json=""
  local hy2_proxy_yaml=""
  local hy2_group_entry=""

  if [[ "$SERVER_HOST" == *:* ]]; then
    uri_host="[$SERVER_HOST]"
  else
    uri_host="$SERVER_HOST"
  fi

  if [[ "$HY2_ENABLED" == "true" ]]; then
    reality_node_name="${NODE_NAME}-REALITY"
    encoded_name="$(url_encode "$reality_node_name")"
    local encoded_hy2_name
    encoded_hy2_name="$(url_encode "$hy2_node_name")"
    hy2_uri="hysteria2://${HY2_PASSWORD}@${uri_host}:${HY2_PORT}/?insecure=1&sni=${HY2_SNI}#${encoded_hy2_name}"

    hy2_inbound_json=$(cat <<EOF
,
    {
      "type": "hysteria2",
      "tag": "hysteria2-in",
      "listen": "0.0.0.0",
      "listen_port": ${HY2_PORT},
      "up_mbps": 200,
      "down_mbps": 200,
      "users": [
        {
          "name": "owner",
          "password": "${HY2_PASSWORD}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${HY2_SNI}",
        "alpn": [
          "h3"
        ],
        "certificate_path": "/etc/sing-box/hy2-cert.pem",
        "key_path": "/etc/sing-box/hy2-key.pem"
      }
    }
EOF
)
    hy2_proxy_yaml=$(cat <<EOF
  - name: "${hy2_node_name}"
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
    hy2_group_entry="      - \"${hy2_node_name}\""
  else
    encoded_name="$(url_encode "$reality_node_name")"
  fi

  vless_uri="vless://${UUID}@${uri_host}:${PROXY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#${encoded_name}"

  (
    umask 077
    cat > "$singbox_config" <<EOF
{
  "log": {
    "level": "${LOG_LEVEL}",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality-in",
      "listen": "0.0.0.0",
      "listen_port": ${PROXY_PORT},
      "users": [
        {
          "name": "owner",
          "uuid": "${UUID}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${REALITY_SNI}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${REALITY_SNI}",
            "server_port": ${REALITY_HANDSHAKE_PORT}
          },
          "private_key": "${REALITY_PRIVATE_KEY}",
          "short_id": [
            "${REALITY_SHORT_ID}"
          ]
        }
      }
    }${hy2_inbound_json}
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff"
      }
    ],
    "final": "direct"
  }
}
EOF

    {
      cat <<EOF
# Generated by cvpn scripts/gcp-proxy.sh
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
  - name: "${reality_node_name}"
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
      if [[ -n "$hy2_proxy_yaml" ]]; then
        printf '%s\n' "$hy2_proxy_yaml"
      fi
      cat <<EOF

proxy-groups:
  - name: "节点选择"
    type: select
    proxies:
      - "${reality_node_name}"
EOF
      if [[ -n "$hy2_group_entry" ]]; then
        printf '%s\n' "$hy2_group_entry"
      fi
      cat <<EOF
      - DIRECT
  - name: "漏网之鱼"
    type: select
    proxies:
      - "节点选择"
      - DIRECT

rules:
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - GEOSITE,private,DIRECT
  - GEOIP,private,DIRECT,no-resolve
  - GEOSITE,cn,DIRECT
  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT
  - DOMAIN-SUFFIX,chatgpt.com,节点选择
  - DOMAIN-SUFFIX,openai.com,节点选择
  - DOMAIN-SUFFIX,oaistatic.com,节点选择
  - DOMAIN-SUFFIX,oaiusercontent.com,节点选择
  - GEOSITE,openai,节点选择
  - GEOSITE,geolocation-!cn,节点选择
  - GEOIP,CN,DIRECT
  - MATCH,漏网之鱼
EOF
    } > "$clash_file"

    printf '%s\n' "$vless_uri" > "$uri_file"
    if [[ -n "$hy2_uri" ]]; then
      printf '%s\n' "$hy2_uri" > "$hy2_uri_file"
    else
      rm -f -- "$hy2_uri_file"
    fi

    if [[ -n "$SUB_DOMAIN" ]]; then
      {
        printf '{\n'
        printf '\tauto_https disable_redirects\n'
        if [[ -n "$SUB_EMAIL" ]]; then
          printf '\temail %s\n' "$SUB_EMAIL"
        fi
        printf '}\n\n'
        printf 'https://%s:%s {\n' "$SUB_DOMAIN" "$SUB_HTTPS_PORT"
        printf '\theader {\n'
        printf '\t\tX-Content-Type-Options "nosniff"\n'
        printf '\t\tCache-Control "no-store"\n'
        printf '\t}\n\n'
        printf '\thandle /%s/clash.yaml {\n' "$SUB_TOKEN"
        printf '\t\trewrite * /clash-verge.yaml\n'
        printf '\t\theader Content-Type "text/yaml; charset=utf-8"\n'
        printf '\t\theader Content-Disposition "attachment; filename=\\"cvpn-gcp.yaml\\""\n'
        printf '\t\theader Profile-Update-Interval "24"\n'
        printf '\t\troot * /srv/sub\n'
        printf '\t\tfile_server\n'
        printf '\t}\n\n'
        printf '\thandle {\n'
        printf '\t\trespond 404\n'
        printf '\t}\n'
        printf '}\n'
      } > "$caddy_file"
    else
      rm -f -- "$caddy_file"
    fi
  )

  # Keep runtime/ private to the host user (700) while allowing bind-mounted container processes
  # (which run with dropped capabilities) to read only the explicitly mounted config/cert/sub files.
  chmod 700 "$runtime_dir"
  chmod 755 "$singbox_dir" "$caddy_dir" "$sub_dir"
  chmod 600 "$secrets_file" "$uri_file"
  chmod 644 "$singbox_config" "$clash_file"
  if [[ -f "$hy2_cert" ]]; then
    chmod 644 "$hy2_cert" "$hy2_key"
  fi
  if [[ -f "$hy2_uri_file" ]]; then
    chmod 600 "$hy2_uri_file"
  fi
  if [[ -f "$caddy_file" ]]; then
    chmod 644 "$caddy_file"
  fi

  printf '%s\n' "Rendered: $singbox_config"
  printf '%s\n' "Rendered: $clash_file"
  printf '%s\n' "Rendered: $uri_file"
  if [[ -f "$hy2_uri_file" ]]; then
    printf '%s\n' "Rendered: $hy2_uri_file (Hysteria2 UDP ${HY2_PORT} enabled)"
  fi
  if [[ -f "$caddy_file" ]]; then
    printf '%s\n' "Rendered: $caddy_file (HTTPS subscription enabled on https://${SUB_DOMAIN}:${SUB_HTTPS_PORT})"
  fi
}

check_singbox_config() {
  [[ -f "$singbox_config" ]] || die "Missing $singbox_config. Run: bash scripts/gcp-proxy.sh render"
  docker run --rm -v "$singbox_dir:/etc/sing-box:ro" "$SING_BOX_IMAGE" check -c /etc/sing-box/config.json
}

do_check() {
  load_env
  validate_env "false"
  require_docker
  compose_cmd config --quiet
  if [[ -f "$singbox_config" ]]; then
    check_singbox_config
    printf '%s\n' 'OK: .env, Compose config, and sing-box config passed validation.'
  else
    printf '%s\n' 'OK: .env and Compose config passed validation (run gen-keys and render to validate sing-box config).'
  fi
}

do_up() {
  load_env
  validate_env "true"
  require_docker
  if [[ ! -f "$secrets_file" ]]; then
    die "Missing runtime/secrets.env. Run: bash scripts/gcp-proxy.sh gen-keys"
  fi
  do_render
  check_singbox_config
  # Force recreate so sing-box and Caddy always reload newly rendered configs/keys.
  compose_cmd up -d --force-recreate --remove-orphans
}

do_export_info() {
  local show_secrets="false"
  if [[ "${1:-}" == "--show-secrets" ]]; then
    show_secrets="true"
  elif [[ -n "${1:-}" ]]; then
    die "Unknown option for export-info: $1"
  fi

  load_env
  validate_env "true"
  load_secrets
  validate_secrets
  [[ -f "$clash_file" ]] || die "Missing $clash_file. Run: bash scripts/gcp-proxy.sh render"

  printf '=== Clash Verge 导入信息 ===\n'
  printf 'Clash 配置文件路径: %s\n' "$clash_file"
  printf 'VLESS 链接文件路径: %s\n' "$uri_file"
  printf 'REALITY 节点地址: %s:%s/tcp (SNI: %s)\n' "$SERVER_HOST" "$PROXY_PORT" "$REALITY_SNI"
  if [[ "$HY2_ENABLED" == "true" ]]; then
    printf 'Hysteria2 节点地址: %s:%s/udp (SNI: %s, %s/%s Mbps)\n' "$SERVER_HOST" "$HY2_PORT" "$HY2_SNI" "$HY2_UP_MBPS" "$HY2_DOWN_MBPS"
  fi
  printf '\n[方式 1 - 免域名直接导入 Clash Verge]\n'
  printf '在本地 Windows PowerShell 运行以下命令拉取配置后，直接拖入 Clash Verge：\n'
  printf '  .\\scripts\\gcp-proxy.ps1 fetch -SshTarget <USER>@%s\n' "$SERVER_HOST"
  printf '或使用 gcloud：\n'
  printf '  .\\scripts\\gcp-proxy.ps1 fetch -Instance <VM_NAME> -Zone <ZONE>\n'

  if [[ -n "$SUB_DOMAIN" ]]; then
    printf '\n[方式 2 - 独立域名原生 HTTPS 订阅 (已启用)]\n'
    if [[ "$show_secrets" == "true" ]]; then
      printf '  https://%s:%s/%s/clash.yaml\n' "$SUB_DOMAIN" "$SUB_HTTPS_PORT" "$SUB_TOKEN"
    else
      printf '  https://%s:%s/<HIDDEN_TOKEN>/clash.yaml\n' "$SUB_DOMAIN" "$SUB_HTTPS_PORT"
      printf '  运行以下命令显示完整订阅链接与节点链接：\n'
      printf '  bash scripts/gcp-proxy.sh export-info --show-secrets\n'
    fi
  else
    printf '\n[方式 2 - 可选 HTTPS 订阅]\n'
    printf '  当前未设置 SUB_DOMAIN（免域名模式）。如需真正的 https:// 订阅链接：\n'
    printf '  - 免域名托管：参考 docs/gcp-clash-deploy.md 部署 deploy/gcp-proxy/cf-worker/worker.js\n'
    printf '  - 独立域名直出：在 deploy/gcp-proxy/.env 设置 SUB_DOMAIN 后重新运行 up\n'
  fi

  if [[ "$show_secrets" == "true" ]]; then
    printf '\n[Cloudflare Worker SUB_TOKEN]\n'
    printf '  %s\n' "$SUB_TOKEN"
    printf '\n[手机/通用客户端 VLESS 链接]\n'
    cat "$uri_file"
    if [[ -f "$hy2_uri_file" ]]; then
      printf '\n[手机/通用客户端 Hysteria2 链接]\n'
      cat "$hy2_uri_file"
    fi
    if command -v qrencode >/dev/null 2>&1; then
      printf '\n[VLESS 二维码]\n'
      qrencode -t ANSIUTF8 < "$uri_file"
    fi
  else
    printf '\n提示：默认隐藏敏感凭据。需查看完整分享链接 / SUB_TOKEN 请运行：\n'
    printf '  bash scripts/gcp-proxy.sh export-info --show-secrets\n'
  fi
}

do_export_node() {
  load_env
  validate_env "true"
  load_secrets
  validate_secrets

  printf 'NODE_NAME=%s\n' "$NODE_NAME"
  printf 'SERVER_HOST=%s\n' "$SERVER_HOST"
  printf 'PROXY_PORT=%s\n' "$PROXY_PORT"
  printf 'UUID=%s\n' "$UUID"
  printf 'REALITY_SNI=%s\n' "$REALITY_SNI"
  printf 'REALITY_PUBLIC_KEY=%s\n' "$REALITY_PUBLIC_KEY"
  printf 'REALITY_SHORT_ID=%s\n' "$REALITY_SHORT_ID"
  printf 'HY2_ENABLED=%s\n' "$HY2_ENABLED"
  printf 'HY2_PORT=%s\n' "$HY2_PORT"
  printf 'HY2_SNI=%s\n' "$HY2_SNI"
  printf 'HY2_UP_MBPS=%s\n' "$HY2_UP_MBPS"
  printf 'HY2_DOWN_MBPS=%s\n' "$HY2_DOWN_MBPS"
  if [[ "$HY2_ENABLED" == "true" ]]; then
    printf 'HY2_PASSWORD=%s\n' "$HY2_PASSWORD"
  fi
}

case "$action" in
  init)
    do_init
    ;;
  gen-keys)
    do_gen_keys "$@"
    ;;
  render)
    do_render
    ;;
  check)
    do_check
    ;;
  pull)
    load_env
    validate_env "false"
    require_docker
    compose_cmd pull
    ;;
  up)
    do_up
    ;;
  down)
    load_env
    require_docker
    # Pass sub-https profile on down as well so Caddy is stopped even if SUB_DOMAIN was cleared.
    docker compose --env-file "$env_file" -f "$compose_file" --profile sub-https down
    ;;
  status)
    load_env
    require_docker
    docker compose --env-file "$env_file" -f "$compose_file" --profile sub-https ps
    ;;
  logs)
    load_env
    require_docker
    compose_cmd logs --tail=100 -f
    ;;
  export-info)
    do_export_info "$@"
    ;;
  export-node)
    do_export_node
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage
    exit 2
    ;;
esac
