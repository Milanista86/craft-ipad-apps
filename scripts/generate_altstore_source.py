#!/usr/bin/env python3
"""
Generates the official AltStore / SideStore / Feather Source v2 catalog (apps.json)
for all 13 ArtCraft Suite for iPadOS native .ipa packages.

Can be imported by build_cloud_hub.py or run standalone after build-ipad-apps.yml
uploads updated .ipa packages to GitHub Release v1.0.0.
"""

import argparse
import datetime
import json
import re
import subprocess
import urllib.request
from pathlib import Path

PAGES_BASE = "https://milanista86.github.io/craft-ipad-apps"
REPO_SLUG = "Milanista86/craft-ipad-apps"
RELEASE_TAG = "v1.0.0"

APP_CATALOG = [
    {
        "id": "photocraft",
        "name": "PhotoCraft",
        "bundle_id": "com.craftsuite.photocraft",
        "subtitle": "Image Editor (Photoshop Alternative)",
        "desc": "Layered raster photo editing, PSD/PSB support, adjustment layers, masks, retouching, and custom brushes.",
        "color": "#2F7BF5",
        "category": "photo-video",
    },
    {
        "id": "vectorcraft",
        "name": "VectorCraft",
        "bundle_id": "com.craftsuite.vectorcraft",
        "subtitle": "Vector Studio (Illustrator Alternative)",
        "desc": "Precision vector illustration, bezier pen workflows, boolean path operations, multi-artboard layouts, and SVG/PDF export.",
        "color": "#E8573F",
        "category": "photo-video",
    },
    {
        "id": "designcraft",
        "name": "DesignCraft",
        "bundle_id": "com.craftsuite.designcraft",
        "subtitle": "Page Layout (InDesign Alternative)",
        "desc": "Multi-page desktop publishing, master pages, baseline typography grids, threaded text frames, and print-ready preflight.",
        "color": "#7BB51C",
        "category": "photo-video",
    },
    {
        "id": "lightcraft",
        "name": "LightCraft",
        "bundle_id": "com.craftsuite.lightcraft",
        "subtitle": "RAW Developer (Lightroom Alternative)",
        "desc": "Non-destructive RAW photo development, film-grade color grading, tone curves, local masking, and catalog management.",
        "color": "#F2A516",
        "category": "photo-video",
    },
    {
        "id": "filmcraft",
        "name": "FilmCraft",
        "bundle_id": "com.craftsuite.filmcraft",
        "subtitle": "Video NLE (Premiere Pro Alternative)",
        "desc": "Nonlinear multi-track video editing, magnetic & ripple timeline trimming, node color grading, and real-time playback.",
        "color": "#8B5CF6",
        "category": "photo-video",
    },
    {
        "id": "effectcraft",
        "name": "EffectCraft",
        "bundle_id": "com.craftsuite.effectcraft",
        "subtitle": "Motion & VFX (After Effects Alternative)",
        "desc": "Keyframe motion graphics, hybrid layer and node compositing, particle emitters, camera tracking, and procedural VFX.",
        "color": "#E0368F",
        "category": "photo-video",
    },
    {
        "id": "figcraft",
        "name": "FigCraft",
        "bundle_id": "com.craftsuite.figcraft",
        "subtitle": "UI/UX Design (Figma Alternative)",
        "desc": "Infinite-canvas interface design, auto-layout frames, variants & design tokens, vector networks, and interactive prototyping.",
        "color": "#02DA96",
        "category": "photo-video",
    },
    {
        "id": "wordcraft",
        "name": "WordCraft",
        "bundle_id": "com.craftsuite.wordcraft",
        "subtitle": "Word Processor (Word Alternative)",
        "desc": "Full Ribbon word processor with real-time paginated layout, paragraph styles, track changes, tables, and native DOCX/ODT support.",
        "color": "#4C6EF5",
        "category": "utilities",
    },
    {
        "id": "gridcraft",
        "name": "GridCraft",
        "bundle_id": "com.craftsuite.gridcraft",
        "subtitle": "Spreadsheet (Excel Alternative)",
        "desc": "High-speed spreadsheet engine with 400+ formulas, pivot tables, financial models, conditional formatting, and XLSX/CSV support.",
        "color": "#1F9D55",
        "category": "utilities",
    },
    {
        "id": "deckcraft",
        "name": "DeckCraft",
        "bundle_id": "com.craftsuite.deckcraft",
        "subtitle": "Presentations (PowerPoint Alternative)",
        "desc": "Slide deck authoring, master slide templates, smart object snapping, keyframe transitions, speaker view, and PPTX support.",
        "color": "#F26B1D",
        "category": "utilities",
    },
    {
        "id": "pdfcraft",
        "name": "PdfCraft",
        "bundle_id": "com.craftsuite.pdfcraft",
        "subtitle": "PDF Workbench (Acrobat Pro Alternative)",
        "desc": "Direct PDF text reflow, page organizer, merger/splitter, OCR recognition, cryptographic redaction, and interactive forms.",
        "color": "#E8204F",
        "category": "utilities",
    },
    {
        "id": "soundcraft",
        "name": "SoundCraft",
        "bundle_id": "com.craftsuite.soundcraft",
        "subtitle": "Digital Audio Workstation (DAW)",
        "desc": "Digital audio workstation for multitrack recording, non-destructive clip editing, piano-roll MIDI, mixing, and mastering.",
        "color": "#14A9C4",
        "category": "utilities",
    },
    {
        "id": "cadcraft",
        "name": "CADCraft",
        "bundle_id": "com.craftsuite.cadcraft",
        "subtitle": "2D / 3D CAD (AutoCAD Alternative)",
        "desc": "Precision 2D drafting and parametric 3D solid modeling, geometric constraints, associative dimensioning, and STEP/DXF/DWG workflows.",
        "color": "#14A3C7",
        "category": "utilities",
    },
]


def normalize_version(tag: str) -> str:
    """Convert an upstream Git tag like 'v0.24.6' into a clean CFBundleShortVersionString ('0.24.6')."""
    if not tag:
        return "1.0.0"
    m = re.search(r"(\d+(?:\.\d+){1,2})", tag)
    return m.group(1) if m else "1.0.0"


def fetch_release_assets_via_gh() -> dict:
    """Return {filename: {'size': int, 'updatedAt': str, 'url': str}} for Release v1.0.0."""
    try:
        res = subprocess.run(
            ["gh", "release", "view", RELEASE_TAG, "--repo", REPO_SLUG, "--json", "assets"],
            capture_output=True, text=True, check=True, timeout=30
        )
        data = json.loads(res.stdout)
        out = {}
        for a in data.get("assets", []):
            out[a["name"]] = {
                "size": int(a.get("size", 0)),
                "updatedAt": a.get("updatedAt") or "",
                "url": a.get("url") or f"https://github.com/{REPO_SLUG}/releases/download/{RELEASE_TAG}/{a['name']}",
            }
        return out
    except Exception:
        pass

    # Fallback to public GitHub REST API
    try:
        req = urllib.request.Request(
            f"https://api.github.com/repos/{REPO_SLUG}/releases/tags/{RELEASE_TAG}",
            headers={"User-Agent": "craft-ipad-altstore-generator"},
        )
        with urllib.request.urlopen(req, timeout=20) as r:
            data = json.loads(r.read().decode("utf-8"))
        out = {}
        for a in data.get("assets", []):
            out[a["name"]] = {
                "size": int(a.get("size", 0)),
                "updatedAt": a.get("updated_at") or "",
                "url": a.get("browser_download_url") or f"https://github.com/{REPO_SLUG}/releases/download/{RELEASE_TAG}/{a['name']}",
            }
        return out
    except Exception:
        return {}


def fetch_upstream_version_via_gh(app_id: str) -> str:
    try:
        res = subprocess.run(
            ["gh", "release", "view", "--repo", f"storytold/{app_id}", "--json", "tagName", "--jq", ".tagName"],
            capture_output=True, text=True, check=True, timeout=20
        )
        return normalize_version(res.stdout.strip())
    except Exception:
        return "1.0.0"


def build_altstore_source(
    versions_by_id: dict | None = None,
    assets_by_name: dict | None = None,
    build_number: str | None = None,
) -> dict:
    """Build a spec-compliant AltStore / SideStore / Feather Source v2 JSON dictionary."""
    now_utc = datetime.datetime.now(datetime.timezone.utc)
    now_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    default_build_num = build_number or now_utc.strftime("%Y%m%d%H")

    versions_map = versions_by_id or {}
    assets_map = assets_by_name if assets_by_name is not None else fetch_release_assets_via_gh()

    apps_list = []
    for app in APP_CATALOG:
        app_id = app["id"]
        app_name = app["name"]
        ipa_name = f"{app_name}-iPad.ipa"
        asset = assets_map.get(ipa_name, {})

        raw_ver = versions_map.get(app_id)
        if not raw_ver:
            raw_ver = fetch_upstream_version_via_gh(app_id)
        version_str = normalize_version(raw_ver)

        size_bytes = int(asset.get("size", 0))
        if size_bytes <= 0:
            size_bytes = 25_000_000  # Safe non-zero fallback if release hasn't been uploaded yet
        updated_iso = asset.get("updatedAt") or now_iso
        download_url = f"https://github.com/{REPO_SLUG}/releases/download/{RELEASE_TAG}/{ipa_name}"

        full_desc = (
            f"{app['desc']}\n\n"
            f"Native iPadOS Desktop Wrapper by @Milanista86 (upstream engine by ArtCraft / @storytold):\n"
            f"• 100% offline localhost WebAssembly engine with streaming file server\n"
            f"• Zero-PC in-app OTA updates (tap ⚙️ → 🔄 inside the app)\n"
            f"• Native Files app integration (Open In & zero-overhead Save to Files)\n"
            f"• Full Magic Keyboard, trackpad, mouse, Apple Pencil double-tap & Stage Manager support"
        )

        apps_list.append({
            "name": app_name,
            "bundleIdentifier": app["bundle_id"],
            "developerName": "ArtCraft (@storytold) · iPadOS by @Milanista86",
            "subtitle": app["subtitle"],
            "localizedDescription": full_desc,
            "iconURL": f"{PAGES_BASE}/{app_id}/icon.png",
            "tintColor": app["color"],
            "category": app["category"],
            "screenshots": [],
            "versions": [
                {
                    "version": version_str,
                    "buildVersion": default_build_num,
                    "date": updated_iso,
                    "localizedDescription": (
                        f"Synced with upstream {app_name} v{version_str}. "
                        f"Includes in-app offline OTA updater, streaming exports, Files app Open-In, "
                        f"Magic Keyboard auto-fade, Apple Pencil double-tap, and Stage Manager multi-window."
                    ),
                    "downloadURL": download_url,
                    "size": size_bytes,
                    "minOSVersion": "15.0",
                }
            ],
            "appPermissions": {
                "entitlements": [],
                "privacy": {},
            },
        })

    return {
        "name": "ArtCraft Suite for iPadOS",
        "identifier": "com.craftsuite.ipad.source",
        "subtitle": "All 13 Open-Source Desktop Creative, Office, Audio & CAD Apps for iPadOS",
        "description": (
            "Unofficial community iPadOS adaptation of all 13 pure-Rust desktop applications by ArtCraft (@storytold). "
            "Automatically synced weekly with upstream releases for 1-tap install and updates in SideStore, AltStore, and Feather."
        ),
        "iconURL": f"{PAGES_BASE}/photocraft/icon.png",
        "headerURL": f"{PAGES_BASE}/social-preview.png",
        "website": f"{PAGES_BASE}/",
        "tintColor": "#2D81FF",
        "featuredApps": [
            "com.craftsuite.photocraft",
            "com.craftsuite.wordcraft",
            "com.craftsuite.pdfcraft",
            "com.craftsuite.vectorcraft",
            "com.craftsuite.lightcraft",
        ],
        "apps": apps_list,
        "news": [
            {
                "title": "All 13 ArtCraft Desktop Apps Now on SideStore & AltStore",
                "identifier": "artcraft-ipad-altstore-v2",
                "caption": "Install and update PhotoCraft, WordCraft, PdfCraft, VectorCraft & 9 more desktop apps directly on your iPad—plus built-in offline OTA updates.",
                "date": now_iso,
                "tintColor": "#2D81FF",
                "imageURL": f"{PAGES_BASE}/social-preview.png",
                "notify": False,
                "url": f"{PAGES_BASE}/",
            }
        ],
    }


def validate_altstore_source(source: dict) -> list[str]:
    """Validate AltStore / SideStore v2 source schema; returns list of error messages (empty = valid)."""
    errors = []
    for req in ("name", "identifier", "apps"):
        if not source.get(req):
            errors.append(f"Missing required top-level key: {req}")
    apps = source.get("apps", [])
    if len(apps) != 13:
        errors.append(f"Expected 13 apps, found {len(apps)}")
    seen_ids = set()
    for a in apps:
        bid = a.get("bundleIdentifier", "")
        if not bid or bid in seen_ids:
            errors.append(f"Invalid or duplicate bundleIdentifier: {bid}")
        seen_ids.add(bid)
        if not re.match(r"^#[0-9A-Fa-f]{6}$", a.get("tintColor", "")):
            errors.append(f"Invalid tintColor on {bid}: {a.get('tintColor')}")
        vers = a.get("versions", [])
        if not vers:
            errors.append(f"No versions array for {bid}")
            continue
        v0 = vers[0]
        if not re.match(r"^\d+(\.\d+){1,2}$", str(v0.get("version", ""))):
            errors.append(f"Non-numeric version for {bid}: {v0.get('version')}")
        if not isinstance(v0.get("size"), int) or v0["size"] <= 0:
            errors.append(f"Invalid .ipa byte size for {bid}: {v0.get('size')}")
        if not str(v0.get("downloadURL", "")).startswith("https://"):
            errors.append(f"Invalid downloadURL for {bid}")
        if "appPermissions" not in a:
            errors.append(f"Missing appPermissions for {bid}")
    return errors


def main():
    parser = argparse.ArgumentParser(description="Generate AltStore / SideStore apps.json")
    parser.add_argument("--output", "-o", required=True, help="Output path for apps.json")
    parser.add_argument("--versions-json", help="Optional JSON file mapping app_id -> version string")
    parser.add_argument("--build-number", help="Optional buildVersion string (e.g. YYYYMMDDHH)")
    args = parser.parse_args()

    versions_map = {}
    if args.versions_json and Path(args.versions_json).is_file():
        versions_map = json.loads(Path(args.versions_json).read_text(encoding="utf-8"))

    source = build_altstore_source(versions_by_id=versions_map, build_number=args.build_number)
    errs = validate_altstore_source(source)
    if errs:
        raise SystemExit("AltStore source validation failed:\n  - " + "\n  - ".join(errs))

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Generated valid AltStore/SideStore source at {out_path} ({len(source['apps'])} apps)")


if __name__ == "__main__":
    main()
