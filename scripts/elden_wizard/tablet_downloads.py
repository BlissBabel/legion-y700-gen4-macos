# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Single-source transfers for the tablet. Desktop wizard failover stays independent."""
from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time
import urllib.parse
import urllib.request
from typing import Callable, TypeVar

from . import network, releases
from .state import WizardState

T = TypeVar("T")
GUI_PROGRESS_PREFIX = "@@ELDEN_OTA_JSON@@ "

MIRROR_LABELS: dict[str, str] = {
    "official": "公益加速站（elden.0v0.live）",
    "ghproxy_org": "加速源 1（gh-proxy.org）",
    "wget_la": "加速源 2（wget.la）",
    "hk_ghproxy": "加速源 3（hk.gh-proxy.org）",
    "direct": "GitHub 官方直连",
    "proxy": "本地代理",
    "custom": "自定义镜像",
    "offline": "离线模式",
}


def mirror_label(mode: str) -> str:
    return MIRROR_LABELS.get(mode, mode)


def auto_mirror_enabled() -> bool:
    return os.environ.get("ELDEN_OTA_AUTO_MIRROR") == "1"


def emit_mirror_event(mode: str, reason: str = "") -> None:
    if os.environ.get("ELDEN_OTA_GUI_PROGRESS") != "1":
        return
    payload = {
        "kind": "mirror",
        "mode": mode,
        "title": mirror_label(mode),
        "detail": reason,
    }
    line = GUI_PROGRESS_PREFIX + json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    try:
        sys.stdout.write(line)
        sys.stdout.flush()
    except OSError:
        pass
    status_file = os.environ.get("ELDEN_OTA_STATUS_FILE") or ""
    if status_file:
        try:
            with open(status_file, "a", encoding="utf-8") as fh:
                fh.write(line)
        except OSError:
            pass


def auto_mirror_candidates(current: str, *, dependency: bool = False, allow_official: bool = True) -> list[str]:
    """Build ordered full failover rotation list across mirrors + official public site."""
    if current in ("offline", "proxy"):
        return [current]
    if dependency or not allow_official:
        pool = ["ghproxy_org", "wget_la", "hk_ghproxy", "direct"]
    else:
        pool = ["official", "ghproxy_org", "wget_la", "hk_ghproxy", "direct"]
    ordered: list[str] = []
    if current in pool or current == "custom":
        ordered.append(current)
    for m in pool:
        if m not in ordered:
            ordered.append(m)
    return ordered


def probe_fastest_mirror(
    state: WizardState,
    *,
    tag: str = "latest",
    allow_official: bool = True,
    timeout_s: float = 5.0,
) -> tuple[str, int | None]:
    """Concurrently probe mirrors (+ official public site when eligible) and return fastest reachable mode."""
    if state.mirror_mode in ("offline", "proxy", "custom"):
        return state.mirror_mode, None

    modes = ["official", "ghproxy_org", "wget_la", "hk_ghproxy", "direct"] if allow_official else [
        "ghproxy_org", "wget_la", "hk_ghproxy", "direct",
    ]
    base_url = network._release_download_url(tag, "PREBUILT-SHA256SUMS")

    def _probe_one(mode: str) -> tuple[str, bool, int]:
        t0 = time.monotonic()
        try:
            opener = network._build_url_opener(state)
            if mode == "official":
                req = urllib.request.Request(
                    network.OFFICIAL_INDEX,
                    headers={"User-Agent": "elden-self-update/1.0"},
                )
                with opener.open(req, timeout=timeout_s) as resp:
                    data = json.loads(resp.read(1 << 20))
                rels = data.get("releases") or []
                if not rels:
                    return mode, False, 99999
                top_tag = str(rels[0].get("tag") or "")
                if tag not in ("", "latest", top_tag):
                    return mode, False, 99999
                return mode, True, int((time.monotonic() - t0) * 1000)
            url = network.rewrite_github_url(base_url, mode, state.custom_mirror_prefix)
            req = urllib.request.Request(url, headers={"User-Agent": "elden-self-update/1.0"})
            with opener.open(req, timeout=timeout_s) as resp:
                body = resp.read(8192).decode("utf-8", errors="ignore")
            ok = "elden-prebuilt-boot.tar.zst" in body and "prebuilt-manifest.json" in body
            return mode, ok, int((time.monotonic() - t0) * 1000)
        except Exception:
            return mode, False, 99999

    results: list[tuple[str, bool, int]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(modes)) as ex:
        futs = [ex.submit(_probe_one, m) for m in modes]
        for fut in concurrent.futures.as_completed(futs):
            results.append(fut.result())

    ok_results = sorted((r for r in results if r[1]), key=lambda r: r[2])
    if ok_results:
        best_mode, _, latency_ms = ok_results[0]
        state.mirror_mode = best_mode
        emit_mirror_event(best_mode, f"已自动测速优选：{mirror_label(best_mode)}（{latency_ms} ms）")
        return best_mode, latency_ms
    return state.mirror_mode, None


def make_gui_download_progress_cb(filename: str) -> Callable[[int, int], None] | None:
    """Return a throttled structured JSON progress callback when GUI OTA progress is enabled."""
    if os.environ.get("ELDEN_OTA_GUI_PROGRESS") != "1":
        return None
    status_file = os.environ.get("ELDEN_OTA_STATUS_FILE") or ""
    started = time.monotonic()
    last_emit = 0.0
    last_done = -1

    def cb(done: int, total: int) -> None:
        nonlocal last_emit, last_done
        now = time.monotonic()
        finished = total > 0 and done >= total
        if not finished and done == last_done:
            return
        if not finished and (now - last_emit) < 0.12:
            return
        last_emit = now
        last_done = done
        elapsed = max(now - started, 0.001)
        speed_bps = int(done / elapsed) if done > 0 else 0
        payload = {
            "kind": "download",
            "file": filename,
            "done": int(done),
            "total": int(total),
            "speed_bps": speed_bps,
        }
        line = GUI_PROGRESS_PREFIX + json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
        try:
            sys.stdout.write(line)
            sys.stdout.flush()
        except OSError:
            pass
        if status_file:
            try:
                with open(status_file, "a", encoding="utf-8") as fh:
                    fh.write(line)
            except OSError:
                pass

    return cb


class DownloadFailure(RuntimeError):
    def __init__(self, mode: str, cause: Exception):
        self.mode = mode
        super().__init__(str(cause))


def confirm_switch(mode: str, other: str, error: Exception) -> bool:
    if not sys.stdin.isatty():
        return False
    labels = {"direct": "GitHub 直连", "official": "官网镜像", "ghproxy_org": "gh-proxy.org"}
    print(f"{labels.get(mode, mode)}下载失败（{error}）。是否切换到{labels.get(other, other)}重试？[y/N] ",
          end="", file=sys.stderr, flush=True)
    return sys.stdin.readline().strip().lower() in ("y", "yes", "是")


def with_consent(
    state: WizardState,
    operation: Callable[[], T],
    *,
    dependency: bool = False,
    allow_official: bool = True,
) -> T:
    """Retry failed transfer: full multi-mirror auto-rotation when --auto-mirror is active, else single consent."""
    mode = state.mirror_mode
    if auto_mirror_enabled() and mode != "offline":
        candidates = auto_mirror_candidates(mode, dependency=dependency, allow_official=allow_official)
        orig_mode = mode
        last_exc: Exception | None = None
        last_mode = mode
        for idx, cand in enumerate(candidates):
            is_last = idx == len(candidates) - 1
            state.mirror_mode = cand
            last_mode = cand
            if idx == 0:
                emit_mirror_event(cand)
            tok = network._TRANSFER_OPTIONS.set(
                (network.FAILOVER_SOCKET_TIMEOUT_S if not is_last else 30.0, not is_last)
            )
            try:
                result = operation()
                if dependency:
                    state.mirror_mode = orig_mode
                return result
            except (PermissionError, FileNotFoundError, IsADirectoryError):
                if dependency:
                    state.mirror_mode = orig_mode
                raise
            except Exception as exc:
                last_exc = exc
                if not is_last:
                    nxt = candidates[idx + 1]
                    msg = f"{mirror_label(cand)} 不可用（{exc}），已自动切换至 {mirror_label(nxt)}"
                    print(f"  [自动换源] {msg}", file=sys.stderr, flush=True)
                    emit_mirror_event(nxt, msg)
            finally:
                network._TRANSFER_OPTIONS.reset(tok)
        if dependency:
            state.mirror_mode = orig_mode
        raise DownloadFailure(last_mode, last_exc or RuntimeError("所有下载源均不可用")) from last_exc

    if dependency:
        other = "ghproxy_org" if mode in ("direct", "official") else "direct"
    else:
        other = "direct" if mode == "official" else "official"
    try:
        return operation()
    except (PermissionError, FileNotFoundError, IsADirectoryError):
        raise
    except Exception as exc:
        if mode == "offline" or not confirm_switch(mode, other, exc):
            raise DownloadFailure(mode, exc) from exc
    state.mirror_mode = other
    try:
        return operation()
    except Exception as exc:
        state.mirror_mode = mode
        raise DownloadFailure(other, exc) from exc
    finally:
        if dependency:
            state.mirror_mode = mode


class TabletDownloads:
    def __init__(self, tag: str | None):
        self.tag = tag or "latest"
        self.assets: dict[str, dict] | None = None

    def resolve(self, state: WizardState, name: str, expected: str | None = None) -> tuple[str, str | None]:
        if state.mirror_mode != "official":
            raw = network._release_download_url(self.tag, name)
            return network.rewrite_github_url(raw, state.mirror_mode, state.custom_mirror_prefix), expected
        if self.assets is None:
            req = urllib.request.Request(
                network.OFFICIAL_INDEX,
                headers={"User-Agent": "elden-self-update/1.0"},
            )
            with network._build_url_opener(state).open(req, timeout=15) as response:
                latest = json.loads(response.read(4 << 20))["releases"][0]
            tag = latest["tag"]
            if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+)*-elden", tag) or self.tag not in ("latest", tag):
                raise ValueError("官网镜像尚未同步指定版本。")
            self.tag = tag
            self.assets = {a["name"]: a for a in latest["assets"]}
        asset = self.assets.get(name, {})
        sha = asset.get("sha256") or ""
        path = f"/downloads/{self.tag}/{sha}/{name}"
        if (name not in releases.PREBUILT_REQUIRED_FILES or not re.fullmatch("[0-9a-f]{64}", sha)
                or asset.get("path") != path or expected and sha != expected):
            raise ValueError(f"官网镜像缺少 {name} 或校验值与发布清单不符。")
        return network.OFFICIAL_SITE + path, sha

    def metadata(self, state: WizardState) -> tuple[str, str, dict, dict]:
        opener = network._build_url_opener(state)
        url, sha = self.resolve(state, "PREBUILT-SHA256SUMS")
        with opener.open(urllib.request.Request(url, headers={"User-Agent": "elden-self-update/1.0"}),
                         timeout=15) as response:
            body = response.read(32768)
        digest = hashlib.sha256(body).hexdigest()
        if sha and digest != sha:
            raise ValueError("官网镜像校验清单摘要不符。")
        expected = releases.parse_prebuilt_sums(body.decode("utf-8"))
        manifest = "prebuilt-manifest.json"
        target, sha = self.resolve(state, manifest, expected[manifest])
        req = urllib.request.Request(target, headers={"User-Agent": "elden-self-update/1.0"})
        with opener.open(req, timeout=15) as response:
            data = response.read(65536)
        if hashlib.sha256(data).hexdigest() != sha:
            raise ValueError("系统更新清单与下载源不一致，请重试。")
        remote = json.loads(data)
        if not isinstance(remote, dict) or (self.tag != "latest" and remote.get("release_tag", self.tag) != self.tag):
            raise ValueError("系统更新清单版本不一致。")
        return url, digest, expected, remote

    def download(self, raw_url: str, dst: Path, *, state: WizardState,
                 expected_sha256: str | None = None, validator: Callable[[Path], bool] | None = None) -> Path:
        # The GitHub API may have pinned a release after this client was created.
        match = re.search(r"/releases/download/([^/]+)/", urllib.parse.urlsplit(raw_url).path)
        if self.tag == "latest" and match:
            self.tag = match[1]

        sha = expected_sha256

        def attempt() -> Path:
            nonlocal sha
            size = None
            if state.mirror_mode == "official":
                url, resolved = self.resolve(state, dst.name, expected_sha256)
                if sha is None:
                    sha = resolved  # Keep the index digest if the user retries via GitHub.
                size = self.assets[dst.name].get("size") if self.assets else None
                if size is not None and (not isinstance(size, int) or not 0 < size <= 2 << 30):
                    raise ValueError("官网镜像文件大小异常。")
            else:
                url = network.rewrite_github_url(raw_url, state.mirror_mode, state.custom_mirror_prefix)
            return network.download_verified(url, dst, state=state, expected_sha256=sha,
                                             validator=validator, mirrored_size=size,
                                             progress_cb=make_gui_download_progress_cb(dst.name))
        return with_consent(state, attempt)


def download_dependency(raw_url: str, dst: Path, *, state: WizardState, validator: Callable[[Path], bool]) -> Path:
    # The site only mirrors project releases, not third-party source archives.
    def attempt() -> Path:
        url = network.rewrite_github_url(raw_url, state.mirror_mode, state.custom_mirror_prefix)
        return network.download_verified(url, dst, state=state, validator=validator,
                                         progress_cb=make_gui_download_progress_cb(dst.name))
    return with_consent(state, attempt, dependency=True)
