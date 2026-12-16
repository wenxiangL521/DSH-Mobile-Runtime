#!/usr/bin/env python3
"""Collects the CI artifacts into one release directory and writes manifest.json
and the release notes. Signing and SHA256SUMS.txt happen afterwards (sign-manifest.sh).

Usage: assemble-release.py --artifacts DIR --out DIR --release-id ID --min-app-version V
                           --repo OWNER/NAME --key-id HEX [--sequence N] [--previous-manifest FILE]

With --previous-manifest (the manifest.json of the previous published release) the assembler also
checks that no layer id was reused for different content, keeps `sequence` above the previous one,
writes the optional manifest field `previous`, and adds what changed and the update download sizes
to the release notes.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import shutil

HERE = os.path.dirname(os.path.abspath(__file__))
ABIS = ["arm64-v8a", "x86_64"]
HARNESS_PATHS = ["/opt/dsh", "/usr/local/bin/dsh"]
# Reserved paths a feature layer must list in its `excludes` and never contain.
FEATURE_RESERVED_PATHS = [
    "/opt/dsh", "/usr/local/bin/dsh", "/root", "/workspaces", "/tmp", "/etc/resolv.conf",
]
ID_HASH_LEN = 12
# The permission presets of /opt/dsh/mobile/android.patch.yml, in the order the harness reports them.
PRESET_IDS = ["danger-full-access", "ask-commands"]
# Every check of scripts/desktop-tests/run.sh must be present and true in the desktop smoke result.
DESKTOP_SMOKE_KEYS = {
    "ran", "binaries", "breezeIcons", "fonts", "qsvgIcon", "vncPasswordFile",
    "vncHandshake", "vncAuthOnly", "dbusViaLaunch", "lxqtSessionAlive",
    "openboxAlive", "lxqtPanelAlive", "dbusGetId", "passed",
}
# What the gate of /opt/dsh/mobile/permission.mjs says when it denies a call: the code (`tool/result` event,
# `data.error.code`) and when it is used. The assembler reads the codes and the size limit from the module itself
# and stops if this table and the module disagree, so the manifest never documents something the code does not do.
DENIAL_CODES = {
    "APPROVAL_NOT_AVAILABLE_TO_SUBAGENT": "A subagent of an 'Ask before commands' session made a gated call; a subagent cannot ask.",
    "APPROVAL_OWNER_SESSION_GONE": "The session that started the subagent is gone, so nobody can be asked.",
    "APPROVAL_SWITCHED_OFF": "Approval is switched off in the session, so a question cannot be asked.",
    "APPROVAL_REJECTED_BY_USER": "The user answered reject.",
    "APPROVAL_CANCELLED": "The question was cancelled while the turn was still running.",
    "APPROVAL_UNAVAILABLE": "No client answered, so there is no approval channel.",
    "APPROVAL_TEXT_TOO_LARGE": "The text to approve is over approvalTextLimitBytes; nothing was asked and nothing ran.",
    "APPROVAL_TEXT_UNREADABLE": "The arguments could not be turned into text to show; nothing was asked and nothing ran.",
    "PERMISSION_GATE_ERROR": "The gate itself failed, so the call was not run.",
}


def permission_module_facts():
    """The denial codes and the approval size limit, read from the shipped permission module."""
    src = open(os.path.join(HERE, "mobile", "permission.mjs")).read()
    block = re.search(r"export const CODES = Object\.freeze\(\{(.*?)\n\}\)", src, re.S)
    assert block, "permission.mjs has no CODES block"
    codes = re.findall(r"^\s+[A-Z_]+: '([A-Z_]+)',", block.group(1), re.M)
    limit = re.search(r"export const MAX_APPROVAL_BYTES = (\d+) \* (\d+)", src)
    assert limit, "permission.mjs has no MAX_APPROVAL_BYTES"
    return codes, int(limit.group(1)) * int(limit.group(2))


def check_against_previous(archs, prev_path):
    """Fails if a layer keeps the id of the same layer in the previous release while its SHA-256 differs."""
    if not prev_path or not os.path.exists(prev_path):
        print("no previous manifest given: layer id check skipped")
        return
    prev = json.load(open(prev_path))
    bad = []
    for abi, arch in archs.items():
        old_arch = prev.get("archs", {}).get(abi, {})
        old = {l["name"]: l for l in old_arch.get("layers", [])}
        for l in arch["layers"]:
            o = old.get(l["name"])
            if o is None:
                continue
            same_id, same_hash = o["id"] == l["id"], o["sha256"] == l["sha256"]
            print(f"{abi} {l['name']}: previous id {o['id']}, new id {l['id']}, "
                  f"{'identical archive' if same_hash else 'archive changed'}")
            if same_id and not same_hash:
                bad.append(f"{abi} {l['name']}: id {l['id']} unchanged but sha256 {o['sha256']} -> {l['sha256']}")
        old_d, new_d = old_arch.get("desktopBase"), arch.get("desktopBase")
        if old_d and new_d and old_d["id"] == new_d["id"] and old_d["sha256"] != new_d["sha256"]:
            bad.append(f"{abi} desktopBase: id {new_d['id']} unchanged but sha256 {old_d['sha256']} -> {new_d['sha256']}")
        old_features = {f["id"]: {l["name"]: l for l in f.get("layers", [])}
                        for f in old_arch.get("features", [])}
        for feat in arch.get("features", []):
            old_f = old_features.get(feat["id"], {})
            for l in feat.get("layers", []):
                o = old_f.get(l["name"])
                if o is None:
                    continue
                same_id, same_hash = o["id"] == l["id"], o["sha256"] == l["sha256"]
                print(f"{abi} {feat['id']}/{l['name']}: previous id {o['id']}, new id {l['id']}, "
                      f"{'identical archive' if same_hash else 'archive changed'}")
                if same_id and not same_hash:
                    bad.append(f"{abi} {feat['id']}/{l['name']}: id {l['id']} unchanged but sha256 {o['sha256']} -> {l['sha256']}")
    if bad:
        raise SystemExit("layer id reused for different content:\n  " + "\n  ".join(bad))


def env_file(path):
    vals = {}
    for line in open(path):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            vals[k] = v
    return vals


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def asset(path, out_dir, **extra):
    shutil.copy2(path, os.path.join(out_dir, os.path.basename(path)))
    d = {"file": os.path.basename(path), "size": os.path.getsize(path), "sha256": sha256(path)}
    d.update(extra)
    return d


def mib(n):
    return f"{n / 1048576:.1f} MiB"


def same_layer(old, new):
    """A layer counts as installed only if both id and sha256 match (see README, "Layers and updates")."""
    return old is not None and old["id"] == new["id"] and old["sha256"] == new["sha256"]


def change_notes(prev, manifest, archs):
    """The "what changed" and "download sizes" parts of the release notes, from the previous manifest."""
    cur = manifest
    lines = []
    if prev is None:
        lines += ["## What changed", "",
                  "This is the first release in this repository, so there is nothing to compare with.", ""]
    else:
        pid = prev["releaseId"]
        h0, h1 = prev["harness"]["version"], cur["harness"]["version"]
        n0, n1 = prev["node"]["version"], cur["node"]["version"]
        lines += [f"## What changed since `{pid}`", ""]
        lines.append(f"- DeepSeek Harness: {h0} to {h1}." if h0 != h1
                     else f"- DeepSeek Harness: stays at {h1}. This release is a rebuild, not a new harness version.")
        lines.append(f"- Node.js: {n0} to {n1}." if n0 != n1 else f"- Node.js: unchanged at {n1}.")
        q0, q1 = (prev.get("pnpm") or {}).get("version"), cur["pnpm"]["version"]
        lines.append(f"- pnpm: {q0} to {q1}." if q0 and q0 != q1
                     else f"- pnpm: added at {q1}, so plugin installs in the built-in harness find `pnpm`." if not q0
                     else f"- pnpm: unchanged at {q1}.")
        base_changed = {abi: not same_layer(next((l for l in prev.get("archs", {}).get(abi, {}).get("layers", [])
                                                  if l["name"] == "base"), None),
                                            next(l for l in archs[abi]["layers"] if l["name"] == "base"))
                        for abi in ABIS}
        if any(base_changed.values()):
            why = []
            if n0 != n1:
                why.append(f"Node.js {n0} to {n1}")
            if q0 != q1:
                why.append(f"pnpm {q0} to {q1}" if q0 else f"pnpm {q1} added")
            s0, s1 = prev["debian"]["snapshot"], cur["debian"]["snapshot"]
            if s0 != s1:
                why.append(f"Debian snapshot {s0} to {s1}")
            lines.append("- Base layer (Debian, Node.js and pnpm): changed" + (f" ({', '.join(why)})." if why else
                         " (rebuilt with the same versions, so the archive bytes differ)."))
        else:
            lines.append("- Base layer (Debian, Node.js and pnpm): unchanged. Apps that already have it do not download it again.")
        if any("desktopBase" in archs[abi] for abi in ABIS):
            lines.append("- Desktop base variant (LXQt, TigerVNC and fonts): optional `desktopBase` base layer per architecture for the App's desktop page.")
        if any(archs[abi].get("features") for abi in ABIS):
            prev_features = {abi: {f["id"]: {l["name"]: l for l in f.get("layers", [])}
                                   for f in prev.get("archs", {}).get(abi, {}).get("features", [])}
                             for abi in ABIS}
            changed = None
            if any(prev_features.values()):
                changed = any(
                    not same_layer(prev_features[abi].get(feat["id"], {}).get(l["name"]), l)
                    for abi in ABIS for feat in archs[abi].get("features", []) for l in feat.get("layers", []))
            if changed is None:
                lines.append("- Desktop feature layer (optional): incremental `features` overlay on the minimal base, pinned to it by `requiresBase`.")
            elif changed:
                lines.append("- Desktop feature layer (optional): changed.")
            else:
                lines.append("- Desktop feature layer (optional): unchanged.")
        p0, p1 = prev["proot"]["commit"], cur["proot"]["commit"]
        lines.append(f"- proot: {p0[:12]} to {p1[:12]}." if p0 != p1 else f"- proot: unchanged ({p1[:12]}).")
        lines += [f"- Rollback: the manifest's `previous` field points at `{pid}` (harness {h0}). "
                  "An app may install it only when the user asks for it.", ""]
    lines += ["## Download sizes", "",
              "What the app downloads (the proot files ship inside the app itself).", ""]
    if prev is None:
        lines += ["| Architecture | Base layer | Harness layer | First install |", "|---|---|---|---|"]
    else:
        lines += [f"| Architecture | Base layer | Harness layer | First install | Update from `{prev['releaseId']}` |",
                  "|---|---|---|---|---|"]
    for abi in ABIS:
        by = {l["name"]: l for l in archs[abi]["layers"]}
        total = by["base"]["size"] + by["harness"]["size"]
        row = f"| {abi} | {mib(by['base']['size'])} | {mib(by['harness']['size'])} | {mib(total)} |"
        if prev is not None:
            old = {l["name"]: l for l in prev.get("archs", {}).get(abi, {}).get("layers", [])}
            upd = sum(l["size"] for l in archs[abi]["layers"] if not same_layer(old.get(l["name"]), l))
            row += f" {mib(upd)} |" if upd else " nothing |"
        lines.append(row)
    lines.append("")
    return lines


def main():
    ap = argparse.ArgumentParser()
    for opt in ("--artifacts", "--out", "--release-id", "--min-app-version", "--repo", "--key-id"):
        ap.add_argument(opt, required=True)
    ap.add_argument("--sequence", type=int)
    ap.add_argument("--previous-manifest", help="manifest.json of the previous published release (id reuse check)")
    a = ap.parse_args()
    pins = env_file(os.path.join(HERE, "versions.env"))
    desktop_packages = [p.strip() for p in pins.get("DESKTOP_PACKAGES", "").split(",") if p.strip()]
    assert desktop_packages, "versions.env has no DESKTOP_PACKAGES"
    os.makedirs(a.out, exist_ok=True)
    art = a.artifacts
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)

    pa = os.path.join(art, "proot-android")
    pinfo = json.load(open(os.path.join(pa, "proot-android.json")))
    sources = [asset(os.path.join(pa, f), a.out) for f in sorted(os.listdir(pa)) if f.endswith(".tar.gz")]

    archs, layer_docs, desktop_docs, smoke = {}, {}, {}, {}
    for abi in ABIS:
        d = os.path.join(art, f"layers-{abi}")
        doc = json.load(open(os.path.join(d, f"layers-{abi}.json")))
        layer_docs[abi] = doc
        dd = os.path.join(art, f"layers-{abi}-desktop")
        ddoc = json.load(open(os.path.join(dd, f"layers-{abi}.json")))
        desktop_docs[abi] = ddoc
        assert ddoc["abi"] == abi and ddoc["debianArch"] == doc["debianArch"], f"{abi}: desktop build ABI"
        assert ddoc["harnessVersion"] == doc["harnessVersion"] and ddoc["nodeVersion"] == doc["nodeVersion"], \
            f"{abi}: desktop build versions differ"
        assert ddoc["debianSnapshot"] == doc["debianSnapshot"], f"{abi}: desktop Debian snapshot differs"
        assert ddoc["pnpmVersion"] == doc["pnpmVersion"], f"{abi}: desktop pnpm version differs"
        assert ddoc["baseId"].endswith("-desktop"), f"{abi}: desktop baseId {ddoc['baseId']!r} does not end with -desktop"
        smoke[abi] = json.load(open(os.path.join(d, f"smoke-{abi}.json")))
        dsmoke_path = os.path.join(dd, f"smoke-{abi}.json")
        assert os.path.isfile(dsmoke_path), f"{abi}: desktop smoke result missing ({dsmoke_path})"
        dsmoke = json.load(open(dsmoke_path))
        assert dsmoke.get("abi") == abi, f"{abi}: desktop smoke ran another ABI"
        desk = dsmoke.get("desktop")
        assert isinstance(desk, dict) and desk, f"{abi}: desktop smoke result has no desktop field"
        missing_keys = sorted(DESKTOP_SMOKE_KEYS - set(desk))
        assert not missing_keys, f"{abi}: desktop smoke result lacks {missing_keys}"
        failed = sorted(k for k, v in desk.items() if v is not True)
        assert not failed, f"{abi}: desktop smoke checks are not all true: {failed}"
        dp = os.path.join(dd, f"debian-packages-{abi}.txt")
        assert os.path.isfile(dp), f"{abi}: desktop Debian package list missing ({dp})"
        installed = {line.split()[0] for line in open(dp) if line.strip()}
        missing_pkgs = [p for p in desktop_packages if p not in installed]
        assert not missing_pkgs, f"{abi}: desktop Debian package list lacks {missing_pkgs}"
        # The smoke test already stops the build on a failure; this makes the release itself refuse too.
        m = smoke[abi]["modulePack"]
        assert m["responsesIdenticalOnVsOff"] is True and m["outsideTreeModuleFromDisk"] is True, f"{abi}: module pack checks"
        assert m["degradedCasesPassed"] >= 9 and m["callsOk"] >= 20, f"{abi}: module pack checks"
        assert m["buildId"] == doc["modulePack"]["buildId"], f"{abi}: smoke test ran another pack"
        sp = smoke[abi]["shellPermissions"]
        assert sp["catalog"]["ids"] == PRESET_IDS and sp["catalog"]["defaultPreset"] == PRESET_IDS[0], \
            f"{abi}: the harness reports presets {sp['catalog']}, not {PRESET_IDS}"
        assert sp["harnessStarts"] >= 9 and sp["failClosedVariants"] >= 5 and sp["scenariosPassed"] >= 30, f"{abi}: shell permission checks"
        proot = [
            asset(os.path.join(pa, f"android-{abi}-libproot.so"), a.out, installAs="libproot.so"),
            asset(os.path.join(pa, f"android-{abi}-libproot-loader.so"), a.out, installAs="libproot-loader.so"),
        ]
        layers = []
        for name in ("base", "harness"):
            l = doc[name]
            entry = asset(os.path.join(d, l["file"]), a.out)
            assert entry["sha256"] == l["sha256"], f"{l['file']} changed between build and release"
            # The id changes whenever the archive changes: readable part plus the first 12 hex digits
            # of the archive SHA-256. The same bytes always give the same id.
            entry.update({"name": name, "id": f"{l['id']}-{entry['sha256'][:ID_HASH_LEN]}", "compression": "zstd", "zstdWindowLog": 27,
                          "format": "tar (GNU)", "unpackedSize": l["unpackedSize"], "entries": l["entries"],
                          "owns": ["/"] if name == "base" else HARNESS_PATHS})
            if name == "base":
                entry["excludes"] = HARNESS_PATHS
            else:
                # Optional extra fields (unknown fields must be ignored by the app).
                mp, dedupe = doc["modulePack"], doc["dedupe"]
                entry["modulePack"] = {"buildId": mp["buildId"], "packBytes": mp["packBytes"], "modules": mp["modules"]}
                entry["dedupe"] = {"copiesLinked": dedupe["linkedCopies"], "filesSaved": dedupe["filesSaved"], "bytesSaved": dedupe["bytesSaved"]}
            layers.append(entry)
        archs[abi] = {"debianArch": doc["debianArch"], "proot": proot, "layers": layers}
        db = ddoc["base"]
        dsrc = os.path.join(dd, db["file"])
        dname = f"dsh-runtime-base-{abi}-desktop.tar.zst"
        ddst = os.path.join(a.out, dname)
        shutil.copy2(dsrc, ddst)
        dsha = sha256(ddst)
        assert dsha == db["sha256"], f"{dname} changed between build and release"
        archs[abi]["desktopBase"] = {
            "file": dname, "size": os.path.getsize(ddst), "sha256": dsha,
            "name": "base", "id": f"{db['id']}-{dsha[:ID_HASH_LEN]}",
            "compression": "zstd", "zstdWindowLog": 27, "format": "tar (GNU)",
            "unpackedSize": db["unpackedSize"], "entries": db["entries"],
            "owns": ["/"], "excludes": HARNESS_PATHS,
        }
        minimal_base_id = layers[0]["id"]
        assert layers[0]["name"] == "base" and layers[1]["name"] == "harness", f"{abi}: layer order"
        feature_entries = []
        feature_layer_ids = set()
        feat_dir = os.path.join(art, f"features-{abi}")
        if os.path.isdir(feat_dir):
            fdoc_path = os.path.join(feat_dir, f"features-{abi}.json")
            assert os.path.isfile(fdoc_path), f"{abi}: feature description missing ({fdoc_path})"
            fdoc = json.load(open(fdoc_path))
            assert fdoc.get("abi") == abi, f"{abi}: feature description is for ABI {fdoc.get('abi')!r}"
            feature_id = fdoc.get("feature")
            assert feature_id == "desktop", f"{abi}: unexpected feature id {feature_id!r}"
            assert fdoc.get("name") == "desktop", f"{abi}: feature layer name {fdoc.get('name')!r}"
            for k in ("debianArch", "debianSuite", "debianSnapshot", "nodeVersion", "pnpmVersion"):
                assert fdoc.get(k) == doc.get(k), \
                    f"{abi}: feature {k} {fdoc.get(k)!r} differs from minimal base {doc.get(k)!r}"
            assert fdoc.get("baseId") == doc["base"]["id"], \
                f"{abi}: feature baseId {fdoc.get('baseId')!r} != minimal base readable id {doc['base']['id']!r}"
            assert fdoc.get("requiresBase") == minimal_base_id, \
                f"{abi}: feature requiresBase {fdoc.get('requiresBase')!r} != minimal base id {minimal_base_id!r}"
            expected_file = f"dsh-runtime-feature-desktop-{abi}.tar.zst"
            assert fdoc.get("file") == expected_file, f"{abi}: feature file {fdoc.get('file')!r} != {expected_file!r}"
            fsrc = os.path.join(feat_dir, expected_file)
            assert os.path.isfile(fsrc), f"{abi}: feature archive missing ({fsrc})"
            fentry = asset(fsrc, a.out)
            assert fentry["sha256"] == fdoc.get("sha256"), f"{abi}: {expected_file} changed between build and release"
            assert fentry["size"] == fdoc.get("size"), f"{abi}: {expected_file} size differs from feature description"
            feature_layer_id = f"{fdoc['name']}-{fentry['sha256'][:ID_HASH_LEN]}"
            assert fdoc.get("id") == feature_layer_id, \
                f"{abi}: feature layer id {fdoc.get('id')!r} != {feature_layer_id!r}"
            fs_path = os.path.join(feat_dir, f"feature-smoke-{abi}.json")
            assert os.path.isfile(fs_path), f"{abi}: desktop feature smoke result missing ({fs_path})"
            fs = json.load(open(fs_path))
            assert fs.get("abi") == abi, f"{abi}: feature smoke ran another ABI"
            assert fs.get("feature") == "desktop", f"{abi}: feature smoke is for another feature"
            assert fs.get("ran") is True and fs.get("passed") is True, f"{abi}: feature smoke did not pass"
            assert fs.get("featureId") == feature_layer_id, \
                f"{abi}: feature smoke tested feature {fs.get('featureId')!r}, not {feature_layer_id!r}"
            assert fs.get("requiresBase") == minimal_base_id, \
                f"{abi}: feature smoke requiresBase {fs.get('requiresBase')!r} != {minimal_base_id!r}"
            assert fs.get("baseId") == doc["base"]["id"], \
                f"{abi}: feature smoke baseId {fs.get('baseId')!r} != {doc['base']['id']!r}"
            fs_f = fs.get("featureArchive") or {}
            fs_b = fs.get("baseArchive") or {}
            assert fs_f.get("sha256") == fentry["sha256"], \
                f"{abi}: feature smoke tested another feature archive ({fs_f.get('sha256')!r})"
            assert fs_b.get("sha256") == doc["base"]["sha256"], \
                f"{abi}: feature smoke tested another minimal base ({fs_b.get('sha256')!r})"
            fs_desk = fs.get("desktop")
            assert isinstance(fs_desk, dict) and fs_desk, f"{abi}: feature smoke result has no desktop field"
            fs_missing = sorted(DESKTOP_SMOKE_KEYS - set(fs_desk))
            assert not fs_missing, f"{abi}: feature smoke result lacks {fs_missing}"
            fs_failed = sorted(k for k, v in fs_desk.items() if v is not True)
            assert not fs_failed, f"{abi}: feature smoke checks are not all true: {fs_failed}"
            owns = fdoc.get("owns")
            excludes = fdoc.get("excludes")
            assert isinstance(owns, list) and owns and all(isinstance(p, str) and p.startswith("/") for p in owns), \
                f"{abi}: feature owns {owns!r}"
            assert isinstance(excludes, list) and all(isinstance(p, str) and p.startswith("/") for p in excludes), \
                f"{abi}: feature excludes {excludes!r}"
            missing_excl = [p for p in FEATURE_RESERVED_PATHS if p not in excludes]
            assert not missing_excl, f"{abi}: feature excludes lacks {missing_excl}"
            assert fdoc.get("compression") == "zstd", f"{abi}: feature compression {fdoc.get('compression')!r}"
            assert fdoc.get("zstdWindowLog", 27) == 27, f"{abi}: feature zstdWindowLog {fdoc.get('zstdWindowLog')!r}"
            assert fdoc.get("format") == "tar (GNU)", f"{abi}: feature format {fdoc.get('format')!r}"
            assert isinstance(fdoc.get("entries"), int) and fdoc["entries"] > 0, f"{abi}: feature entries {fdoc.get('entries')!r}"
            assert isinstance(fdoc.get("unpackedSize"), int) and fdoc["unpackedSize"] >= 0, \
                f"{abi}: feature unpackedSize {fdoc.get('unpackedSize')!r}"
            used_ids = {l["id"] for l in layers} | {archs[abi]["desktopBase"]["id"]}
            assert feature_layer_id not in used_ids and feature_layer_id not in feature_layer_ids, \
                f"{abi}: duplicate feature layer id {feature_layer_id}"
            feature_layer_ids.add(feature_layer_id)
            fpl_name = f"debian-packages-{abi}-desktop-feature.txt"
            fpl = os.path.join(feat_dir, fpl_name)
            assert os.path.isfile(fpl), f"{abi}: desktop feature Debian package list missing ({fpl})"
            shutil.copy2(fpl, os.path.join(a.out, fpl_name))
            finstalled = {line.split()[0] for line in open(fpl) if line.strip()}
            missing_fpkgs = [p for p in desktop_packages if p not in finstalled]
            assert not missing_fpkgs, f"{abi}: desktop feature package list lacks {missing_fpkgs}"
            base_installed = {line.split()[0] for line in open(os.path.join(d, f"debian-packages-{abi}.txt")) if line.strip()}
            missing_base = sorted(base_installed - finstalled)
            assert not missing_base, f"{abi}: desktop feature package list lacks base packages {missing_base[:10]}"
            feature_entries.append({
                "id": feature_id,
                "requiresBase": fdoc["requiresBase"],
                "layers": [{
                    "file": fentry["file"], "size": fentry["size"], "sha256": fentry["sha256"],
                    "name": fdoc["name"], "id": feature_layer_id,
                    "compression": "zstd", "zstdWindowLog": 27, "format": "tar (GNU)",
                    "unpackedSize": fdoc["unpackedSize"], "entries": fdoc["entries"],
                    "owns": owns, "excludes": excludes,
                }],
            })
        if feature_entries:
            assert len({f["id"] for f in feature_entries}) == len(feature_entries), f"{abi}: duplicate feature id"
            archs[abi]["features"] = feature_entries
        for extra in (f"debian-packages-{abi}.txt",):
            shutil.copy2(os.path.join(d, extra), os.path.join(a.out, extra))
        shutil.copy2(dp, os.path.join(a.out, f"debian-packages-{abi}-desktop.txt"))

    harness_version = layer_docs[ABIS[0]]["harnessVersion"]
    node_version = layer_docs[ABIS[0]]["nodeVersion"]
    pnpm_version = layer_docs[ABIS[0]]["pnpmVersion"]
    snapshot = layer_docs[ABIS[0]]["debianSnapshot"]
    for abi in ABIS:
        for k, v in (("harnessVersion", harness_version), ("nodeVersion", node_version),
                     ("pnpmVersion", pnpm_version), ("debianSnapshot", snapshot)):
            assert layer_docs[abi][k] == v, f"{abi} has a different {k}"

    # What the running harness reported for its presets (both architectures must agree); this is what
    # the optional manifest field `runtime.permissions` describes.
    cat = smoke[ABIS[0]]["shellPermissions"]["catalog"]
    for abi in ABIS:
        assert smoke[abi]["shellPermissions"]["catalog"] == cat, f"{abi} reports other permission presets"
    names = dict(zip(cat["ids"], cat["names"]))
    module_codes, limit_bytes = permission_module_facts()
    assert sorted(module_codes) == sorted(DENIAL_CODES), f"denial codes differ between permission.mjs {sorted(module_codes)} and assemble-release.py {sorted(DENIAL_CODES)}"
    permissions = {
        # 2: the question carries the whole text (limit approvalTextLimitBytes, above it the call is refused),
        # and every denial of the gate has a code. Version 1 shortened the text to 2000 characters and had no codes.
        "version": 2,
        "description": "Two permission presets for the built-in harness, because no kernel sandbox can run in an Android app. "
                       "See the README, 'Shell commands and permissions on Android'.",
        "patch": "/opt/dsh/mobile/android.patch.yml",
        "catalogMethod": "permissionPresets/catalog",
        "presets": [
            {"id": "danger-full-access", "name": names["danger-full-access"], "envValue": "full", "approval": "never",
             "asksBeforeCommands": False},
            {"id": "ask-commands", "name": names["ask-commands"], "envValue": "ask", "approval": "ask",
             "asksBeforeCommands": True},
        ],
        "defaultEnv": "DSH_RUNTIME_DEFAULT_PERMISSION",
        "defaultEnvValues": ["full", "ask"],
        "defaultWhenUnset": "danger-full-access",
        "defaultForUnknownValue": "ask-commands",
        "disableEnv": "DSH_RUNTIME_MOBILE_PATCH",
        "disableValue": "0",
        "approvalChannel": "approval/request, answered with allowed-once or rejected over the harness client protocol",
        "approvalTextComplete": True,
        "approvalTextLimitBytes": limit_bytes,
        "denialCodeField": "tool/result event, data.error.code (data.error.name is DshMobilePermissionDenied)",
        "denialCodes": [{"code": c, "when": DENIAL_CODES[c]} for c in module_codes],
    }

    check_against_previous(archs, a.previous_manifest)
    prev = json.load(open(a.previous_manifest)) if a.previous_manifest and os.path.exists(a.previous_manifest) else None

    # The sequence must keep increasing, also for several releases within one second of the
    # clock (or a clock that is behind): never at or below the previous release.
    sequence = a.sequence or int(now.timestamp())
    if prev is not None and sequence <= prev["sequence"]:
        if a.sequence:
            raise SystemExit(f"--sequence {a.sequence} is not above the previous release's {prev['sequence']}")
        sequence = prev["sequence"] + 1

    manifest = {
        "schemaVersion": 1,
        "releaseId": a.release_id,
        "sequence": sequence,
        "createdAt": now.isoformat().replace("+00:00", "Z"),
        "minAppVersion": a.min_app_version,
        "signing": {"algorithm": "Ed25519", "keyId": a.key_id, "signatureFile": "manifest.json.sig"},
        "assetBaseUrl": f"https://github.com/{a.repo}/releases/download/{a.release_id}/",
        "harness": {"package": "@deepseek-ai/dsh", "version": harness_version, "license": "MIT"},
        "node": {"version": node_version, "home": "/opt/node"},
        "pnpm": {"version": pnpm_version, "bin": "/usr/local/bin/pnpm", "corepackHome": "/opt/corepack"},
        "debian": {"suite": pins["DEBIAN_SUITE"], "snapshot": snapshot,
                   "baseId": layer_docs[ABIS[0]]["baseId"]},
        "proot": {"repo": pins["PROOT_REPO"], "commit": pins["PROOT_COMMIT"], "version": pins["PROOT_VERSION"],
                  "talloc": pins["TALLOC_VERSION"], "ndk": pins["NDK_VERSION"], "androidApi": int(pins["ANDROID_API"]),
                  "license": "GPL-2.0-or-later (talloc: LGPL-3.0-or-later)", "sources": sources},
        "runtime": {
            "entrypoint": "/usr/local/bin/dsh",
            "readinessPrefix": "dsh web: http://127.0.0.1:",
            "fakeProc": [{"source": f"/opt/dsh-runtime/proc/{n}", "target": f"/proc/{n}"}
                         for n in ("stat", "loadavg", "uptime")],
            "resolvConf": "/etc/resolv.conf",
            # Optional. The app needs to do nothing: /usr/local/bin/dsh turns the pack on by itself.
            "startup": {
                "modulePack": {
                    "enabledByDefault": True,
                    "disableEnv": "DSH_RUNTIME_MODULE_PACK",
                    "disableValue": "0",
                    "directory": "/opt/dsh/runtime-pack",
                    "buildIdFile": "/opt/dsh/build-id",
                    "mechanism": "node --import preload that uses module.registerHooks; falls back to normal Node.js on any miss",
                    "validatedNodeVersion": node_version,
                },
                "dedupe": "identical nested packages (same name, version and content) are symlinks to one shared copy",
            },
            # Optional. Present when this harness layer supports the two permission presets and the
            # environment switches; an older runtime has no such field and no presets.
            "permissions": permissions,
        },
        "archs": archs,
    }
    if prev is not None:
        # Optional. Lets an app offer "go back to the previous version": fetch manifestUrl,
        # check its signature (manifest.json.sig next to it) with the same pinned key, and
        # install it only on an explicit user action. See the README.
        manifest["previous"] = {
            "releaseId": prev["releaseId"],
            "harnessVersion": prev["harness"]["version"],
            "sequence": prev["sequence"],
            "manifestUrl": f"https://github.com/{a.repo}/releases/download/{prev['releaseId']}/manifest.json",
        }
    with open(os.path.join(a.out, "manifest.json"), "w") as f:
        json.dump(manifest, f, indent=2)
        f.write("\n")

    # Release notes.
    lines = [
        f"DSH Mobile runtime bundle `{a.release_id}`.",
        "",
    ] + change_notes(prev, manifest, archs) + [
        "## Versions",
        "",
        "| Component | Version |",
        "|---|---|",
        f"| DeepSeek Harness (`@deepseek-ai/dsh`) | {harness_version} |",
        f"| Node.js | {node_version} |",
        f"| pnpm | {pnpm_version} |",
        f"| Debian | {pins['DEBIAN_SUITE']}, snapshot {snapshot} |",
        f"| proot | {pins['PROOT_VERSION']} ([`{pins['PROOT_COMMIT'][:12]}`]({pins['PROOT_REPO']}/tree/{pins['PROOT_COMMIT']})), talloc {pins['TALLOC_VERSION']} static, NDK {pins['NDK_VERSION']} |",
        f"| Minimum app version | {a.min_app_version} |",
        "",
        "## Layers and checks",
        "",
        "| Architecture | Layer | File | Compressed | Unpacked | Entries |",
        "|---|---|---|---|---|---|",
    ]
    for abi in ABIS:
        for l in archs[abi]["layers"]:
            lines.append(f"| {abi} | {l['name']} | `{l['file']}` | {mib(l['size'])} | {mib(l['unpackedSize'])} | {l['entries']:,} |")
        for feat in archs[abi].get("features", []):
            for l in feat["layers"]:
                lines.append(f"| {abi} | {feat['id']}/{l['name']} (feature) | `{l['file']}` | {mib(l['size'])} | {mib(l['unpackedSize'])} | {l['entries']:,} |")
    lines += ["", "| Architecture | proot | loader | Smoke test: first start to ready | Pruned |",
              "|---|---|---|---|---|"]
    for abi in ABIS:
        p, s, pr = archs[abi]["proot"], smoke[abi], layer_docs[abi]["prune"]
        lines.append(f"| {abi} | {p[0]['size']:,} B | {p[1]['size']:,} B | {s['firstStartToReadySeconds']} s "
                     f"| {pr['removedFiles']} files, {mib(pr['removedBytes'])} |")
    lines += ["", "Start-up work in the harness layer (nothing for the app to do):", "",
              "| Architecture | Module pack | Start to ready, pack on (median of 3) | pack off | Path syscalls on / off | Shared nested copies |",
              "|---|---|---|---|---|---|"]
    for abi in ABIS:
        mp, dd, s = layer_docs[abi]["modulePack"], layer_docs[abi]["dedupe"], smoke[abi]["modulePack"]
        sc_on, sc_off = s["packOn"]["pathSyscalls"], s["packOff"]["pathSyscalls"]
        sc = f"{sc_on:,} / {sc_off:,}" if sc_on and sc_off else "not measured"
        lines.append(f"| {abi} | {mib(mp['packBytes'])}, {mp['modules']:,} modules | {s['packOn']['medianSeconds']} s "
                     f"| {s['packOff']['medianSeconds']} s | {sc} "
                     f"| {dd['linkedCopies']} links, {dd['filesSaved']:,} files, {mib(dd['bytesSaved'])} saved |")
    lines += ["", "Shell commands and permissions (nothing for the app to do except choose; see the README):", "",
              "| Architecture | Harness starts | Scenarios passed | Fail-closed variants | Presets, as the running harness reports them |",
              "|---|---|---|---|---|"]
    for abi in ABIS:
        sp = smoke[abi]["shellPermissions"]
        presets = ", ".join(f"`{i}` ({n})" for i, n in zip(sp["catalog"]["ids"], sp["catalog"]["names"]))
        lines.append(f"| {abi} | {sp['harnessStarts']} | {sp['scenariosPassed']} | {sp['failClosedVariants']} | {presets} |")
    lines += ["",
              "`DSH_RUNTIME_DEFAULT_PERMISSION` (`full` or `ask`, default `full`) picks the preset a new session starts with, and "
              "`DSH_RUNTIME_MOBILE_PATCH=0` switches the presets off again (upstream behaviour: every shell command is refused; "
              "the refusal carries the code `SANDBOX_UNAVAILABLE` in some cases and no code in others, see the README). The manifest describes both in the optional field `runtime.permissions`, "
              "version 2: the approval question carries the whole text of the command (never cut; above "
              f"{permission_module_facts()[1]:,} bytes the call is refused with the code `APPROVAL_TEXT_TOO_LARGE` instead of being asked), "
              "and every denial of the gate has a code in the `tool/result` event.",
              "",
              "The module pack is on by default and `DSH_RUNTIME_MODULE_PACK=0` turns it off (see the README). "
              "Smoke test times are from the GitHub Actions runner under a Linux build of the same proot "
              "commit, not from a phone.",
              "",
              f"ELF alignment: arm64 {layer_docs['arm64-v8a']['alignment']['aligned']} of "
              f"{layer_docs['arm64-v8a']['alignment']['checked']} files at 16 KB or more (required). "
              f"x86_64 {layer_docs['x86_64']['alignment']['aligned']} of {layer_docs['x86_64']['alignment']['checked']} "
              "(reported only: Debian builds x86_64 with 4 KB pages). Both proot builds: "
              f"{pinfo['alignmentSummary']}.",
              "",
              "Verify `manifest.json` with `manifest.json.sig` (Ed25519) and the public key in the repository "
              "README before trusting any hash in it. `SHA256SUMS.txt` covers every asset."]
    with open(os.path.join(a.out, "release-notes.md"), "w") as f:
        f.write("\n".join(lines) + "\n")
    print(json.dumps({"releaseId": a.release_id, "harness": harness_version, "node": node_version}))


if __name__ == "__main__":
    main()
