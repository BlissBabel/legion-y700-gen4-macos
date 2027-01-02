#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Aggregate GitHub community plugins (topic:elden-plugin) and feeds (topic:elden-plugin-feed).

Publishes a single static `community-v2.json` index (for the orphan `plugin-index` branch)
so clients load the entire community catalog in 1 mirrored request with zero N+1 fan-out
and zero traffic to the charity relay server.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import pack_eldenpack  # noqa: E402

OFFICIAL_REPO = "chenyuhao0628/legion-y700-gen4-macos"
REPO_NAME_RE = re.compile(r"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$")
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
SAFE_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
MAX_RESPONSE_BYTES = 2 * 1024 * 1024


def validate_catalog_item(item: dict) -> bool:
    if not isinstance(item, dict):
        return False
    pkg_id = item.get("id")
    name = item.get("name")
    version = item.get("version")
    kind = item.get("kind") or "extension"
    slot = item.get("slot")
    dl = item.get("download_url")
    sha = item.get("sha256")
    caps = item.get("capabilities") or []
    min_host = item.get("min_host_version")

    if not isinstance(pkg_id, str) or not pack_eldenpack.VALID_ID_RE.fullmatch(pkg_id):
        return False
    if ".." in pkg_id or pkg_id.endswith("."):
        return False
    if pkg_id.lower().startswith(pack_eldenpack.BUILTIN_PREFIX):
        return False
    if pkg_id.lower().startswith("com.elden.example."):
        return False
    if not isinstance(name, str) or not name.strip():
        return False
    if not isinstance(version, str) or not version.strip():
        return False
    if not isinstance(sha, str) or not SHA256_RE.fullmatch(sha):
        return False
    if not isinstance(dl, str):
        return False
    parsed = urllib.parse.urlparse(dl)
    if parsed.scheme != "https" or not parsed.netloc:
        return False
    if min_host is not None and (not isinstance(min_host, str) or not re.fullmatch(r"^[0-9]+(\.[0-9]+){0,2}$", min_host)):
        return False
    if kind not in pack_eldenpack.VALID_KINDS:
        return False
    if not isinstance(caps, list) or not all(isinstance(c, str) for c in caps):
        return False
    if set(caps) - pack_eldenpack.CAPABILITIES:
        return False
    for capability, target in (
        ("input.key_event", "slot.keyboard"),
        ("input.secure_field", "slot.keyboard"),
        ("input.pointer_event", "slot.trackpad"),
        ("ime.compose", "slot.keyboard.ime"),
    ):
        if capability in caps and (kind != "slot_provider" or slot != target):
            return False

    if kind in pack_eldenpack.CODE_KINDS:
        if kind == "slot_provider":
            if slot not in pack_eldenpack.SLOT_EXPECTED_KINDS or "slot_provider" not in pack_eldenpack.SLOT_EXPECTED_KINDS[slot]:
                return False
        elif slot is not None:
            if slot not in pack_eldenpack.SLOT_EXPECTED_KINDS or kind not in pack_eldenpack.SLOT_EXPECTED_KINDS[slot]:
                return False
    else:
        if caps:
            return False
        if slot not in pack_eldenpack.SLOT_EXPECTED_KINDS or kind not in pack_eldenpack.SLOT_EXPECTED_KINDS[slot]:
            return False
    return True


def matches_github_repo(item: dict, repository: str) -> bool:
    """Verify strict repository-to-ID and same-repository Release URL binding.

    Supports both:
    - Single-plugin repo: id == io.github.<owner>.<repo>, asset == plugin.eldenpack
    - Multi-plugin repo:  id == io.github.<owner>.<repo>.<slug>, asset == <file>.eldenpack
      inside https://github.com/<owner>/<repo>/releases/download/v<X.Y.Z>/<file>.eldenpack
    """
    if not REPO_NAME_RE.fullmatch(repository) or not validate_catalog_item(item):
        return False
    mirrors = item.get("mirror_urls") or []
    if not isinstance(mirrors, list) or len(mirrors) > 0:
        return False
    version = item.get("version", "")
    if not SEMVER_RE.fullmatch(version):
        return False

    repo_prefix = "io.github." + repository.lower().replace("/", ".")
    pkg_id = item["id"]
    dl = item["download_url"]
    escaped_repo = re.escape(repository)

    if pkg_id == repo_prefix:
        return dl == f"https://github.com/{repository}/releases/download/v{version}/plugin.eldenpack"

    if pkg_id.startswith(repo_prefix + "."):
        slug = pkg_id[len(repo_prefix) + 1:]
        if not SAFE_SLUG_RE.fullmatch(slug) or ".." in slug:
            return False
        pattern = rf"^https://github\.com/{escaped_repo}/releases/download/v[0-9]+\.[0-9]+\.[0-9]+/[a-zA-Z0-9][a-zA-Z0-9._-]*\.eldenpack$"
        return bool(re.fullmatch(pattern, dl)) and ".." not in dl

    return False


def parse_repo_plugin_payload(
    raw: bytes,
    repository: str,
    *,
    stars: int | None = None,
    updated_at: str | None = None,
) -> list[dict]:
    """Decode single-item or schema_version=2 multi-item `elden-plugin.json`."""
    try:
        doc = json.loads(raw.decode("utf-8"))
    except Exception:
        return []
    if not isinstance(doc, dict):
        return []

    if doc.get("schema_version") == 2 and isinstance(doc.get("items"), list):
        candidates = doc["items"]
    else:
        candidates = [doc]

    repo_url = f"https://github.com/{repository}"
    valid_items: list[dict] = []
    seen: set[str] = set()
    for raw_item in candidates:
        if not isinstance(raw_item, dict):
            continue
        if not matches_github_repo(raw_item, repository):
            continue
        key = raw_item["id"].lower()
        if key in seen:
            continue
        seen.add(key)
        entry = {
            "id": raw_item["id"],
            "name": raw_item["name"],
            "version": raw_item["version"],
            "author": raw_item.get("author") or repository.split("/")[0],
            "description": raw_item.get("description") or "",
            "kind": raw_item.get("kind") or "extension",
            "slot": raw_item.get("slot"),
            "download_url": raw_item["download_url"],
            "mirror_urls": [],
            "sha256": raw_item["sha256"].lower(),
            "capabilities": raw_item.get("capabilities") or [],
            "min_host_version": raw_item.get("min_host_version"),
            "stars": stars if isinstance(stars, int) and stars >= 0 else None,
            "updated_at": updated_at or raw_item.get("updated_at"),
            "repo_url": repo_url,
            "source_repo": repository,
        }
        if raw_item.get("preview_url"):
            p = urllib.parse.urlparse(str(raw_item["preview_url"]))
            if p.scheme == "https" and p.netloc:
                entry["preview_url"] = str(raw_item["preview_url"])
        valid_items.append(entry)
    return valid_items


def parse_third_party_feed(
    raw: bytes,
    *,
    repository: str,
    feed_url: str,
    repo_description: str | None = None,
    stars: int | None = None,
    updated_at: str | None = None,
) -> dict | None:
    """Validate a community-maintained feed repository (topic:elden-plugin-feed)."""
    if repository.lower() == OFFICIAL_REPO.lower():
        return None
    parsed_url = urllib.parse.urlparse(feed_url)
    if parsed_url.scheme != "https" or not parsed_url.netloc:
        return None
    try:
        doc = json.loads(raw.decode("utf-8"))
    except Exception:
        return None
    if not isinstance(doc, dict) or doc.get("schema_version") != 2:
        return None
    raw_items = doc.get("items")
    if not isinstance(raw_items, list):
        return None
    valid_count = sum(1 for it in raw_items if validate_catalog_item(it))
    if valid_count == 0:
        return None
    feed_name = str(doc.get("feed_name") or repository).strip()[:60]
    desc = (repo_description or "").strip()[:160]
    return {
        "id": "feed.github." + repository.lower().replace("/", "."),
        "name": feed_name or repository,
        "description": desc,
        "url": feed_url,
        "repo_url": f"https://github.com/{repository}",
        "author": repository.split("/")[0],
        "stars": stars if isinstance(stars, int) and stars >= 0 else 0,
        "updated_at": updated_at or doc.get("updated_at"),
        "item_count": valid_count,
    }


def make_http_fetcher(token: str | None = None, timeout: float = 12.0) -> Callable[[str], bytes]:
    def fetch(url: str) -> bytes:
        headers = {"User-Agent": "EldenCenter-PluginIndex/2"}
        if token and urllib.parse.urlparse(url).netloc == "api.github.com":
            headers["Authorization"] = f"Bearer {token}"
            headers["Accept"] = "application/vnd.github+json"
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if resp.status != 200:
                raise urllib.error.HTTPError(url, resp.status, "non-200", resp.headers, None)
            data = resp.read(MAX_RESPONSE_BYTES + 1)
            if len(data) > MAX_RESPONSE_BYTES:
                raise ValueError("response too large")
            return data
    return fetch


def search_github_topic(
    topic: str,
    fetch: Callable[[str], bytes],
    *,
    max_pages: int = 10,
) -> tuple[list[dict], bool]:
    repos: dict[str, dict] = {}
    incomplete = False
    query = urllib.parse.quote(f"topic:{topic} is:public archived:false fork:true", safe="")
    for page in range(1, max_pages + 1):
        url = f"https://api.github.com/search/repositories?q={query}&sort=updated&per_page=100&page={page}"
        payload = json.loads(fetch(url).decode("utf-8"))
        items = payload.get("items") or []
        for repo in items:
            full_name = repo.get("full_name") or ""
            if REPO_NAME_RE.fullmatch(full_name):
                repos[full_name] = {
                    "full_name": full_name,
                    "stars": int(repo.get("stargazers_count") or 0),
                    "updated_at": repo.get("pushed_at") or repo.get("updated_at"),
                    "default_branch": repo.get("default_branch") or "main",
                    "description": repo.get("description") or "",
                }
        total = int(payload.get("total_count") or 0)
        if payload.get("incomplete_results") or total > max_pages * 100:
            incomplete = True
        if page * 100 >= total or not items:
            break
    return [repos[k] for k in sorted(repos)], incomplete


def aggregate(
    fetch: Callable[[str], bytes],
    *,
    previous: dict | None = None,
    workers: int = 8,
    now_iso: str | None = None,
) -> dict:
    now_str = now_iso or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    prev_items_by_repo: dict[str, list[dict]] = {}
    for it in (previous or {}).get("items") or []:
        repo = it.get("source_repo")
        if isinstance(repo, str) and repo:
            prev_items_by_repo.setdefault(repo, []).append(it)
    prev_feeds_by_id: dict[str, dict] = {
        f["id"]: f for f in ((previous or {}).get("discovered_feeds") or []) if isinstance(f, dict) and f.get("id")
    }

    # 1. Discover plugins (topic:elden-plugin)
    plugin_repos, plugin_incomplete = search_github_topic("elden-plugin", fetch, max_pages=10)
    plugin_repo_names = {r["full_name"] for r in plugin_repos}
    collected_items: list[dict] = []
    if plugin_incomplete:
        for repo, old_list in prev_items_by_repo.items():
            if repo not in plugin_repo_names:
                collected_items.extend(old_list)

    def fetch_plugin_repo(repo_meta: dict) -> list[dict]:
        name = repo_meta["full_name"]
        url = f"https://github.com/{name}/releases/latest/download/elden-plugin.json"
        try:
            raw = fetch(url)
            parsed = parse_repo_plugin_payload(
                raw, name, stars=repo_meta["stars"], updated_at=repo_meta["updated_at"]
            )
            return parsed
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return []
            return prev_items_by_repo.get(name, [])
        except Exception:
            return prev_items_by_repo.get(name, [])

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for result in pool.map(fetch_plugin_repo, plugin_repos):
            collected_items.extend(result)

    deduped_items: dict[str, dict] = {}
    for it in collected_items:
        key = it["id"].lower()
        if key not in deduped_items:
            deduped_items[key] = it
    final_items = sorted(
        deduped_items.values(),
        key=lambda x: (-(x.get("stars") or 0), x["id"].lower()),
    )

    # 2. Discover third-party feed repositories (topic:elden-plugin-feed)
    feed_repos, feed_incomplete = search_github_topic("elden-plugin-feed", fetch, max_pages=5)
    discovered_feeds: dict[str, dict] = {}
    if feed_incomplete:
        discovered_feeds.update(prev_feeds_by_id)

    def fetch_feed_repo(repo_meta: dict) -> dict | None:
        name = repo_meta["full_name"]
        if name.lower() == OFFICIAL_REPO.lower():
            return None
        branch = repo_meta.get("default_branch") or "main"
        candidates = [
            f"https://raw.githubusercontent.com/{name}/{branch}/plugins-v2.json",
            f"https://raw.githubusercontent.com/{name}/{branch}/registry/plugins-v2.json",
            f"https://github.com/{name}/releases/latest/download/elden-plugin-feed.json",
        ]
        saw_transient = False
        for url in candidates:
            try:
                raw = fetch(url)
                parsed = parse_third_party_feed(
                    raw,
                    repository=name,
                    feed_url=url,
                    repo_description=repo_meta.get("description"),
                    stars=repo_meta.get("stars"),
                    updated_at=repo_meta.get("updated_at"),
                )
                if parsed:
                    return parsed
            except urllib.error.HTTPError as exc:
                if exc.code != 404:
                    saw_transient = True
            except Exception:
                saw_transient = True
        if saw_transient:
            fid = "feed.github." + name.lower().replace("/", ".")
            return prev_feeds_by_id.get(fid)
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for feed_entry in pool.map(fetch_feed_repo, feed_repos):
            if feed_entry:
                discovered_feeds[feed_entry["id"]] = feed_entry

    final_feeds = sorted(
        discovered_feeds.values(),
        key=lambda x: (-(x.get("stars") or 0), x["id"].lower()),
    )

    return {
        "schema_version": 2,
        "feed_name": "GitHub 社区自动发现",
        "updated_at": now_str,
        "items": final_items,
        "discovered_feeds": final_feeds,
    }


def content_changed(prev: dict | None, current: dict) -> bool:
    if not isinstance(prev, dict):
        return True
    p = {k: v for k, v in prev.items() if k != "updated_at"}
    c = {k: v for k, v in current.items() if k != "updated_at"}
    return p != c


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Aggregate Elden GitHub community plugins & feeds.")
    parser.add_argument("--out", type=Path, required=True, help="Output community-v2.json path")
    parser.add_argument("--previous", type=Path, default=None, help="Optional previous community-v2.json for fallback")
    parser.add_argument("--workers", type=int, default=8, help="Concurrent fetch worker count")
    parser.add_argument("--write-only-if-changed", action="store_true", help="Exit 0 without overwriting if items/feeds are unchanged")
    args = parser.parse_args(argv)

    prev = None
    if args.previous and args.previous.is_file():
        try:
            prev = json.loads(args.previous.read_text(encoding="utf-8"))
        except Exception:
            prev = None

    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    fetch = make_http_fetcher(token=token)
    result = aggregate(fetch, previous=prev, workers=max(1, min(args.workers, 16)))

    if args.write_only_if_changed and not content_changed(prev, result) and args.out.is_file():
        print(f"UNCHANGED: {len(result['items'])} plugins, {len(result['discovered_feeds'])} feeds")
        return 0

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"OK: wrote {args.out} ({len(result['items'])} plugins, {len(result['discovered_feeds'])} feeds)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
