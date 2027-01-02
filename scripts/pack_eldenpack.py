#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Validate and pack an EldenCenter Protocol v2 plugin/theme/layout directory into `.eldenpack`."""
import argparse
import hashlib
import json
import os
import re
import sys
import zipfile
from pathlib import Path

VALID_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,126}[A-Za-z0-9]?$")
BUILTIN_PREFIX = "org.elden.builtin."
VALID_KINDS = {"theme_pack", "layout_pack", "widget", "slot_provider", "extension"}
CODE_KINDS = {"widget", "slot_provider", "extension"}
SLOT_EXPECTED_KINDS = {
    "keyboard.theme": {"theme_pack"},
    "keyboard.layout": {"layout_pack"},
    "keyboard.lexicon": {"layout_pack"},
    "keyboard.symbols": {"layout_pack"},
    "keyboard.shortcuts": {"layout_pack"},
    "trackpad.theme": {"theme_pack"},
    "trackpad.gestures": {"layout_pack"},
    "center.theme": {"theme_pack"},
    "overlay.theme": {"theme_pack"},
    "lockscreen.theme": {"theme_pack"},
    "automation.profile": {"layout_pack"},
    "center.widget": {"widget", "extension"},
    "menubar.widget": {"widget", "extension"},
    "center.page": {"widget", "extension"},
    "slot.keyboard": {"slot_provider"},
    "slot.keyboard.ime": {"slot_provider"},
    "slot.trackpad": {"slot_provider"},
    "slot.control_center": {"slot_provider"},
    "slot.overlay.rotation": {"slot_provider"},
    "slot.overlay.hud": {"slot_provider"},
    "slot.voice": {"slot_provider"},
}
CAPABILITIES = {
    "telemetry.read", "ui.statusbar", "ui.card", "ui.overlay", "ui.panel",
    "input.insert_text", "hardware.haptic", "system.control", "input.key_event",
    "input.secure_field", "input.pointer_event", "focus.observe", "display.observe",
    "ime.compose", "diagnostics.read",
}
MAX_ENTRIES = 256
MAX_BYTES = 32 * 1024 * 1024


class PackValidationError(ValueError):
    pass


def _check_safe_rel(root: Path, rel: str) -> Path:
    if not isinstance(rel, str):
        raise PackValidationError(f"Resource path must be string: {rel!r}")
    s = rel.strip()
    if not s or s.startswith("/") or "\\" in s or "\x00" in s:
        raise PackValidationError(f"Unsafe resource path: {rel!r}")
    parts = s.split("/")
    if ".." in parts or "" in parts:
        raise PackValidationError(f"Path traversal forbidden: {rel!r}")
    base = root.resolve()
    cand = (base / s).resolve()
    try:
        cand.relative_to(base)
    except ValueError as exc:
        raise PackValidationError(f"Resource escapes package root: {rel!r}") from exc
    if not cand.is_file():
        raise PackValidationError(f"Missing resource file: {rel!r}")
    return cand


def validate_package_dir(src_dir: Path) -> tuple[dict, list[Path]]:
    if not src_dir.is_dir():
        raise PackValidationError(f"Source directory not found: {src_dir}")

    # Reject symlinks & special files anywhere in package root.
    files: list[Path] = []
    total_bytes = 0
    for dirpath, dirnames, filenames in os.walk(src_dir, followlinks=False):
        dp = Path(dirpath)
        for dname in list(dirnames):
            p = dp / dname
            if p.is_symlink():
                raise PackValidationError(f"Symlink forbidden: {p.relative_to(src_dir)}")
            if dname == "__pycache__":
                dirnames.remove(dname)
        dirnames.sort()
        for fname in sorted(filenames):
            if fname == ".DS_Store":
                continue
            p = dp / fname
            if p.is_symlink():
                raise PackValidationError(f"Symlink forbidden: {p.relative_to(src_dir)}")
            if not p.is_file():
                raise PackValidationError(f"Special file forbidden: {p.relative_to(src_dir)}")
            files.append(p)
            total_bytes += p.stat().st_size

    if len(files) > MAX_ENTRIES:
        raise PackValidationError(f"Too many files ({len(files)} > {MAX_ENTRIES})")
    if total_bytes > MAX_BYTES:
        raise PackValidationError(f"Package too large ({total_bytes} > {MAX_BYTES} bytes)")

    manifest_path = src_dir / "manifest.json"
    if not manifest_path.is_file() or manifest_path.is_symlink():
        raise PackValidationError("Missing manifest.json at package root")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except Exception as exc:
        raise PackValidationError(f"Invalid manifest.json: {exc}") from exc
    if not isinstance(manifest, dict):
        raise PackValidationError("manifest.json must be a JSON object")

    pkg_id = manifest.get("id", "")
    if not isinstance(pkg_id, str) or not VALID_ID_RE.fullmatch(pkg_id) or ".." in pkg_id or pkg_id.endswith("."):
        raise PackValidationError(f"Invalid plugin id: {pkg_id!r}")
    if pkg_id.lower().startswith(BUILTIN_PREFIX):
        raise PackValidationError(f"Builtin namespace '{BUILTIN_PREFIX}*' is reserved")

    for field in ("name", "version"):
        value = manifest.get(field)
        if not isinstance(value, str) or not value.strip():
            raise PackValidationError(f"Missing {field}")
    minimum = manifest.get("min_host_version")
    if minimum is not None and (not isinstance(minimum, str)
                                or not re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", minimum)):
        raise PackValidationError("Invalid min_host_version")
    api_ver = manifest.get("api_version", 1)
    if type(api_ver) is not int or api_ver not in (1, 2):
        raise PackValidationError(f"Unsupported api_version: {api_ver!r}")

    for field in ("author", "description", "kind", "slot", "preview", "payload", "entrypoint", "ui_placement"):
        if manifest.get(field) is not None and not isinstance(manifest[field], str):
            raise PackValidationError(f"{field} must be a string")
    args = manifest.get("args", [])
    if not isinstance(args, list) or not all(isinstance(arg, str) for arg in args):
        raise PackValidationError("args must be a list of strings")
    kind = manifest.get("kind") or "extension"
    if kind not in VALID_KINDS:
        raise PackValidationError(f"Unknown kind: {kind!r}")

    slot = manifest.get("slot")
    caps = manifest.get("capabilities", [])
    if not isinstance(caps, list) or not all(isinstance(c, str) for c in caps):
        raise PackValidationError("capabilities must be a list of strings")

    unknown = set(caps) - CAPABILITIES
    if unknown:
        raise PackValidationError(f"Unknown capabilities: {sorted(unknown)}")
    for capability, target in (
        ("input.key_event", "slot.keyboard"),
        ("input.secure_field", "slot.keyboard"),
        ("input.pointer_event", "slot.trackpad"),
        ("ime.compose", "slot.keyboard.ime"),
    ):
        if capability in caps and (kind != "slot_provider" or slot != target):
            raise PackValidationError(f"{capability} requires {target}")

    entry = manifest.get("entrypoint")
    payload = manifest.get("payload")

    if kind in CODE_KINDS:
        if not entry or not isinstance(entry, str):
            raise PackValidationError(f"Executable kind '{kind}' requires entrypoint")
        _check_safe_rel(src_dir, entry)
        if kind == "slot_provider":
            if slot not in SLOT_EXPECTED_KINDS or "slot_provider" not in SLOT_EXPECTED_KINDS[slot]:
                raise PackValidationError(f"slot_provider cannot bind to slot {slot!r}")
        elif slot and (slot not in SLOT_EXPECTED_KINDS or (
                (api_ver == 2 or kind == "widget") and kind not in SLOT_EXPECTED_KINDS[slot])):
            raise PackValidationError(f"{kind} cannot bind to slot {slot!r}")
    else:
        if entry:
            raise PackValidationError(f"Declarative pack '{kind}' must not define entrypoint")
        if caps:
            raise PackValidationError(f"Declarative pack '{kind}' must have empty capabilities")
        if slot not in SLOT_EXPECTED_KINDS or kind not in SLOT_EXPECTED_KINDS[slot]:
            raise PackValidationError(f"Slot {slot!r} does not accept kind {kind!r}")
        if not payload or not isinstance(payload, str) or not payload.lower().endswith(".json"):
            raise PackValidationError(f"Declarative pack '{kind}' requires a .json payload")
        payload_path = _check_safe_rel(src_dir, payload)
        try:
            pdata = json.loads(payload_path.read_text(encoding="utf-8"))
        except Exception as exc:
            raise PackValidationError(f"Invalid payload JSON '{payload}': {exc}") from exc
        if not isinstance(pdata, dict):
            raise PackValidationError(f"Payload '{payload}' must be a JSON object")

        if "id" in pdata and pdata["id"] != pkg_id:
            raise PackValidationError("Payload id must match manifest id")

    preview = manifest.get("preview")
    if preview:
        _check_safe_rel(src_dir, preview)

    assets = manifest.get("assets", [])
    if not isinstance(assets, list):
        raise PackValidationError("assets must be a list of relative paths")
    for asset in assets:
        _check_safe_rel(src_dir, asset)

    return manifest, sorted(files, key=lambda p: p.relative_to(src_dir).as_posix())


def build_eldenpack(src_dir: Path, out_path: Path) -> tuple[dict, str]:
    manifest, files = validate_package_dir(src_dir)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for fpath in files:
            rel = fpath.relative_to(src_dir).as_posix()
            st = fpath.stat()
            zi = zipfile.ZipInfo(rel, date_time=(2026, 1, 1, 0, 0, 0))
            zi.create_system = 3
            zi.external_attr = ((st.st_mode & 0o777) | 0o100000) << 16
            zf.writestr(zi, fpath.read_bytes())
    digest = hashlib.sha256(out_path.read_bytes()).hexdigest()
    return manifest, digest


SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
GITHUB_REPO_RE = re.compile(r"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$")
SAFE_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")


def _make_snippet(manifest: dict, download_url: str, digest: str) -> dict:
    return {
        "id": manifest["id"],
        "name": manifest.get("name", manifest["id"]),
        "version": manifest.get("version", "1.0.0"),
        "author": manifest.get("author", "Community"),
        "description": manifest.get("description", ""),
        "kind": manifest.get("kind") or "extension",
        "slot": manifest.get("slot"),
        "download_url": download_url,
        "mirror_urls": [],
        "sha256": digest,
        "capabilities": manifest.get("capabilities", []),
        "min_host_version": manifest.get("min_host_version"),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate & pack one or more Elden .eldenpack archives.")
    parser.add_argument("source_dirs", nargs="+", type=Path, help="Plugin/theme/layout director(ies) containing manifest.json")
    parser.add_argument("--out", type=Path, default=None, help="Output .eldenpack path (single mode) or dist directory (GitHub/multi mode)")
    parser.add_argument("--download-url", default="", help="Optional HTTPS download URL for registry snippet (single mode)")
    parser.add_argument("--github", metavar="OWNER/REPO", help="Generate GitHub release assets (supports single-plugin and multi-plugin repos)")
    parser.add_argument("--tag", help="Release tag, must match vX.Y.Z (and equal v<manifest version> in single-plugin mode)")
    parser.add_argument("--feed-name", default="", help="Optional display name for multi-plugin collection metadata")
    parser.add_argument("--check-only", action="store_true", help="Validate manifest, payload, and GitHub naming rules without writing archives")
    args = parser.parse_args(argv)

    sources = [p.resolve() for p in args.source_dirs]
    try:
        validated = [(src, *validate_package_dir(src)) for src in sources]

        if args.github:
            if not GITHUB_REPO_RE.fullmatch(args.github):
                raise PackValidationError(f"Invalid GitHub repository: {args.github!r}")
            expected_prefix = "io.github." + args.github.lower().replace("/", ".")
            if not args.tag or not re.fullmatch(r"^v[0-9]+\.[0-9]+\.[0-9]+$", args.tag):
                raise PackValidationError("Use a vX.Y.Z tag (e.g. v1.0.0)")

            single_exact = len(validated) == 1 and validated[0][1]["id"] == expected_prefix
            dist_dir = args.out or Path("dist")
            if single_exact:
                src, manifest, files = validated[0]
                version = manifest["version"]
                if not SEMVER_RE.fullmatch(version) or args.tag != f"v{version}":
                    raise PackValidationError("Use a vX.Y.Z tag matching manifest.version")
                if args.check_only:
                    print(f"OK (check-only): {manifest['id']} v{version} ({len(files)} files)")
                    return 0
                out_path = dist_dir / "plugin.eldenpack"
                dl_url = f"https://github.com/{args.github}/releases/download/{args.tag}/plugin.eldenpack"
                manifest, digest = build_eldenpack(src, out_path)
                snippet = _make_snippet(manifest, dl_url, digest)
                listing = out_path.with_name("elden-plugin.json")
                listing.write_text(json.dumps(snippet, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
                print(f"OK: packed {len(files)} files -> {out_path}")
                print(f"SHA-256: {digest}")
                print(json.dumps(snippet, ensure_ascii=False, indent=2))
                return 0

            # Multi-plugin collection repository (or single prefixed item in a collection repo)
            seen_ids: set[str] = set()
            seen_slugs: set[str] = set()
            plan: list[tuple[Path, dict, list[Path], str]] = []
            for src, manifest, files in validated:
                pkg_id = manifest["id"]
                version = manifest["version"]
                if not SEMVER_RE.fullmatch(version):
                    raise PackValidationError(f"Plugin {pkg_id} version must be X.Y.Z (got {version!r})")
                if pkg_id == expected_prefix:
                    slug = "plugin"
                elif pkg_id.startswith(expected_prefix + "."):
                    slug = pkg_id[len(expected_prefix) + 1:]
                    if not SAFE_SLUG_RE.fullmatch(slug) or ".." in slug:
                        raise PackValidationError(f"Invalid collection plugin slug in id: {pkg_id!r}")
                else:
                    if len(validated) == 1:
                        raise PackValidationError(f"GitHub id must be {expected_prefix} (or {expected_prefix}.<slug> for a multi-plugin repo)")
                    raise PackValidationError(f"GitHub collection id must start with {expected_prefix}. (got {pkg_id!r})")
                if pkg_id in seen_ids:
                    raise PackValidationError(f"Duplicate plugin id in collection: {pkg_id!r}")
                if slug in seen_slugs:
                    raise PackValidationError(f"Duplicate archive slug in collection: {slug!r}")
                seen_ids.add(pkg_id)
                seen_slugs.add(slug)
                plan.append((src, manifest, files, slug))

            if args.check_only:
                for _, manifest, files, slug in plan:
                    print(f"OK (check-only): {manifest['id']} v{manifest['version']} -> {slug}.eldenpack ({len(files)} files)")
                return 0

            items: list[dict] = []
            for src, manifest, files, slug in plan:
                archive_name = f"{slug}.eldenpack"
                out_path = dist_dir / archive_name
                dl_url = f"https://github.com/{args.github}/releases/download/{args.tag}/{archive_name}"
                manifest, digest = build_eldenpack(src, out_path)
                items.append(_make_snippet(manifest, dl_url, digest))
                print(f"OK: packed {len(files)} files -> {out_path} (SHA-256: {digest})")

            collection = {
                "schema_version": 2,
                "feed_name": args.feed_name.strip() or args.github,
                "items": items,
            }
            listing = dist_dir / "elden-plugin.json"
            listing.write_text(json.dumps(collection, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            print(json.dumps(collection, ensure_ascii=False, indent=2))
            return 0

        if len(validated) != 1:
            raise PackValidationError("Passing multiple source_dirs requires --github OWNER/REPO --tag vX.Y.Z")
        src, manifest, files = validated[0]
        if args.check_only:
            print(f"OK (check-only): {manifest['id']} v{manifest.get('version', '1.0.0')} ({len(files)} files)")
            return 0
        out_path = args.out or (Path.cwd() / f"{manifest['id']}-{manifest.get('version', '1.0.0')}.eldenpack")
        manifest, digest = build_eldenpack(src, out_path)
    except PackValidationError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    snippet = _make_snippet(manifest, args.download_url or f"https://example.com/{out_path.name}", digest)
    print(f"OK: packed {len(files)} files -> {out_path}")
    print(f"SHA-256: {digest}")
    print(json.dumps(snippet, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
