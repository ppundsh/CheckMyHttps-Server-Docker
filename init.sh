#!/usr/bin/env bash
set -euo pipefail

UPSTREAM_API_URL="https://raw.githubusercontent.com/checkmyhttps/checkmyhttps/master/server-php/www/api.php"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

MODE=""
DOMAIN=""
PUBLIC_IP=""
FORCE_KEYS=false
UPDATE_API_ONLY=false

usage() {
  cat <<'EOF'
Usage: ./init.sh [OPTIONS]

Initialize or update a CheckMyHTTPS Docker API server.

Options:
  --mode <direct|cloudflare>  Deployment mode:
                                direct     - Caddy auto-HTTPS (Let's Encrypt, ports 80/443)
                                cloudflare - Cloudflare Proxy + Origin Cert (default port 8443)
  --domain <fqdn>             Your API domain name (e.g. cmh.example.com)
  --ip <public_ip>            Optional public IPv4/IPv6 for $TRUSTED_HOSTS in direct mode
  --force-keys                Regenerate RSA-4096 signing keys even if they already exist
  --update-api                Only re-download www/api.php without modifying configs or keys
  -h, --help                  Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      [[ $# -ge 2 ]] || { echo "Error: --mode requires a value." >&2; exit 1; }
      MODE="$2"
      shift 2
      ;;
    --domain)
      [[ $# -ge 2 ]] || { echo "Error: --domain requires a value." >&2; exit 1; }
      DOMAIN="$2"
      shift 2
      ;;
    --ip)
      [[ $# -ge 2 ]] || { echo "Error: --ip requires a value." >&2; exit 1; }
      PUBLIC_IP="$2"
      shift 2
      ;;
    --force-keys)
      FORCE_KEYS=true
      shift
      ;;
    --update-api)
      UPDATE_API_ONLY=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$1'" >&2
      usage
      exit 1
      ;;
  esac
done

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Error: Required command '$1' is not installed." >&2
    exit 1
  fi
}

require_cmd curl
require_cmd openssl

download_api() {
  mkdir -p www/download
  echo "Downloading latest api.php from upstream CheckMyHTTPS repository..."
  curl -fsSL "$UPSTREAM_API_URL" -o www/api.php.tmp
  mv www/api.php.tmp www/api.php
  chmod 644 www/api.php
  echo "Updated www/api.php successfully."
}

if [[ "$UPDATE_API_ONLY" == true ]]; then
  download_api
  echo "Done. Restart PHP container if running: docker compose restart php"
  exit 0
fi

# Interactive prompts if flags were omitted
if [[ -z "$MODE" ]]; then
  echo "Select deployment mode:"
  echo "  1) direct     - Direct connection with Caddy auto-HTTPS (Let's Encrypt, ports 80/443)"
  echo "  2) cloudflare - Behind Cloudflare Proxy with Origin Certificate (custom port, e.g. 8443)"
  read -r -p "Enter choice [1/2] (default: 1): " mode_choice
  case "${mode_choice:-1}" in
    1|direct) MODE="direct" ;;
    2|cloudflare) MODE="cloudflare" ;;
    *)
      echo "Error: Invalid mode selection." >&2
      exit 1
      ;;
  esac
fi

if [[ "$MODE" != "direct" && "$MODE" != "cloudflare" ]]; then
  echo "Error: --mode must be 'direct' or 'cloudflare'." >&2
  exit 1
fi

if [[ -z "$DOMAIN" ]]; then
  read -r -p "Enter your CheckMyHTTPS domain (e.g. cmh.example.com): " DOMAIN
fi

if [[ -z "$DOMAIN" || "$DOMAIN" =~ [[:space:]] ]]; then
  echo "Error: Invalid domain name." >&2
  exit 1
fi

if [[ "$MODE" == "direct" && -z "$PUBLIC_IP" ]]; then
  read -r -p "Enter your server public IP for \$TRUSTED_HOSTS (optional, press Enter to skip): " PUBLIC_IP || true
fi

# Prepare directories
mkdir -p www/download keys
if [[ "$MODE" == "cloudflare" ]]; then
  mkdir -p origin
fi

# 1. Download upstream api.php
download_api

# 2. Generate RSA-4096 signing keypair
if [[ "$FORCE_KEYS" == true || ! -f keys/private_key || ! -f www/download/public_key ]]; then
  echo "Generating RSA-4096 signing keypair..."
  rm -f keys/private_key www/download/public_key
  openssl genrsa -out keys/private_key 4096
  openssl rsa -in keys/private_key -pubout -out www/download/public_key
else
  echo "Existing RSA keypair found (keys/private_key); keeping it. Use --force-keys to regenerate."
fi

# Ensure Alpine php-fpm www-data (UID 82, GID 82) can read keys/private_key
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  chown 82:82 keys/private_key
  chmod 400 keys/private_key
elif command -v sudo >/dev/null 2>&1; then
  echo "Setting ownership (82:82) and permissions (400) on keys/private_key via sudo..."
  sudo chown 82:82 keys/private_key
  sudo chmod 400 keys/private_key
else
  chmod 644 keys/private_key
  echo "Warning: 'sudo' is unavailable and you are not root." >&2
  echo "Please run 'chown 82:82 keys/private_key && chmod 400 keys/private_key' as root before starting containers." >&2
fi
chmod 644 www/download/public_key

# 3. Generate www/config.php and Caddyfile
if [[ "$MODE" == "direct" ]]; then
  if [[ -n "$PUBLIC_IP" ]]; then
    TRUSTED_HOSTS_PHP="['${DOMAIN}', '${PUBLIC_IP}']"
  else
    TRUSTED_HOSTS_PHP="['${DOMAIN}']"
  fi

  cat > Caddyfile <<EOF
${DOMAIN} {
    root * /var/www/cmh_api

    @blocked path /config.php
    respond @blocked 403

    php_fastcgi 127.0.0.1:9000
    file_server
}
EOF
else
  TRUSTED_HOSTS_PHP="[]"

  cat > Caddyfile <<EOF
${DOMAIN} {
    tls /etc/caddy/origin/cert.pem /etc/caddy/origin/key.pem
    root * /var/www/cmh_api

    @blocked path /config.php
    respond @blocked 403

    php_fastcgi php:9000
    file_server
}
EOF
fi

cat > www/config.php <<EOF
<?php
\$PRIVATE_KEY = '/etc/cmh_key/private_key';
\$TRUSTED_HOSTS = ${TRUSTED_HOSTS_PHP};

\$use_cache = true;
\$path_to_cache = '/var/tmp/cmh_cache/';
\$cacheTTL = 21600;
\$LOG_REQS = false;
EOF
chmod 644 Caddyfile www/config.php

echo ""
echo "============================================================"
echo " Initialization complete! (Mode: ${MODE}, Domain: ${DOMAIN})"
echo "============================================================"
echo ""

if [[ "$MODE" == "direct" ]]; then
  cat <<EOF
Next steps (Direct Auto-HTTPS mode):
  1. Ensure DNS A/AAAA record for '${DOMAIN}' points directly to this server (no CDN proxy).
  2. Allow ports 80/tcp and 443/tcp in your firewall:
       sudo ufw allow 80/tcp
       sudo ufw allow 443/tcp
  3. Build and start the containers:
       docker compose up -d --build
  4. Verify API & print public key for the browser extension:
       curl -s "https://${DOMAIN}/api.php?info"; echo
       curl -s "https://${DOMAIN}/api.php?host=example.com&port=443"; echo
       cat www/download/public_key
EOF
else
  cat <<EOF
Next steps (Cloudflare Proxy mode):
  1. In Cloudflare SSL/TLS -> Origin Server, create a 15-year Origin Certificate for '${DOMAIN}'
     and save the files to:
       origin/cert.pem   (Origin Certificate)
       origin/key.pem    (Private Key)
     Then lock down the private key permission:
       chmod 600 origin/key.pem
  2. In Cloudflare DNS, set '${DOMAIN}' to Proxied (orange cloud).
     (Recommended) Set a Cloudflare Origin Rule to rewrite Destination Port for '${DOMAIN}' to 8443
     (or set CMH_HTTPS_PORT in .env if you choose another port).
     Keep SSL/TLS mode at Full (or create a Configuration Rule for '${DOMAIN}' -> Full (Strict)).
  3. Allow the origin port in your firewall (default 8443/tcp):
       sudo ufw allow 8443/tcp
  4. Build and start the containers:
       docker compose -f docker-compose.cloudflare.yml up -d --build
  5. Verify API & print public key for the browser extension:
       curl -s "https://${DOMAIN}/api.php?info"; echo
       curl -s "https://${DOMAIN}/api.php?host=example.com&port=443"; echo
       cat www/download/public_key
EOF
fi
