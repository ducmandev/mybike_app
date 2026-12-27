#!/usr/bin/env python3
"""Generate and update `sidestore_source.json` (SideStore / AltStore 2.0 source)
from GitHub Releases of `ducmandev/mybike_app` that contain a `.ipa` asset.

Usage:
    python3 tools/update_sidestore_source.py
    GITHUB_TOKEN=... python3 tools/update_sidestore_source.py
"""

from __future__ import annotations

import json
import os
import re
import sys
import urllib.request
from pathlib import Path

OWNER = "ducmandev"
REPO = "mybike_app"
BRANCH = "main"
BUNDLE_ID = "vn.mybike.mybikeApp"
MIN_OS_VERSION = "15.0"
APP_NAME = "My Bike"
TINT_COLOR = "#00A86B"
ICON_URL = f"https://raw.githubusercontent.com/{OWNER}/{REPO}/{BRANCH}/assets/icon/icon.png"
SOURCE_URL = f"https://raw.githubusercontent.com/{OWNER}/{REPO}/{BRANCH}/sidestore_source.json"
REPO_URL = f"https://github.com/{OWNER}/{REPO}"

ROOT_DIR = Path(__file__).resolve().parent.parent
OUTPUT_FILE = ROOT_DIR / "sidestore_source.json"


def _fetch_releases(limit: int = 30) -> list[dict]:
    url = f"https://api.github.com/repos/{OWNER}/{REPO}/releases?per_page={limit}"
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "mybike-sidestore-source-generator",
    }
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _clean_markdown(text: str) -> str:
    if not text:
        return "Cập nhật cải thiện độ ổn định kết nối BLE và trải nghiệm lái xe."
    cleaned = re.sub(r"^#{1,6}\s*", "", text, flags=re.MULTILINE)
    cleaned = re.sub(r"\*\*(.*?)\*\*", r"\1", cleaned)
    cleaned = re.sub(r"`([^`]+)`", r"\1", cleaned)
    cleaned = re.sub(r"\r\n", "\n", cleaned)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned).strip()
    if len(cleaned) > 1200:
        cleaned = cleaned[:1197].rstrip() + "..."
    return cleaned


def _extract_build_version(rel: dict, fallback_num: int) -> str:
    haystack = f"{rel.get('name', '')}\n{rel.get('body', '')}"
    m = re.search(r"Build\s+(\d+)", haystack, flags=re.IGNORECASE)
    if m:
        return m.group(1)
    return str(fallback_num)


def _extract_version(tag_name: str, asset_name: str) -> str:
    m = re.search(r"(\d+\.\d+\.\d+)", tag_name)
    if m:
        return m.group(1)
    m = re.search(r"(\d+\.\d+\.\d+)", asset_name)
    if m:
        return m.group(1)
    return tag_name.lstrip("vV")


def build_source(releases: list[dict]) -> dict:
    versions: list[dict] = []
    seen_versions: set[str] = set()

    ipa_releases: list[tuple[dict, dict]] = []
    for rel in releases:
        if rel.get("draft"):
            continue
        ipa_asset = next(
            (
                a
                for a in rel.get("assets", [])
                if str(a.get("name", "")).lower().endswith(".ipa")
            ),
            None,
        )
        if ipa_asset is not None:
            ipa_releases.append((rel, ipa_asset))

    total = len(ipa_releases)
    for idx, (rel, asset) in enumerate(ipa_releases):
        ver = _extract_version(rel.get("tag_name", ""), asset.get("name", ""))
        if ver in seen_versions:
            continue
        seen_versions.add(ver)

        published = (
            rel.get("published_at")
            or rel.get("created_at")
            or "2026-12-27T00:00:00Z"
        )
        build_ver = _extract_build_version(rel, fallback_num=max(1, total - idx))
        desc = _clean_markdown(rel.get("body") or rel.get("name") or "")

        versions.append(
            {
                "version": ver,
                "buildVersion": build_ver,
                "date": published,
                "localizedDescription": desc,
                "downloadURL": asset["browser_download_url"],
                "size": int(asset.get("size", 0)),
                "minOSVersion": MIN_OS_VERSION,
            }
        )

    if not versions:
        raise RuntimeError("No GitHub Releases with an .ipa asset found.")

    latest = versions[0]

    app_entry = {
        "name": APP_NAME,
        "bundleIdentifier": BUNDLE_ID,
        "developerName": OWNER,
        "subtitle": "Điều khiển, định vị & cập nhật OTA cho xe điện Dat Bike",
        "localizedDescription": (
            "Ứng dụng điều khiển và theo dõi xe máy điện Dat Bike qua Bluetooth (BLE): "
            "đồng hồ telemetry thời gian thực, tự động khóa/mở theo khoảng cách, ghi hành trình GPS, "
            "bản đồ dẫn đường ngoại tuyến và nâng cấp firmware Fast OTA qua BLE."
        ),
        "iconURL": ICON_URL,
        "tintColor": TINT_COLOR,
        "category": "utilities",
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
        "appPermissions": {
            "entitlements": [],
            "privacy": {
                "NSBluetoothAlwaysUsageDescription": (
                    "Ứng dụng cần quyền truy cập Bluetooth để kết nối, hiển thị thông số và "
                    "điều khiển khóa/mở xe điện My Bike."
                ),
                "NSLocationWhenInUseUsageDescription": (
                    "Ứng dụng cần quyền vị trí để định vị người dùng trên bản đồ, tính toán "
                    "quãng đường và tìm trạm sạc gần nhất cho My Bike."
                ),
                "NSLocationAlwaysAndWhenInUseUsageDescription": (
                    "Ứng dụng cần quyền vị trí liên tục để tự động ghi lại lộ trình di chuyển "
                    "của chuyến đi ngay cả khi ứng dụng chạy ngầm hoặc khóa màn hình."
                ),
            },
        },
        "versions": versions,
    }

    news = [
        {
            "title": f"My Bike v{latest['version']} đã sẵn sàng",
            "identifier": f"mybike-release-{latest['version']}",
            "caption": "Cập nhật 1 chạm trực tiếp từ nguồn GitHub Release qua SideStore / AltStore.",
            "date": latest["date"],
            "tintColor": TINT_COLOR,
            "notify": True,
            "appID": BUNDLE_ID,
            "url": f"{REPO_URL}/releases/tag/v{latest['version']}",
        }
    ]

    return {
        "name": "My Bike Official Source",
        "identifier": "vn.mybike.sidestore.source",
        "subtitle": "Nguồn cập nhật 1 chạm cho ứng dụng My Bike (Dat Bike BLE)",
        "description": (
            "Nguồn SideStore / AltStore chính thức tự động đồng bộ từ GitHub Releases của "
            "ducmandev/mybike_app. Thêm nguồn này vào SideStore để cập nhật bản mới chỉ với 1 chạm."
        ),
        "iconURL": ICON_URL,
        "website": REPO_URL,
        "sourceURL": SOURCE_URL,
        "tintColor": TINT_COLOR,
        "featuredApps": [BUNDLE_ID],
        "apps": [app_entry],
        "news": news,
    }


def main() -> int:
    releases = _fetch_releases()
    source = build_source(releases)
    OUTPUT_FILE.write_text(
        json.dumps(source, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    latest = source["apps"][0]["versions"][0]
    print(
        f"Updated {OUTPUT_FILE.name}: {len(source['apps'][0]['versions'])} IPA version(s), "
        f"latest=v{latest['version']} (build {latest['buildVersion']}, {latest['size']} bytes)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
