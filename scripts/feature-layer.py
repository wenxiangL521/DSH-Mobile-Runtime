#!/usr/bin/env python3
"""Builds and checks the incremental overlay of an optional feature layer.

A feature layer (for example the LXQt desktop feature) is the diff between the minimal
base root file system and a copy of it with the feature's packages installed. It holds
only entries that are new or changed (files, directories and symbolic links); an entry
is never an absolute path, never has a '.' or '..' component and never repeats.

Usage:
  feature-layer.py diff --base DIR --installed DIR --list FILE --json FILE [--feature NAME]
  feature-layer.py compare --expected DIR --actual DIR [--deleted-from DIFF.json] [--json FILE]
  feature-layer.py check-tar TAR

Reserved runtime paths and transient package-manager state are never put in a feature
layer. Deletions cannot be expressed by a tar overlay; they are recorded in the diff
JSON (known limitation). Type changes between a directory and a non-directory are
rejected because an overlay cannot replace one with the other safely.
"""
import argparse
import fnmatch
import hashlib
import json
import os
import stat
import sys
import tarfile

# Absolute guest paths a feature layer must never contain or change. They are written
# to the manifest layer's `excludes` field.
RESERVED = (
    "/opt/dsh",
    "/usr/local/bin/dsh",
    "/opt/dsh-runtime",
    "/root",
    "/workspaces",
    "/tmp",
    "/etc/resolv.conf",
    "/etc/hosts",
    "/etc/hostname",
    "/etc/machine-id",
    "/var/lib/dbus/machine-id",
    "/proc",
    "/sys",
    "/dev",
    "/run",
)
RESERVED_REL = tuple(p.strip("/") for p in RESERVED)

# Relative paths/patterns of build and package-manager scratch state that must not be
# shipped in a feature layer. They are ignored on both sides of the diff.
IGNORED_PREFIXES = ("var/lib/apt/lists", "var/cache/apt", "var/log")
IGNORED_GLOBS = (
    "var/cache/debconf/*-old",
    "var/cache/ldconfig/aux-cache",
    "var/lib/dpkg/lock",
    "var/lib/dpkg/lock-*",
    "var/lib/dpkg/triggers/Unincorp",
)


def check_rel(rel):
    """Rejects absolute, empty, '.' or '..' member names (defense in depth)."""
    if not rel or rel.startswith("/") or rel.endswith("/"):
        raise ValueError(f"unsafe layer path: {rel!r}")
    if any(p in ("", ".", "..") for p in rel.split("/")):
        raise ValueError(f"unsafe layer path: {rel!r}")
    if "\x00" in rel:
        raise ValueError(f"unsafe layer path: {rel!r}")
    return rel


def _is_under(rel, prefix):
    return rel == prefix or rel.startswith(prefix + "/")


def exclusion(rel):
    """Returns 'reserved', 'ignored' or None for a relative tree path."""
    for prefix in RESERVED_REL:
        if _is_under(rel, prefix):
            return "reserved"
    for prefix in IGNORED_PREFIXES:
        if _is_under(rel, prefix):
            return "ignored"
    for pat in IGNORED_GLOBS:
        if fnmatch.fnmatchcase(rel, pat):
            return "ignored"
    parts = rel.split("/")
    for i in range(1, len(parts)):
        sub = "/".join(parts[:i])
        for pat in IGNORED_GLOBS:
            if fnmatch.fnmatchcase(sub, pat):
                return "ignored"
    return None


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def scan(root):
    """Returns {relpath: entry} for a root tree, never following symlinks."""
    root = os.path.abspath(root)
    state = {}
    stack = [("", root)]
    while stack:
        rel_dir, abs_dir = stack.pop()
        try:
            with os.scandir(abs_dir) as it:
                entries = sorted(it, key=lambda e: e.name)
        except OSError as e:
            raise SystemExit(f"cannot read directory {abs_dir}: {e}")
        for e in entries:
            rel = e.name if not rel_dir else rel_dir + "/" + e.name
            try:
                check_rel(rel)
            except ValueError as ex:
                raise SystemExit(str(ex))
            if exclusion(rel):
                continue
            try:
                st = e.stat(follow_symlinks=False)
            except OSError as ex:
                raise SystemExit(f"cannot stat {e.path}: {ex}")
            mode = stat.S_IMODE(st.st_mode)
            if stat.S_ISDIR(st.st_mode):
                state[rel] = {"t": "d", "mode": mode}
                stack.append((rel, e.path))
            elif stat.S_ISLNK(st.st_mode):
                try:
                    target = os.readlink(e.path)
                except OSError as ex:
                    raise SystemExit(f"cannot read symlink {e.path}: {ex}")
                state[rel] = {"t": "l", "target": target}
            elif stat.S_ISREG(st.st_mode):
                try:
                    digest = sha256_file(e.path)
                except OSError as ex:
                    raise SystemExit(f"cannot read {e.path}: {ex}")
                state[rel] = {"t": "f", "mode": mode, "size": st.st_size, "sha256": digest}
            else:
                if stat.S_ISSOCK(st.st_mode):
                    kind = "socket"
                elif stat.S_ISFIFO(st.st_mode):
                    kind = "fifo"
                elif stat.S_ISCHR(st.st_mode):
                    kind = "char-device"
                elif stat.S_ISBLK(st.st_mode):
                    kind = "block-device"
                else:
                    kind = "unknown"
                state[rel] = {"t": "special", "kind": kind, "mode": mode}
    return state


def same_entry(a, b):
    if a["t"] != b["t"]:
        return False
    if a["t"] == "d":
        return a["mode"] == b["mode"]
    if a["t"] == "l":
        return a["target"] == b["target"]
    if a["t"] == "f":
        return (a["mode"] == b["mode"] and a["size"] == b["size"]
                and a["sha256"] == b["sha256"])
    return False


def cmd_diff(a):
    base = scan(a.base)
    new = scan(a.installed)
    selected = []
    counts = {"addedFiles": 0, "addedSymlinks": 0, "newDirectories": 0,
              "modifiedFiles": 0, "modifiedSymlinks": 0, "changedDirectories": 0}
    conflicts = []
    for rel in sorted(new):
        nb = new[rel]
        if nb["t"] == "special":
            raise SystemExit(f"unsupported special file in installed tree: {rel} ({nb.get('kind')})")
        ob = base.get(rel)
        if ob is None:
            if nb["t"] == "d":
                counts["newDirectories"] += 1
            elif nb["t"] == "l":
                counts["addedSymlinks"] += 1
            else:
                counts["addedFiles"] += 1
            selected.append(rel)
            continue
        if ob["t"] == "special":
            raise SystemExit(f"unsupported special file in base tree: {rel} ({ob.get('kind')})")
        if nb["t"] == "d":
            if ob["t"] != "d":
                conflicts.append(f"{rel}: {ob['t']} -> directory")
            elif ob["mode"] != nb["mode"]:
                counts["changedDirectories"] += 1
                selected.append(rel)
            continue
        if ob["t"] == "d":
            conflicts.append(f"{rel}: directory -> {nb['t']}")
            continue
        if not same_entry(ob, nb):
            if nb["t"] == "l":
                counts["modifiedSymlinks"] += 1
            else:
                counts["modifiedFiles"] += 1
            selected.append(rel)
    if conflicts:
        for c in conflicts[:50]:
            print(f"type conflict: {c}", file=sys.stderr)
        raise SystemExit(f"{len(conflicts)} directory/non-directory type changes cannot be expressed by an overlay")
    deleted = sorted(k for k in base if k not in new)
    for rel in selected:
        try:
            check_rel(rel)
        except ValueError as ex:
            raise SystemExit(str(ex))
    with open(a.list, "wb") as f:
        for rel in selected:
            f.write(os.fsencode(rel) + b"\x00")
    counts["deleted"] = len(deleted)
    counts["entries"] = len(selected)
    doc = {
        "feature": a.feature,
        "excludes": list(RESERVED),
        "selected": len(selected),
        "counts": counts,
        "deleted": deleted,
        "typeConflicts": conflicts,
    }
    with open(a.json, "w") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    print(f"feature diff: {len(selected)} selected entries ({counts}), {len(deleted)} deleted (not expressed)")
    if deleted:
        print(f"warning: {len(deleted)} deleted paths cannot be expressed by an overlay; first: {deleted[:5]}", file=sys.stderr)
    return 0


def cmd_compare(a):
    expected = scan(a.expected)
    actual = scan(a.actual)
    allowed_deleted = set()
    if a.deleted_from:
        doc = json.load(open(a.deleted_from))
        allowed_deleted = set(doc.get("deleted", []))
    missing = []
    extra = []
    changed = []
    ignored = 0
    for rel in sorted(set(expected) | set(actual)):
        if rel in expected and rel in actual:
            if not same_entry(expected[rel], actual[rel]):
                changed.append(f"{rel}: expected {expected[rel]} actual {actual[rel]}")
        elif rel in expected:
            missing.append(rel)
        else:
            if rel in allowed_deleted:
                ignored += 1
            else:
                extra.append(rel)
    ok = not missing and not extra and not changed
    doc = {"equal": ok, "checked": len(expected), "missing": len(missing),
           "extra": len(extra), "changed": len(changed), "ignoredDeleted": ignored}
    if a.json:
        with open(a.json, "w") as f:
            json.dump(doc, f, indent=2)
            f.write("\n")
    print(f"compare: {len(expected)} expected paths vs {len(actual)} actual; "
          f"equal={ok} missing={len(missing)} extra={len(extra)} changed={len(changed)} ignoredDeleted={ignored}")
    if not ok:
        for label, items in (("missing", missing), ("extra", extra), ("changed", changed)):
            for item in items[:50]:
                print(f"{label}: {item}", file=sys.stderr)
        return 1
    return 0


def cmd_check_tar(a):
    seen = set()
    problems = []
    entries = files = dirs = links = 0
    with tarfile.open(a.tar, "r:") as t:
        for m in t:
            entries += 1
            name = m.name
            try:
                check_rel(name)
            except ValueError as ex:
                problems.append(str(ex))
                continue
            if exclusion(name):
                problems.append(f"excluded path in feature tar: {name}")
            if name in seen:
                problems.append(f"duplicate tar member: {name}")
            seen.add(name)
            if m.isreg():
                files += 1
            elif m.isdir():
                dirs += 1
            elif m.issym():
                links += 1
            else:
                problems.append(f"unsupported tar member type {m.type!r}: {name}")
    if problems:
        for p in problems[:50]:
            print(p, file=sys.stderr)
        print(f"{len(problems)} problems in feature tar {a.tar}", file=sys.stderr)
        return 1
    print(json.dumps({"entries": entries, "files": files, "directories": dirs,
                      "symlinks": links, "reservedOrIgnored": 0}))
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("diff", help="diff base and installed root trees")
    d.add_argument("--base", required=True)
    d.add_argument("--installed", required=True)
    d.add_argument("--list", required=True)
    d.add_argument("--json", required=True)
    d.add_argument("--feature", default="desktop")
    d.set_defaults(func=cmd_diff)
    c = sub.add_parser("compare", help="compare two root trees")
    c.add_argument("--expected", required=True)
    c.add_argument("--actual", required=True)
    c.add_argument("--deleted-from")
    c.add_argument("--json")
    c.set_defaults(func=cmd_compare)
    t = sub.add_parser("check-tar", help="check a feature tar for unsafe or excluded members")
    t.add_argument("tar")
    t.set_defaults(func=cmd_check_tar)
    a = p.parse_args()
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
