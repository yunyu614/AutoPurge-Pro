#!/usr/bin/env python3
"""Check a module ZIP against the KernelSU Modules repository rules.

The rules are the ones documented by KernelSU Modules (developers.kernelsu.org/docs/checks
and the module guide at kernelsu.org). This script mirrors them so a package can be
verified before it reaches CI or the module-release action.

Usage: ksu_package_check.py <module.zip> <module.yaml>
Exit code 0 when every rule passes, 1 otherwise.
"""
import re
import struct
import sys
import zipfile

REQUIRED_PROP = ("id", "name", "version", "versionCode", "author", "description")
ID_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9._-]+$")
RESERVED_SUFFIX = (".json", ".html", ".htm", ".md", ".xml", ".txt")
ALLOWED_METHODS = {0, 8, 9, 14, 95}

errors = []
warnings = []


def err(msg):
    errors.append(msg)


def warn(msg):
    warnings.append(msg)


def normalize(name):
    """Path the way KernelSU extracts it: '.' and empty segments are dropped."""
    return "/".join(seg for seg in name.split("/") if seg not in ("", "."))


def check_module_prop(data):
    if len(data) > 64 * 1024:
        err("prop-too-large: module.prop is larger than 64 KiB")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        err("prop-encoding: module.prop is not valid UTF-8")
        return {}
    if b"\r" in data:
        err("prop-line-ending: module.prop must use LF line breaks")
    values = {}
    seen = {}
    continuation = False
    logical = []
    for raw in text.split("\n"):
        line = raw
        if continuation:
            logical[-1] += line
        else:
            logical.append(line)
        continuation = (len(line) - len(line.rstrip("\\"))) % 2 == 1
    if continuation:
        err("prop-line-invalid: module.prop ends with a line continuation")
    for line in logical:
        stripped = line.lstrip(" \t\f")
        if not stripped or stripped[0] in "#!":
            continue
        if "=" not in line:
            err(f"prop-line-invalid: line without '=': {line[:60]!r}")
            continue
        key, value = line.split("=", 1)
        key = key.strip(" \t\f")
        if key in seen:
            (err if key in REQUIRED_PROP else warn)(
                f"prop-duplicate-key: {key} appears more than once")
        seen[key] = True
        values[key] = value
    for key in REQUIRED_PROP:
        if not values.get(key, "").strip():
            err(f"prop-missing-field: {key} is missing or empty")
    module_id = values.get("id", "").strip()
    if not (2 <= len(module_id) <= 64) or not ID_RE.match(module_id):
        err(f"prop-id-invalid: id {module_id!r} does not match the module id rules")
    if module_id.lower().endswith(RESERVED_SUFFIX):
        err(f"id-reserved-suffix: id {module_id!r} ends with a reserved file suffix")
    code = values.get("versionCode", "").strip()
    if not re.match(r"^[0-9]+$", code):
        err(f"prop-versioncode-invalid: versionCode {code!r} is not a plain decimal integer")
    elif not (1 <= int(code) <= 2147483647):
        err(f"prop-versioncode-range: versionCode {code} is outside 1..2147483647")
    # KernelSU reads module.prop as Java properties: a broken \uXXXX escape breaks the install.
    for match in re.finditer(r"\\u([0-9A-Fa-f]{0,4})", text):
        if len(match.group(1)) != 4 or 0xD800 <= int(match.group(1), 16) <= 0xDFFF:
            err("prop-syntax: malformed \\uXXXX escape in module.prop")
            break
    for key, value in values.items():
        if "\n" in value:
            err(f"prop-multiline: {key} spans several lines")
    return values


def check_manifest(path, module_id):
    try:
        import yaml
    except ImportError:
        warn("manifest-skipped: PyYAML is not installed, module.yaml was not parsed")
        return None
    with open(path, "rb") as handle:
        data = handle.read()
    if len(data) > 64 * 1024:
        err("manifest-too-large: module.yaml is larger than 64 KiB")
    try:
        manifest = yaml.safe_load(data.decode("utf-8"))
    except Exception as exc:  # yaml.YAMLError and UnicodeDecodeError
        err(f"manifest-yaml: module.yaml is not valid YAML: {exc}")
        return None
    if not isinstance(manifest, dict):
        err("manifest-yaml: module.yaml is not a mapping")
        return None
    if manifest.get("schemaVersion") != 1:
        err("manifest-unsupported-version: schemaVersion must be 1")
    for key in ("id", "name", "summary", "description"):
        if not isinstance(manifest.get(key), str) or not manifest.get(key):
            err(f"manifest-schema: {key} is missing or not a string")
    limits = {"name": 100, "summary": 500, "description": 256, "license": 64}
    for key, limit in limits.items():
        value = manifest.get(key)
        if isinstance(value, str) and len(value) > limit:
            err(f"manifest-schema: {key} is longer than {limit} characters")
    if manifest.get("id") != module_id:
        err(f"manifest-id-mismatch: module.yaml id {manifest.get('id')!r} differs from module.prop id {module_id!r}")
    known = {"schemaVersion", "id", "name", "summary", "description", "license", "homepage", "support",
             "tags", "icon", "metamodule", "kind", "authors", "starsRepository", "compatibility", "release"}
    for key in manifest:
        if key not in known:
            warn(f"manifest-schema: unknown field {key} is ignored")
    tags = manifest.get("tags")
    if tags is not None:
        if not isinstance(tags, list) or len(tags) > 10 or any(
                not isinstance(tag, str) or not re.match(r"^[A-Za-z0-9][A-Za-z0-9-]{0,31}$", tag) for tag in tags):
            err("manifest-schema: tags must be at most 10 strings matching ^[A-Za-z0-9][A-Za-z0-9-]{0,31}$")
    pattern = (manifest.get("release") or {}).get("assetPattern")
    if pattern is not None and ("/" in pattern or "\\" in pattern or not pattern):
        err("asset-pattern-invalid: release.assetPattern must be a file name glob without '/' or '\\'")
    description = manifest.get("description")
    if isinstance(description, str):
        import os
        desc_path = os.path.join(os.path.dirname(os.path.abspath(path)), description)
        if not os.path.isfile(desc_path):
            err(f"manifest-path-missing: description file {description!r} does not exist in the repository")
    return manifest


def check_zip(path):
    with open(path, "rb") as handle:
        data = handle.read()
    if len(data) > 100 * 1024 * 1024:
        err("zip-too-large: the ZIP is larger than 100 MiB")
    eocd = data.rfind(b"PK\x05\x06")
    if eocd < 0:
        err("zip-not-zip: no end-of-central-directory record")
        return
    comment_len = struct.unpack_from("<H", data, eocd + 20)[0]
    if eocd + 22 + comment_len != len(data):
        err("zip-not-zip: data is appended after the archive")
    disk = struct.unpack_from("<H", data, eocd + 4)[0]
    if disk != 0 or struct.unpack_from("<H", data, eocd + 6)[0] != 0:
        err("zip-multi-disk: the archive is split into several volumes")
    try:
        archive = zipfile.ZipFile(path)
    except zipfile.BadZipFile as exc:
        err(f"zip-corrupt: {exc}")
        return
    infos = archive.infolist()
    if len(infos) > 20000:
        err("zip-too-many-entries: more than 20000 entries")
    total = 0
    packed = 0
    seen = {}
    for info in infos:
        total += info.file_size
        packed += info.compress_size
        if info.compress_type not in ALLOWED_METHODS:
            err(f"zip-unsupported-method: {info.filename} uses compression method {info.compress_type}")
        if info.flag_bits & 0x1:
            err(f"zip-encrypted: {info.filename} is password protected")
        try:
            name = info.filename
        except Exception:
            err("zip-path-invalid: an entry name cannot be decoded")
            continue
        if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in name):
            err(f"zip-path-invalid: control character in {name!r}")
        if "\\" in name:
            err(f"zip-backslash-path: {name!r}")
        if name.startswith("/") or re.match(r"^[A-Za-z]:", name):
            err(f"zip-absolute-path: {name!r}")
        if ".." in name.split("/"):
            err(f"zip-path-traversal: {name!r}")
        mode = (info.external_attr >> 16) & 0o170000
        if mode == 0o120000:
            warn(f"zip-symlink: {name!r} is a symlink and is skipped by the release action")
        if info.file_size > 0 and info.file_size > 200 * max(info.compress_size, 1):
            err(f"zip-bomb-ratio: {name!r} compresses better than 200:1")
        key = normalize(name)
        if key in seen:
            err(f"zip-duplicate-entry: {name!r} and {seen[key]!r} extract to the same path")
        seen[key] = name
    if total > 512 * 1024 * 1024:
        err("zip-uncompressed-too-large: more than 512 MiB uncompressed")
    if packed and total > 200 * packed:
        err("zip-bomb-ratio: the archive compresses better than 200:1")
    prop = [info for info in infos if normalize(info.filename) == "module.prop"]
    if not prop:
        err("prop-missing: module.prop is not at the root of the ZIP")
        return None
    if prop[0].is_dir():
        err("prop-duplicate-entry: module.prop is a directory")
        return None
    if prop[0].compress_type not in (0, 8):
        err("zip-unsupported-method: module.prop must be stored or deflated")
    try:
        return check_module_prop(archive.read(prop[0]))
    except Exception as exc:
        err(f"zip-entry-corrupt: module.prop cannot be read: {exc}")
        return None


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    zip_path, manifest_path = sys.argv[1:]
    values = check_zip(zip_path) or {}
    module_id = values.get("id", "").strip()
    manifest = check_manifest(manifest_path, module_id) if module_id else None
    if manifest:
        pattern = (manifest.get("release") or {}).get("assetPattern") or "*.zip"
        import fnmatch
        import os
        # The module-release action always names the release asset "<id>-<versionCode>-<version>.zip",
        # so a differently named local build only gets a reminder.
        if not fnmatch.fnmatch(os.path.basename(zip_path), pattern):
            warn(f"asset-name: {os.path.basename(zip_path)!r} does not match release.assetPattern "
                 f"{pattern!r}; the module-release action renames the asset on publish")
    for message in warnings:
        print(f"warning: {message}")
    for message in errors:
        print(f"error: {message}")
    print(f"KernelSU Modules package check: {len(errors)} errors, {len(warnings)} warnings")
    sys.exit(1 if errors else 0)
