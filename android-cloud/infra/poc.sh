#!/usr/bin/env bash
# Phase 1 proof of concept: can this server run a real Android (Redroid)?
#
#   sudo bash poc.sh check              read-only compatibility report
#   sudo bash poc.sh boot               install what is missing, boot Android, verify it
#   sudo bash poc.sh install <file.apk> install and launch a real APK
#   sudo bash poc.sh status             report on the running device
#   sudo bash poc.sh stop               stop the device, keep its data
#
# It only touches the container and volume named below. ADB is bound to
# 127.0.0.1 and must never be exposed publicly.
set -Eeuo pipefail

NAME=android-cloud-poc
VOLUME=android-cloud-poc-data
IMAGE=${IMAGE:-redroid/redroid:13.0.0-latest}
ADB_PORT=${ADB_PORT:-5555}
MEMORY_GB=${MEMORY_GB:-5}
CPUS=${CPUS:-3}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-240}
MIN_DISK_GB=15
OUT_DIR=${OUT_DIR:-/root/android-cloud-poc}

ok()   { printf '  [ok]   %s\n' "$*"; }
warn() { printf '  [warn] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAILED=1; }
die()  { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }
FAILED=0

need_root() { [ "$(id -u)" -eq 0 ] || die "run this with sudo or as root"; }
droid()     { docker exec "$NAME" "$@"; }
prop()      { droid getprop "$1" 2>/dev/null | tr -d '\r'; }
exists()    { docker container inspect "$NAME" >/dev/null 2>&1; }
running()   { [ "$(docker container inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ]; }
require_running() { command -v docker >/dev/null || die "Docker is not installed; run: boot"
                    running || die "the Android device is not running; run: boot"; }

binder_state() {
  if grep -qw binder /proc/filesystems || [ -e /dev/binder ]; then echo loaded
  elif modinfo binder_linux >/dev/null 2>&1; then echo available
  else echo missing; fi
}

check() {
  FAILED=0
  echo "Host"
  # shellcheck disable=SC1091
  echo "  $(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r), $(nproc) CPUs"
  [ "$(uname -m)" = x86_64 ] && ok "x86_64" || bad "unsupported architecture: $(uname -m)"
  if grep -qw sse4_2 /proc/cpuinfo && grep -qw ssse3 /proc/cpuinfo; then
    ok "CPU has the instructions Android needs"
  else bad "CPU lacks SSE4.2 or SSSE3"; fi
  local mem disk
  mem=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  disk=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
  if [ "$mem" -ge "$MEMORY_GB" ]; then ok "${mem} GB RAM available"
  elif running; then ok "${mem} GB RAM available (device already running)"
  else bad "${mem} GB RAM available, need ${MEMORY_GB}"; fi
  [ "$disk" -ge "$MIN_DISK_GB" ] && ok "${disk} GB disk free" || bad "${disk} GB disk free, need ${MIN_DISK_GB}"

  echo "Kernel"
  case $(binder_state) in
    loaded)    ok "binder driver is loaded" ;;
    available) ok "binder driver is available, not loaded yet" ;;
    missing)   bad "no binder_linux module for kernel $(uname -r)" ;;
  esac

  echo "Software"
  if command -v docker >/dev/null; then
    docker info >/dev/null 2>&1 && ok "Docker is running" || bad "Docker is installed but not responding"
  else warn "Docker is not installed; 'boot' will install it"; fi
  if ! running && [ -n "$(ss -Hltn "sport = :$ADB_PORT" 2>/dev/null)" ]; then
    bad "port $ADB_PORT is in use; choose another with ADB_PORT=5556"
  else ok "port $ADB_PORT is available"; fi

  if [ "$FAILED" -eq 0 ]; then echo "RESULT: this server can attempt an Android boot"
  else echo "RESULT: fix the [FAIL] lines first"; return 1; fi
}

install_docker() {
  command -v docker >/dev/null && return
  echo "Installing Docker from the Ubuntu repository"
  # NEEDRESTART_MODE=l: only list services, never restart unrelated ones.
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
  apt-get update -q
  apt-get install -y -q --no-install-recommends docker.io
  systemctl enable --now docker
}

load_binder() {
  [ "$(binder_state)" = loaded ] || modprobe binder_linux || die "could not load binder_linux"
  [ "$(binder_state)" = loaded ] || die "binder_linux loaded but the driver did not appear"
}

show_failure() {
  echo "--- container state"; docker container inspect -f '{{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' "$NAME" || true
  echo "--- container log";   docker logs --tail 30 "$NAME" 2>&1 || true
  echo "--- android errors";  running && { timeout 15 docker exec "$NAME" logcat -d -b all '*:F' 2>&1 | tail -30 || true; }
  echo "--- kernel log";      dmesg -T 2>/dev/null | grep -iE 'binder|init:|oom' | tail -20 || true
}

boot() {
  need_root
  check || die "compatibility check did not pass"
  install_docker
  load_binder
  if ! exists; then
    echo "Downloading $IMAGE"
    docker pull -q "$IMAGE" || die "could not download $IMAGE"
    # Redroid requires --privileged: install only APKs you trust.
    docker run -d --privileged --name "$NAME" \
      --memory "${MEMORY_GB}g" --memory-swap "${MEMORY_GB}g" --cpus "$CPUS" \
      -v "$VOLUME:/data" -p "127.0.0.1:$ADB_PORT:5555" "$IMAGE" \
      androidboot.redroid_width=720 androidboot.redroid_height=1280 \
      androidboot.redroid_dpi=320 androidboot.redroid_fps=30 \
      androidboot.redroid_gpu_mode=guest androidboot.use_memfd=true >/dev/null
  elif ! running; then docker start "$NAME" >/dev/null; fi

  echo "Waiting for Android to finish booting (limit ${BOOT_TIMEOUT}s)"
  local start=$SECONDS
  until [ "$(prop sys.boot_completed || true)" = 1 ]; do
    running || { show_failure; die "the Android container stopped during boot"; }
    [ $((SECONDS - start)) -lt "$BOOT_TIMEOUT" ] || { show_failure; die "Android did not boot in time"; }
    sleep 2
  done
  echo "Android reported boot complete after $((SECONDS - start))s"
  # Load the driver after a reboot only now that it is known to work.
  echo binder_linux > /etc/modules-load.d/android-cloud.conf
  sleep 5
  status
}

status() {
  need_root; require_running
  FAILED=0
  echo "Android device"
  [ "$(prop sys.boot_completed)" = 1 ] && ok "booted: Android $(prop ro.build.version.release), API $(prop ro.build.version.sdk)" || bad "not fully booted"
  echo "  app processor types: $(prop ro.product.cpu.abilist)"
  grep -q arm <<<"$(prop ro.product.cpu.abilist)" && ok "ARM apps have a translation layer" || warn "no ARM support in this image"

  # Collect first: grep -q on a live pipe can trip pipefail.
  local pkgs cams loc shot
  pkgs=$(droid pm list packages)
  grep -q com.google.android.gms <<<"$pkgs" && ok "Google Play services present" || warn "no Google Play services (expected)"
  cams=$(droid dumpsys media.camera 2>/dev/null | grep -i 'number of camera devices' || true)
  echo "  camera: ${cams:-no camera service information}"
  loc=$(droid dumpsys location 2>/dev/null | grep -iE '^ *(gps|network|fused|passive) provider' | tr -s ' ' | tr '\n' ';' || true)
  echo "  location: ${loc:-no providers reported}"
  droid ping -c1 -W3 1.1.1.1 >/dev/null 2>&1 && ok "internet works inside Android" || warn "no ping reply inside Android"

  mkdir -p "$OUT_DIR"; shot=$OUT_DIR/screen.png
  if droid screencap -p > "$shot" && [ "$(head -c 4 "$shot" | tail -c 3)" = PNG ]; then
    ok "real screenshot saved: $shot ($(stat -c %s "$shot") bytes)"
  else bad "could not capture the Android screen"; fi
  echo "  memory used: $(docker stats --no-stream --format '{{.MemUsage}}, CPU {{.CPUPerc}}' "$NAME")"
  [ "$FAILED" -eq 0 ] && echo "RESULT: Android is running" || { echo "RESULT: problems found"; return 1; }
}

install_apk() {
  need_root; require_running
  local apk=${1:-} before after pkg result remote=/data/local/tmp/upload.apk
  [ -f "$apk" ] || die "usage: poc.sh install <file.apk>"
  [ "$(head -c 2 "$apk")" = PK ] || die "$apk is not an APK file"
  before=$(droid pm list packages -3 | sort)
  docker exec -i "$NAME" sh -c "cat > $remote" < "$apk"
  # Android's own installer verifies the signature; its message is shown as is.
  result=$(droid pm install -r "$remote" 2>&1) || true
  droid rm -f "$remote"
  echo "Android said: $result"
  grep -qx Success <<<"$(tr -d '\r' <<<"$result")" || die "Android rejected the APK"
  after=$(droid pm list packages -3 | sort)
  pkg=$(comm -13 <(echo "$before") <(echo "$after") | head -1 | cut -d: -f2 | tr -d '\r')
  [ -n "$pkg" ] || { echo "RESULT: updated an app that was already installed"; return; }
  echo "Installed package: $pkg"
  droid monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || die "$pkg has no launchable screen"
  sleep 8
  mkdir -p "$OUT_DIR"; droid screencap -p > "$OUT_DIR/app.png"
  [ -n "$(droid pidof "$pkg" || true)" ] || { droid logcat -d -b crash | tail -40; die "$pkg closed after launch"; }
  echo "RESULT: $pkg is installed and running; screenshot: $OUT_DIR/app.png"
}

stop() { need_root; require_running; docker stop -t 30 "$NAME" >/dev/null; echo "Stopped; data kept in volume $VOLUME"; }

case ${1:-} in
  check)   check ;;
  boot)    boot ;;
  status)  status ;;
  install) install_apk "${2:-}" ;;
  stop)    stop ;;
  *) sed -n '2,11p' "$0"; exit 2 ;;
esac
