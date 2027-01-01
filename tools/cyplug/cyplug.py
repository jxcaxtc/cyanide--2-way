#!/usr/bin/env python3
"""cyplug: the reference implementation of PLUGIN-BUNDLE-FORMAT.md.

The rules live in that document; Cyanide/tweaks/plugin_bundle.m and this script
are two implementations of them, so a bundle that validates here should import
there. Same budgets, same rejections.

    cyplug.py validate <file.cyplug>       # check every rule, print each file
    cyplug.py list <file.cyplug>           # manifest summary
    cyplug.py pack <folder> <out.cyplug>   # pack a folder, adding sha256 hashes
    cyplug.py pack --js main.js --id com.you.thing --name Thing --version 1.0 <out.cyplug>
"""
import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

MAX_ARCHIVE_BYTES = 8 * 1024 * 1024
MAX_ENTRIES = 256
MAX_DEPTH = 4
MAX_MANIFEST_BYTES = 64 * 1024
MAX_SCRIPT_BYTES = 512 * 1024
MAX_OTHER_BYTES = 2 * 1024 * 1024
MAX_ID_LEN = 96
MAX_NAME_LEN = 48
MANIFEST = "bundle.json"

FORBIDDEN_EXT = {
    "dylib", "so", "a", "o", "framework", "deb", "ipa", "app",
    "xcarchive", "dsym", "macho", "arm64", "arm64e", "bundle", "plist",
}
PATH_COMPONENT = re.compile(r"^[A-Za-z0-9._-]{1,96}$")
ID_LABEL = re.compile(r"^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$")
VERSION = re.compile(r"^\d{1,6}(\.\d{1,6}){1,2}$")
SHA256 = re.compile(r"^[0-9a-f]{64}$")
# Objective-C class names: a letter first, then letters, digits and single
# underscores. No double underscore: those are reserved for the runtime.
NATIVE_CLASS = re.compile(r"^[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)*$")


class Refused(Exception):
    """One rule said no. The message is what the phone would show."""


def _check_path(name):
    if len(name) > 160:
        raise Refused(f"{name[:40]}…: path longer than 160 characters")
    if name.startswith("/") or "\\" in name or ":" in name:
        raise Refused(f"{name}: not a plain relative path")
    parts = name.split("/")
    if len(parts) > MAX_DEPTH:
        raise Refused(f"{name}: nested deeper than {MAX_DEPTH} folders")
    for part in parts:
        if part in ("", ".", ".."):
            raise Refused(f"{name}: empty, '.' or '..' component")
        if not PATH_COMPONENT.match(part):
            raise Refused(f"{name}: {part!r} may only use letters, digits, dot, dash and underscore")


def _sha256(data):
    return hashlib.sha256(data).hexdigest()


def _load_manifest(entries):
    """bundle.json at the root, or inside the single folder a zip of a folder has."""
    if MANIFEST in entries:
        return "", entries[MANIFEST]
    tops = {name.split("/")[0] for name in entries}
    if len(tops) == 1:
        only = tops.pop()
        nested = f"{only}/{MANIFEST}"
        if nested in entries:
            return f"{only}/", entries[nested]
    raise Refused(f"no {MANIFEST} at the top of the archive")


def _validate_manifest(manifest, prefix, entries):
    if not isinstance(manifest, dict):
        raise Refused(f"{MANIFEST} is not a JSON object")
    if manifest.get("spec") != 1:
        raise Refused(f'{MANIFEST} needs "spec": 1')
    bundle_id = manifest.get("id")
    if not isinstance(bundle_id, str) or not (3 <= len(bundle_id) <= MAX_ID_LEN):
        raise Refused('"id" must be a string of 3–96 characters')
    labels = bundle_id.split(".")
    if len(labels) < 2 or not all(ID_LABEL.match(label) for label in labels):
        raise Refused('"id" must be lower-case reverse-DNS, e.g. "com.you.thing"')
    name = manifest.get("name")
    if not isinstance(name, str) or not (1 <= len(name.strip()) <= MAX_NAME_LEN):
        raise Refused(f'"name" must be 1–{MAX_NAME_LEN} characters')
    version = manifest.get("version")
    if not isinstance(version, str) or not VERSION.match(version):
        raise Refused('"version" must look like 1.0 or 1.2.3')
    kind = manifest.get("kind")
    if kind not in ("script", "native"):
        raise Refused('"kind" must be "script" or "native"')

    entry = None
    if kind == "script":
        entry = manifest.get("entry", "main.js")
        if not isinstance(entry, str) or not entry.lower().endswith(".js"):
            raise Refused('"entry" must be a relative .js path')
        _check_path(entry)
        if (prefix + entry) not in entries:
            raise Refused(f'"entry" points at {entry}, which the archive does not contain')

    if kind == "native":
        native = manifest.get("native")
        if not isinstance(native, dict):
            raise Refused('a native bundle needs "native": { "class": "MyPluginClass" }')
        klass = native.get("class")
        if not isinstance(klass, str) or not NATIVE_CLASS.match(klass):
            raise Refused('"native.class" must be a plain Objective-C class name')
        sources = native.get("sources")
        if sources is not None:
            if not isinstance(sources, list) or not sources:
                raise Refused('"native.sources" must be a non-empty array of .m paths')
            for source in sources:
                if not isinstance(source, str) or not source.endswith(".m"):
                    raise Refused('every entry of "native.sources" must be a .m path')
                _check_path(source)
                if (prefix + source) not in entries:
                    raise Refused(f'"native.sources" lists {source}, which the archive does not contain')
        elif not any(name.endswith(".m") for name in entries):
            raise Refused('a native bundle carries at least one .m source')

    declared = manifest.get("files")
    if declared is not None:
        if not isinstance(declared, list):
            raise Refused('"files" must be an array of { "path", "sha256" }')
        listed = set()
        for item in declared:
            if not isinstance(item, dict):
                raise Refused('"files" holds something that is not an object')
            path = item.get("path")
            digest = item.get("sha256")
            if not isinstance(path, str) or not isinstance(digest, str) or not SHA256.match(digest):
                raise Refused('each "files" entry needs a relative "path" and a 64-character "sha256"')
            _check_path(path)
            key = prefix + path
            if key not in entries:
                raise Refused(f'"files" lists {path}, which the archive does not contain')
            if _sha256(entries[key]) != digest:
                raise Refused(f"{path} does not match its declared sha256")
            listed.add(key)
        listed.add(prefix + MANIFEST)
        extras = [name for name in entries if name not in listed]
        if extras:
            raise Refused(f"{extras[0]} is not listed in \"files\"; no extras are allowed then")
    return bundle_id, name, version, kind, entry


def validate_archive(path):
    archive = Path(path)
    if archive.suffix.lower() not in (".cyplug", ".zip"):
        raise Refused("only .cyplug (or .zip) bundles can be imported")
    size = archive.stat().st_size
    if size == 0:
        raise Refused("the selected file is empty")
    if size > MAX_ARCHIVE_BYTES:
        raise Refused(f"the bundle is {size} bytes; the limit is {MAX_ARCHIVE_BYTES}")

    entries = {}
    with zipfile.ZipFile(archive) as zf:
        infos = [info for info in zf.infolist() if not info.is_dir()]
        if len(infos) > MAX_ENTRIES:
            raise Refused(f"a bundle may hold at most {MAX_ENTRIES} files")
        for info in infos:
            name = info.filename
            _check_path(name)
            mode = info.external_attr >> 16
            if mode and (mode & 0o170000) == 0o120000:
                raise Refused(f"{name} is a symbolic link; bundles may not link out of themselves")
            ext = name.rsplit(".", 1)[-1].lower() if "." in name else ""
            if ext in FORBIDDEN_EXT:
                raise Refused(f"{name} is compiled code; ship .m/.h sources and rebuild Cyanide")
            data = zf.read(info)
            if not data:
                raise Refused(f"{name} is empty")
            cap = MAX_SCRIPT_BYTES if name.rsplit("/", 1)[-1] == "main.js" else MAX_OTHER_BYTES
            if len(data) > cap:
                raise Refused(f"{name} is {len(data)} bytes; the limit is {cap}")
            entries[name] = data

    manifest_blob = None
    prefix, manifest_blob = _load_manifest(entries)
    if len(manifest_blob) > MAX_MANIFEST_BYTES:
        raise Refused(f"{MANIFEST} is larger than 64 KiB")
    try:
        manifest = json.loads(manifest_blob.decode("utf-8"))
    except Exception as exc:
        raise Refused(f"{MANIFEST} is not UTF-8 JSON ({exc})") from exc

    bundle_id, name, version, kind, entry = _validate_manifest(manifest, prefix, entries)
    if kind == "script":
        script = entries[prefix + entry]
        try:
            text = script.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise Refused(f"{entry} is not UTF-8 text") from exc
        if not text.strip():
            raise Refused(f"{entry} is empty")
    return {
        "id": bundle_id,
        "name": name,
        "version": version,
        "kind": kind,
        "entry": (prefix + entry) if entry else None,
        "files": sorted(entries),
        "manifest": manifest,
        "prefix": prefix,
        "entries": entries,
    }


def cmd_validate(args):
    try:
        info = validate_archive(args.file)
    except Refused as exc:
        print(f"REFUSED: {exc}")
        return 1
    print(f"OK: {info['name']} {info['version']} ({info['id']}, kind={info['kind']})")
    for name in info["files"]:
        print(f"  {len(info['entries'][name]):>8}  {name}")
    if info["kind"] == "native":
        ident = info["id"]
        print("NOTE: native sources are stored, not compiled: copy this bundle into the repo as "
              f"plugins/native/{ident}/ and rebuild "
              "(scripts/plugin_native_gen.py compiles it in).")
    return 0


def cmd_list(args):
    try:
        info = validate_archive(args.file)
    except Refused as exc:
        print(f"REFUSED: {exc}")
        return 1
    print(json.dumps({k: info[k] for k in ("id", "name", "version", "kind", "entry")}, indent=2))
    return 0


def _pack(files, out):
    """files: list of (arcname, bytes). Writes bundle.json last for readability."""
    out = Path(out)
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
        for arcname, data in sorted(files, key=lambda item: item[0] == MANIFEST):
            zf.writestr(arcname, data)
    print(f"wrote {out} ({out.stat().st_size} bytes)")
    return 0


def cmd_pack_folder(args):
    root = Path(args.folder)
    if not (root / MANIFEST).exists():
        print(f"error: {root}/{MANIFEST} is missing", file=sys.stderr)
        return 2
    manifest = json.loads((root / MANIFEST).read_text("utf-8"))
    files, hashes = [], []
    for item in sorted(root.rglob("*")):
        if not item.is_file():
            continue
        rel = item.relative_to(root).as_posix()
        data = item.read_bytes()
        files.append((rel, data))
        if rel != MANIFEST:
            hashes.append({"path": rel, "sha256": _sha256(data)})
    if hashes and "files" not in manifest:
        # Hashes are optional, but a packed bundle is more useful with them: the
        # phone can then refuse a bundle that was tampered with in transit.
        manifest["files"] = hashes
        files = [(name, json.dumps(manifest, indent=2).encode() if name == MANIFEST else data)
                 for name, data in files]
    return _pack(files, args.out)


def cmd_pack_js(args):
    script = Path(args.js)
    if not script.exists():
        print(f"error: {script} not found", file=sys.stderr)
        return 2
    data = script.read_bytes()
    manifest = {
        "spec": 1,
        "id": args.id,
        "name": args.name,
        "version": args.version,
        "kind": "script",
        "entry": "main.js",
        "files": [{"path": "main.js", "sha256": _sha256(data)}],
    }
    return _pack([(MANIFEST, json.dumps(manifest, indent=2).encode()), ("main.js", data)], args.out)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    v = sub.add_parser("validate", help="check a bundle against the rules")
    v.add_argument("file")
    v.set_defaults(func=cmd_validate)

    l = sub.add_parser("list", help="print the manifest summary")
    l.add_argument("file")
    l.set_defaults(func=cmd_list)

    f = sub.add_parser("pack", help="pack a folder that already has bundle.json")
    f.add_argument("folder")
    f.add_argument("out")
    f.set_defaults(func=cmd_pack_folder)

    j = sub.add_parser("pack-js", help="pack one .js as a script bundle")
    j.add_argument("--js", required=True)
    j.add_argument("--id", required=True)
    j.add_argument("--name", required=True)
    j.add_argument("--version", default="1.0")
    j.add_argument("out")
    j.set_defaults(func=cmd_pack_js)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
