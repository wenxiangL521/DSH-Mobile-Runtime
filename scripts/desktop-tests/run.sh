#!/bin/bash
# Headless desktop smoke test. Runs inside the proot guest (see smoke-test.sh)
# against an unpacked DESKTOP=1 root file system.
#
# It checks the desktop packages/files, creates an 8-byte VncAuth password with
# tigervncpasswd -f, starts Xtigervnc :1 on 127.0.0.1:5901 without a GPU render
# node, checks the RFB 003.008 handshake and that only VncAuth is offered, then
# starts startlxqt with no DBUS_SESSION_BUS_ADDRESS and requires startlxqt to
# launch dbus via dbus-launch, keeps lxqt-session/openbox/lxqt-panel alive and
# answers org.freedesktop.DBus.GetId on that new session bus.
#
# Usage: run.sh [result.json]
set -euo pipefail

BASE=$(cd "$(dirname "$0")" && pwd)
RESULT=${1:-$BASE/result.json}
LOGS=$BASE/logs
HOME_DIR=$BASE/home
RUNTIME_DIR=$BASE/run
WRAP=$BASE/wrap
MARKER=$LOGS/dbus-launch.args
VNCPASS=$BASE/vncpasswd
VNC_PORT=5901
DISPLAY_NUM=1

export DSH_DESKTOP_SMOKE_TAG="dsh-desktop-smoke-$$-$(date +%s%N 2>/dev/null || date +%s)"
export HOME=$HOME_DIR
export XDG_RUNTIME_DIR=$RUNTIME_DIR
export DISPLAY=":$DISPLAY_NUM"

rm -rf "$LOGS" "$HOME_DIR" "$RUNTIME_DIR" "$WRAP" "$VNCPASS" "$RESULT"
mkdir -p "$LOGS" "$HOME_DIR" "$RUNTIME_DIR" "$WRAP"
chmod 700 "$RUNTIME_DIR"
mkdir -p /tmp/.X11-unix
chmod 1777 /tmp/.X11-unix 2>/dev/null || true
rm -f /tmp/.X11-unix/X"$DISPLAY_NUM" /tmp/.X"$DISPLAY_NUM"-lock
# Match the App's run bind: D-Bus needs a 32-hex machine-id.
if [ ! -s /etc/machine-id ]; then
  printf '0123456789abcdef0123456789abcdef\n' > /etc/machine-id 2>/dev/null || true
fi
mkdir -p /var/lib/dbus 2>/dev/null || true
if [ ! -s /var/lib/dbus/machine-id ]; then
  cp /etc/machine-id /var/lib/dbus/machine-id 2>/dev/null || true
fi
: > "$LOGS/xtigervnc.log"
: > "$LOGS/lxqt.log"
: > "$LOGS/rfb.log"
: > "$LOGS/dbus-send.log"
: > "$MARKER"
unset DBUS_SESSION_BUS_ADDRESS DBUS_SESSION_BUS_PID

XVNC_PID=
LX_PID=

log() { printf '== %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

proc_env() { # <pid> <name>
  local pid=$1 name=$2 envd line
  [ -r "/proc/$pid/environ" ] || return 0
  envd=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null) || return 0
  while IFS= read -r line; do
    case "$line" in
      "$name="*) printf '%s' "${line#"$name="}"; return 0 ;;
    esac
  done <<< "$envd"
  return 0
}

tagged_pids() {
  local envf pid envd
  for envf in /proc/[0-9]*/environ; do
    [ -r "$envf" ] || continue
    envd=$(tr '\0' '\n' < "$envf" 2>/dev/null) || continue
    case $'\n'"$envd"$'\n' in
      *$'\n'"DSH_DESKTOP_SMOKE_TAG=$DSH_DESKTOP_SMOKE_TAG"$'\n'*)
        pid=${envf#/proc/}
        pid=${pid%/environ}
        if [ "$pid" != "$$" ] && [ "$pid" != "${BASHPID:-}" ]; then
          printf '%s\n' "$pid"
        fi
        ;;
    esac
  done
}

tagged_named() { # <comm>
  local name=$1 pid comm
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    comm=$(cat "/proc/$pid/comm" 2>/dev/null) || continue
    if [ "$comm" = "$name" ]; then
      printf '%s\n' "$pid"
      return 0
    fi
  done < <(tagged_pids)
  return 1
}

dump_logs() {
  local f
  for f in "$LOGS"/*; do
    [ -f "$f" ] || continue
    [ -s "$f" ] || continue
    echo "--- $(basename "$f")" >&2
    tail -n 80 "$f" >&2 || true
  done
}

cleanup() {
  local rc=$? pids i
  trap - EXIT INT TERM HUP
  set +e
  pids=$(tagged_pids || true)
  [ -n "$pids" ] && kill -TERM $pids 2>/dev/null || true
  [ -n "$XVNC_PID" ] && kill -TERM "$XVNC_PID" 2>/dev/null || true
  for i in $(seq 1 20); do
    if [ -z "$(tagged_pids || true)" ] && { [ -z "$XVNC_PID" ] || ! kill -0 "$XVNC_PID" 2>/dev/null; }; then
      break
    fi
    sleep 0.1
  done
  pids=$(tagged_pids || true)
  [ -n "$pids" ] && kill -KILL $pids 2>/dev/null || true
  [ -n "$XVNC_PID" ] && kill -KILL "$XVNC_PID" 2>/dev/null || true
  wait 2>/dev/null || true
  if [ "$rc" -ne 0 ]; then
    echo "desktop smoke failed (exit $rc)" >&2
    dump_logs
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 124' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

log "required binaries"
BINARIES=(Xtigervnc startlxqt openbox lxqt-panel tigervncpasswd dbus-launch dbus-daemon dbus-send node)
declare -A BIN_PATH=()
for b in "${BINARIES[@]}"; do
  p=$(command -v "$b" 2>/dev/null || true)
  [ -n "$p" ] || fail "missing required binary: $b"
  BIN_PATH[$b]=$p
  printf '  %-16s %s\n' "$b" "$p"
done
XTIGERVNC_BIN=${BIN_PATH[Xtigervnc]}
STARTLXQT_BIN=${BIN_PATH[startlxqt]}
TIGERVNCPASSWD_BIN=${BIN_PATH[tigervncpasswd]}
DBUS_LAUNCH_BIN=${BIN_PATH[dbus-launch]}
DBUS_SEND_BIN=${BIN_PATH[dbus-send]}
NODE_BIN=${BIN_PATH[node]}

log "desktop files, icons, fonts and Qt SVG icon engine"
BREEZE=/usr/share/icons/breeze
[ -s "$BREEZE/index.theme" ] || fail "missing $BREEZE/index.theme"
SVG=$(find "$BREEZE" -type f -name '*.svg' -print -quit 2>/dev/null || true)
[ -n "$SVG" ] || fail "no SVG icon found under $BREEZE"
for font in /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf /usr/share/fonts/truetype/wqy/wqy-zenhei.ttc; do
  [ -s "$font" ] || fail "missing font file: $font"
done
QSVG=
for p in /usr/lib/*/qt6/plugins/iconengines/libqsvgicon.so /usr/lib/qt6/plugins/iconengines/libqsvgicon.so; do
  if [ -f "$p" ]; then QSVG=$p; break; fi
done
[ -n "$QSVG" ] || fail "missing Qt SVG icon engine libqsvgicon.so"

BASE_ID=$("$NODE_BIN" -p "require('/opt/dsh-runtime/base.json').baseId" 2>/dev/null || true)
if [ -n "${DSH_DESKTOP_EXPECT_BASE_ID:-}" ]; then
  # The feature smoke test runs this script on the minimal base plus the feature
  # overlay, where base.json still carries the minimal base id.
  [ "$BASE_ID" = "$DSH_DESKTOP_EXPECT_BASE_ID" ] || \
    fail "base.json baseId '$BASE_ID' does not match the expected base '$DSH_DESKTOP_EXPECT_BASE_ID'"
else
  case "$BASE_ID" in
    *-desktop) ;;
    *) fail "desktop base.json baseId does not end with -desktop: '$BASE_ID'" ;;
  esac
fi
printf '  breeze=%s svg=%s\n  fonts=ok qsvgicon=%s\n  baseId=%s\n' "$BREEZE/index.theme" "$SVG" "$QSVG" "$BASE_ID"

log "generating VNC password file with tigervncpasswd -f"
printf 'dshsmoke\n' | "$TIGERVNCPASSWD_BIN" -f > "$VNCPASS" || fail "tigervncpasswd -f failed"
chmod 600 "$VNCPASS"
PASS_BYTES=$(stat -c %s "$VNCPASS" 2>/dev/null || echo 0)
[ "$PASS_BYTES" = "8" ] || fail "VNC password file has $PASS_BYTES bytes, expected 8"

log "starting Xtigervnc :$DISPLAY_NUM on 127.0.0.1:$VNC_PORT (VncAuth, no render node)"
"$XTIGERVNC_BIN" ":$DISPLAY_NUM" \
  -localhost yes \
  -interface 127.0.0.1 \
  -rfbport "$VNC_PORT" \
  -PasswordFile "$VNCPASS" \
  -SecurityTypes VncAuth \
  -desktop DSH-Smoke \
  -geometry 1024x768 \
  -depth 24 \
  -nolisten tcp \
  -rendernode '' \
  >"$LOGS/xtigervnc.log" 2>&1 &
XVNC_PID=$!

deadline=$((SECONDS + 30))
while [ ! -S /tmp/.X11-unix/X"$DISPLAY_NUM" ]; do
  kill -0 "$XVNC_PID" 2>/dev/null || fail "Xtigervnc exited before creating display :$DISPLAY_NUM"
  [ "$SECONDS" -lt "$deadline" ] || fail "Xtigervnc did not create display :$DISPLAY_NUM in 30s"
  sleep 0.1
done

log "checking RFB 003.008 handshake and VncAuth-only security types"
if ! RFB_OUT=$(RFB_WAIT_MS=20000 "$NODE_BIN" "$BASE/rfb.mjs" 127.0.0.1 "$VNC_PORT" 2>"$LOGS/rfb.log"); then
  fail "RFB handshake/VncAuth check failed"
fi
printf '  %s\n' "$RFB_OUT"
kill -0 "$XVNC_PID" 2>/dev/null || fail "Xtigervnc is not running after the RFB check"

cat > "$WRAP/dbus-launch" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" >> "$MARKER"
exec "$DBUS_LAUNCH_BIN" "\$@"
EOF
chmod 755 "$WRAP/dbus-launch"

log "starting startlxqt without a session bus (DBUS_SESSION_BUS_ADDRESS unset)"
env -u DBUS_SESSION_BUS_ADDRESS -u DBUS_SESSION_BUS_PID \
  HOME="$HOME_DIR" XDG_RUNTIME_DIR="$RUNTIME_DIR" DISPLAY=":$DISPLAY_NUM" \
  QT_QPA_PLATFORM=xcb LIBGL_ALWAYS_SOFTWARE=1 \
  PATH="$WRAP:$PATH" \
  "$STARTLXQT_BIN" >"$LOGS/lxqt.log" 2>&1 &
LX_PID=$!

LXQT_SESSION_PID=
OPENBOX_PID=
PANEL_PID=
BUS_ADDRESS=
deadline=$((SECONDS + 60))
while :; do
  kill -0 "$LX_PID" 2>/dev/null || fail "startlxqt exited before the session was ready"
  if [ -z "$LXQT_SESSION_PID" ]; then
    LXQT_SESSION_PID=$(tagged_named lxqt-session || true)
  fi
  if [ -z "$BUS_ADDRESS" ] && [ -n "$LXQT_SESSION_PID" ]; then
    BUS_ADDRESS=$(proc_env "$LXQT_SESSION_PID" DBUS_SESSION_BUS_ADDRESS)
  fi
  if [ -z "$BUS_ADDRESS" ]; then
    BUS_ADDRESS=$(proc_env "$LX_PID" DBUS_SESSION_BUS_ADDRESS)
  fi
  if [ -z "$OPENBOX_PID" ]; then
    OPENBOX_PID=$(tagged_named openbox || true)
  fi
  if [ -z "$PANEL_PID" ]; then
    PANEL_PID=$(tagged_named lxqt-panel || true)
  fi
  if [ -n "$LXQT_SESSION_PID" ] && [ -n "$BUS_ADDRESS" ] && [ -s "$MARKER" ] \
     && [ -n "$OPENBOX_PID" ] && [ -n "$PANEL_PID" ]; then
    break
  fi
  [ "$SECONDS" -lt "$deadline" ] || fail "LXQt session not ready in 60s (session=${LXQT_SESSION_PID:-none} bus=${BUS_ADDRESS:+set} openbox=${OPENBOX_PID:-none} panel=${PANEL_PID:-none} dbus-launch-marker=$(wc -c < "$MARKER"))"
  sleep 0.2
done

log "checking that startlxqt launched dbus-launch"
DBUS_LAUNCH_ARGS=$(cat "$MARKER")
[ -n "$DBUS_LAUNCH_ARGS" ] || fail "startlxqt did not invoke dbus-launch"
case "$DBUS_LAUNCH_ARGS" in
  *--sh-syntax*--exit-with-session*) ;;
  *) fail "startlxqt called dbus-launch without --sh-syntax --exit-with-session: $DBUS_LAUNCH_ARGS" ;;
esac
printf '  dbus-launch args: %s\n' "$DBUS_LAUNCH_ARGS"
printf '  session bus: %s\n' "$BUS_ADDRESS"

log "calling org.freedesktop.DBus.GetId on the new session bus with dbus-send"
ID=
deadline=$((SECONDS + 10))
while :; do
  ID_OUT=
  if ID_OUT=$(DBUS_SESSION_BUS_ADDRESS="$BUS_ADDRESS" "$DBUS_SEND_BIN" --session --print-reply \
      --dest=org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.GetId 2>>"$LOGS/dbus-send.log"); then
    if [[ "$ID_OUT" =~ ([0-9a-f]{32}) ]]; then
      ID=${BASH_REMATCH[1]}
      break
    fi
  fi
  [ "$SECONDS" -lt "$deadline" ] || fail "dbus-send GetId did not return a 32-hex bus id"
  sleep 0.2
done
printf '  bus id: %s\n' "$ID"

sleep 0.5
kill -0 "$XVNC_PID" 2>/dev/null || fail "Xtigervnc exited during the desktop session"
LXQT_SESSION_PID=$(tagged_named lxqt-session || true)
[ -n "$LXQT_SESSION_PID" ] || fail "lxqt-session is not running"
OPENBOX_PID=$(tagged_named openbox || true)
[ -n "$OPENBOX_PID" ] || fail "openbox is not running"
PANEL_PID=$(tagged_named lxqt-panel || true)
[ -n "$PANEL_PID" ] || fail "lxqt-panel is not running"
printf '  lxqt-session=%s openbox=%s lxqt-panel=%s xtigervnc=%s\n' \
  "$LXQT_SESSION_PID" "$OPENBOX_PID" "$PANEL_PID" "$XVNC_PID"

cat > "$RESULT" <<'EOF'
{
  "ran": true,
  "binaries": true,
  "breezeIcons": true,
  "fonts": true,
  "qsvgIcon": true,
  "vncPasswordFile": true,
  "vncHandshake": true,
  "vncAuthOnly": true,
  "dbusViaLaunch": true,
  "lxqtSessionAlive": true,
  "openboxAlive": true,
  "lxqtPanelAlive": true,
  "dbusGetId": true,
  "passed": true
}
EOF
log "headless desktop smoke passed"
