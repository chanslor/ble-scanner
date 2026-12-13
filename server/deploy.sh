#!/usr/bin/env bash
# =============================================================================
#  deploy.sh  -  run the ble-scanner results server on Fly.io
#  Version : 2.1.0   Date: 2026-12-13   Author: Michael Chanslor
#  Purpose : Go + SQLite server that takes scan results (POST /api/logs) from
#            ble-scanner and airscan boards and shows them on a live dashboard,
#            plus /3d.html (Signal Tunnel), built from 3d-src/ before each deploy.
#            App "ble-scanner" (fly.toml), region iad, SQLite on volume ble_data.
#  Audit   : house header with the version + SHA-256 of this script, flyctl
#            version, app and region. .claude in the project is removed
#            (never on host mdcws).
#  Usage   : ./deploy.sh [deploy]   # create app/volume/secret if missing, then deploy
#            ./deploy.sh status | logs | db | key | local
#            ./deploy.sh --no-color | --version | --help
#  Env     : BLE_API_KEY - API key the boards send. If unset, it is read from
#            ../.env_creds (export BLE_API_KEY=...); if that has none, a new key
#            is generated and saved there (mode 600, gitignored). Never printed
#            in full except by `./deploy.sh key`.
#            FLY_APP (ble-scanner), FLY_REGION (iad), NO_COLOR
#  Exit    : 0 success  |  1 a problem  |  2 usage
# =============================================================================
set -euo pipefail

VERSION="2.1.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SELF="$(basename "${BASH_SOURCE[0]}")"
APP="${FLY_APP:-ble-scanner}"
REGION="${FLY_REGION:-iad}"
CREDS="$PROJECT_DIR/.env_creds"
ACTION="deploy"; COLOR=1

usage() { sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,2\}//'; exit 0; }
while [ $# -gt 0 ]; do
  case "$1" in
    deploy|status|logs|db|key|local) ACTION="$1"; shift ;;
    --no-color) COLOR=0; shift ;;
    -V|--version) echo "$SELF $VERSION"; exit 0 ;;
    -h|--help) usage ;;
    *) echo "$SELF: unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

FLY="$(command -v fly || command -v flyctl || true)"
[ -z "$FLY" ] && [ -x "$HOME/.fly/bin/fly" ] && FLY="$HOME/.fly/bin/fly"
[ -n "$FLY" ] || { echo "$SELF: missing tool: fly (flyctl)" >&2; exit 1; }
for bin in sha256sum openssl awk; do
  command -v "$bin" >/dev/null 2>&1 || { echo "$SELF: missing tool: $bin" >&2; exit 1; }
done

[[ -t 1 && -z "${NO_COLOR:-}" ]] || COLOR=0
if [ "$COLOR" = 1 ]; then
  SKY=$'\e[38;5;117m'; GRN=$'\e[32m'; YEL=$'\e[33m'; RED=$'\e[31m'; BLD=$'\e[1m'; RST=$'\e[0m'
else
  SKY=""; GRN=""; YEL=""; RED=""; BLD=""; RST=""
fi
ok()   { printf '   %s%s%s\n' "$GRN" "$*" "$RST"; }
warn() { printf '   %s%s%s\n' "$YEL" "$*" "$RST"; }
bad()  { printf '   %s%s%s\n' "$RED" "$*" "$RST"; }
meta() { printf '   %s%s%s\n' "$SKY" "$*" "$RST"; }

HOST="$(hostname -s 2>/dev/null || hostname)"
RULE='================================================================================'

# --- audit header (house style) ----------------------------------------------------------------
if [ "$ACTION" != "key" ]; then
  echo
  echo "${BLD}${RULE}${RST}"
  echo "${SKY}            BLE-SCANNER RESULTS SERVER (Fly.io) - deploy v${VERSION}${RST}"
  echo "${BLD}${RULE}${RST}"
  printf '  %-12s: %s  by %s (uid %s)   [%s]\n' "Run" "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$(id -un)" "$(id -u)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  printf '  %-12s: %s  (%s %s)\n' "Run from" "$HOST" "$(uname -s)" "$(uname -r)"
  printf '  %-12s: %s v%s  SHA-256 %s\n' "Tool" "$SELF" "$VERSION" "$(sha256sum "${BASH_SOURCE[0]}" | cut -d' ' -f1)"
  printf '  %-12s: %s\n' "flyctl" "$("$FLY" version 2>/dev/null | awk '{print $2}')"
  printf '  %-12s: %s  region %s  https://%s.fly.dev/\n' "App" "$APP" "$REGION" "$APP"
  printf '  %-12s: %s\n' "Action" "$ACTION"
  echo
fi

# --- housekeeping: .claude in the project (never on host mdcws) -------------------------------
if [ -d "$PROJECT_DIR/.claude" ]; then
  if [ "$HOST" = "mdcws" ]; then [ "$ACTION" = "key" ] || meta "host is mdcws - leaving $PROJECT_DIR/.claude in place"
  else rm -rf "$PROJECT_DIR/.claude"; [ "$ACTION" = "key" ] || meta "removed $PROJECT_DIR/.claude"; fi
fi

cd "$SCRIPT_DIR"

load_key() {
  if [ -z "${BLE_API_KEY:-}" ] && [ -f "$CREDS" ]; then
    BLE_API_KEY="$(awk '/^export BLE_API_KEY=/ { sub(/^export BLE_API_KEY=/, ""); gsub(/"/, ""); print; exit }' "$CREDS")"
  fi
  if [ -z "${BLE_API_KEY:-}" ]; then
    BLE_API_KEY="$(openssl rand -hex 16)"
    ( umask 077; printf 'export BLE_API_KEY="%s"\n' "$BLE_API_KEY" >> "$CREDS" )
    chmod 600 "$CREDS"
    warn "generated a new API key and saved it to $CREDS" >&2
  fi
}

ensure_app() {
  if "$FLY" status -a "$APP" >/dev/null 2>&1; then
    ok "app $APP exists"
  else
    "$FLY" apps create "$APP" --org personal
    ok "created app $APP"
  fi
  if "$FLY" volumes list -a "$APP" 2>/dev/null | grep -q 'ble_data'; then
    ok "volume ble_data exists"
  else
    "$FLY" volumes create ble_data -a "$APP" --region "$REGION" --size 1 --yes
    ok "created volume ble_data (1 GB, $REGION)"
  fi
  # Staged so it lands with the deploy below; setting the same value again is harmless.
  printf 'API_KEY=%s\n' "$BLE_API_KEY" | "$FLY" secrets import -a "$APP" --stage >/dev/null
  ok "API_KEY secret staged (key ${BLE_API_KEY:0:4}..., ./deploy.sh key shows it in full)"
}

case "$ACTION" in
  deploy)
    load_key
    ensure_app
    if [ -x "$SCRIPT_DIR/3d-src/build.sh" ]; then
      "$SCRIPT_DIR/3d-src/build.sh" >/dev/null
      ok "built static/3d.html (SHA-256 $(sha256sum "$SCRIPT_DIR/static/3d.html" | cut -c1-12)...)"
    fi
    echo "${SKY}Deploying $APP...${RST}"
    "$FLY" deploy -a "$APP" --ha=false
    echo
    ok "Dashboard : https://$APP.fly.dev/"
    ok "3D view   : https://$APP.fly.dev/3d.html"
    ok "Boards post to https://$APP.fly.dev/api/logs with header X-API-Key"
    ;;
  status) "$FLY" status -a "$APP" ;;
  logs)   exec "$FLY" logs -a "$APP" ;;
  db)     exec "$FLY" ssh console -a "$APP" -C "sqlite3 /data/ble-scanner.db" ;;
  key)    load_key; echo "$BLE_API_KEY" ;;
  local)
    load_key
    command -v go >/dev/null 2>&1 || { bad "go is not installed"; exit 1; }
    CGO_ENABLED=1 go build -o server .
    API_KEY="$BLE_API_KEY" DB_PATH="./ble-scanner.db" exec ./server
    ;;
esac
