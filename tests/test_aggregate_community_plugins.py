#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))
import aggregate_community_plugins as agg  # noqa: E402
import pack_eldenpack  # noqa: E402


def _make_theme_dir(root: Path, pkg_id: str, name: str, version: str = "1.0.0") -> Path:
    root.mkdir(parents=True, exist_ok=True)
    (root / "manifest.json").write_text(json.dumps({
        "api_version": 2,
        "id": pkg_id,
        "name": name,
        "version": version,
        "author": "Alice",
        "description": f"{name} 皮肤",
        "kind": "theme_pack",
        "slot": "keyboard.theme",
        "payload": "theme.json",
        "entrypoint": None,
        "capabilities": [],
        "min_host_version": "3.1.0",
    }, ensure_ascii=False, indent=2), encoding="utf-8")
    (root / "theme.json").write_text(json.dumps({"id": pkg_id, "material": "glass"}), encoding="utf-8")
    return root


class TestMultiPluginAndCommunityAggregator(unittest.TestCase):
    def test_multi_plugin_pack_and_check_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            p1 = _make_theme_dir(base / "themes/neon", "io.github.alice.themes.neon", "霓虹玻璃")
            p2 = _make_theme_dir(base / "themes/ink", "io.github.alice.themes.ink", "墨水极简", version="1.2.0")
            dist = base / "dist"

            check = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/pack_eldenpack.py"),
                 str(p1), str(p2), "--github", "Alice/Themes", "--tag", "v2.0.0", "--check-only"],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("check-only", check.stdout)
            self.assertFalse(dist.exists())

            subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/pack_eldenpack.py"),
                 str(p1), str(p2), "--github", "Alice/Themes", "--tag", "v2.0.0", "--out", str(dist)],
                capture_output=True, text=True, check=True,
            )
            self.assertTrue((dist / "neon.eldenpack").is_file())
            self.assertTrue((dist / "ink.eldenpack").is_file())
            listing = json.loads((dist / "elden-plugin.json").read_text(encoding="utf-8"))
            self.assertEqual(listing["schema_version"], 2)
            self.assertEqual(len(listing["items"]), 2)
            for item in listing["items"]:
                self.assertTrue(agg.matches_github_repo(item, "Alice/Themes"))
            # Spoofing another owner/repo must be rejected
            self.assertFalse(agg.matches_github_repo(listing["items"][0], "Bob/Themes"))

            # Reject mismatched prefix during packing
            bad = _make_theme_dir(base / "themes/evil", "io.github.bob.themes.evil", "伪造")
            res = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/pack_eldenpack.py"),
                 str(p1), str(bad), "--github", "Alice/Themes", "--tag", "v2.0.0", "--out", str(dist)],
                capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)

    def test_aggregate_single_multi_and_third_party_feeds(self):
        sha_a = hashlib.sha256(b"single").hexdigest()
        sha_b1 = hashlib.sha256(b"multi1").hexdigest()
        sha_b2 = hashlib.sha256(b"multi2").hexdigest()
        sha_feed = hashlib.sha256(b"feed-item").hexdigest()

        single_json = json.dumps({
            "id": "io.github.dev1.glass",
            "name": "冰霜皮肤",
            "version": "1.0.0",
            "author": "dev1",
            "description": "单插件仓库",
            "kind": "theme_pack",
            "slot": "keyboard.theme",
            "download_url": "https://github.com/Dev1/Glass/releases/download/v1.0.0/plugin.eldenpack",
            "mirror_urls": [],
            "sha256": sha_a,
            "capabilities": [],
            "min_host_version": "3.1.0",
        }).encode()

        multi_json = json.dumps({
            "schema_version": 2,
            "feed_name": "Alice/Themes",
            "items": [
                {
                    "id": "io.github.alice.themes.neon",
                    "name": "霓虹皮肤",
                    "version": "1.0.0",
                    "kind": "theme_pack",
                    "slot": "keyboard.theme",
                    "download_url": "https://github.com/Alice/Themes/releases/download/v1.0.0/neon.eldenpack",
                    "mirror_urls": [],
                    "sha256": sha_b1,
                    "capabilities": [],
                },
                {
                    "id": "io.github.alice.themes.ink",
                    "name": "墨水皮肤",
                    "version": "1.1.0",
                    "kind": "theme_pack",
                    "slot": "keyboard.theme",
                    "download_url": "https://github.com/Alice/Themes/releases/download/v1.0.0/ink.eldenpack",
                    "mirror_urls": [],
                    "sha256": sha_b2,
                    "capabilities": [],
                },
                {
                    # Spoofed external download URL must be silently dropped
                    "id": "io.github.alice.themes.bad",
                    "name": "外链攻击",
                    "version": "1.0.0",
                    "kind": "theme_pack",
                    "slot": "keyboard.theme",
                    "download_url": "https://evil.example/bad.eldenpack",
                    "mirror_urls": [],
                    "sha256": sha_b2,
                    "capabilities": [],
                },
            ],
        }).encode()

        third_party_feed_json = json.dumps({
            "schema_version": 2,
            "feed_name": "社区精选主题合集源",
            "updated_at": "2027-01-02",
            "items": [
                {
                    "id": "com.community.curated.pack",
                    "name": "精选皮肤",
                    "version": "1.0.0",
                    "kind": "theme_pack",
                    "slot": "keyboard.theme",
                    "download_url": "https://example.com/curated.eldenpack",
                    "sha256": sha_feed,
                    "capabilities": [],
                }
            ],
        }).encode()

        plugin_search = json.dumps({
            "total_count": 3,
            "incomplete_results": False,
            "items": [
                {"full_name": "Dev1/Glass", "stargazers_count": 15, "pushed_at": "2027-01-01T12:00:00Z"},
                {"full_name": "Alice/Themes", "stargazers_count": 42, "pushed_at": "2027-01-02T08:00:00Z"},
                {"full_name": "Noise/EmptyRepo", "stargazers_count": 99, "pushed_at": "2027-01-02T00:00:00Z"},
            ],
        }).encode()

        feed_search = json.dumps({
            "total_count": 2,
            "incomplete_results": False,
            "items": [
                {
                    "full_name": "Curator/EldenFeed",
                    "stargazers_count": 28,
                    "pushed_at": "2027-01-02T06:00:00Z",
                    "default_branch": "main",
                    "description": "社区维护的主题与手势精选源",
                },
                {
                    "full_name": agg.OFFICIAL_REPO,
                    "stargazers_count": 999,
                    "pushed_at": "2027-01-02T06:00:00Z",
                    "default_branch": "main",
                    "description": "Official repo should be excluded from third-party feeds",
                },
            ],
        }).encode()

        def fake_fetch(url: str) -> bytes:
            if "topic%3Aelden-plugin-feed" in url:
                return feed_search
            if "topic%3Aelden-plugin" in url:
                return plugin_search
            if url == "https://github.com/Dev1/Glass/releases/latest/download/elden-plugin.json":
                return single_json
            if url == "https://github.com/Alice/Themes/releases/latest/download/elden-plugin.json":
                return multi_json
            if url == "https://raw.githubusercontent.com/Curator/EldenFeed/main/plugins-v2.json":
                return third_party_feed_json
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)

        res = agg.aggregate(fake_fetch, now_iso="2027-01-02T10:00:00Z")
        self.assertEqual(res["schema_version"], 2)
        self.assertEqual(
            [it["id"] for it in res["items"]],
            ["io.github.alice.themes.ink", "io.github.alice.themes.neon", "io.github.dev1.glass"],
        )
        self.assertEqual(res["items"][0]["stars"], 42)
        self.assertEqual(res["items"][0]["source_repo"], "Alice/Themes")
        self.assertEqual(len(res["discovered_feeds"]), 1)
        feed = res["discovered_feeds"][0]
        self.assertEqual(feed["id"], "feed.github.curator.eldenfeed")
        self.assertEqual(feed["item_count"], 1)
        self.assertEqual(feed["stars"], 28)

        # Unchanged content check ignores updated_at timestamp
        res2 = dict(res, updated_at="2027-01-02T10:30:00Z")
        self.assertFalse(agg.content_changed(res, res2))


if __name__ == "__main__":
    unittest.main()
