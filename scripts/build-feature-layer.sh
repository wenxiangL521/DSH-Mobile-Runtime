#!/usr/bin/env bash
# Builds the optional desktop feature layer for one architecture: an incremental
# overlay that upgrades the minimal base layer to the LXQt/TigerVNC/fonts desktop
# package set. Runs as root inside a privileged debian:trixie container on a runner
# of the same architecture, like build-layers.sh.
#
# Usage: build-feature-layer.sh <abi: arm64-v8a|x86_64> <minimal-layers-dir> <out-dir>
#   <minimal-layers-dir> is the artifact of the layers-<abi> job: it holds
#   layers-<abi>.json, dsh-runtime-base-<abi>.tar.zst and debian-packages-<abi>.txt.
#
# The Debian snapshot, suite, base id and versions come from <minimal-layers-dir>,
# so the feature layer always matches that exact minimal base. The package set is
# DESKTOP_PACKAGES from versions.env.
#
# Output (in <out-dir>):
#   dsh-runtime-feature-desktop-<abi>.tar.zst   incremental overlay (GNU tar, zstd)
#   features-<abi>.json                         layer metadata, diff, alignment, round-trip
#   debian-packages-<abi>-desktop-feature.txt   full package list after the feature install
#   feature-smoke-<abi>.json                    headless desktop smoke result on the
#                                               minimal base + feature archive combination
#   feature-smoke-<abi>.txt                     smoke transcript
#   feature-smoke-logs-<abi>/                   xtigervnc, lxqt, rfb and dbus logs
# Set FEATURE_SMOKE=0 to skip the headless smoke test (release assembly requires its result).
#
# Destructive only inside /work: unpacks the minimal base there, installs packages in
# a chroot, restores reserved files, packs the diff and re-applies the overlay to a
# fresh copy of the base to prove it produces the same tree.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ABI=$1
MIN_DIR=$(realpath "$2")
OUT=$(realpath -m "$3")
case $ABI in
  arm64-v8a) DEBARCH=arm64; MACHINE=aarch64; STRICT=--strict ;;
  x86_64) DEBARCH=amd64; MACHINE=x86_64; STRICT= ;;
  *) echo "unknown abi $ABI" >&2; exit 1 ;;
esac
[ "$(dpkg --print-architecture)" = "$DEBARCH" ] || { echo "run this on a $DEBARCH host" >&2; exit 1; }
# shellcheck source=versions.env
. "$HERE/versions.env"
[ -n "${DESKTOP_PACKAGES:-}" ] || { echo "versions.env has no DESKTOP_PACKAGES" >&2; exit 1; }
BASE_TAR=$MIN_DIR/dsh-runtime-base-$ABI.tar.zst
BASE_DOC=$MIN_DIR/layers-$ABI.json
[ -f "$BASE_DOC" ] || { echo "missing $BASE_DOC" >&2; exit 1; }
[ -f "$BASE_TAR" ] || { echo "missing $BASE_TAR" >&2; exit 1; }

WORK=${FEATURE_WORK:-/work/$ABI-feature}
rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"
T0=$(date +%s)
log() { echo "== [$(( $(date +%s) - T0 ))s] $*"; }
export DEBIAN_FRONTEND=noninteractive

log "tools"
apt-get update -qq
apt-get install -y -qq --no-install-recommends python3 zstd tar binutils ca-certificates >/dev/null

log "read minimal base metadata from $BASE_DOC"
python3 - "$BASE_DOC" "$BASE_TAR" "$ABI" "$DEBARCH" "$WORK/base-meta.json" <<'EOF'
import hashlib, json, os, sys
doc_path, tar_path, abi, debarch, out = sys.argv[1:6]
doc = json.load(open(doc_path))
assert doc.get("abi") == abi, f"layers json ABI {doc.get('abi')!r} != {abi!r}"
assert doc.get("debianArch") == debarch, f"layers json debianArch {doc.get('debianArch')!r} != {debarch!r}"
base = doc["base"]
assert base["file"] == os.path.basename(tar_path), f"base file {base['file']!r} != {os.path.basename(tar_path)!r}"
h = hashlib.sha256()
with open(tar_path, "rb") as f:
    for chunk in iter(lambda: f.read(1 << 20), b""):
        h.update(chunk)
sha = h.hexdigest()
assert sha == base["sha256"], f"base archive sha256 {sha} != layers json {base['sha256']}"
assert os.path.getsize(tar_path) == base["size"], "base archive size differs from layers json"
meta = {
    "requiresBase": f"{base['id']}-{sha[:12]}",
    "baseId": base["id"],
    "baseSha256": sha,
    "debianArch": doc["debianArch"],
    "debianSuite": doc["debianSuite"],
    "debianSnapshot": doc["debianSnapshot"],
    "nodeVersion": doc["nodeVersion"],
    "pnpmVersion": doc["pnpmVersion"],
    "sourceDateEpoch": doc["sourceDateEpoch"],
}
json.dump(meta, open(out, "w"), indent=2)
print(json.dumps(meta))
EOF
meta() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$WORK/base-meta.json" "$1"; }
DEB_SNAPSHOT=$(meta debianSnapshot)
DEB_SUITE=$(meta debianSuite)
SOURCE_DATE_EPOCH=$(meta sourceDateEpoch)
export SOURCE_DATE_EPOCH
[ "$DEB_SUITE" = "$DEBIAN_SUITE" ] || { echo "minimal base suite $DEB_SUITE differs from versions.env $DEBIAN_SUITE" >&2; exit 1; }

log "unpack minimal base layer"
BASE_ROOT=$WORK/base-rootfs
R=$WORK/rootfs
mkdir -p "$BASE_ROOT" "$R"
zstd -dc --long=27 "$BASE_TAR" | tar --extract --file=- --directory="$BASE_ROOT" \
  --numeric-owner --same-owner --preserve-permissions
cp -a "$BASE_ROOT/." "$R/"
dpkg-query --admindir="$BASE_ROOT/var/lib/dpkg" -W -f='${Package} ${Version}\n' | LC_ALL=C sort > "$WORK/base-packages.txt"

log "prepare chroot apt for snapshot $DEB_SNAPSHOT"
# Same dpkg path exclusions as the mmdebstrap build in build-layers.sh.
mkdir -p "$R/etc/dpkg/dpkg.cfg.d" "$R/usr/sbin" "$R/proc" "$R/dev"
cat > "$R/etc/dpkg/dpkg.cfg.d/99-dsh-feature-path-exclude" <<'EOF'
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/lintian/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/locale.alias
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
EOF
# Never try to start services in a chroot image build.
if [ ! -e "$BASE_ROOT/usr/sbin/policy-rc.d" ] && [ ! -L "$BASE_ROOT/usr/sbin/policy-rc.d" ]; then
  printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"
  chmod 755 "$R/usr/sbin/policy-rc.d"
fi
cat > "$R/etc/apt/sources.list.d/debian.sources" <<EOF
Types: deb
URIs: https://snapshot.debian.org/archive/debian/$DEB_SNAPSHOT
Suites: $DEB_SUITE $DEB_SUITE-updates
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: https://snapshot.debian.org/archive/debian-security/$DEB_SNAPSHOT
Suites: $DEB_SUITE-security
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
rm -f "$R/etc/resolv.conf"
cp /etc/resolv.conf "$R/etc/resolv.conf"
mount -t proc proc "$R/proc"
mount --rbind /dev "$R/dev"
cleanup_mounts() { umount -R "$R/dev" 2>/dev/null || true; umount "$R/proc" 2>/dev/null || true; }
trap cleanup_mounts EXIT

PACKAGE_ARGS=()
IFS=',' read -r -a PKG_ITEMS <<< "$DESKTOP_PACKAGES"
for p in "${PKG_ITEMS[@]}"; do
  p=${p//[[:space:]]/}
  [ -n "$p" ] && PACKAGE_ARGS+=("$p")
done
[ "${#PACKAGE_ARGS[@]}" -gt 0 ] || { echo "DESKTOP_PACKAGES has no package names" >&2; exit 1; }
log "install ${#PACKAGE_ARGS[@]} desktop packages: ${PACKAGE_ARGS[*]}"
chroot "$R" /usr/bin/env -i HOME=/root USER=root LANG=C.UTF-8 TERM=dumb TMPDIR=/tmp \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  DEBIAN_FRONTEND=noninteractive \
  /bin/bash -euc '
    set -euo pipefail
    APT_OPTS=(
      -o Acquire::Check-Valid-Until=false
      -o Acquire::Retries=8
      -o Acquire::http::Timeout=120
      -o Acquire::https::Timeout=120
      -o APT::Install-Recommends=false
      -o Dpkg::Options::=--force-confdef
      -o Dpkg::Options::=--force-confold
    )
    apt-get "${APT_OPTS[@]}" update -qq
    apt-get "${APT_OPTS[@]}" install -y -qq --no-install-recommends "$@"
  ' dsh-feature "${PACKAGE_ARGS[@]}"
cleanup_mounts
trap - EXIT

log "record package list and package changes"
FEATURE_PKGS="$OUT/debian-packages-$ABI-desktop-feature.txt"
dpkg-query --admindir="$R/var/lib/dpkg" -W -f='${Package} ${Version}\n' | LC_ALL=C sort > "$FEATURE_PKGS"
python3 - "$WORK/base-packages.txt" "$FEATURE_PKGS" "$WORK/packages-diff.json" "$DESKTOP_PACKAGES" <<'EOF'
import json, sys
def read_pkgs(path):
    out = {}
    for line in open(path):
        if line.strip():
            name, version = line.split(None, 1)
            out[name] = version.strip()
    return out
base = read_pkgs(sys.argv[1])
new = read_pkgs(sys.argv[2])
want = [p.strip() for p in sys.argv[4].split(",") if p.strip()]
missing_want = [p for p in want if p not in new]
missing_base = [p for p in sorted(base) if p not in new]
added = [p for p in sorted(new) if p not in base]
removed = [p for p in sorted(base) if p not in new]
changed = [p for p in sorted(base) if p in new and base[p] != new[p]]
doc = {"baseCount": len(base), "installedCount": len(new), "added": added,
       "removed": removed, "changed": changed,
       "missingDesktopPackages": missing_want, "missingBasePackages": missing_base}
json.dump(doc, open(sys.argv[3], "w"), indent=2)
assert not missing_want, f"installed tree lacks DESKTOP_PACKAGES: {missing_want}"
assert not missing_base, f"installed tree lost base packages: {missing_base}"
print(f"packages: {len(base)} -> {len(new)}, added {len(added)}, removed {len(removed)}, changed {len(changed)}")
EOF

log "restore reserved baseline files and clean transient state"
restore_from_base() {
  local rel=$1
  if [ -e "$BASE_ROOT/$rel" ] || [ -L "$BASE_ROOT/$rel" ]; then
    rm -rf "$R/$rel"
    mkdir -p "$(dirname "$R/$rel")"
    cp -a "$BASE_ROOT/$rel" "$R/$rel"
  else
    rm -rf "$R/$rel"
  fi
}
restore_from_base etc/apt/sources.list.d/debian.sources
restore_from_base etc/apt/sources.list
restore_from_base etc/resolv.conf
restore_from_base etc/hosts
restore_from_base etc/hostname
restore_from_base etc/machine-id
restore_from_base var/lib/dbus/machine-id
restore_from_base usr/sbin/policy-rc.d
restore_from_base etc/dpkg/dpkg.cfg.d/99-dsh-feature-path-exclude
rm -rf "$R"/var/lib/apt/lists/* "$R"/var/cache/apt/* "$R"/var/cache/debconf/*-old \
       "$R"/var/cache/ldconfig/aux-cache "$R"/var/log/* "$R"/tmp/* "$R"/tmp/.[!.]* \
       "$R"/run/* "$R"/dev/* "$R"/proc/* "$R"/sys/*
rm -f "$R"/var/lib/dpkg/lock "$R"/var/lib/dpkg/lock-frontend "$R"/var/lib/dpkg/lock-* \
      "$R"/var/lib/dpkg/triggers/Unincorp
rm -rf "$R"/var/lib/dpkg/updates/*

log "ELF alignment (min 16 KB, ${STRICT:-report only})"
python3 "$HERE/check-elf-alignment.py" --machine "$MACHINE" --min 16384 $STRICT \
  --json "$WORK/feature-alignment.json" "$R"

log "diff minimal base against installed tree"
python3 "$HERE/feature-layer.py" diff --base "$BASE_ROOT" --installed "$R" \
  --list "$WORK/feature-files.nul" --json "$WORK/feature-diff.json" --feature desktop

log "pack feature layer"
FILES=$WORK/feature-files.nul
[ -s "$FILES" ] || { echo "feature diff is empty" >&2; exit 1; }
( cd "$R" && tar --create --file="$WORK/feature.tar" --format=gnu --sort=name \
    --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
    --hard-dereference --no-acls --no-xattrs --no-selinux \
    --no-recursion --null --files-from="$FILES" )
python3 "$HERE/tar-stats.py" "$WORK/feature.tar" > "$WORK/feature.stats.json"
cat "$WORK/feature.stats.json"
python3 "$HERE/feature-layer.py" check-tar "$WORK/feature.tar" > "$WORK/feature-check.json"
cat "$WORK/feature-check.json"
OUT_TAR="$OUT/dsh-runtime-feature-desktop-$ABI.tar.zst"
zstd -q -19 --long=27 -T0 -f -o "$OUT_TAR" "$WORK/feature.tar"
log "feature layer: $(stat -c %s "$OUT_TAR") bytes compressed"

log "verify base + feature overlay equals the installed tree"
VERIFY=$WORK/verify-rootfs
rm -rf "$VERIFY"
mkdir -p "$VERIFY"
zstd -dc --long=27 "$BASE_TAR" | tar --extract --file=- --directory="$VERIFY" \
  --numeric-owner --same-owner --preserve-permissions
zstd -dc --long=27 "$OUT_TAR" | tar --extract --file=- --directory="$VERIFY" \
  --numeric-owner --same-owner --preserve-permissions
for p in usr/bin/startlxqt usr/bin/Xtigervnc usr/bin/openbox usr/bin/lxqt-panel \
         usr/bin/dbus-launch usr/bin/tigervncpasswd \
         usr/share/icons/breeze/index.theme \
         usr/share/fonts/truetype/dejavu/DejaVuSans.ttf \
         usr/share/fonts/truetype/wqy/wqy-zenhei.ttc; do
  [ -e "$VERIFY/$p" ] || { echo "feature overlay lacks required path /$p" >&2; exit 1; }
done
python3 "$HERE/feature-layer.py" compare --expected "$R" --actual "$VERIFY" \
  --deleted-from "$WORK/feature-diff.json" --json "$WORK/feature-roundtrip.json"
cat "$WORK/feature-roundtrip.json"

log "write features-$ABI.json"
STRICT_FLAG=false
[ -n "$STRICT" ] && STRICT_FLAG=true
python3 - "$OUT" "$ABI" "$WORK" "$STRICT_FLAG" <<'EOF'
import hashlib, json, os, sys
out, abi, work, strict_flag = sys.argv[1:5]
meta = json.load(open(os.path.join(work, "base-meta.json")))
diff = json.load(open(os.path.join(work, "feature-diff.json")))
stats = json.load(open(os.path.join(work, "feature.stats.json")))
align = json.load(open(os.path.join(work, "feature-alignment.json")))
roundtrip = json.load(open(os.path.join(work, "feature-roundtrip.json")))
pkgs = json.load(open(os.path.join(work, "packages-diff.json")))
assert roundtrip["equal"], "base + feature overlay does not match the installed tree"
assert stats["entries"] > 0 and diff["counts"]["entries"] == stats["entries"], "feature tar entry count mismatch"
feature_file = f"dsh-runtime-feature-desktop-{abi}.tar.zst"
path = os.path.join(out, feature_file)
h = hashlib.sha256()
with open(path, "rb") as f:
    for chunk in iter(lambda: f.read(1 << 20), b""):
        h.update(chunk)
sha = h.hexdigest()
doc = {
    "abi": abi,
    "feature": "desktop",
    "name": "desktop",
    "id": f"desktop-{sha[:12]}",
    "file": feature_file,
    "size": os.path.getsize(path),
    "sha256": sha,
    "compression": "zstd",
    "zstdWindowLog": 27,
    "format": "tar (GNU)",
    "unpackedSize": stats["fileBytes"],
    "entries": stats["entries"],
    "owns": ["/"],
    "excludes": diff["excludes"],
    "requiresBase": meta["requiresBase"],
    "baseId": meta["baseId"],
    "debianArch": meta["debianArch"],
    "debianSuite": meta["debianSuite"],
    "debianSnapshot": meta["debianSnapshot"],
    "nodeVersion": meta["nodeVersion"],
    "pnpmVersion": meta["pnpmVersion"],
    "sourceDateEpoch": meta["sourceDateEpoch"],
    "stats": stats,
    "diff": {
        "counts": diff["counts"],
        "deletedCount": diff["counts"]["deleted"],
        "deleted": diff["deleted"],
        "typeConflicts": diff["typeConflicts"],
        "addedPackages": pkgs["added"],
        "removedPackages": pkgs["removed"],
        "changedPackages": pkgs["changed"],
        "packageCount": pkgs["installedCount"],
        "alignment": {"checked": align["checked"], "aligned": align["aligned"],
                      "below": len(align["below"]), "histogram": align["histogram"],
                      "strict": strict_flag == "true"},
        "roundTrip": {"equal": roundtrip["equal"], "checked": roundtrip["checked"],
                      "ignoredDeleted": roundtrip["ignoredDeleted"]},
    },
}
json.dump(doc, open(os.path.join(out, f"features-{abi}.json"), "w"), indent=2)
print(json.dumps({k: doc[k] for k in ("feature", "id", "file", "size", "sha256", "entries", "unpackedSize", "requiresBase")}, indent=2))
EOF
cat "$OUT/features-$ABI.json"
if [ "${FEATURE_SMOKE:-1}" = "1" ]; then
  log "headless desktop smoke on the minimal base + final feature archive combination"
  FEATURE_SMOKE_WORK="$WORK/smoke" bash "$HERE/desktop-tests/feature-smoke.sh" "$ABI" "$MIN_DIR" "$OUT" "$OUT"
else
  log "headless desktop smoke skipped (FEATURE_SMOKE=$FEATURE_SMOKE)"
fi
log "done"
