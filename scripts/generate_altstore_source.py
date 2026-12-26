#!/usr/bin/env python3
"""
Generates the official AltStore / SideStore / Feather Source v2 catalog (apps.json)
for the All-in-One ArtCraft Studio .ipa plus all 15 standalone ArtCraft Suite .ipa packages,
and renders the crisp full-bleed ArtCraft Studio app icon from assets/craft-ipad-logo.svg geometry.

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
ALL_IN_ONE_VERSION = "2.2.0"

SCREENSHOT_WIDTH = 2732
SCREENSHOT_HEIGHT = 2048

APP_SCREENSHOTS: dict[str, list[str]] = {
    "artcraft": [
        f"{PAGES_BASE}/screenshots/01-studio-home.png",
        f"{PAGES_BASE}/screenshots/02-photocraft.png",
        f"{PAGES_BASE}/screenshots/03-document-app.png",
        f"{PAGES_BASE}/screenshots/04-second-app.png",
    ],
    "photocraft": [
        f"{PAGES_BASE}/screenshots/02-photocraft.png",
    ],
    "wordcraft": [
        f"{PAGES_BASE}/screenshots/03-document-app.png",
    ],
    "materialcraft": [
        f"{PAGES_BASE}/screenshots/04-second-app.png",
    ],
}


def build_screenshot_fields(app_id: str) -> dict:
    """Return AltStore/SideStore v2 screenshots and legacy screenshotURLs fields."""
    urls = APP_SCREENSHOTS.get(app_id, [])
    if not urls:
        return {"screenshots": []}
    return {
        "screenshots": {
            "ipad": [
                {"imageURL": u, "width": SCREENSHOT_WIDTH, "height": SCREENSHOT_HEIGHT}
                for u in urls
            ]
        },
        "screenshotURLs": list(urls),
    }

ALL_IN_ONE_APP = {
    "id": "artcraft",
    "name": "ArtCraft Studio",
    "ipa_name": "ArtCraft-iPad.ipa",
    "bundle_id": "com.craftsuite.artcraft",
    "subtitle": "All 15 Desktop Apps in 1 App Slot (Free Apple ID Friendly)",
    "desc": (
        "All-in-One native iPadOS studio launcher giving you PhotoCraft, WordCraft, PdfCraft, VectorCraft, "
        "DesignCraft, LightCraft, FilmCraft, EffectCraft, FigCraft, MaterialCraft, TextureCraft, GridCraft, "
        "DeckCraft, SoundCraft, and CADCraft inside ONE single sideloaded App ID slot.\n\n"
        "• Ultra-lightweight ~215 KB installer — downloads & caches only the apps you use for 100% offline work\n"
        "• Built-in SHA-256 verified offline OTA updates & storage manager (long-press any app card)\n"
        "• Dedicated floating ⌨️ Keyboard Bar + ⌘ Modifier Pad (Shift+Click, Alt+Drag) + 2-finger Pan/Zoom + haptics\n"
        "• Smart iPadOS Files app 'Open In...' auto-routing (.psd, .docx, .pdf, .svg, .sbs, .obj, .glb & more)\n"
        "• Full Magic Keyboard, trackpad, mouse, Apple Pencil double-tap & Stage Manager support"
    ),
    "color": "#2D81FF",
    "category": "utilities",
}

def render_artcraft_icon(out_png: Path, size: int = 1024):
    """Render a crisp 4x-supersampled full-bleed App Icon matching assets/craft-ipad-logo.svg."""
    from PIL import Image, ImageDraw

    scale = 4
    dim = size * scale
    img = Image.new("RGBA", (dim, dim), (17, 19, 24, 255))

    # Subtle ambient top-right blue glow on dark slate background
    glow = Image.new("RGBA", (dim, dim), (0, 0, 0, 0))
    gdraw = ImageDraw.Draw(glow)
    for step in range(18, 0, -1):
        rad = int(dim * 0.65 * (step / 18.0))
        alpha = int(3 * (19 - step) / 18.0)
        cx, cy = int(dim * 0.78), int(dim * 0.22)
        gdraw.ellipse((cx - rad, cy - rad, cx + rad, cy + rad), fill=(45, 129, 255, alpha))
    img = Image.alpha_composite(img, glow)

    # Map the 256x256 SVG viewBox into the icon with a balanced 13% optical safe margin
    margin = dim * 0.13
    inner = dim - (margin * 2.0)

    def pt(x: float, y: float) -> tuple[float, float]:
        return (margin + (x / 256.0) * inner, margin + (y / 256.0) * inner)

    def sc(v: float) -> float:
        return (v / 256.0) * inner

    # 1. Build exact C-Frame mask:
    # M 80 32 H 172 L 128 76 H 88 A 12 12 0 0 0 76 88 V 168 A 12 12 0 0 0 88 180 H 192 L 192 224 H 80 A 48 48 0 0 1 32 176 V 80 A 48 48 0 0 1 80 32 Z
    c_mask = Image.new("L", (dim, dim), 0)
    mdraw = ImageDraw.Draw(c_mask)
    # Outer left rounded block + right flat extension to x=192
    mdraw.rounded_rectangle((*pt(32, 32), *pt(140, 224)), radius=sc(48), fill=255)
    mdraw.rectangle((*pt(80, 32), *pt(192, 224)), fill=255)
    # Carve top-right 45-degree bevel & right opening
    mdraw.polygon([pt(172, 32), pt(256, 32), pt(256, 180), pt(128, 180), pt(128, 76)], fill=0)
    # Carve inner rounded cutout (x=76..200, y=76..180, r=12)
    mdraw.rounded_rectangle((*pt(76, 76), *pt(204, 180)), radius=sc(12), fill=0)

    c_layer = Image.new("RGBA", (dim, dim), (242, 241, 238, 255))
    img.paste(c_layer, (0, 0), c_mask)

    # 2. Draw precision 45-degree Apple Pencil nib cone & barrel (#2D81FF)
    draw = ImageDraw.Draw(img)
    nib_pts = [pt(104, 152), pt(104, 116), pt(140, 152)]
    barrel_pts = [pt(116, 104), pt(188, 32), pt(224, 68), pt(152, 140)]
    draw.polygon(nib_pts, fill=(45, 129, 255, 255))
    draw.polygon(barrel_pts, fill=(45, 129, 255, 255))

    final_img = img.resize((size, size), Image.Resampling.LANCZOS).convert("RGB")
    out_png.parent.mkdir(parents=True, exist_ok=True)
    final_img.save(out_png, format="PNG", optimize=True)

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
        "id": "materialcraft",
        "name": "MaterialCraft",
        "bundle_id": "com.craftsuite.materialcraft",
        "subtitle": "3D Node Materials (Substance Designer Alt)",
        "desc": "Node-based procedural PBR material authoring, real-time 3D viewport preview, noise generators, and SBS/EXR texture export.",
        "color": "#178A9C",
        "category": "photo-video",
    },
    {
        "id": "texturecraft",
        "name": "TextureCraft",
        "bundle_id": "com.craftsuite.texturecraft",
        "subtitle": "3D Texture Painting (Substance Painter Alt)",
        "desc": "Real-time 3D PBR texture painting directly on meshes, smart masks, multi-channel brush engine, HDRI lighting, and OBJ/GLB support.",
        "color": "#C2672B",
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

    # 0. Featured #1: All-in-One ArtCraft Studio (all 15 desktop apps in 1 single App ID slot)
    aio_ipa = ALL_IN_ONE_APP["ipa_name"]
    aio_asset = assets_map.get(aio_ipa, {})
    aio_ver = normalize_version(versions_map.get("artcraft") or ALL_IN_ONE_VERSION)
    aio_size = int(aio_asset.get("size", 0))
    if aio_size <= 0:
        aio_size = 1_500_000
    aio_updated = aio_asset.get("updatedAt") or now_iso
    aio_entry = {
        "name": ALL_IN_ONE_APP["name"],
        "bundleIdentifier": ALL_IN_ONE_APP["bundle_id"],
        "developerName": "ArtCraft (@storytold) · iPadOS by @Milanista86",
        "subtitle": ALL_IN_ONE_APP["subtitle"],
        "localizedDescription": ALL_IN_ONE_APP["desc"],
        "iconURL": f"{PAGES_BASE}/artcraft-icon.png",
        "tintColor": ALL_IN_ONE_APP["color"],
        "category": ALL_IN_ONE_APP["category"],
        **build_screenshot_fields(ALL_IN_ONE_APP["id"]),
        "versions": [
            {
                "version": aio_ver,
                "buildVersion": default_build_num,
                "date": aio_updated,
                "localizedDescription": (
                    f"ArtCraft Studio v{aio_ver}: Expanded to ALL 15 desktop ArtCraft apps (NEW: MaterialCraft 3D node materials & "
                    f"TextureCraft 3D mesh painting!) inside 1 single App ID slot, plus the floating ⌨️ Keyboard Bar, ⌘ Modifier Pad "
                    f"(Shift+Click & Alt+Drag), 2-finger Pan/Zoom, Pencil-safe Long-Press Right-Click, and native haptics."
                ),
                "downloadURL": f"https://github.com/{REPO_SLUG}/releases/download/{RELEASE_TAG}/{aio_ipa}",
                "size": aio_size,
                "minOSVersion": "15.0",
            }
        ],
        "appPermissions": {
            "entitlements": [],
            "privacy": {},
        },
    }
    apps_list.append(aio_entry)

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
            **build_screenshot_fields(app_id),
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
        "subtitle": "All-in-One Studio + 15 Open-Source Desktop Creative, 3D, Office, Audio & CAD Apps",
        "description": (
            "Unofficial community iPadOS adaptation of all 15 pure-Rust desktop applications by ArtCraft (@storytold), "
            "including the new MaterialCraft and TextureCraft 3D studios. Install ArtCraft Studio (all 15 apps in 1 single App ID slot) "
            "or individual standalone .ipa apps with automatic weekly updates in SideStore, AltStore, and Feather."
        ),
        "iconURL": f"{PAGES_BASE}/artcraft-icon.png",
        "headerURL": f"{PAGES_BASE}/social-preview.png",
        "website": f"{PAGES_BASE}/",
        "tintColor": "#2D81FF",
        "featuredApps": [
            "com.craftsuite.artcraft",
            "com.craftsuite.photocraft",
            "com.craftsuite.wordcraft",
            "com.craftsuite.pdfcraft",
            "com.craftsuite.materialcraft",
            "com.craftsuite.texturecraft",
        ],
        "apps": apps_list,
        "news": [
            {
                "title": "NEW: 15 Desktop Apps — MaterialCraft & TextureCraft 3D Studios Added!",
                "identifier": "artcraft-studio-15-apps-v22",
                "caption": "ArtCraft Studio v2.2.0 now includes all 15 desktop apps (including 3D PBR MaterialCraft & TextureCraft) in 1 single sideload slot, plus Pro Touch Controls and floating Keyboard Bar.",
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
    expected_count = len(APP_CATALOG) + 1  # ArtCraft Studio (All-in-One) + 15 standalone apps
    if len(apps) != expected_count:
        errors.append(f"Expected {expected_count} apps, found {len(apps)}")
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
        if "screenshotURLs" in a:
            surls = a["screenshotURLs"]
            if not isinstance(surls, list) or not all(isinstance(u, str) and u.startswith("https://") for u in surls):
                errors.append(f"Invalid screenshotURLs on {bid}")
        shots = a.get("screenshots")
        if isinstance(shots, dict):
            ipad_shots = shots.get("ipad", [])
            if not isinstance(ipad_shots, list) or not all(
                isinstance(item, dict)
                and str(item.get("imageURL", "")).startswith("https://")
                and isinstance(item.get("width"), int)
                and isinstance(item.get("height"), int)
                for item in ipad_shots
            ):
                errors.append(f"Invalid screenshots.ipad on {bid}")
        elif not isinstance(shots, list):
            errors.append(f"Invalid screenshots type on {bid}")
    return errors


def main():
    parser = argparse.ArgumentParser(description="Generate AltStore / SideStore apps.json or render ArtCraft icon")
    parser.add_argument("--output", "-o", help="Output path for apps.json")
    parser.add_argument("--versions-json", help="Optional JSON file mapping app_id -> version string")
    parser.add_argument("--build-number", help="Optional buildVersion string (e.g. YYYYMMDDHH)")
    parser.add_argument("--render-icon", help="Optional output PNG path to render the ArtCraft Studio icon")
    parser.add_argument("--icon-size", type=int, default=1024, help="Pixel size for --render-icon (default 1024)")
    args = parser.parse_args()

    if args.render_icon:
        render_artcraft_icon(Path(args.render_icon), size=args.icon_size)
        print(f"Rendered {args.icon_size}x{args.icon_size} ArtCraft Studio icon at {args.render_icon}")
        if not args.output:
            return

    if not args.output:
        raise SystemExit("Error: --output is required unless --render-icon is used alone")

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
