#!/usr/bin/env bash
# Headless desktop smoke test for the desktop feature combination: the minimal
# base archive with the final feature archive unpacked over it, in the same
# order the app installs them (minimal base, then the feature layer). The
# archives are extracted into a fresh directory; the archives themselves are
# only read.
#
# Runs as root inside a privileged Linux container (or on a root host): it
# chroots into the combined tree with /proc, /sys and /dev mounted and runs
# scripts/desktop-tests/run.sh, which checks the desktop binaries, Breeze SVG
# icons, fonts, Qt SVG icon engine, tigervncpasswd, Xtigervnc VncAuth RFB
# handshake, startlxqt + dbus-launch + openbox/lxqt-panel and dbus-send GetId.
#
# Usage: feature-smoke.sh <abi: arm64-v8a|x86_64> <minimal-layers-dir> <feature-dir> [<out-dir>]
#   <minimal-layers-dir> holds layers-<abi>.json and the base archive named there.
#   <feature-dir> holds features-<abi>.json and the feature archive named there.
#   <out-dir> (defaults to <feature-dir>) receives:
#     feature-smoke-<abi>.txt              transcript of the smoke run
#     feature-smoke-<abi>.json             result with every run.sh check
#     feature-smoke-logs-<abi>/            xtigervnc.log, lxqt.log, rfb.log,
#                                          dbus-send.log, dbus-launch.args
#
# Set FEATURE_SMOKE_WORK to choose the scratch directory (default: mktemp -d).
# The scratch rootfs, mounts and any remaining processes are cleaned up on exit.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  echo "Usage: feature-smoke.sh <abi> <minimal-layers-dir> <feature-dir> [<out-dir>]" >&2
  exit 2
fi
ABI=$1
MIN_DIR=$(realpath "$2" 2>/dev/null) || fail "minimal layers dir not found: $2"
FEAT_DIR=$(realpath "$3" 2>/dev/null) || fail "feature dir not found: $3"
OUT=$(realpath -m "${4:-$3}")

case $ABI in
  arm64-v8a) DEBARCH=arm64 ;;
  x86_64) DEBARCH=amd64 ;;
  *) fail "unknown abi $ABI" ;;
esac
[ "$(id -u)" = "0" ] || fail "feature-smoke.sh must run as root (needs chroot and mounts)"
if command -v dpkg >/dev/null 2>&1; then
  [ "$(dpkg --print-architecture)" = "$DEBARCH" ] || fail "run this on a $DEBARCH host/container"
fi

CREATED_WORK=0
if [ -n "${FEATURE_SMOKE_WORK:-}" ]; then
  WORK=$(realpath -m "$FEATURE_SMOKE_WORK")
  case $WORK in
    /) fail "FEATURE_SMOKE_WORK must not be /" ;;
  esac
else
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsh-feature-smoke.XXXXXX")
  CREATED_WORK=1
fi
R=$WORK/rootfs
SMOKE_TXT=$OUT/feature-smoke-$ABI.txt
RESULT_JSON=$OUT/feature-smoke-$ABI.json
LOGS_OUT=$OUT/feature-smoke-logs-$ABI
MOUNTED_PROC=0
MOUNTED_SYS=0
MOUNTED_DEV=0

meta() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$WORK/meta.json" "$1"; }

mounts_remaining() {
  local target=$1 src mp rest
  while read -r src mp rest; do
    [ "$mp" = "$target" ] && return 0
    case $mp in
      "$target"/*) return 0 ;;
    esac
  done < /proc/mounts
  return 1
}

kill_chroot_procs() {
  local want pid p root
  local pids=()
  want=$(readlink -f "$R" 2>/dev/null || true)
  [ -n "$want" ] || return 0
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    [ "$pid" != "$$" ] || continue
    root=$(readlink "$p/root" 2>/dev/null || true)
    root=${root% (deleted)}
    if [ -n "$root" ] && [ "$root" = "$want" ]; then
      pids+=("$pid")
    fi
  done
  [ "${#pids[@]}" -gt 0 ] || return 0
  kill -TERM "${pids[@]}" 2>/dev/null || true
  local i alive
  for i in 1 2 3 4 5 6 7 8 9 10; do
    alive=0
    for pid in "${pids[@]}"; do
      if [ -d "/proc/$pid" ] && kill -0 "$pid" 2>/dev/null; then
        alive=1
      fi
    done
    [ "$alive" = 0 ] && return 0
    sleep 0.1
  done
  for pid in "${pids[@]}"; do
    [ -d "/proc/$pid" ] || continue
    root=$(readlink "/proc/$pid/root" 2>/dev/null || true)
    root=${root% (deleted)}
    if [ "$root" = "$want" ]; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  return 0
}

cleanup_mounts() {
  set +e
  if [ "$MOUNTED_DEV" = "1" ]; then
    umount -R "$R/dev" 2>/dev/null || umount -R -l "$R/dev" 2>/dev/null || true
    MOUNTED_DEV=0
  fi
  if [ "$MOUNTED_SYS" = "1" ]; then
    umount "$R/sys" 2>/dev/null || umount -l "$R/sys" 2>/dev/null || true
    MOUNTED_SYS=0
  fi
  if [ "$MOUNTED_PROC" = "1" ]; then
    umount "$R/proc" 2>/dev/null || umount -l "$R/proc" 2>/dev/null || true
    MOUNTED_PROC=0
  fi
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM HUP
  set +e
  kill_chroot_procs
  cleanup_mounts
  if mounts_remaining "$R/dev" || mounts_remaining "$R/sys" || mounts_remaining "$R/proc"; then
    echo "warning: mounts remain under $R; leaving $WORK in place" >&2
  elif [ "$CREATED_WORK" = "1" ]; then
    rm -rf "$WORK"
  else
    rm -rf "$R" "$WORK/meta.json" "$WORK/desktop-result.json"
    rmdir "$WORK" 2>/dev/null || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 124' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

mkdir -p "$WORK" "$OUT"
rm -f "$SMOKE_TXT" "$RESULT_JSON"
rm -rf "$LOGS_OUT"
mkdir -p "$LOGS_OUT"

# Validate the final artifacts against their metadata before touching anything.
# The base archive must be the exact base the feature pins via requiresBase.
python3 - "$MIN_DIR" "$FEAT_DIR" "$ABI" "$WORK/meta.json" <<'PY'
import hashlib, json, os, sys

min_dir, feat_dir, abi, out = sys.argv[1:5]
debarch = {"arm64-v8a": "arm64", "x86_64": "amd64"}[abi]

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

layers_path = os.path.join(min_dir, f"layers-{abi}.json")
feature_doc_path = os.path.join(feat_dir, f"features-{abi}.json")
if not os.path.isfile(layers_path):
    raise SystemExit(f"missing minimal base metadata: {layers_path}")
if not os.path.isfile(feature_doc_path):
    raise SystemExit(f"missing feature metadata: {feature_doc_path}")
layers = json.load(open(layers_path))
feature = json.load(open(feature_doc_path))
if layers.get("abi") != abi or layers.get("debianArch") != debarch:
    raise SystemExit(f"minimal base metadata is not {abi}/{debarch}")
base = layers.get("base") or {}
base_file = base.get("file")
if not isinstance(base_file, str) or os.path.basename(base_file) != base_file:
    raise SystemExit(f"invalid minimal base file name: {base_file!r}")
base_tar = os.path.join(min_dir, base_file)
if not os.path.isfile(base_tar):
    raise SystemExit(f"minimal base archive missing: {base_tar}")
if os.path.getsize(base_tar) != base.get("size"):
    raise SystemExit("minimal base archive size differs from layers json")
base_sha = sha256(base_tar)
if base_sha != base.get("sha256"):
    raise SystemExit("minimal base archive sha256 differs from layers json")
if feature.get("abi") != abi or feature.get("feature") != "desktop" or feature.get("name") != "desktop":
    raise SystemExit(f"feature metadata is not the {abi} desktop feature")
if feature.get("baseId") != base.get("id"):
    raise SystemExit("feature baseId differs from the minimal base id")
expected_requires = f"{base.get('id')}-{base_sha[:12]}"
if feature.get("requiresBase") != expected_requires:
    raise SystemExit(f"feature requiresBase {feature.get('requiresBase')!r} != {expected_requires!r}")
feature_file = feature.get("file")
if not isinstance(feature_file, str) or os.path.basename(feature_file) != feature_file:
    raise SystemExit(f"invalid feature file name: {feature_file!r}")
feature_tar = os.path.join(feat_dir, feature_file)
if not os.path.isfile(feature_tar):
    raise SystemExit(f"feature archive missing: {feature_tar}")
if os.path.getsize(feature_tar) != feature.get("size"):
    raise SystemExit("feature archive size differs from features json")
feature_sha = sha256(feature_tar)
if feature_sha != feature.get("sha256"):
    raise SystemExit("feature archive sha256 differs from features json")
if feature.get("id") != f"desktop-{feature_sha[:12]}":
    raise SystemExit("feature id differs from the feature archive sha256")
json.dump({
    "baseTar": base_tar, "baseFile": base_file, "baseSha256": base_sha, "baseId": base["id"],
    "featureTar": feature_tar, "featureFile": feature_file, "featureSha256": feature_sha,
    "featureId": feature["id"], "requiresBase": feature["requiresBase"],
}, open(out, "w"), indent=2)
PY

BASE_TAR=$(meta baseTar)
BASE_FILE=$(meta baseFile)
BASE_SHA=$(meta baseSha256)
BASE_ID=$(meta baseId)
FEATURE_TAR=$(meta featureTar)
FEATURE_FILE=$(meta featureFile)
FEATURE_SHA=$(meta featureSha256)
FEATURE_ID=$(meta featureId)

log() { printf '== %s\n' "$*"; }
log "unpack minimal base + feature archive into $R"
mkdir -p "$R"
zstd -dc --long=27 "$BASE_TAR" | tar --extract --file=- --directory="$R" \
  --numeric-owner --same-owner --preserve-permissions
zstd -dc --long=27 "$FEATURE_TAR" | tar --extract --file=- --directory="$R" \
  --numeric-owner --same-owner --preserve-permissions

log "mount /proc, /sys and /dev in the chroot"
mkdir -p "$R/proc" "$R/sys" "$R/dev" "$R/tmp"
mount -t proc proc "$R/proc"
MOUNTED_PROC=1
mount -t sysfs sysfs "$R/sys"
MOUNTED_SYS=1
mount --rbind /dev "$R/dev"
MOUNTED_DEV=1

DT=$R/tmp/desktop-tests
rm -rf "$DT"
mkdir -p "$DT/logs"
cp "$HERE/run.sh" "$HERE/rfb.mjs" "$DT/"
chmod 755 "$DT/run.sh"

{
  echo "== feature smoke: abi=$ABI baseId=$BASE_ID featureId=$FEATURE_ID"
  echo "== base archive: $BASE_FILE sha256=$BASE_SHA"
  echo "== feature archive: $FEATURE_FILE sha256=$FEATURE_SHA"
} > "$SMOKE_TXT"

set +e
chroot "$R" /usr/bin/env -i \
  HOME=/root USER=root LOGNAME=root LANG=C.UTF-8 TERM=dumb TMPDIR=/tmp \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/node/bin \
  DSH_DESKTOP_EXPECT_BASE_ID="$BASE_ID" \
  /bin/bash -c 'exec timeout --signal=TERM --kill-after=10 240 bash /tmp/desktop-tests/run.sh /tmp/desktop-tests/result.json' \
  >> "$SMOKE_TXT" 2>&1
SMOKE_RC=$?
set -e
cat "$SMOKE_TXT"

if [ -d "$R/tmp/desktop-tests/logs" ]; then
  cp -a "$R/tmp/desktop-tests/logs/." "$LOGS_OUT/" 2>/dev/null || true
fi
DESKTOP_RESULT=$R/tmp/desktop-tests/result.json
if [ -f "$DESKTOP_RESULT" ]; then
  cp "$DESKTOP_RESULT" "$WORK/desktop-result.json"
fi

if [ "$SMOKE_RC" -ne 0 ]; then
  echo "--- feature smoke logs" >&2
  for f in "$LOGS_OUT"/*; do
    [ -f "$f" ] || continue
    [ -s "$f" ] || continue
    echo "--- $(basename "$f")" >&2
    tail -n 80 "$f" >&2 || true
  done
  fail "desktop feature smoke failed (exit $SMOKE_RC); transcript: $SMOKE_TXT"
fi
[ -s "$WORK/desktop-result.json" ] || fail "desktop smoke did not write a result JSON"

python3 - "$WORK/desktop-result.json" "$WORK/meta.json" "$RESULT_JSON" "$ABI" <<'PY'
import json, sys

result_path, meta_path, out_path, abi = sys.argv[1:5]
meta = json.load(open(meta_path))
result = json.load(open(result_path))
required = [
    "ran", "binaries", "breezeIcons", "fonts", "qsvgIcon", "vncPasswordFile",
    "vncHandshake", "vncAuthOnly", "dbusViaLaunch", "lxqtSessionAlive",
    "openboxAlive", "lxqtPanelAlive", "dbusGetId", "passed",
]
if not isinstance(result, dict) or not result:
    raise SystemExit("desktop smoke result is empty")
missing = [k for k in required if k not in result]
if missing:
    raise SystemExit(f"desktop smoke result lacks {missing}")
failed = sorted(k for k, v in result.items() if v is not True)
if failed:
    raise SystemExit(f"desktop smoke checks are not all true: {failed}")
doc = {
    "abi": abi,
    "feature": "desktop",
    "featureId": meta["featureId"],
    "requiresBase": meta["requiresBase"],
    "baseId": meta["baseId"],
    "baseArchive": {"file": meta["baseFile"], "sha256": meta["baseSha256"]},
    "featureArchive": {"file": meta["featureFile"], "sha256": meta["featureSha256"]},
    "ran": True,
    "passed": True,
    "desktop": result,
}
with open(out_path, "w") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
print(json.dumps({k: doc[k] for k in ("abi", "feature", "featureId", "baseId", "requiresBase", "passed")}, indent=2))
PY

AFTER_SHA_SUM=$(sha256sum "$FEATURE_TAR")
AFTER_SHA=${AFTER_SHA_SUM%% *}
[ "$AFTER_SHA" = "$FEATURE_SHA" ] || fail "feature archive changed during the smoke test"
log "desktop feature smoke passed; result: $RESULT_JSON"
