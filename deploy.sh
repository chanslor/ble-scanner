#!/usr/bin/env bash
# =============================================================================
#  deploy.sh  -  build and flash the BLE Security Scanner to an ESP32-3248S035
#  Version : 2.0.0   Date: 2026-12-13   Author: Michael Chanslor
#  Purpose : Compiles ble-scanner.ino for the ESP32-3248S035 (C or R) cheap
#            yellow board (ST7796 480x320, huge_app partition) and uploads it
#            over USB serial. The TFT_eSPI display setup is passed as compiler
#            flags (USER_SETUP_LOADED), so the shared
#            ~/Arduino/libraries/TFT_eSPI/User_Setup.h is neither read nor
#            changed, and other projects that use it keep working.
#  Audit   : house header with the version + SHA-256 of this script and of
#            ble-scanner.ino, the firmware version (FW_VERSION), library
#            versions, and the chip on the port. .claude in the repo
#            directory is removed (never on host mdcws).
#  Usage   : ./deploy.sh [deploy]       # compile + upload (default)
#            ./deploy.sh compile        # compile only
#            ./deploy.sh upload         # upload the last build only
#            ./deploy.sh monitor        # serial monitor (run in your own terminal)
#            ./deploy.sh --no-color | --version | --help
#  Env     : DEPLOY_PORT (auto: first /dev/ttyUSB* or /dev/ttyACM*),
#            DEPLOY_FQBN (esp32:esp32:esp32:PartitionScheme=huge_app),
#            DEPLOY_BAUD (115200), DEPLOY_SPI_HZ (80000000), NO_COLOR
#  Exit    : 0 success  |  1 a problem  |  2 usage
# =============================================================================
set -euo pipefail

VERSION="2.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$(basename "${BASH_SOURCE[0]}")"
SKETCH="ble-scanner.ino"
FQBN="${DEPLOY_FQBN:-esp32:esp32:esp32:PartitionScheme=huge_app}"
BAUD="${DEPLOY_BAUD:-115200}"
SPI_HZ="${DEPLOY_SPI_HZ:-80000000}"
PORT="${DEPLOY_PORT:-}"
BUILD_DIR="$SCRIPT_DIR/build"
ACTION="deploy"; COLOR=1

usage() { sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,2\}//'; exit 0; }
while [ $# -gt 0 ]; do
  case "$1" in
    deploy|compile|upload|monitor) ACTION="$1"; shift ;;
    --no-color) COLOR=0; shift ;;
    -V|--version) echo "$SELF $VERSION"; exit 0 ;;
    -h|--help) usage ;;
    *) echo "$SELF: unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done
for bin in arduino-cli sha256sum awk; do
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

# --- TFT_eSPI setup for ESP32-3248S035 (ST7796, HSPI) as compiler flags -------------------------
TFT_FLAGS="-DUSER_SETUP_LOADED=1 -DST7796_DRIVER=1 -DTFT_WIDTH=320 -DTFT_HEIGHT=480 \
-DTFT_MISO=12 -DTFT_MOSI=13 -DTFT_SCLK=14 -DTFT_CS=15 -DTFT_DC=2 -DTFT_RST=-1 \
-DTFT_BL=27 -DTFT_BACKLIGHT_ON=HIGH -DUSE_HSPI_PORT=1 \
-DSPI_FREQUENCY=${SPI_HZ} -DSPI_READ_FREQUENCY=20000000 -DSPI_TOUCH_FREQUENCY=2500000 \
-DLOAD_GLCD=1 -DLOAD_FONT2=1 -DLOAD_FONT4=1 -DLOAD_FONT6=1 -DLOAD_FONT7=1 -DLOAD_FONT8=1 \
-DLOAD_GFXFF=1 -DSMOOTH_FONT=1"

# --- facts for the header ---------------------------------------------------------------------
HOST="$(hostname -s 2>/dev/null || hostname)"
RULE='================================================================================'
fw_ver() { awk -F'"' '/^#define FW_VERSION/ { print $2; exit }' "$SCRIPT_DIR/$SKETCH" 2>/dev/null || true; }
lib_ver() { arduino-cli lib list 2>/dev/null | awk -v n="$1" '$1==n { print $2; exit }'; }
find_port() {
  [ -n "$PORT" ] && { [ -e "$PORT" ] || { bad "DEPLOY_PORT=$PORT does not exist"; exit 1; }; return; }
  for p in /dev/ttyUSB* /dev/ttyACM*; do [ -e "$p" ] && { PORT="$p"; return; }; done
  bad "no USB serial device found (plug the board in, or set DEPLOY_PORT)"; exit 1
}
FW="$(fw_ver)"

# --- audit header (house style) ----------------------------------------------------------------
echo
echo "${BLD}${RULE}${RST}"
echo "${SKY}            BLE SECURITY SCANNER (ESP32-3248S035) - deploy v${VERSION}${RST}"
echo "${BLD}${RULE}${RST}"
printf '  %-12s: %s  by %s (uid %s)   [%s]\n' "Run" "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$(id -un)" "$(id -u)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
printf '  %-12s: %s  (%s %s)\n' "Run from" "$HOST" "$(uname -s)" "$(uname -r)"
printf '  %-12s: %s v%s  SHA-256 %s\n' "Tool" "$SELF" "$VERSION" "$(sha256sum "${BASH_SOURCE[0]}" | cut -d' ' -f1)"
printf '  %-12s: %s fw %s  SHA-256 %s\n' "Firmware" "$SKETCH" "${FW:-?}" "$(sha256sum "$SCRIPT_DIR/$SKETCH" | cut -d' ' -f1)"
printf '  %-12s: TFT_eSPI %s, NimBLE-Arduino %s, ArduinoJson %s, %s\n' "Libraries" \
  "$(lib_ver TFT_eSPI)" "$(lib_ver NimBLE-Arduino)" "$(lib_ver ArduinoJson)" "$(arduino-cli version 2>/dev/null | awk '{print $1" "$3}')"
printf '  %-12s: %s\n' "Board" "$FQBN"
printf '  %-12s: ST7796 480x320 on HSPI @ %s Hz (flags; shared User_Setup.h untouched)\n' "Display" "$SPI_HZ"
printf '  %-12s: %s\n' "Action" "$ACTION"
echo

# --- housekeeping: .claude in the repo directory (never on host mdcws) ------------------------
if [ -d "$SCRIPT_DIR/.claude" ]; then
  if [ "$HOST" = "mdcws" ]; then meta "host is mdcws - leaving $SCRIPT_DIR/.claude in place"
  else rm -rf "$SCRIPT_DIR/.claude"; meta "removed $SCRIPT_DIR/.claude"; fi
fi
[ -f "$SCRIPT_DIR/secrets.h" ] || { bad "secrets.h missing - copy secrets.h.example to secrets.h and fill it in"; exit 1; }

compile() {
  echo "${SKY}Compiling ${SKETCH} (fw ${FW:-?})...${RST}"
  arduino-cli compile --build-path "$BUILD_DIR" --fqbn "$FQBN" \
    --build-property "compiler.cpp.extra_flags=$TFT_FLAGS" \
    --build-property "compiler.c.extra_flags=$TFT_FLAGS" \
    "$SCRIPT_DIR"
  [ -f "$BUILD_DIR/$SKETCH.bin" ] && ok "built $SKETCH.bin ($(du -h "$BUILD_DIR/$SKETCH.bin" | cut -f1))"
}

upload() {
  find_port
  [ -f "$BUILD_DIR/$SKETCH.bin" ] || { bad "no build found - run ./deploy.sh compile first"; exit 1; }
  echo "${SKY}Uploading to ${PORT}...${RST}"
  arduino-cli upload -p "$PORT" --fqbn "$FQBN" --input-dir "$BUILD_DIR" "$SCRIPT_DIR"
  ok "flashed fw ${FW:-?} to $PORT"
}

case "$ACTION" in
  compile) compile ;;
  upload)  upload ;;
  monitor) find_port; meta "serial monitor on $PORT @ $BAUD (Ctrl+C to exit)"
           exec arduino-cli monitor -p "$PORT" -c "baudrate=$BAUD" ;;
  deploy)  compile; upload; echo; ok "deploy complete - run ./deploy.sh monitor in another terminal to watch it boot" ;;
esac
