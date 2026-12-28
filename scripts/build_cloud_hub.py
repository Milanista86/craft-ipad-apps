#!/usr/bin/env python3
"""
Builds and updates the complete 15-app ArtCraft Suite for iPadOS static site (gh-pages).
Downloads the latest web release zips and official 1024x1024 icons from github.com/storytold,
applies iPadOS Home Screen full-bleed icon formatting, Status Bar safe-area offset,
and Pro Touch Controls, and generates the main hub index.html.
"""

import datetime
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import generate_altstore_source as altstore_gen

CHUNK_THRESHOLD_BYTES = 20 * 1024 * 1024  # Gzip-split any .wasm > 20 MB to stay well under GitHub's 100 MB file & 1 GB Pages limits
CHUNK_PART_BYTES = 18 * 1024 * 1024       # 18 MB per .gz.part-XX chunk
MAX_ALLOWED_FILE_BYTES = 50 * 1024 * 1024 # Hard safety guard before pushing to gh-pages
MAX_TOTAL_SITE_BYTES = 900 * 1024 * 1024  # Keep comfortably under GitHub Pages' 1 GB limit

APPS = [
    # Creative & Design Suite
    {
        "id": "photocraft",
        "name": "PhotoCraft",
        "prefix": "Photo",
        "suffix": "Craft",
        "role": "Image Editor",
        "category": "Creative & Design",
        "equiv": "Adobe Photoshop Alternative",
        "desc": "Layered raster photo editing, PSD/PSB support, adjustment layers, masks, retouching, and custom brushes.",
        "fallback_bg": (47, 123, 245),
        "color": "#2f7bf5",
        "ink_dark": "#7fb0ff",
        "ink_light": "#1a5bc4",
        "menus": "File  Edit  Image  Layer  Type  Select  Filter  View",
        "tags": ["PSD / PSB", "RAW", "Adjustment Layers", "Brush Engine"],
    },
    {
        "id": "vectorcraft",
        "name": "VectorCraft",
        "prefix": "Vector",
        "suffix": "Craft",
        "role": "Vector Studio",
        "category": "Creative & Design",
        "equiv": "Adobe Illustrator Alternative",
        "desc": "Precision vector illustration, bezier pen workflows, boolean path operations, multi-artboard layouts, and SVG/PDF export.",
        "fallback_bg": (234, 88, 12),
        "color": "#e8573f",
        "ink_dark": "#ff8a70",
        "ink_light": "#b83a24",
        "menus": "File  Edit  Object  Type  Select  Effect  View  Window",
        "tags": ["SVG / AI / EPS", "Bezier Pen", "Boolean Ops", "CMYK & Pantone"],
    },
    {
        "id": "designcraft",
        "name": "DesignCraft",
        "prefix": "Design",
        "suffix": "Craft",
        "role": "Page Layout",
        "category": "Creative & Design",
        "equiv": "Adobe InDesign Alternative",
        "desc": "Multi-page desktop publishing, master pages, baseline typography grids, threaded text frames, and print-ready preflight.",
        "fallback_bg": (219, 39, 119),
        "color": "#7bb51c",
        "ink_dark": "#a6e04a",
        "ink_light": "#457008",
        "menus": "File  Edit  Layout  Type  Object  Table  View  Window",
        "tags": ["IDML / PDF-X", "Master Pages", "Threaded Text", "CMYK Print"],
    },
    {
        "id": "lightcraft",
        "name": "LightCraft",
        "prefix": "Light",
        "suffix": "Craft",
        "role": "RAW Developer",
        "category": "Creative & Design",
        "equiv": "Adobe Lightroom Alternative",
        "desc": "Non-destructive RAW photo development, film-grade color grading, tone curves, local masking, and catalog management.",
        "fallback_bg": (14, 116, 144),
        "color": "#f2a516",
        "ink_dark": "#ffc14d",
        "ink_light": "#8a5800",
        "menus": "File  Edit  Library  Photo  Develop  Metadata  View",
        "tags": ["CR3 / NEF / ARW", "32-Bit Float", "LUTs & Curves", "Catalog"],
    },
    {
        "id": "filmcraft",
        "name": "FilmCraft",
        "prefix": "Film",
        "suffix": "Craft",
        "role": "Video NLE",
        "category": "Creative & Design",
        "equiv": "Adobe Premiere Pro Alternative",
        "desc": "Nonlinear multi-track video editing, magnetic & ripple timeline trimming, node color grading, and real-time playback.",
        "fallback_bg": (124, 58, 237),
        "color": "#8b5cf6",
        "ink_dark": "#b69cff",
        "ink_light": "#6a3fd6",
        "menus": "File  Edit  Clip  Sequence  Markers  Color  Audio  View",
        "tags": ["4K / ProRes", "Multi-Track NLE", "Color Wheels", "Audio Mix"],
    },
    {
        "id": "effectcraft",
        "name": "EffectCraft",
        "prefix": "Effect",
        "suffix": "Craft",
        "role": "Motion & VFX",
        "category": "Creative & Design",
        "equiv": "Adobe After Effects Alternative",
        "desc": "Keyframe motion graphics, hybrid layer and node compositing, particle emitters, camera tracking, and procedural VFX.",
        "fallback_bg": (79, 70, 229),
        "color": "#e0368f",
        "ink_dark": "#ff7ab8",
        "ink_light": "#b0206c",
        "menus": "File  Edit  Composition  Layer  Effect  Animation  View",
        "tags": ["Graph Editor", "Node + Layer", "3D Camera", "Particles & Shaders"],
    },
    {
        "id": "figcraft",
        "name": "FigCraft",
        "prefix": "Fig",
        "suffix": "Craft",
        "role": "UI / UX Design",
        "category": "Creative & Design",
        "equiv": "Figma Alternative",
        "desc": "Infinite-canvas interface design, auto-layout frames, variants & design tokens, vector networks, and interactive prototyping.",
        "fallback_bg": (16, 185, 129),
        "color": "#02da96",
        "ink_dark": "#3fe6ae",
        "ink_light": "#017a54",
        "menus": "File  Edit  View  Object  Text  Arrange  Vector  Plugins",
        "tags": ["Auto-Layout", "Design Tokens", "Prototyping", "Code Inspect"],
    },
    {
        "id": "materialcraft",
        "name": "MaterialCraft",
        "prefix": "Material",
        "suffix": "Craft",
        "role": "3D PBR Materials",
        "category": "Creative & Design",
        "equiv": "Adobe Substance 3D Designer Alternative",
        "desc": "Node-based procedural PBR material designer with real-time 3D viewport preview, noise generators, and SBS/EXR texture export.",
        "fallback_bg": (23, 138, 156),
        "color": "#178a9c",
        "ink_dark": "#45c8dc",
        "ink_light": "#0e606e",
        "menus": "File  Edit  Graph  Nodes  3D View  Export  Window",
        "tags": ["Node PBR", "SBS / EXR", "3D Preview", "Procedural"],
        "is_new": True,
    },
    {
        "id": "texturecraft",
        "name": "TextureCraft",
        "prefix": "Texture",
        "suffix": "Craft",
        "role": "3D Texture Painting",
        "category": "Creative & Design",
        "equiv": "Adobe Substance 3D Painter Alternative",
        "desc": "Real-time 3D PBR texture painting directly on meshes with smart masks, multi-channel brushes, HDRI lighting, and OBJ/GLB support.",
        "fallback_bg": (194, 103, 43),
        "color": "#c2672b",
        "ink_dark": "#f09556",
        "ink_light": "#8c4416",
        "menus": "File  Edit  Mesh  Layers  Brush  Shader  Export",
        "tags": ["3D Mesh Paint", "OBJ / GLB", "Smart Masks", "HDRI PBR"],
        "is_new": True,
    },
    # Office, Audio & Engineering Suite
    {
        "id": "wordcraft",
        "name": "WordCraft",
        "prefix": "Word",
        "suffix": "Craft",
        "role": "Word Processor",
        "category": "Office, Audio & Engineering",
        "equiv": "Microsoft Word Alternative",
        "desc": "Full Ribbon word processor with real-time paginated layout, paragraph styles, track changes, tables, and native DOCX/ODT support.",
        "fallback_bg": (59, 91, 219),
        "color": "#4c6ef5",
        "ink_dark": "#8da2fb",
        "ink_light": "#253e99",
        "menus": "File  Home  Insert  Design  Layout  References  Review  View",
        "tags": ["DOCX / ODT", "Track Changes", "Citations & TOC", "Print Layout"],
    },
    {
        "id": "gridcraft",
        "name": "GridCraft",
        "prefix": "Grid",
        "suffix": "Craft",
        "role": "Spreadsheet",
        "category": "Office, Audio & Engineering",
        "equiv": "Microsoft Excel Alternative",
        "desc": "High-speed spreadsheet engine with 400+ formulas, pivot tables, financial models, conditional formatting, and XLSX/CSV support.",
        "fallback_bg": (22, 163, 74),
        "color": "#1f9d55",
        "ink_dark": "#5ee089",
        "ink_light": "#136938",
        "menus": "File  Home  Insert  Page Layout  Formulas  Data  Review  View",
        "tags": ["XLSX / CSV", "400+ Formulas", "Pivot Tables", "Charts"],
    },
    {
        "id": "deckcraft",
        "name": "DeckCraft",
        "prefix": "Deck",
        "suffix": "Craft",
        "role": "Presentations",
        "category": "Office, Audio & Engineering",
        "equiv": "Microsoft PowerPoint Alternative",
        "desc": "Slide deck authoring, master slide templates, smart object snapping, keyframe transitions, speaker view, and PPTX support.",
        "fallback_bg": (217, 119, 6),
        "color": "#f26b1d",
        "ink_dark": "#ff9657",
        "ink_light": "#ad4306",
        "menus": "File  Home  Insert  Design  Transitions  Animations  Slide Show",
        "tags": ["PPTX / PDF", "Master Slides", "Animations", "Presenter View"],
    },
    {
        "id": "pdfcraft",
        "name": "PdfCraft",
        "prefix": "PDF",
        "suffix": "Craft",
        "role": "PDF Workbench",
        "category": "Office, Audio & Engineering",
        "equiv": "Adobe Acrobat Pro Alternative",
        "desc": "Direct PDF text reflow, page organizer, merger/splitter, OCR recognition, cryptographic redaction, and interactive forms.",
        "fallback_bg": (183, 2, 40),
        "color": "#e8204f",
        "ink_dark": "#f23a62",
        "ink_light": "#b70228",
        "menus": "File  Edit  View  Document  Pages  Forms  Protect  Comment",
        "tags": ["PDF Edit & OCR", "Merge & Split", "Redaction", "Forms & Sign"],
    },
    {
        "id": "soundcraft",
        "name": "SoundCraft",
        "prefix": "Sound",
        "suffix": "Craft",
        "role": "Digital Audio",
        "category": "Office, Audio & Engineering",
        "equiv": "Avid Pro Tools Alternative",
        "desc": "Digital audio workstation (DAW) for multitrack recording, non-destructive clip editing, piano-roll MIDI, mixing, and mastering.",
        "fallback_bg": (13, 148, 136),
        "color": "#14a9c4",
        "ink_dark": "#52d1ea",
        "ink_light": "#0b6f82",
        "menus": "File  Edit  Track  Clip  Event  AudioSuite  Mix  Window",
        "tags": ["Multitrack DAW", "MIDI & Synths", "FX Rack", "WAV / FLAC"],
    },
    {
        "id": "cadcraft",
        "name": "CADCraft",
        "prefix": "CAD",
        "suffix": "Craft",
        "role": "2D / 3D CAD",
        "category": "Office, Audio & Engineering",
        "equiv": "AutoCAD Alternative",
        "desc": "Precision 2D drafting and parametric 3D solid modeling, geometric constraints, associative dimensioning, and STEP/DXF/DWG workflows.",
        "fallback_bg": (220, 38, 38),
        "color": "#14a3c7",
        "ink_dark": "#4cc7e6",
        "ink_light": "#09596d",
        "menus": "File  Edit  View  Draw  Dimension  Modify  Parametric  Solid",
        "tags": ["DXF / DWG / STEP", "2D Drafting", "3D B-Rep Solids", "Dimensions"],
    },
]
TOUCH_HELPER_SCRIPT = """<script>
(function() {
  if (window.__craftIpadHelperInstalled) return;
  window.__craftIpadHelperInstalled = true;
  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.getRegistrations().then(function(regs) {
      for (let reg of regs) { reg.unregister(); }
    });
    if (window.caches) {
      caches.keys().then(function(keys) {
        for (let k of keys) { caches.delete(k); }
      });
    }
  }
  if (navigator.storage && navigator.storage.persist) {
    navigator.storage.persist().catch(function() {});
  }
  const isNativeBridgeActive = Boolean(
    window.__craftNativeBridgeInstalled ||
    (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.craftSaveFile)
  );
  // If running inside the native .ipa wrapper, CraftWebViewController already injects the native
  // file-save bridge, floating dock, and gesture handlers. Skip installing duplicates here.
  if (isNativeBridgeActive) {
    return;
  }
  const isIPadDevice = /iPad|Macintosh/i.test(navigator.userAgent) && ('ontouchend' in document);
  async function shareOrDownloadBlob(blob, filename, fallbackFn) {
    const safeName = filename || "document";
    if (isIPadDevice && navigator.canShare && navigator.share) {
      try {
        const file = new File([blob], safeName, { type: blob.type || "application/octet-stream" });
        if (navigator.canShare({ files: [file] })) {
          await navigator.share({ files: [file], title: safeName });
          return;
        }
      } catch (err) {
        if (err && err.name === "AbortError") return;
      }
    }
    if (fallbackFn) fallbackFn();
  }
  const origAnchorClick = HTMLAnchorElement.prototype.click;
  HTMLAnchorElement.prototype.click = function() {
    const hasDownload = this.hasAttribute("download") || Boolean(this.download);
    const href = this.href || "";
    const self = this;
    const args = arguments;
    if (isIPadDevice && hasDownload && (href.startsWith("blob:") || href.startsWith("data:"))) {
      const fname = this.getAttribute("download") || this.download || "export";
      fetch(href)
        .then(function(r) { return r.blob(); })
        .then(function(blob) {
          shareOrDownloadBlob(blob, fname, function() { origAnchorClick.apply(self, args); });
        })
        .catch(function() { origAnchorClick.apply(self, args); });
      return;
    }
    return origAnchorClick.apply(this, arguments);
  };
  if (isIPadDevice && !window.showSaveFilePicker) {
    window.showSaveFilePicker = async function(options) {
      const suggestedName = (options && options.suggestedName) ? options.suggestedName : "document";
      return {
        name: suggestedName,
        createWritable: async function() {
          const chunks = [];
          return {
            write: async function(data) {
              chunks.push((data && data.data) ? data.data : data);
            },
            close: async function() {
              const blob = new Blob(chunks);
              await shareOrDownloadBlob(blob, suggestedName);
            }
          };
        }
      };
    };
  }
  window.addEventListener("DOMContentLoaded", function() {
    if (document.getElementById("craft-ipad-helper")) return;
    const isNativeIpa = window.location.search.indexOf("ipa=1") !== -1;
    const statusOffset = isNativeIpa ? "0px" : "18px";
    const style = document.createElement("style");
    style.textContent = `
      :root {
        --ipad-status-offset: ${statusOffset};
      }
      html, body {
        margin: 0 !important;
        padding: 0 !important;
        width: 100% !important;
        height: 100% !important;
        overflow: hidden !important;
        background: #1c1c1e !important;
        overscroll-behavior: none !important;
        -webkit-touch-callout: none !important;
        -webkit-user-select: none !important;
        user-select: none !important;
        touch-action: none !important;
      }
      body > canvas, canvas[id] {
        position: fixed !important;
        top: var(--ipad-status-offset) !important;
        left: 0 !important;
        right: 0 !important;
        bottom: 0 !important;
        width: 100% !important;
        height: calc(100% - var(--ipad-status-offset)) !important;
        display: block !important;
        touch-action: none !important;
      }
      #craft-ipad-helper {
        position: fixed; right: 12px; bottom: 12px; z-index: 2147483647;
        display: flex; align-items: center; flex-wrap: nowrap; width: max-content;
        max-width: calc(100vw - 16px); overflow-x: auto; scrollbar-width: none; gap: 5px;
        background: rgba(24, 24, 28, 0.90);
        backdrop-filter: blur(12px); -webkit-backdrop-filter: blur(12px);
        border: 1px solid rgba(255, 255, 255, 0.18);
        border-radius: 999px; padding: 4px 7px;
        font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif;
        color: #f0f0f5; box-shadow: 0 4px 16px rgba(0,0,0,0.4);
        touch-action: none; user-select: none; -webkit-user-select: none;
        transition: opacity 0.2s ease;
      }
      #craft-ipad-helper::-webkit-scrollbar { display: none; }
      #craft-ipad-helper.desktop-subtle.collapsed { opacity: 0.24; }
      #craft-ipad-helper.desktop-subtle.collapsed:hover { opacity: 0.95; }
      #craft-ipad-helper.collapsed .helper-btn { display: none; }
      #craft-ipad-helper button {
        appearance: none; border: none; background: rgba(255, 255, 255, 0.12);
        color: #f0f0f5; padding: 6px 9px; border-radius: 999px; font: inherit; cursor: pointer;
        white-space: nowrap;
      }
      #craft-ipad-helper button:active { background: rgba(255, 255, 255, 0.24); }
      #craft-ipad-helper button.active { background: #0a84ff; color: #fff; }
      #craft-mod-pad {
        position: fixed; left: 14px; bottom: 64px; max-width: calc(100vw - 16px); z-index: 2147483646;
        display: none; flex-direction: column; gap: 6px;
        background: rgba(20, 22, 27, 0.92);
        backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px);
        border: 1px solid rgba(255, 255, 255, 0.16); border-radius: 16px; padding: 8px;
        font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif; color: #f3f4f6;
        box-shadow: 0 10px 28px rgba(0,0,0,0.45);
        touch-action: none; user-select: none; -webkit-user-select: none;
      }
      #craft-kb-bar {
        position: fixed; top: calc(var(--ipad-status-offset) + 12px); left: 50%; transform: translateX(-50%);
        z-index: 2147483647; display: none; align-items: center; gap: 6px; max-width: calc(100vw - 20px);
        background: rgba(20, 22, 27, 0.94); backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px);
        border: 1px solid rgba(45, 129, 255, 0.45); border-radius: 14px; padding: 6px 8px;
        box-shadow: 0 12px 32px rgba(0,0,0,0.55); font-family: -apple-system, BlinkMacSystemFont, sans-serif;
      }
      #craft-kb-bar.open { display: flex; }
      #craft-kb-input {
        width: min(240px, 42vw); height: 34px; padding: 0 10px; border-radius: 9px;
        border: 1px solid rgba(255,255,255,0.18); background: rgba(255,255,255,0.08); color: #fff;
        font-size: 16px !important; outline: none;
        -webkit-user-select: text !important; user-select: text !important; touch-action: manipulation !important;
      }
      #craft-kb-input:focus { border-color: #2d81ff; }
      #craft-kb-bar button {
        appearance: none; border: 1px solid rgba(255,255,255,0.14); background: rgba(255,255,255,0.1);
        color: #f3f4f6; height: 34px; padding: 0 9px; border-radius: 9px;
        font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif; cursor: pointer; white-space: nowrap;
      }
      #craft-kb-bar button.kb-done { background: #2d81ff; border-color: #2d81ff; color: #fff; }
      #craft-mod-pad.open { display: flex; }
      #craft-mod-pad .mod-row { display: flex; align-items: center; gap: 5px; flex-wrap: nowrap; }
      #craft-mod-pad .mod-drag { font-size: 11px; color: rgba(255,255,255,0.48); padding: 4px 6px; cursor: grab; }
      #craft-mod-pad button {
        appearance: none; border: 1px solid rgba(255,255,255,0.12);
        background: rgba(255,255,255,0.08); color: #f3f4f6; padding: 7px 10px;
        border-radius: 10px; font: inherit; cursor: pointer; white-space: nowrap;
      }
      #craft-mod-pad button.active { background: #0a84ff; border-color: #3b9cff; color: #fff; box-shadow: 0 0 10px rgba(10,132,255,0.45); }
      #craft-mod-pad button.quick-btn { padding: 6px 8px; font-size: 11px; color: #d1d5db; }
      #craft-rc-ring {
        position: fixed; width: 44px; height: 44px; margin-left: -22px; margin-top: -22px;
        border-radius: 50%; border: 2px solid rgba(45,129,255,0.9); background: rgba(45,129,255,0.16);
        pointer-events: none; z-index: 2147483647; opacity: 0; transform: scale(0.5);
        transition: transform 0.18s ease, opacity 0.18s ease;
      }
      #craft-rc-ring.pop { opacity: 1; transform: scale(1.15); }
      #craft-help-modal {
        position: fixed; inset: 0; z-index: 2147483647; display: none;
        align-items: center; justify-content: center; padding: 20px;
        background: rgba(8,10,14,0.74); backdrop-filter: blur(10px); -webkit-backdrop-filter: blur(10px);
        font-family: -apple-system, BlinkMacSystemFont, sans-serif; color: #f3f4f6;
      }
      #craft-help-modal.open { display: flex; }
      #craft-help-card {
        width: min(460px, 94vw); background: #14161b; border: 1px solid rgba(255,255,255,0.14);
        border-radius: 18px; padding: 20px 22px; box-shadow: 0 20px 48px rgba(0,0,0,0.55);
      }
      #craft-help-card h3 { margin: 0 0 12px 0; font-size: 17px; font-weight: 700; }
      #craft-help-card ul { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 9px; font-size: 13px; line-height: 1.45; color: #b4bac6; }
      #craft-help-card li strong { color: #ffffff; }
      #craft-help-close { margin-top: 16px; width: 100%; padding: 10px; border: none; border-radius: 10px; background: #2d81ff; color: #fff; font: 600 13.5px -apple-system, BlinkMacSystemFont, sans-serif; cursor: pointer; }
      #craft-ipad-toast {
        position: fixed; top: calc(var(--ipad-status-offset) + 34px); left: 50%;
        transform: translateX(-50%); z-index: 2147483647;
        background: rgba(20, 20, 24, 0.88); color: #fff;
        border: 1px solid rgba(255,255,255,0.16); border-radius: 999px;
        padding: 6px 14px; font: 600 12px/1 -apple-system, BlinkMacSystemFont, sans-serif;
        pointer-events: none; opacity: 0; transition: opacity 0.15s ease;
        box-shadow: 0 4px 12px rgba(0,0,0,0.35);
      }
      #craft-ipad-toast.show { opacity: 1; }
    `;
    document.head.appendChild(style);
    const toast = document.createElement("div");
    toast.id = "craft-ipad-toast";
    document.body.appendChild(toast);
    let toastTimer = null;
    function showToast(text) {
      toast.textContent = text;
      toast.classList.add("show");
      if (toastTimer) clearTimeout(toastTimer);
      toastTimer = setTimeout(function() { toast.classList.remove("show"); }, 650);
    }
    function sendKeyShortcut(key, code, keyCode, ctrlOrCmd, shift) {
      const opts = {
        key: key, code: code, keyCode: keyCode, which: keyCode,
        ctrlKey: Boolean(ctrlOrCmd), metaKey: Boolean(ctrlOrCmd), shiftKey: Boolean(shift),
        bubbles: true, cancelable: true
      };
      // Dispatch once on canvas (bubbles up to window) or on window if canvas is absent
      const target = document.querySelector("canvas") || window;
      target.dispatchEvent(new KeyboardEvent("keydown", opts));
      setTimeout(function() {
        target.dispatchEvent(new KeyboardEvent("keyup", opts));
      }, 20);
    }
    let rightClickArmed = false;
    const bar = document.createElement("div");
    bar.id = "craft-ipad-helper";
    bar.className = "collapsed";
    bar.innerHTML = `
      <button id="craft-mod-btn" class="helper-btn" title="Toggle Pro Modifier & Shortcut Pad (Shift / Ctrl / Alt / Space)">⌘ Pad</button>
      <button id="craft-undo-btn" class="helper-btn" title="Undo (Ctrl+Z)">↩️</button>
      <button id="craft-redo-btn" class="helper-btn" title="Redo (Ctrl+Y)">↪️</button>
      <button id="craft-del-btn" class="helper-btn" title="Delete Selected">⌫</button>
      <button id="craft-rc-btn" class="helper-btn" title="Tap then touch canvas to Right-Click">Right-Click</button>
      <button id="craft-kb-btn" class="helper-btn" title="Open On-Screen Keyboard">⌨️</button>
      <button id="craft-reload-btn" class="helper-btn" title="Reload / Fetch Latest Update">🔄</button>
      <button id="craft-help-btn" class="helper-btn" title="iPadOS Touch & Gesture Guide">?</button>
      <button id="craft-toggle-btn" title="Tap to open tools, or drag to move">⚙️</button>
    `;
    document.body.appendChild(bar);
    const modPad = document.createElement("div");
    modPad.id = "craft-mod-pad";
    modPad.innerHTML = `
      <div class="mod-row">
        <span id="craft-mod-drag" class="mod-drag" title="Drag Modifier Pad">⠿</span>
        <button data-mod="shift" title="Tap to lock or Hold while drawing (Shift)">⇧ Shift</button>
        <button data-mod="ctrl" title="Tap to lock or Hold (Ctrl / Cmd)">⌘ Ctrl</button>
        <button data-mod="alt" title="Tap to lock or Hold (Alt / Option)">⌥ Alt</button>
        <button data-mod="space" title="Tap to lock or Hold to Pan (Space)">␣ Pan</button>
      </div>
      <div class="mod-row">
        <button class="quick-btn" data-act="copy" title="Copy (Cmd+C)">Copy</button>
        <button class="quick-btn" data-act="paste" title="Paste (Cmd+V)">Paste</button>
        <button class="quick-btn" data-act="save" title="Save (Cmd+S)">Save</button>
        <button class="quick-btn" data-act="fit" title="Zoom to Fit (Cmd+0)">Fit</button>
        <button class="quick-btn" data-act="all" title="Select All (Cmd+A)">All</button>
        <button class="quick-btn" data-act="cmdk" title="Command Palette (Cmd+K)">⌘K</button>
      </div>
    `;
    document.body.appendChild(modPad);
    const kbBar = document.createElement("div");
    kbBar.id = "craft-kb-bar";
    kbBar.innerHTML = `
      <input id="craft-kb-input" type="text" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false" enterkeyhint="done" placeholder="Type text or key…">
      <button type="button" data-kbkey="Escape">Esc</button>
      <button type="button" data-kbkey="Tab">Tab</button>
      <button type="button" data-kbkey="ArrowLeft">←</button>
      <button type="button" data-kbkey="ArrowRight">→</button>
      <button type="button" data-kbkey="Enter">↵</button>
      <button type="button" id="craft-kb-done" class="kb-done">Done</button>
    `;
    document.body.appendChild(kbBar);
    const rcRing = document.createElement("div");
    rcRing.id = "craft-rc-ring";
    document.body.appendChild(rcRing);
    const helpModal = document.createElement("div");
    helpModal.id = "craft-help-modal";
    helpModal.innerHTML = `
      <div id="craft-help-card">
        <h3>iPadOS Pro Touch Controls</h3>
        <ul>
          <li><strong>2-Finger Tap / 3-Finger Tap:</strong> Instant Undo / Redo</li>
          <li><strong>2-Finger Drag / Pinch:</strong> Smooth canvas Pan &amp; cursor-centered Zoom</li>
          <li><strong>Long-Press (1 Finger):</strong> Opens desktop Right-Click menu (Pencil-safe)</li>
          <li><strong>⌘ Pad (Shift / Ctrl / Alt / Space):</strong> Hold with thumb while drawing or tap to lock (Shift+Click, Alt+Drag), plus Copy, Paste, Save, Fit &amp; ⌘K</li>
          <li><strong>⌨️ Keyboard Bar:</strong> Stays open reliably for typing text, tool shortcuts, Esc, Tab &amp; Arrows</li>
          <li><strong>Magic Keyboard &amp; Mouse:</strong> Dock auto-fades out of your way automatically</li>
        </ul>
        <button id="craft-help-close" type="button">Got It</button>
      </div>
    `;
    document.body.appendChild(helpModal);
    const OVERLAY_BLOCKED_EVENTS = [
      "pointerdown", "pointermove", "pointerup",
      "mousedown", "mousemove", "mouseup",
      "touchstart", "touchmove", "touchend",
      "click", "contextmenu", "wheel"
    ];
    [bar, modPad, kbBar, helpModal].forEach(function(panel) {
      OVERLAY_BLOCKED_EVENTS.forEach(function(evtName) {
        panel.addEventListener(evtName, function(e) { e.stopPropagation(); });
      });
    });
    function isOverlayTarget(el) {
      return Boolean(el && (bar.contains(el) || modPad.contains(el) || kbBar.contains(el) || helpModal.contains(el)));
    }
    function clampElToViewport(el, minTop) {
      if (el.style.left && el.style.left !== "auto") {
        const rect = el.getBoundingClientRect();
        const maxLeft = Math.max(6, window.innerWidth - rect.width - 6);
        const maxTop = Math.max(minTop, window.innerHeight - rect.height - 6);
        el.style.left = Math.min(Math.max(6, parseFloat(el.style.left) || 6), maxLeft) + "px";
        el.style.top = Math.min(Math.max(minTop, parseFloat(el.style.top) || minTop), maxTop) + "px";
      }
    }
    function clampBarToViewport() {
      clampElToViewport(bar, 20);
      clampElToViewport(modPad, 20);
    }
    try {
      const savedPos = JSON.parse(localStorage.getItem("craft_helper_pos") || "null");
      if (savedPos && typeof savedPos.left === "number" && typeof savedPos.top === "number") {
        bar.style.left = savedPos.left + "px";
        bar.style.top = savedPos.top + "px";
        bar.style.right = "auto";
        bar.style.bottom = "auto";
        clampBarToViewport();
      }
    } catch (e) {}
    window.addEventListener("resize", clampBarToViewport);
    window.addEventListener("orientationchange", function() {
      setTimeout(clampBarToViewport, 120);
    });
    const modBtn = document.getElementById("craft-mod-btn");
    const undoBtn = document.getElementById("craft-undo-btn");
    const redoBtn = document.getElementById("craft-redo-btn");
    const delBtn = document.getElementById("craft-del-btn");
    const rcBtn = document.getElementById("craft-rc-btn");
    const kbBtn = document.getElementById("craft-kb-btn");
    const reloadBtn = document.getElementById("craft-reload-btn");
    const helpBtn = document.getElementById("craft-help-btn");
    const toggleBtn = document.getElementById("craft-toggle-btn");
    const modDrag = document.getElementById("craft-mod-drag");
    const helpClose = document.getElementById("craft-help-close");
    const MOD_KEYS = {
      shift: { key: "Shift", code: "ShiftLeft", keyCode: 16 },
      ctrl:  { key: "Control", code: "ControlLeft", keyCode: 17 },
      alt:   { key: "Alt", code: "AltLeft", keyCode: 18 },
      space: { key: " ", code: "Space", keyCode: 32 }
    };
    const modActive = { shift: false, ctrl: false, alt: false, space: false };
    try {
      [["shiftKey", "shift"], ["ctrlKey", "ctrl"], ["metaKey", "ctrl"], ["altKey", "alt"]].forEach(function(pair) {
        const prop = pair[0], modKey = pair[1];
        const desc = Object.getOwnPropertyDescriptor(MouseEvent.prototype, prop);
        if (desc && desc.get && desc.configurable) {
          const origGet = desc.get;
          Object.defineProperty(MouseEvent.prototype, prop, {
            configurable: true,
            enumerable: desc.enumerable,
            get: function() { return Boolean(origGet.call(this) || modActive[modKey]); }
          });
        }
      });
    } catch (e) {}
    function setModifierState(name, active) {
      const spec = MOD_KEYS[name];
      if (!spec || modActive[name] === active) return;
      modActive[name] = active;
      const btn = modPad.querySelector('button[data-mod="' + name + '"]');
      if (btn) btn.classList.toggle("active", active);
      const target = document.querySelector("canvas") || window;
      const opts = {
        key: spec.key, code: spec.code, keyCode: spec.keyCode, which: spec.keyCode,
        shiftKey: modActive.shift, ctrlKey: modActive.ctrl, metaKey: modActive.ctrl, altKey: modActive.alt,
        bubbles: true, cancelable: true
      };
      target.dispatchEvent(new KeyboardEvent(active ? "keydown" : "keyup", opts));
      if (name === "ctrl") {
        target.dispatchEvent(new KeyboardEvent(active ? "keydown" : "keyup", { ...opts, key: "Meta", code: "MetaLeft", keyCode: 91, which: 91 }));
      }
    }
    function releaseAllModifiers() {
      ["shift", "ctrl", "alt", "space"].forEach(function(m) { setModifierState(m, false); });
    }
    window.addEventListener("blur", releaseAllModifiers);
    document.addEventListener("visibilitychange", function() { if (document.hidden) releaseAllModifiers(); });
    modPad.querySelectorAll("button[data-mod]").forEach(function(btn) {
      const name = btn.getAttribute("data-mod");
      let downAt = 0;
      let wasActiveAtDown = false;
      btn.addEventListener("pointerdown", function(e) {
        e.stopPropagation(); e.preventDefault();
        downAt = Date.now();
        wasActiveAtDown = modActive[name];
        if (!wasActiveAtDown) setModifierState(name, true);
      });
      btn.addEventListener("pointerup", function(e) {
        e.stopPropagation(); e.preventDefault();
        if (wasActiveAtDown) setModifierState(name, false);
        else if (Date.now() - downAt > 240) setModifierState(name, false);
      });
      btn.addEventListener("pointercancel", function() {
        if (!wasActiveAtDown) setModifierState(name, false);
      });
    });
    modPad.querySelectorAll("button[data-act]").forEach(function(btn) {
      btn.addEventListener("pointerdown", function(e) {
        e.stopPropagation(); e.preventDefault();
        const act = btn.getAttribute("data-act");
        if (act === "copy") { sendKeyShortcut("c", "KeyC", 67, true, false); showToast("📋 Copy"); }
        else if (act === "paste") { sendKeyShortcut("v", "KeyV", 86, true, false); showToast("📋 Paste"); }
        else if (act === "save") { sendKeyShortcut("s", "KeyS", 83, true, false); showToast("💾 Save"); }
        else if (act === "fit") { sendKeyShortcut("0", "Digit0", 48, true, false); showToast("🔍 Fit View"); }
        else if (act === "all") { sendKeyShortcut("a", "KeyA", 65, true, false); showToast("☑️ Select All"); }
        else if (act === "cmdk") { sendKeyShortcut("k", "KeyK", 75, true, false); showToast("⌘K Commands"); }
      });
    });
    let modDragStart = null;
    modDrag.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      modDrag.setPointerCapture(e.pointerId);
      const rect = modPad.getBoundingClientRect();
      modDragStart = { x: e.clientX, y: e.clientY, left: rect.left, top: rect.top };
    });
    modDrag.addEventListener("pointermove", function(e) {
      if (!modDragStart) return;
      const rect = modPad.getBoundingClientRect();
      modPad.style.left = Math.min(Math.max(6, modDragStart.left + (e.clientX - modDragStart.x)), window.innerWidth - rect.width - 6) + "px";
      modPad.style.top = Math.min(Math.max(20, modDragStart.top + (e.clientY - modDragStart.y)), window.innerHeight - rect.height - 6) + "px";
      modPad.style.bottom = "auto";
    });
    modDrag.addEventListener("pointerup", function(e) {
      if (!modDragStart) return;
      e.stopPropagation();
      modDragStart = null;
    });
    // Draggable + Tappable toggle button
    let dragStart = null;
    let didDragPill = false;
    toggleBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      toggleBtn.setPointerCapture(e.pointerId);
      const rect = bar.getBoundingClientRect();
      dragStart = { x: e.clientX, y: e.clientY, left: rect.left, top: rect.top };
      didDragPill = false;
    });
    toggleBtn.addEventListener("pointermove", function(e) {
      if (!dragStart) return;
      const dx = e.clientX - dragStart.x;
      const dy = e.clientY - dragStart.y;
      if (Math.hypot(dx, dy) > 6) {
        didDragPill = true;
        const rect = bar.getBoundingClientRect();
        const newLeft = Math.min(Math.max(6, dragStart.left + dx), window.innerWidth - rect.width - 6);
        const newTop = Math.min(Math.max(20, dragStart.top + dy), window.innerHeight - rect.height - 6);
        bar.style.left = newLeft + "px";
        bar.style.top = newTop + "px";
        bar.style.right = "auto";
        bar.style.bottom = "auto";
      }
    });
    toggleBtn.addEventListener("pointerup", function(e) {
      if (!dragStart) return;
      e.stopPropagation();
      if (didDragPill) {
        try {
          const rect = bar.getBoundingClientRect();
          localStorage.setItem("craft_helper_pos", JSON.stringify({ left: rect.left, top: rect.top }));
        } catch (err) {}
      } else {
        bar.classList.toggle("collapsed");
        clampBarToViewport();
      }
      dragStart = null;
      didDragPill = false;
    });
    modBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      const isOpen = modPad.classList.toggle("open");
      modBtn.classList.toggle("active", isOpen);
      if (!isOpen) releaseAllModifiers();
      clampElToViewport(modPad, 20);
    });
    undoBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      sendKeyShortcut("z", "KeyZ", 90, true, false);
      showToast("↩️ Undo");
    });
    redoBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      sendKeyShortcut("z", "KeyZ", 90, true, true);
      showToast("↪️ Redo");
    });
    delBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      sendKeyShortcut("Backspace", "Backspace", 8, false, false);
    });
    rcBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      rightClickArmed = !rightClickArmed;
      rcBtn.classList.toggle("active", rightClickArmed);
      if (rightClickArmed) showToast("Tap canvas to Right-Click");
    });
    const kbInput = document.getElementById("craft-kb-input");
    const kbDone = document.getElementById("craft-kb-done");
    function forwardCharToApp(ch) {
      const target = document.querySelector("canvas") || window;
      const upper = ch.toUpperCase();
      const isLetter = upper >= "A" && upper <= "Z";
      const isDigit = ch >= "0" && ch <= "9";
      const code = isLetter ? ("Key" + upper) : (isDigit ? ("Digit" + ch) : (ch === " " ? "Space" : ""));
      const keyCode = ch.charCodeAt(0);
      const opts = {
        key: ch, code: code, keyCode: keyCode, which: keyCode,
        shiftKey: modActive.shift || (ch !== ch.toLowerCase() && ch === upper),
        ctrlKey: modActive.ctrl, metaKey: modActive.ctrl, altKey: modActive.alt,
        bubbles: true, cancelable: true
      };
      target.dispatchEvent(new KeyboardEvent("keydown", opts));
      setTimeout(function() { target.dispatchEvent(new KeyboardEvent("keyup", opts)); }, 15);
    }
    function closeKeyboardBar() {
      kbBar.classList.remove("open");
      kbBtn.classList.remove("active");
      kbInput.blur();
    }
    kbBtn.addEventListener("click", function(e) {
      e.stopPropagation();
      if (kbBar.classList.contains("open")) {
        closeKeyboardBar();
      } else {
        kbBar.classList.add("open");
        kbBtn.classList.add("active");
        kbInput.value = "";
        kbInput.focus();
      }
    });
    kbDone.addEventListener("click", function(e) {
      e.stopPropagation();
      closeKeyboardBar();
    });
    kbBar.querySelectorAll("button[data-kbkey]").forEach(function(btn) {
      btn.addEventListener("pointerdown", function(e) {
        e.stopPropagation();
        e.preventDefault();
        const k = btn.getAttribute("data-kbkey");
        const map = {
          Escape: ["Escape", "Escape", 27],
          Tab: ["Tab", "Tab", 9],
          ArrowLeft: ["ArrowLeft", "ArrowLeft", 37],
          ArrowRight: ["ArrowRight", "ArrowRight", 39],
          Enter: ["Enter", "Enter", 13]
        };
        const spec = map[k];
        if (spec) sendKeyShortcut(spec[0], spec[1], spec[2], false, false);
      });
    });
    kbInput.addEventListener("keydown", function(e) {
      e.stopPropagation();
      const specialMap = {
        Backspace: ["Backspace", "Backspace", 8],
        Enter: ["Enter", "Enter", 13],
        Escape: ["Escape", "Escape", 27],
        Tab: ["Tab", "Tab", 9],
        ArrowLeft: ["ArrowLeft", "ArrowLeft", 37],
        ArrowRight: ["ArrowRight", "ArrowRight", 39],
        ArrowUp: ["ArrowUp", "ArrowUp", 38],
        ArrowDown: ["ArrowDown", "ArrowDown", 40]
      };
      if (specialMap[e.key]) {
        e.preventDefault();
        const s = specialMap[e.key];
        sendKeyShortcut(s[0], s[1], s[2], false, false);
      }
    });
    kbInput.addEventListener("keyup", function(e) { e.stopPropagation(); });
    function flushKeyboardInput(rawText) {
      if (!rawText) return;
      kbInput.value = "";
      for (let i = 0; i < rawText.length; i++) forwardCharToApp(rawText[i]);
    }
    kbInput.addEventListener("input", function(e) {
      e.stopPropagation();
      if (e.isComposing) return;
      flushKeyboardInput(kbInput.value || e.data || "");
    });
    kbInput.addEventListener("compositionend", function(e) {
      e.stopPropagation();
      flushKeyboardInput(kbInput.value || e.data || "");
    });
    reloadBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      window.location.replace(window.location.pathname + "?v=" + Date.now());
    });
    helpBtn.addEventListener("pointerdown", function(e) {
      e.stopPropagation();
      e.preventDefault();
      helpModal.classList.add("open");
    });
    helpClose.addEventListener("click", function(e) {
      e.stopPropagation();
      helpModal.classList.remove("open");
    });
    helpModal.addEventListener("click", function(e) {
      if (e.target === helpModal) helpModal.classList.remove("open");
    });
    function dispatchRightClickAt(target, clientX, clientY, screenX, screenY) {
      const canvas = document.querySelector("canvas") || target;
      const moveOpts = {
        bubbles: true, cancelable: true,
        clientX: clientX, clientY: clientY,
        screenX: screenX || clientX, screenY: screenY || clientY,
        button: 0, buttons: 0
      };
      const downOpts = { ...moveOpts, button: 2, buttons: 2 };
      canvas.dispatchEvent(new MouseEvent("mousemove", moveOpts));
      canvas.dispatchEvent(new MouseEvent("mousedown", downOpts));
      canvas.dispatchEvent(new MouseEvent("contextmenu", downOpts));
      setTimeout(function() {
        canvas.dispatchEvent(new MouseEvent("mouseup", { ...moveOpts, button: 2, buttons: 0 }));
      }, 35);
    }
    function flashRightClickRing(x, y) {
      rcRing.style.left = x + "px";
      rcRing.style.top = y + "px";
      rcRing.classList.add("pop");
      setTimeout(function() { rcRing.classList.remove("pop"); }, 220);
    }
    let longPressTimer = null;
    let longPressOrigin = null;
    let activeTouchPointers = new Set();
    function cancelLongPress() {
      if (longPressTimer) { clearTimeout(longPressTimer); longPressTimer = null; }
      longPressOrigin = null;
    }
    window.addEventListener("pointerdown", function(e) {
      if (e.pointerType === "mouse") bar.classList.add("desktop-subtle");
      else if (e.pointerType === "touch" || e.pointerType === "pen") bar.classList.remove("desktop-subtle");
      if (isOverlayTarget(e.target)) return;
      if (rightClickArmed) {
        rightClickArmed = false;
        rcBtn.classList.remove("active");
        e.stopImmediatePropagation();
        e.preventDefault();
        flashRightClickRing(e.clientX, e.clientY);
        dispatchRightClickAt(e.target, e.clientX, e.clientY, e.screenX, e.screenY);
        return;
      }
      if (e.pointerType === "touch") {
        activeTouchPointers.add(e.pointerId);
        if (activeTouchPointers.size === 1 && !modActive.space) {
          cancelLongPress();
          const target = e.target;
          const cx = e.clientX, cy = e.clientY, sx = e.screenX, sy = e.screenY;
          longPressOrigin = { id: e.pointerId, x: cx, y: cy };
          longPressTimer = setTimeout(function() {
            longPressTimer = null;
            if (activeTouchPointers.size === 1) {
              flashRightClickRing(cx, cy);
              dispatchRightClickAt(target, cx, cy, sx, sy);
            }
          }, 520);
        } else {
          cancelLongPress();
        }
      }
    }, true);
    window.addEventListener("pointermove", function(e) {
      if (longPressOrigin && e.pointerId === longPressOrigin.id) {
        if (Math.hypot(e.clientX - longPressOrigin.x, e.clientY - longPressOrigin.y) > 10) cancelLongPress();
      }
    }, { passive: true });
    function handleTouchPointerEnd(e) {
      if (e.pointerType === "touch") {
        activeTouchPointers.delete(e.pointerId);
        if (!longPressOrigin || e.pointerId === longPressOrigin.id) cancelLongPress();
      }
    }
    window.addEventListener("pointerup", handleTouchPointerEnd, { passive: true });
    window.addEventListener("pointercancel", handleTouchPointerEnd, { passive: true });
    // Passive multi-finger touch gestures (2-finger tap = Undo, 3-finger tap = Redo, 2-finger drag = Pan, 2-finger pinch = Zoom)
    // Never intercepts mouse, trackpad, keyboard, Apple Pencil, or 1-finger touch events
    let touchState = null;
    window.addEventListener("touchstart", function(e) {
      if (isOverlayTarget(e.target)) return;
      const count = e.touches.length;
      if (count >= 2) {
        cancelLongPress();
        const pts = [];
        for (let i = 0; i < count; i++) {
          pts.push({ x: e.touches[i].clientX, y: e.touches[i].clientY });
        }
        const dist = count === 2 ? Math.hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y) : 0;
        const midX = count === 2 ? (pts[0].x + pts[1].x) / 2 : 0;
        const midY = count === 2 ? (pts[0].y + pts[1].y) / 2 : 0;
        touchState = {
          maxFingers: Math.max(touchState ? touchState.maxFingers : 0, count),
          startTime: touchState ? touchState.startTime : Date.now(),
          startPts: pts,
          lastDist: dist,
          lastMidX: midX,
          lastMidY: midY,
          maxMove: touchState ? touchState.maxMove : 0
        };
      }
    }, { passive: true });
    window.addEventListener("touchmove", function(e) {
      if (!touchState) return;
      const count = e.touches.length;
      if (count >= 2 && touchState.startPts.length >= 2) {
        const dx0 = e.touches[0].clientX - touchState.startPts[0].x;
        const dy0 = e.touches[0].clientY - touchState.startPts[0].y;
        touchState.maxMove = Math.max(touchState.maxMove, Math.hypot(dx0, dy0));
        if (count === 2) {
          const x0 = e.touches[0].clientX, y0 = e.touches[0].clientY;
          const x1 = e.touches[1].clientX, y1 = e.touches[1].clientY;
          const midX = (x0 + x1) / 2;
          const midY = (y0 + y1) / 2;
          const newDist = Math.hypot(x1 - x0, y1 - y0);
          const deltaDist = touchState.lastDist - newDist;
          const panDx = midX - touchState.lastMidX;
          const panDy = midY - touchState.lastMidY;
          const canvas = document.querySelector("canvas");
          if (canvas && touchState.maxMove > 10) {
            if (Math.abs(deltaDist) > 2.5) {
              canvas.dispatchEvent(new WheelEvent("wheel", {
                deltaY: deltaDist * 1.45,
                ctrlKey: true,
                metaKey: true,
                clientX: midX,
                clientY: midY,
                bubbles: true,
                cancelable: true
              }));
              touchState.lastDist = newDist;
            }
            if (Math.abs(panDx) > 1.5 || Math.abs(panDy) > 1.5) {
              canvas.dispatchEvent(new WheelEvent("wheel", {
                deltaX: -panDx * 1.3,
                deltaY: -panDy * 1.3,
                ctrlKey: false,
                metaKey: false,
                clientX: midX,
                clientY: midY,
                bubbles: true,
                cancelable: true
              }));
              touchState.lastMidX = midX;
              touchState.lastMidY = midY;
            }
          }
        }
      }
    }, { passive: true });
    window.addEventListener("touchend", function(e) {
      if (!touchState) return;
      if (e.touches.length === 0) {
        const elapsed = Date.now() - touchState.startTime;
        if (elapsed < 260 && touchState.maxMove < 14) {
          if (touchState.maxFingers === 2) {
            sendKeyShortcut("z", "KeyZ", 90, true, false);
            showToast("↩️ Undo");
          } else if (touchState.maxFingers === 3) {
            sendKeyShortcut("z", "KeyZ", 90, true, true);
            showToast("↪️ Redo");
          }
        }
        touchState = null;
      }
    }, { passive: true });
    window.addEventListener("touchcancel", function() {
      touchState = null;
    }, { passive: true });
  });
})();
</script>"""
def make_full_bleed_icons(src_png: Path, out_dir: Path, fallback_rgb):
    from PIL import Image
    img = Image.open(src_png).convert("RGBA")
    w, h = img.size
    pixels = img.load()
    min_x, min_y, max_x, max_y = w, h, 0, 0
    for y in range(0, h, 2):
        for x in range(0, w, 2):
            if pixels[x, y][3] > 200:
                if x < min_x: min_x = x
                if y < min_y: min_y = y
                if x > max_x: max_x = x
                if y > max_y: max_y = y
    if max_x <= min_x or max_y <= min_y:
        min_x, min_y, max_x, max_y = 0, 0, w - 1, h - 1
    sample_y = min(h - 1, min_y + 25)
    sample_px = pixels[w // 2, sample_y]
    bg_rgb = (sample_px[0], sample_px[1], sample_px[2]) if sample_px[3] > 200 else fallback_rgb
    cropped = img.crop((min_x, min_y, max_x + 1, max_y + 1))
    for size, names in [(512, ["icon.png"]), (180, ["apple-touch-icon.png", "apple-touch-icon-precomposed.png"])]:
        bg = Image.new("RGBA", (size, size), (*bg_rgb, 255))
        resized = cropped.resize((size, size), Image.Resampling.LANCZOS)
        bg.alpha_composite(resized)
        final_img = bg.convert("RGB")
        for fname in names:
            final_img.save(out_dir / fname, format="PNG", optimize=True)
    return "#{:02x}{:02x}{:02x}".format(*bg_rgb)
def strip_redundant_assets(app_dir: Path):
    """Remove precompressed duplicates (.gz/.br) when uncompressed files exist, plus upstream sw.js."""
    removed_bytes = 0
    for sw_name in ("sw.js", "service-worker.js"):
        sw_path = app_dir / sw_name
        if sw_path.is_file():
            removed_bytes += sw_path.stat().st_size
            sw_path.unlink()
    for p in list(app_dir.rglob("*")):
        if not p.is_file():
            continue
        if p.suffix in {".gz", ".br"}:
            uncompressed = p.with_suffix("")
            if uncompressed.is_file():
                removed_bytes += p.stat().st_size
                p.unlink()
    if removed_bytes:
        print(f"  [{app_dir.name}] Stripped {removed_bytes / (1024 * 1024):.2f} MB of redundant precompressed/SW files")


def build_multipart_app_html(app_id: str, app_name: str, app_dir: Path):
    """Handle apps that already ship split gzip chunks inside app/*.part-* (e.g. PhotoCraft)."""
    app_sub = app_dir / "app"
    if not app_sub.is_dir():
        return
    if (app_dir / "snippets").is_dir():
        shutil.copytree(app_dir / "snippets", app_sub / "snippets", dirs_exist_ok=True)
    parts = sorted(app_sub.glob("*.part-*"))
    js_files = list(app_sub.glob("*-web.js"))
    if not parts or not js_files:
        return
    js_name = js_files[0].name
    shutil.copy2(js_files[0], app_dir / js_name)
    for boot_f in app_dir.glob("*-web-boot*"):
        boot_f.unlink(missing_ok=True)

    # Keep chunks compressed (<20 MB each) and stream-decompress in browser to stay far below GitHub size limits
    total_gz = sum(p.stat().st_size for p in parts)
    print(f"  [{app_id}] Keeping {len(parts)} compressed parts ({total_gz / (1024 * 1024):.2f} MB total)")
    part_urls = [f"./app/{p.name}" for p in parts]
    part_urls_json = json.dumps(part_urls)
    index_html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
  <title>{app_name}</title>
  <script type="module">
    import init, * as bindings from './{js_name}';
    const PART_URLS = {part_urls_json};
    try {{
      const loadingEl = document.getElementById('{app_id}_loading');
      const gzStream = new ReadableStream({{
        async start(controller) {{
          try {{
            for (let i = 0; i < PART_URLS.length; i++) {{
              if (loadingEl) loadingEl.textContent = `Downloading {app_name} (part ${{i + 1}} of ${{PART_URLS.length}})…`;
              const r = await fetch(PART_URLS[i]);
              if (!r.ok) throw new Error(`HTTP ${{r.status}} fetching ${{PART_URLS[i]}}`);
              const reader = r.body ? r.body.getReader() : null;
              if (reader) {{
                while (true) {{
                  const {{ done, value }} = await reader.read();
                  if (done) break;
                  controller.enqueue(value);
                }}
              }} else {{
                controller.enqueue(new Uint8Array(await r.arrayBuffer()));
              }}
            }}
            controller.close();
          }} catch (err) {{
            controller.error(err);
          }}
        }}
      }});
      if (loadingEl) loadingEl.textContent = `Starting {app_name}…`;
      const decompressedStream = gzStream.pipeThrough(new DecompressionStream('gzip'));
      const wasmBytes = await new Response(decompressedStream).arrayBuffer();
      const wasm = await init({{ module_or_path: wasmBytes }});
      window.wasmBindings = bindings;
      if (loadingEl) loadingEl.remove();
      dispatchEvent(new CustomEvent("TrunkApplicationStarted", {{detail: {{wasm}}}}));
    }} catch (err) {{
      console.error("{app_name} init error:", err);
      const loading = document.getElementById('{app_id}_loading');
      if (loading) loading.textContent = "Error starting {app_name}: " + err;
    }}
  </script>
  <style>
    html, body {{ margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden; background: #1c1c1e; }}
    #{app_id}_canvas {{ position: absolute; inset: 0; width: 100%; height: 100%; display: block; }}
    #{app_id}_loading {{ position: absolute; inset: 0; display: flex; flex-direction: column; align-items: center; justify-content: center;
      padding: 0 16px; text-align: center; color: #b8b8b8; font: 14px system-ui, sans-serif; pointer-events: none; }}
  </style>
</head>
<body>
  <canvas id="{app_id}_canvas"></canvas>
  <div id="{app_id}_loading"><p>Loading {app_name}&hellip;</p></div>
</body>
</html>
"""
    (app_dir / "index.html").write_text(index_html, encoding="utf-8")


def chunk_large_wasm_files(app_id: str, app_name: str, app_dir: Path) -> str:
    """
    Gzip-compress and split any .wasm file exceeding CHUNK_THRESHOLD_BYTES into <18 MB .gz.part-XX files,
    removing the raw .wasm file and returning a transparent fetch() shim <script> for <head>.
    Preserves 100% of each upstream app's original index.html boot logic, canvas ID, and workers.
    """
    chunk_map = {}
    for wasm_path in sorted(app_dir.rglob("*.wasm")):
        size = wasm_path.stat().st_size
        is_worker = "worker" in wasm_path.name.lower()
        if size <= CHUNK_THRESHOLD_BYTES or (is_worker and size <= 80 * 1024 * 1024):
            continue

        rel_wasm = wasm_path.relative_to(app_dir).as_posix()
        gz_tmp = wasm_path.with_name(wasm_path.name + ".tmp.gz")
        with open(wasm_path, "rb") as src, gzip.open(gz_tmp, "wb", compresslevel=6) as dst:
            shutil.copyfileobj(src, dst, length=1024 * 1024)

        gz_size = gz_tmp.stat().st_size
        part_rel_urls = []
        with open(gz_tmp, "rb") as src:
            part_idx = 0
            while True:
                chunk = src.read(CHUNK_PART_BYTES)
                if not chunk:
                    break
                part_path = wasm_path.with_name(f"{wasm_path.name}.gz.part-{part_idx:02d}")
                part_path.write_bytes(chunk)
                part_rel_urls.append("./" + part_path.relative_to(app_dir).as_posix())
                part_idx += 1

        gz_tmp.unlink(missing_ok=True)
        wasm_path.unlink()
        chunk_map[rel_wasm] = part_rel_urls
        print(
            f"  [{app_id}] Chunked {rel_wasm}: {size / (1024 * 1024):.2f} MB raw -> "
            f"{gz_size / (1024 * 1024):.2f} MB gzipped ({len(part_rel_urls)} parts)"
        )

    if not chunk_map:
        return ""

    chunk_map_json = json.dumps(chunk_map)
    app_name_json = json.dumps(app_name)
    app_id_json = json.dumps(app_id)
    return f"""<script>
(function() {{
  const CHUNKED_WASM = {chunk_map_json};
  const APP_NAME = {app_name_json};
  const APP_ID = {app_id_json};
  const origFetch = window.fetch.bind(window);
  function setLoadingStatus(text) {{
    const el = document.getElementById(APP_ID + "_loading") || document.getElementById("status") || document.getElementById("loading");
    if (el && !el.querySelector("img")) el.textContent = text;
    else if (el && document.getElementById("status")) document.getElementById("status").textContent = text;
  }}
  window.fetch = function(input, init) {{
    try {{
      const method = (init && init.method) || (input && typeof input === "object" && "method" in input ? input.method : "GET");
      if (String(method || "GET").toUpperCase() === "GET") {{
        const rawUrl = (typeof input === "string")
          ? input
          : (input instanceof URL ? input.href : (input && input.url ? input.url : String(input)));
        const parsed = new URL(rawUrl, window.location.href);
        if (parsed.origin === window.location.origin) {{
          const pageDir = window.location.pathname.endsWith("/")
            ? window.location.pathname
            : window.location.pathname.replace(/[^/]*$/, "");
          let relPath = parsed.pathname;
          if (relPath.startsWith(pageDir)) relPath = relPath.slice(pageDir.length);
          relPath = relPath.replace(/^\\/+/, "");
          const parts = CHUNKED_WASM[relPath] || CHUNKED_WASM[relPath.split("/").pop()];
          if (parts && parts.length > 0) {{
            return (async function() {{
              const gzStream = new ReadableStream({{
                async start(controller) {{
                  try {{
                    for (let i = 0; i < parts.length; i++) {{
                      if (parts.length > 1) {{
                        setLoadingStatus("Downloading " + APP_NAME + " (part " + (i + 1) + " of " + parts.length + ")…");
                      }} else {{
                        setLoadingStatus("Downloading " + APP_NAME + "…");
                      }}
                      const resp = await origFetch(parts[i]);
                      if (!resp.ok) throw new Error("HTTP " + resp.status + " fetching " + parts[i]);
                      const reader = resp.body ? resp.body.getReader() : null;
                      if (reader) {{
                        while (true) {{
                          const chunk = await reader.read();
                          if (chunk.done) break;
                          controller.enqueue(chunk.value);
                        }}
                      }} else {{
                        controller.enqueue(new Uint8Array(await resp.arrayBuffer()));
                      }}
                    }}
                    controller.close();
                  }} catch (err) {{
                    controller.error(err);
                  }}
                }}
              }});
              setLoadingStatus("Starting " + APP_NAME + "…");
              const decompressedStream = gzStream.pipeThrough(new DecompressionStream("gzip"));
              const wasmBytes = await new Response(decompressedStream).arrayBuffer();
              return new Response(wasmBytes, {{
                status: 200,
                headers: {{ "Content-Type": "application/wasm" }}
              }});
            }})();
          }}
        }}
      }}
    }} catch (e) {{}}
    return origFetch(input, init);
  }};
}})();
</script>"""


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def write_ota_version_manifest(app_id: str, app_name: str, version: str, build_id: str, app_dir: Path):
    """Write version.json with SHA-256 checksums for zero-PC OTA offline updates inside native .ipa apps."""
    excluded = {"icon.png", "apple-touch-icon.png", "apple-touch-icon-precomposed.png", "manifest.json", "version.json"}
    files_manifest = []
    for f in sorted(app_dir.rglob("*")):
        if not f.is_file():
            continue
        rel = f.relative_to(app_dir).as_posix()
        if rel in excluded:
            continue
        files_manifest.append({
            "path": rel,
            "size": f.stat().st_size,
            "sha256": sha256_file(f),
        })
    manifest = {
        "appId": app_id,
        "appName": app_name,
        "version": version,
        "buildId": build_id,
        "files": files_manifest,
    }
    (app_dir / "version.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")


def process_app(app_meta: dict, out_root: Path, build_id: str, build_stamp: str) -> str:
    app_id = app_meta["id"]
    app_name = app_meta["name"]
    repo = f"storytold/{app_id}"
    print(f"=== Processing {app_name} ({repo}) ===")
    app_dir = out_root / app_id
    shutil.rmtree(app_dir, ignore_errors=True)
    app_dir.mkdir(parents=True, exist_ok=True)
    # 1. Fetch latest release tagName + assets
    res = subprocess.run(
        ["gh", "release", "view", "--repo", repo, "--json", "tagName,assets"],
        capture_output=True, text=True, check=True
    )
    rel_info = json.loads(res.stdout)
    raw_tag = rel_info.get("tagName") or "1.0.0"
    version_str = altstore_gen.normalize_version(raw_tag)
    assets = [a["name"].strip() for a in rel_info.get("assets", []) if re.search(r"web.*\.zip$", a.get("name", ""), re.I)]
    if not assets:
        raise RuntimeError(f"No web zip asset found for {repo}")
    asset_name = assets[0]
    print(f"  Upstream {raw_tag} (v{version_str}) — downloading {asset_name}...")
    with tempfile.TemporaryDirectory(prefix=f"{app_id}-") as tmp_str:
        tmp_path = Path(tmp_str)
        dl_dir = tmp_path / "dl"
        ext_dir = tmp_path / "ext"
        dl_dir.mkdir()
        ext_dir.mkdir()
        subprocess.run(["gh", "release", "download", "--repo", repo, "--pattern", asset_name, "--dir", str(dl_dir)], check=True)
        with zipfile.ZipFile(dl_dir / asset_name, "r") as zf:
            zf.extractall(ext_dir)
        index_files = list(ext_dir.rglob("index.html"))
        if not index_files:
            raise RuntimeError(f"No index.html inside {asset_name}")
        bundle_dir = index_files[0].parent
        for item in bundle_dir.iterdir():
            if item.name in {".htaccess", "_headers", "HOSTING.md", "README.md", "ATTRIBUTION.md", "NOTICE"} or item.name.startswith("LICENSE") or item.suffix == ".ico":
                continue
            dest = app_dir / item.name
            if item.is_dir():
                shutil.copytree(item, dest, dirs_exist_ok=True)
            else:
                shutil.copy2(item, dest)
        # 2. Download official 1024x1024 icon and format edge-to-edge for iPadOS
        icon_url = f"https://raw.githubusercontent.com/storytold/{app_id}/main/assets/app-icon/{app_id}-1024.png"
        raw_icon = tmp_path / f"{app_id}-1024.png"
        urllib.request.urlretrieve(icon_url, str(raw_icon))
        bg_hex = make_full_bleed_icons(raw_icon, app_dir, app_meta["fallback_bg"])
    # 3. Strip redundant precompressed files / SW, configure multipart apps, and chunk any large .wasm files
    strip_redundant_assets(app_dir)
    build_multipart_app_html(app_id, app_name, app_dir)
    chunk_shim_script = chunk_large_wasm_files(app_id, app_name, app_dir)
    # 4. Write manifest.json
    manifest = {
        "name": app_name,
        "short_name": app_name,
        "description": app_meta["desc"],
        "start_url": f"./?v={build_stamp}",
        "scope": "./",
        "display": "standalone",
        "orientation": "any",
        "background_color": bg_hex,
        "theme_color": "#1c1c1e",
        "icons": [
            {"src": f"./apple-touch-icon.png?v={build_stamp}", "sizes": "180x180", "type": "image/png"},
            {"src": f"./icon.png?v={build_stamp}", "sizes": "512x512", "type": "image/png", "purpose": "any maskable"},
        ],
    }
    (app_dir / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    # 5. Patch index.html with chunked fetch shim (if needed) + iPad PWA headers + Status Bar safe-area offset + Touch Helper
    index_path = app_dir / "index.html"
    html = index_path.read_text(encoding="utf-8")
    html = re.sub(r'\s+integrity="[^"]+"', "", html)
    html = re.sub(r'<link\s+rel="(?:icon|apple-touch-icon|manifest)"[^>]*>', "", html, flags=re.I)
    html = re.sub(r'<link\s+rel="preload"[^>]*(?:type="application/wasm"|\.wasm)[^>]*>', "", html, flags=re.I)
    if chunk_shim_script:
        html = re.sub(r"(<head[^>]*>)", lambda m: m.group(1) + "\n" + chunk_shim_script, html, count=1, flags=re.I)
    pwa_head = f"""
  <meta name="apple-mobile-web-app-capable" content="yes">
  <meta name="mobile-web-app-capable" content="yes">
  <meta name="apple-mobile-web-app-status-bar-style" content="black">
  <meta name="apple-mobile-web-app-title" content="{app_name}">
  <link rel="apple-touch-icon" sizes="180x180" href="./apple-touch-icon.png?v={build_stamp}">
  <link rel="apple-touch-icon" sizes="512x512" href="./icon.png?v={build_stamp}">
  <link rel="icon" type="image/png" sizes="180x180" href="./apple-touch-icon.png?v={build_stamp}">
  <link rel="manifest" href="./manifest.json?v={build_stamp}">"""
    html = re.sub(r"(<title>[^<]+</title>)", lambda m: m.group(1) + pwa_head, html, count=1)
    html = html.replace("</head>", TOUCH_HELPER_SCRIPT + "\n</head>")
    index_path.write_text(html, encoding="utf-8")
    # 6. Write OTA version.json manifest (after final index.html is written)
    write_ota_version_manifest(app_id, app_name, version_str, build_id, app_dir)
    # 7. Safety check: verify no single file exceeds GitHub's file size guard
    for f in app_dir.rglob("*"):
        if f.is_file() and f.stat().st_size > MAX_ALLOWED_FILE_BYTES:
            raise RuntimeError(
                f"File {f.relative_to(out_root)} is {f.stat().st_size / (1024 * 1024):.2f} MB "
                f"(exceeds {MAX_ALLOWED_FILE_BYTES / (1024 * 1024):.0f} MB safety limit)"
            )
    return version_str


def generate_hub_index(
    out_root: Path,
    versions_by_id: dict | None = None,
    synced_label: str | None = None,
    build_stamp: str = "5",
):
    versions_map = versions_by_id or {}
    synced_text = synced_label or datetime.datetime.now(datetime.timezone.utc).strftime("%b %d, %Y")
    # Audited 100/100 geometric SVG mark (C-Frame + 45-degree Apple Pencil barrel & nib cone)
    logo_svg_inline = """<svg class="brand-logo-svg" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" role="img" aria-label="Craft for iPadOS Logo">
            <path class="logo-frame" d="M 80 32 H 172 L 128 76 H 88 A 12 12 0 0 0 76 88 V 168 A 12 12 0 0 0 88 180 H 192 L 192 224 H 80 A 48 48 0 0 1 32 176 V 80 A 48 48 0 0 1 80 32 Z"/>
            <polygon class="logo-nib" points="104,152 104,116 140,152"/>
            <polygon class="logo-nib" points="116,104 188,32 224,68 152,140"/>
          </svg>"""
    favicon_svg_uri = (
        "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 256 256'%3E"
        "%3Crect width='256' height='256' rx='56' fill='%23111318'/%3E"
        "%3Cpath fill='%23F2F1EE' d='M 80 32 H 172 L 128 76 H 88 A 12 12 0 0 0 76 88 V 168 A 12 12 0 0 0 88 180 H 192 L 192 224 H 80 A 48 48 0 0 1 32 176 V 80 A 48 48 0 0 1 80 32 Z'/%3E"
        "%3Cpolygon fill='%232D81FF' points='104,152 104,116 140,152'/%3E"
        "%3Cpolygon fill='%232D81FF' points='116,104 188,32 224,68 152,140'/%3E"
        "%3C/svg%3E"
    )
    lineup_cards = []
    for app in APPS:
        cat_slug = "creative" if app["category"] == "Creative & Design" else "office"
        short_equiv = app["equiv"].replace("Adobe ", "").replace("Microsoft ", "").replace("Avid ", "")
        tags_html = "".join(f'<span class="tag">{t}</span>' for t in app["tags"][:2])
        ver_str = versions_map.get(app["id"])
        new_badge_html = '<span class="new-pill">NEW</span>' if app.get("is_new") else ""
        ver_badge_html = f'<span class="ver-pill">v{ver_str}</span>' if ver_str else ""
        badges_html = f'<div class="card-badges">{new_badge_html}{ver_badge_html}</div>' if (new_badge_html or ver_badge_html) else ""
        search_blob = f"{app['name']} {app['role']} {app['equiv']} {app['desc']} {' '.join(app['tags'])}".lower()
        hex_col = app["color"].lstrip("#")
        r, g, b = int(hex_col[0:2], 16), int(hex_col[2:4], 16), int(hex_col[4:6], 16)
        hover_fg = "#000000" if (0.299 * r + 0.587 * g + 0.114 * b) > 160 else "#ffffff"
        lineup_cards.append(f"""        <article id="app-{app['id']}" class="app-card" data-cat="{cat_slug}" data-search="{search_blob}" style="--app: {app['color']}; --app-dark: {app['ink_dark']}; --app-light: {app['ink_light']}; --app-hover-fg: {hover_fg};">
          <div class="card-top">
            <a href="./{app['id']}/?v={build_stamp}" class="card-icon" aria-label="Launch {app['name']}">
              <img src="./{app['id']}/icon.png?v={build_stamp}" alt="{app['name']} icon" loading="lazy">
            </a>
            <div class="card-heading">
              <div class="card-title-line">
                <h2 class="card-title">
                  <a href="./{app['id']}/?v={build_stamp}">{app['prefix']}<span class="craft-tint">{app['suffix']}</span></a>
                </h2>
                {badges_html}
              </div>
              <div class="card-equiv" title="{app['role']}">{short_equiv}</div>
            </div>
          </div>
          <p class="card-desc">{app['desc']}</p>
          <div class="card-tags">
            {tags_html}
          </div>
          <div class="card-footer">
            <a class="btn-launch" href="./{app['id']}/?v={build_stamp}">
              <span>Launch App</span>
              <span class="launch-arrow">↗</span>
            </a>
            <div class="card-sub-links">
              <a class="btn-pill" href="https://github.com/Milanista86/craft-ipad-apps/releases/download/v1.0.0/{app['name']}-iPad.ipa" title="Download Native iPadOS .ipa Installer">.IPA</a>
              <a class="btn-pill" href="https://github.com/storytold/{app['id']}" target="_blank" rel="noopener noreferrer" title="View Upstream Source by @storytold">GitHub</a>
            </div>
          </div>
        </article>""")
    lineup_html = "\n".join(lineup_cards)
    hub_html = f"""<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=5">
  <title>Craft for iPadOS — 15 Open-Source Desktop Apps Adapted for iPad</title>
  <meta name="description" content="Community iPadOS hub by @Milanista86 adapting all 15 open-source desktop creative, 3D, office, audio, and CAD apps by ArtCraft (@storytold) for fullscreen iPadOS use.">
  <meta property="og:title" content="Craft for iPadOS — 15 Desktop Apps Adapted for iPad">
  <meta property="og:description" content="Run all 15 open-source desktop apps by ArtCraft (@storytold) on iPadOS — All-in-One ArtCraft Studio .IPA (1 slot), SideStore/AltStore Source &amp; Instant Web Apps.">
  <meta property="og:type" content="website">
  <meta property="og:image" content="https://milanista86.github.io/craft-ipad-apps/social-preview.png">
  <link rel="icon" type="image/svg+xml" href="{favicon_svg_uri}">
  <link rel="apple-touch-icon" href="./artcraft-icon.png?v={build_stamp}">
  <link rel="preconnect" href="https://fonts.googleapis.com">
  <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
  <link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800&family=JetBrains+Mono:wght@500;600&display=swap" rel="stylesheet">
  <script>
    (function() {{
      try {{
        var saved = localStorage.getItem('artcraft_ipad_theme');
        if (saved === 'light' || saved === 'dark') {{
          document.documentElement.setAttribute('data-theme', saved);
        }}
      }} catch (e) {{}}
    }})();
  </script>
  <style>
    :root {{
      --bg: #f5f5f7;
      --surface: #ffffff;
      --surface-hover: #fcfcfd;
      --surface-subtle: #ededf2;
      --header-bg: rgba(245, 245, 247, 0.82);
      --text: #111114;
      --text-secondary: #52525b;
      --text-muted: #71717a;
      --border: rgba(17, 17, 20, 0.09);
      --border-strong: rgba(17, 17, 20, 0.18);
      --accent: #2d81ff;
      --accent-soft: rgba(45, 129, 255, 0.1);
      --logo-frame: #111114;
      --shadow-card: 0 2px 8px rgba(0, 0, 0, 0.04), 0 1px 2px rgba(0, 0, 0, 0.03);
      --shadow-hover: 0 12px 28px rgba(0, 0, 0, 0.08), 0 2px 6px rgba(0, 0, 0, 0.04);
      --font-sans: 'Inter', -apple-system, BlinkMacSystemFont, sans-serif;
      --font-mono: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
      color-scheme: light;
    }}
    :root[data-theme="dark"] {{
      --bg: #0c0d10;
      --surface: #14161b;
      --surface-hover: #191c23;
      --surface-subtle: #1d2028;
      --header-bg: rgba(12, 13, 16, 0.82);
      --text: #f3f4f6;
      --text-secondary: #a1a1aa;
      --text-muted: #71717a;
      --border: rgba(255, 255, 255, 0.08);
      --border-strong: rgba(255, 255, 255, 0.16);
      --accent: #2d81ff;
      --accent-soft: rgba(45, 129, 255, 0.14);
      --logo-frame: #f2f1ee;
      --shadow-card: 0 4px 12px rgba(0, 0, 0, 0.25);
      --shadow-hover: 0 14px 32px rgba(0, 0, 0, 0.45);
      color-scheme: dark;
    }}
    * {{
      box-sizing: border-box;
      margin: 0;
      padding: 0;
    }}
    html {{
      scroll-behavior: smooth;
      background: var(--bg);
      color: var(--text);
      font-family: var(--font-sans);
      -webkit-font-smoothing: antialiased;
      -moz-osx-font-smoothing: grayscale;
    }}
    body {{
      background:
        radial-gradient(ellipse 85% 42% at 50% -12%, rgba(45, 129, 255, 0.16), transparent 72%),
        radial-gradient(ellipse 45% 30% at 85% 6%, rgba(23, 138, 156, 0.10), transparent 65%),
        radial-gradient(circle at 1px 1px, rgba(255, 255, 255, 0.035) 1px, transparent 0),
        var(--bg);
      background-size: 100% 100%, 100% 100%, 28px 28px, 100% 100%;
      color: var(--text);
      min-height: 100vh;
    }}
    :root[data-theme="light"] body {{
      background:
        radial-gradient(ellipse 85% 42% at 50% -12%, rgba(45, 129, 255, 0.10), transparent 72%),
        radial-gradient(circle at 1px 1px, rgba(17, 17, 20, 0.045) 1px, transparent 0),
        var(--bg);
      background-size: 100% 100%, 28px 28px, 100% 100%;
    }}
    a {{
      color: inherit;
      text-decoration: none;
    }}
    /* SVG Brand Mark Styling */
    .brand-logo-svg {{
      display: block;
      width: 100%;
      height: 100%;
    }}
    .brand-logo-svg .logo-frame {{
      fill: var(--logo-frame);
      transition: fill 0.2s ease;
    }}
    .brand-logo-svg .logo-nib {{
      fill: #2d81ff;
    }}
    /* Sticky Glass Header */
    .site-header {{
      position: sticky;
      top: 0;
      z-index: 50;
      height: 60px;
      background: var(--header-bg);
      backdrop-filter: blur(16px);
      -webkit-backdrop-filter: blur(16px);
      border-bottom: 1px solid var(--border);
    }}
    .header-inner {{
      max-width: 1240px;
      height: 100%;
      margin: 0 auto;
      padding: 0 24px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 16px;
    }}
    .brand-lockup {{
      display: inline-flex;
      align-items: center;
      gap: 11px;
    }}
    .brand-mark-box {{
      width: 34px;
      height: 34px;
      border-radius: 9px;
      padding: 5px;
      background: var(--surface);
      border: 1px solid var(--border-strong);
      box-shadow: var(--shadow-card);
      flex-shrink: 0;
    }}
    .brand-text {{
      display: flex;
      align-items: center;
      gap: 8px;
      font-weight: 700;
      font-size: 16px;
      letter-spacing: -0.025em;
    }}
    .brand-text span.sub {{
      font-weight: 500;
      color: var(--text-secondary);
    }}
    .badge-community {{
      font-family: var(--font-mono);
      font-size: 10.5px;
      font-weight: 600;
      padding: 2px 8px;
      border-radius: 999px;
      background: var(--accent-soft);
      color: var(--accent);
      border: 1px solid rgba(45, 129, 255, 0.25);
    }}
    .header-nav {{
      display: flex;
      align-items: center;
      gap: 8px;
    }}
    .nav-btn {{
      height: 34px;
      padding: 0 12px;
      border-radius: 8px;
      border: 1px solid var(--border);
      background: var(--surface);
      color: var(--text-secondary);
      font-size: 12.5px;
      font-weight: 600;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      cursor: pointer;
      transition: all 0.15s ease;
    }}
    .nav-btn:hover {{
      color: var(--text);
      border-color: var(--border-strong);
      background: var(--surface-hover);
    }}
    /* Main Container */
    .container {{
      max-width: 1240px;
      margin: 0 auto;
      padding: 0 24px 64px;
    }}
    /* Compact, Focused Hero */
    .hero {{
      padding: 40px 0 28px;
      text-align: center;
      max-width: 780px;
      margin: 0 auto;
    }}
    .hero-logo-badge {{
      width: 60px;
      height: 60px;
      margin: 0 auto 16px;
      padding: 10px;
      border-radius: 16px;
      background: var(--surface);
      border: 1px solid var(--border-strong);
      box-shadow: var(--shadow-hover);
    }}
    .hero h1 {{
      font-size: clamp(1.85rem, 3.6vw, 2.65rem);
      font-weight: 800;
      letter-spacing: -0.035em;
      line-height: 1.12;
      margin-bottom: 12px;
    }}
    .hero h1 span {{
      background: linear-gradient(135deg, #2d81ff 0%, #60a5fa 100%);
      -webkit-background-clip: text;
      -webkit-text-fill-color: transparent;
    }}
    .hero-sub {{
      font-size: 15.5px;
      line-height: 1.6;
      color: var(--text-secondary);
      margin-bottom: 16px;
    }}
    .hero-sub a {{
      color: var(--text);
      font-weight: 600;
      text-decoration: underline;
      text-underline-offset: 3px;
    }}
    .credit-pill {{
      display: inline-flex;
      align-items: center;
      flex-wrap: wrap;
      justify-content: center;
      gap: 8px;
      padding: 6px 14px;
      border-radius: 999px;
      background: var(--surface);
      border: 1px solid var(--border);
      font-size: 12.5px;
      color: var(--text-secondary);
      box-shadow: var(--shadow-card);
    }}
    .credit-pill a {{
      color: var(--accent);
      font-weight: 600;
    }}
    .credit-pill a:hover {{
      text-decoration: underline;
    }}
    .dot-live {{
      width: 7px;
      height: 7px;
      border-radius: 50%;
      background: #10b981;
      box-shadow: 0 0 8px #10b981;
    }}
    .hero-actions {{
      display: flex;
      align-items: center;
      justify-content: center;
      flex-wrap: wrap;
      gap: 10px;
      margin: 18px 0 22px;
    }}
    .hero-cta-primary {{
      height: 44px;
      padding: 0 20px;
      border-radius: 12px;
      background: linear-gradient(135deg, #2d81ff 0%, #1b6ef3 100%);
      color: #ffffff;
      font-size: 14px;
      font-weight: 700;
      display: inline-flex;
      align-items: center;
      gap: 8px;
      box-shadow: 0 8px 24px rgba(45, 129, 255, 0.32), inset 0 1px 0 rgba(255, 255, 255, 0.22);
      transition: transform 0.15s ease, box-shadow 0.15s ease, filter 0.15s ease;
    }}
    .hero-cta-primary:hover {{
      transform: translateY(-1px);
      filter: brightness(1.07);
      box-shadow: 0 12px 30px rgba(45, 129, 255, 0.42);
    }}
    .hero-cta-secondary {{
      height: 44px;
      padding: 0 16px;
      border-radius: 12px;
      background: var(--surface);
      border: 1px solid var(--border-strong);
      color: var(--text);
      font-size: 13.5px;
      font-weight: 600;
      display: inline-flex;
      align-items: center;
      gap: 7px;
      box-shadow: var(--shadow-card);
      transition: all 0.15s ease;
    }}
    .hero-cta-secondary:hover {{
      border-color: var(--accent);
      background: var(--accent-soft);
      color: var(--accent);
    }}
    .stats-strip {{
      display: grid;
      grid-template-columns: repeat(4, 1fr);
      gap: 12px;
      margin: 6px 0 22px;
    }}
    .stat-box {{
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 14px 16px;
      text-align: center;
      box-shadow: var(--shadow-card);
    }}
    .stat-num {{
      font-size: 20px;
      font-weight: 800;
      letter-spacing: -0.03em;
      color: var(--text);
    }}
    .stat-num.accent {{
      color: var(--accent);
    }}
    .stat-label {{
      font-size: 11.5px;
      color: var(--text-muted);
      margin-top: 3px;
      font-weight: 500;
    }}
    .card-badges {{
      display: inline-flex;
      align-items: center;
      gap: 4px;
      flex-shrink: 0;
    }}
    .new-pill {{
      font-family: var(--font-mono);
      font-size: 9.5px;
      font-weight: 700;
      padding: 2px 6px;
      border-radius: 6px;
      background: rgba(16, 185, 129, 0.16);
      color: #10b981;
      border: 1px solid rgba(16, 185, 129, 0.35);
      letter-spacing: 0.03em;
    }}
    .star-count-pill {{
      font-family: var(--font-mono);
      font-size: 11px;
      font-weight: 700;
      padding: 1px 6px;
      border-radius: 999px;
      background: rgba(245, 158, 11, 0.18);
      color: #f59e0b;
    }}
    .coming-soon-bar {{
      margin-top: 16px;
      padding: 13px 18px;
      border-radius: 14px;
      background: var(--surface);
      border: 1px dashed var(--border-strong);
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 10px;
      font-size: 12.5px;
      color: var(--text-secondary);
    }}
    .coming-soon-tags {{
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 6px;
    }}
    .coming-pill {{
      font-family: var(--font-mono);
      font-size: 11px;
      font-weight: 600;
      padding: 3px 9px;
      border-radius: 999px;
      background: var(--surface-subtle);
      color: var(--text);
      border: 1px solid var(--border);
    }}
    .compare-grid {{
      display: grid;
      grid-template-columns: repeat(3, 1fr);
      gap: 14px;
      margin-top: 30px;
    }}
    .compare-card {{
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 18px 20px;
      box-shadow: var(--shadow-card);
      display: flex;
      flex-direction: column;
      gap: 10px;
    }}
    .compare-card.featured {{
      border-color: rgba(45, 129, 255, 0.45);
      background:
        radial-gradient(ellipse 90% 60% at 50% 0%, rgba(45, 129, 255, 0.12), transparent 70%),
        var(--surface);
    }}
    .compare-head {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
    }}
    .compare-head h3 {{
      font-size: 15px;
      font-weight: 700;
      letter-spacing: -0.02em;
    }}
    .compare-list {{
      list-style: none;
      display: flex;
      flex-direction: column;
      gap: 7px;
      font-size: 12.5px;
      color: var(--text-secondary);
      line-height: 1.45;
    }}
    .star-cta-banner {{
      margin-top: 32px;
      padding: 24px 26px;
      border-radius: 18px;
      background:
        radial-gradient(ellipse 70% 130% at 10% 0%, rgba(245, 158, 11, 0.14), transparent 65%),
        radial-gradient(ellipse 60% 130% at 90% 100%, rgba(45, 129, 255, 0.14), transparent 65%),
        var(--surface);
      border: 1px solid rgba(245, 158, 11, 0.30);
      box-shadow: var(--shadow-card);
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 16px;
    }}
    .star-cta-copy h3 {{
      font-size: 17px;
      font-weight: 800;
      letter-spacing: -0.025em;
      margin-bottom: 4px;
    }}
    .star-cta-copy p {{
      font-size: 13.5px;
      color: var(--text-secondary);
      max-width: 580px;
      line-height: 1.5;
    }}
    .star-cta-btn {{
      height: 40px;
      padding: 0 18px;
      border-radius: 10px;
      background: linear-gradient(135deg, #f59e0b 0%, #d97706 100%);
      color: #111114;
      font-size: 13.5px;
      font-weight: 700;
      display: inline-flex;
      align-items: center;
      gap: 7px;
      box-shadow: 0 6px 20px rgba(245, 158, 11, 0.28);
      transition: transform 0.15s ease, filter 0.15s ease;
    }}
    .star-cta-btn:hover {{
      transform: translateY(-1px);
      filter: brightness(1.06);
    }}
    @media (max-width: 820px) {{
      .stats-strip {{ grid-template-columns: repeat(2, 1fr); }}
      .compare-grid {{ grid-template-columns: 1fr; }}
    }}
    /* Toolbar: Category Filter Tabs + Search */
    .toolbar {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 12px;
      margin: 8px 0 20px;
      padding: 10px 12px;
      border-radius: 14px;
      background: var(--surface);
      border: 1px solid var(--border);
      box-shadow: var(--shadow-card);
    }}
    .filter-tabs {{
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 6px;
    }}
    .filter-btn {{
      height: 34px;
      padding: 0 14px;
      border-radius: 9px;
      border: 1px solid transparent;
      background: transparent;
      color: var(--text-secondary);
      font-family: var(--font-sans);
      font-size: 13px;
      font-weight: 600;
      cursor: pointer;
      transition: all 0.15s ease;
    }}
    .filter-btn:hover {{
      color: var(--text);
      background: var(--surface-subtle);
    }}
    .filter-btn.active {{
      background: var(--text);
      color: var(--bg);
    }}
    .search-box {{
      position: relative;
      flex: 1;
      min-width: 210px;
      max-width: 280px;
    }}
    .search-input {{
      width: 100%;
      height: 34px;
      padding: 0 12px;
      border-radius: 9px;
      border: 1px solid var(--border);
      background: var(--bg);
      color: var(--text);
      font-family: var(--font-sans);
      font-size: 13px;
      outline: none;
      transition: border-color 0.15s ease;
    }}
    .search-input:focus {{
      border-color: var(--accent);
    }}
    /* Compact 3-to-4 Column App Grid */
    .apps-grid {{
      display: grid;
      grid-template-columns: repeat(auto-fill, minmax(275px, 1fr));
      gap: 16px;
    }}
    .app-card {{
      position: relative;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 18px;
      display: flex;
      flex-direction: column;
      gap: 12px;
      box-shadow: var(--shadow-card);
      transition: transform 0.18s ease, border-color 0.18s ease, box-shadow 0.18s ease, background-color 0.18s ease;
      overflow: hidden;
    }}
    .app-card::before {{
      content: "";
      position: absolute;
      top: 0;
      left: 0;
      right: 0;
      height: 3px;
      background: var(--app);
      opacity: 0.75;
      transition: opacity 0.18s ease, height 0.18s ease;
    }}
    .app-card:hover {{
      transform: translateY(-3px);
      background: var(--surface-hover);
      border-color: color-mix(in srgb, var(--app) 50%, var(--border-strong));
      box-shadow: var(--shadow-hover);
    }}
    .app-card:hover::before {{
      opacity: 1;
    }}
    .card-top {{
      display: flex;
      align-items: center;
      gap: 13px;
    }}
    .card-icon {{
      width: 50px;
      height: 50px;
      border-radius: 12px;
      overflow: hidden;
      flex-shrink: 0;
      border: 1px solid var(--border);
      box-shadow: 0 3px 8px rgba(0, 0, 0, 0.18);
    }}
    .card-icon img {{
      width: 100%;
      height: 100%;
      object-fit: cover;
      display: block;
    }}
    .card-heading {{
      flex: 1;
      min-width: 0;
    }}
    .card-title-line {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 6px;
    }}
    .card-title {{
      font-size: 17px;
      font-weight: 700;
      letter-spacing: -0.02em;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }}
    .craft-tint {{
      color: var(--app-light);
    }}
    :root[data-theme="dark"] .craft-tint {{
      color: var(--app-dark);
    }}
    .role-pill {{
      font-family: var(--font-mono);
      font-size: 10px;
      font-weight: 600;
      padding: 2px 7px;
      border-radius: 6px;
      background: var(--surface-subtle);
      color: var(--text-secondary);
      white-space: nowrap;
      flex-shrink: 0;
    }}
    .card-equiv {{
      font-size: 12px;
      font-weight: 500;
      color: var(--text-muted);
      margin-top: 2px;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }}
    .card-desc {{
      font-size: 13px;
      line-height: 1.5;
      color: var(--text-secondary);
      display: -webkit-box;
      -webkit-line-clamp: 2;
      -webkit-box-orient: vertical;
      overflow: hidden;
      min-height: 39px;
    }}
    .card-tags {{
      display: flex;
      flex-wrap: nowrap;
      gap: 5px;
      overflow: hidden;
    }}
    .tag {{
      font-family: var(--font-mono);
      font-size: 10px;
      font-weight: 500;
      padding: 3px 7px;
      border-radius: 6px;
      background: var(--surface-subtle);
      color: var(--text-secondary);
      white-space: nowrap;
    }}
    .card-footer {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
      padding-top: 10px;
      margin-top: auto;
      border-top: 1px solid var(--border);
    }}
    .btn-launch {{
      flex: 1;
      height: 34px;
      padding: 0 13px;
      border-radius: 9px;
      background: var(--text);
      color: var(--bg);
      font-size: 12.5px;
      font-weight: 600;
      display: inline-flex;
      align-items: center;
      justify-content: space-between;
      transition: background-color 0.15s ease, color 0.15s ease, transform 0.15s ease;
    }}
    .btn-launch:hover {{
      background: var(--app);
      color: var(--app-hover-fg, #ffffff);
    }}
    .launch-arrow {{
      font-family: var(--font-mono);
      font-size: 13px;
    }}
    .card-sub-links {{
      display: flex;
      align-items: center;
      gap: 5px;
    }}
    .btn-pill {{
      height: 34px;
      padding: 0 10px;
      border-radius: 9px;
      border: 1px solid var(--border);
      background: transparent;
      color: var(--text-secondary);
      font-family: var(--font-mono);
      font-size: 11px;
      font-weight: 600;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      transition: all 0.15s ease;
    }}
    .btn-pill:hover {{
      color: var(--text);
      border-color: var(--border-strong);
      background: var(--surface-subtle);
    }}
    .empty-state {{
      display: none;
      text-align: center;
      padding: 40px 20px;
      border-radius: 16px;
      border: 1px dashed var(--border-strong);
      color: var(--text-secondary);
      font-size: 14px;
      margin-top: 12px;
    }}
    .ver-pill {{
      font-family: var(--font-mono);
      font-size: 10px;
      font-weight: 600;
      padding: 2px 6px;
      border-radius: 6px;
      background: var(--surface-subtle);
      color: var(--text-muted);
      border: 1px solid var(--border);
      white-space: nowrap;
      flex-shrink: 0;
    }}
    .source-banner {{
      margin-top: 28px;
      padding: 18px 22px;
      border-radius: 16px;
      background: var(--surface);
      border: 1px solid var(--border);
      box-shadow: var(--shadow-card);
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 14px;
    }}
    .source-banner-copy h3 {{
      font-size: 15.5px;
      font-weight: 700;
      letter-spacing: -0.02em;
      margin-bottom: 4px;
    }}
    .source-banner-copy p {{
      font-size: 13px;
      color: var(--text-secondary);
      line-height: 1.45;
    }}
    .source-actions {{
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 8px;
    }}
    .source-btn {{
      height: 36px;
      padding: 0 14px;
      border-radius: 9px;
      border: 1px solid var(--border-strong);
      background: var(--surface-subtle);
      color: var(--text);
      font-family: var(--font-sans);
      font-size: 12.5px;
      font-weight: 600;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      cursor: pointer;
      transition: all 0.15s ease;
    }}
    .source-btn:hover {{
      border-color: var(--accent);
      background: var(--accent-soft);
      color: var(--accent);
    }}
    .source-btn.primary {{
      background: var(--accent);
      border-color: var(--accent);
      color: #ffffff;
    }}
    .source-btn.primary:hover {{
      filter: brightness(1.08);
      color: #ffffff;
    }}
    .aio-spotlight {{
      margin: 4px 0 22px;
      padding: 20px 22px;
      border-radius: 18px;
      background:
        radial-gradient(ellipse 60% 120% at 0% 0%, rgba(45, 129, 255, 0.16), transparent 65%),
        var(--surface);
      border: 1px solid rgba(45, 129, 255, 0.32);
      box-shadow: var(--shadow-card);
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 18px;
    }}
    .aio-left {{
      display: flex;
      align-items: center;
      gap: 16px;
      flex: 1;
      min-width: 280px;
    }}
    .aio-icon {{
      width: 60px;
      height: 60px;
      border-radius: 14px;
      overflow: hidden;
      flex-shrink: 0;
      border: 1px solid rgba(45, 129, 255, 0.35);
      box-shadow: 0 6px 18px rgba(45, 129, 255, 0.22);
    }}
    .aio-icon img {{
      width: 100%;
      height: 100%;
      display: block;
      object-fit: cover;
    }}
    .aio-copy {{
      display: flex;
      flex-direction: column;
      gap: 5px;
    }}
    .aio-title-row {{
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 8px;
    }}
    .aio-title-row h2 {{
      font-size: 17px;
      font-weight: 800;
      letter-spacing: -0.025em;
    }}
    .aio-pill {{
      font-family: var(--font-mono);
      font-size: 10.5px;
      font-weight: 700;
      padding: 2px 8px;
      border-radius: 999px;
      background: rgba(45, 129, 255, 0.18);
      color: var(--accent);
      border: 1px solid rgba(45, 129, 255, 0.35);
    }}
    .aio-copy p {{
      font-size: 13.5px;
      line-height: 1.5;
      color: var(--text-secondary);
      max-width: 620px;
    }}
    .nav-btn.star-btn {{
      border-color: rgba(245, 158, 11, 0.35);
      color: var(--text);
    }}
    .nav-btn.star-btn:hover {{
      border-color: rgba(245, 158, 11, 0.65);
      background: rgba(245, 158, 11, 0.12);
    }}
    /* Interactive iPad Pro Slideshow */
    .showcase-section {{
      margin-top: 34px;
    }}
    .showcase-head {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 10px;
      margin-bottom: 14px;
    }}
    .showcase-head h2 {{
      font-size: 18px;
      font-weight: 800;
      letter-spacing: -0.025em;
    }}
    .slide-tabs {{
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 6px;
    }}
    .slide-tab {{
      height: 30px;
      padding: 0 11px;
      border-radius: 999px;
      border: 1px solid var(--border);
      background: var(--surface);
      color: var(--text-secondary);
      font-family: var(--font-sans);
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
      transition: all 0.15s ease;
    }}
    .slide-tab:hover {{
      color: var(--text);
      border-color: var(--border-strong);
    }}
    .slide-tab.active {{
      background: var(--accent);
      border-color: var(--accent);
      color: #ffffff;
    }}
    .slideshow-card {{
      position: relative;
      max-width: 920px;
      margin: 0 auto;
      background: #0c0d10;
      border: 1px solid var(--border-strong);
      border-radius: 18px;
      overflow: hidden;
      box-shadow: var(--shadow-hover);
    }}
    .slideshow-stage {{
      position: relative;
      width: 100%;
      aspect-ratio: 1200 / 920;
      background: #0c0d10;
      cursor: zoom-in;
      overflow: hidden;
    }}
    .slideshow-slide {{
      position: absolute;
      inset: 0;
      width: 100%;
      height: 100%;
      object-fit: contain;
      opacity: 0;
      transition: opacity 0.45s ease;
      pointer-events: none;
    }}
    .slideshow-slide.active {{
      opacity: 1;
    }}
    .slide-nav-btn {{
      position: absolute;
      top: 50%;
      transform: translateY(-50%);
      z-index: 4;
      width: 38px;
      height: 38px;
      border-radius: 999px;
      border: 1px solid rgba(255, 255, 255, 0.18);
      background: rgba(16, 18, 24, 0.72);
      backdrop-filter: blur(8px);
      -webkit-backdrop-filter: blur(8px);
      color: #ffffff;
      font-size: 20px;
      line-height: 1;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      cursor: pointer;
      transition: background 0.15s ease, transform 0.15s ease;
    }}
    .slide-nav-btn:hover {{
      background: rgba(45, 129, 255, 0.88);
    }}
    .slide-nav-btn.prev {{ left: 14px; }}
    .slide-nav-btn.next {{ right: 14px; }}
    .slideshow-footer {{
      padding: 13px 18px;
      background: var(--surface);
      border-top: 1px solid var(--border);
      display: flex;
      align-items: center;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 10px;
    }}
    .slideshow-meta strong {{
      display: block;
      font-size: 14px;
      font-weight: 700;
      color: var(--text);
    }}
    .slideshow-meta span {{
      font-size: 12.5px;
      color: var(--text-secondary);
    }}
    .slide-dots {{
      display: flex;
      align-items: center;
      gap: 7px;
    }}
    .slide-dot {{
      width: 8px;
      height: 8px;
      border-radius: 999px;
      border: none;
      padding: 0;
      background: var(--border-strong);
      cursor: pointer;
      transition: all 0.2s ease;
    }}
    .slide-dot.active {{
      width: 24px;
      background: var(--accent);
    }}
    .lightbox {{
      position: fixed;
      inset: 0;
      z-index: 200;
      background: rgba(8, 10, 14, 0.88);
      backdrop-filter: blur(10px);
      -webkit-backdrop-filter: blur(10px);
      display: none;
      align-items: center;
      justify-content: center;
      padding: 24px;
      cursor: zoom-out;
    }}
    .lightbox.open {{
      display: flex;
    }}
    .lightbox img {{
      max-width: min(1120px, 95vw);
      max-height: 90vh;
      border-radius: 14px;
      box-shadow: 0 24px 64px rgba(0, 0, 0, 0.65);
    }}
    /* Compact 2-Column Info Section Below Grid */
    .info-grid {{
      display: grid;
      grid-template-columns: repeat(2, 1fr);
      gap: 16px;
      margin-top: 32px;
    }}
    .info-card {{
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 22px 24px;
      box-shadow: var(--shadow-card);
    }}
    .info-card-head {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      margin-bottom: 14px;
      padding-bottom: 12px;
      border-bottom: 1px solid var(--border);
    }}
    .info-card h3 {{
      font-size: 16px;
      font-weight: 700;
      letter-spacing: -0.02em;
    }}
    .info-list {{
      list-style: none;
      display: flex;
      flex-direction: column;
      gap: 10px;
    }}
    .info-list li {{
      display: flex;
      align-items: baseline;
      gap: 10px;
      font-size: 13.5px;
      line-height: 1.55;
      color: var(--text-secondary);
    }}
    .info-list li strong {{
      color: var(--text);
      font-weight: 600;
    }}
    .step-dot {{
      font-family: var(--font-mono);
      font-size: 11px;
      font-weight: 600;
      color: var(--accent);
      flex-shrink: 0;
    }}
    /* Clean Minimal Centered Footer */
    .site-footer {{
      margin-top: 48px;
      padding-top: 28px;
      border-top: 1px solid var(--border);
      display: flex;
      flex-direction: column;
      align-items: center;
      text-align: center;
      gap: 10px;
      font-size: 12.5px;
      line-height: 1.6;
      color: var(--text-muted);
      max-width: 780px;
      margin-left: auto;
      margin-right: auto;
    }}
    .footer-links {{
      display: flex;
      align-items: center;
      justify-content: center;
      flex-wrap: wrap;
      gap: 6px 14px;
    }}
    .site-footer a {{
      color: var(--text-secondary);
      font-weight: 500;
      text-decoration: underline;
      text-underline-offset: 3px;
    }}
    .site-footer a:hover {{
      color: var(--text);
    }}
    @media (max-width: 820px) {{
      .info-grid {{
        grid-template-columns: 1fr;
      }}
      .badge-community {{
        display: none;
      }}
      .search-box {{
        max-width: 100%;
      }}
    }}
  </style>
</head>
<body>
  <!-- Sticky Header -->
  <header class="site-header">
    <div class="header-inner">
      <a href="#" class="brand-lockup">
        <div class="brand-mark-box">
          {logo_svg_inline}
        </div>
        <div class="brand-text">
          <span>Craft <span class="sub">for iPadOS</span></span>
          <span class="badge-community">Community Edition</span>
        </div>
      </a>
      <div class="header-nav">
        <a href="#apps" class="nav-btn">All 15 Apps</a>
        <a href="#guide" class="nav-btn">Install Guide</a>
        <a href="https://github.com/Milanista86/craft-ipad-apps" target="_blank" rel="noopener noreferrer" class="nav-btn star-btn">
          <span>⭐ Star</span>
          <span id="headerStarCount" class="star-count-pill" style="display:none;"></span>
        </a>
        <button type="button" id="themeToggle" class="nav-btn" title="Toggle Dark / Light Mode">
          <span id="themeIcon">☀</span>
          <span id="themeLabel">Light</span>
        </button>
      </div>
    </div>
  </header>

  <main class="container">
    <!-- Clean, Focused Hero -->
    <section class="hero">
      <div class="hero-logo-badge">
        {logo_svg_inline}
      </div>
      <h1>15 Pro Desktop Apps, <span>Native on iPadOS</span></h1>
      <p class="hero-sub">
        Unofficial community iPadOS adaptation — apps by <a href="https://getartcraft.com" target="_blank" rel="noopener noreferrer">ArtCraft (@storytold)</a>, adapted for edge-to-edge iPadOS with full Magic Keyboard, Mouse, Apple Pencil, and Pro Touch Controls.
      </p>
      <div class="hero-actions">
        <a class="hero-cta-primary" href="https://github.com/Milanista86/craft-ipad-apps/releases/download/v1.0.0/ArtCraft-iPad.ipa">
          <span>✨ Download ArtCraft-iPad.ipa</span>
          <span style="opacity:0.85;font-weight:500;">(All 15 Apps · 212 KB)</span>
        </a>
        <a class="hero-cta-secondary" href="sidestore://source?url=https://milanista86.github.io/craft-ipad-apps/apps.json">Add to SideStore</a>
        <a class="hero-cta-secondary" href="#apps">Browse Web Apps ↓</a>
      </div>
      <div class="credit-pill">
        <span class="dot-live"></span>
        <span>Synced <strong>{synced_text}</strong> &middot; NEW: <strong>MaterialCraft</strong> &amp; <strong>TextureCraft</strong> 3D Studios &middot; by <a href="https://github.com/storytold" target="_blank" rel="noopener noreferrer">@storytold</a> &amp; <a href="https://github.com/Milanista86/craft-ipad-apps" target="_blank" rel="noopener noreferrer">@Milanista86</a></span>
      </div>
    </section>

    <!-- Live Trust & Capability Strip -->
    <section class="stats-strip" aria-label="Suite highlights">
      <div class="stat-box">
        <div class="stat-num accent">15 Apps</div>
        <div class="stat-label">Creative, 3D, Office, Audio &amp; CAD</div>
      </div>
      <div class="stat-box">
        <div class="stat-num">1 App Slot</div>
        <div class="stat-label">Free Apple ID Friendly (.IPA)</div>
      </div>
      <div class="stat-box">
        <div class="stat-num">100% Free</div>
        <div class="stat-label">Open Source · Zero Subscriptions</div>
      </div>
      <div class="stat-box">
        <div class="stat-num">100% Offline</div>
        <div class="stat-label">Zero-PC OTA Updates &amp; Files App</div>
      </div>
    </section>

    <!-- Featured All-in-One Studio Spotlight -->
    <section class="aio-spotlight" aria-label="ArtCraft Studio All-in-One App">
      <div class="aio-left">
        <div class="aio-icon">
          <img src="./artcraft-icon.png?v={build_stamp}" alt="ArtCraft Studio All-in-One icon">
        </div>
        <div class="aio-copy">
          <div class="aio-title-row">
            <h2>ArtCraft Studio — All-in-One <code>.IPA</code></h2>
            <span class="aio-pill">v2.2.0 · All 15 Apps in 1 Slot</span>
            <span class="aio-pill">212 KB · Free Apple ID Friendly</span>
          </div>
          <p>
            Run all 15 desktop apps (including the new <strong>MaterialCraft</strong> &amp; <strong>TextureCraft</strong> 3D studios) inside <strong>one single sideloaded App ID</strong>. Downloads and caches only the apps you use for 100% offline work, with automatic Files app routing, floating <code>⌘ Pad</code> &amp; Keyboard Bar, and built-in OTA updates.
          </p>
        </div>
      </div>
      <div class="source-actions">
        <a class="source-btn primary" href="https://github.com/Milanista86/craft-ipad-apps/releases/download/v1.0.0/ArtCraft-iPad.ipa">Download ArtCraft-iPad.ipa</a>
        <a class="source-btn" href="altstore://source?url=https://milanista86.github.io/craft-ipad-apps/apps.json">Add to AltStore</a>
      </div>
    </section>

    <!-- Filter & Search Bar -->
    <div id="apps" class="toolbar">
      <div class="filter-tabs" role="tablist" aria-label="Filter applications by category">
        <button type="button" class="filter-btn active" data-filter="all">All 15 Apps</button>
        <button type="button" class="filter-btn" data-filter="creative">Creative &amp; 3D (9)</button>
        <button type="button" class="filter-btn" data-filter="office">Office, Audio &amp; CAD (6)</button>
      </div>
      <div class="search-box">
        <input type="search" id="appSearch" class="search-input" placeholder="Search 15 apps or formats (.psd, .docx, .sbs, .glb)...">
      </div>
    </div>

    <!-- Compact 15-App Grid -->
    <section class="apps-grid" aria-label="15 Applications">
{lineup_html}
    </section>
    <div id="emptyState" class="empty-state">No matching applications found. Try clearing your search filter.</div>

    <!-- Coming Soon Upstream Teaser -->
    <div class="coming-soon-bar">
      <div><strong>Coming next from <a href="https://github.com/storytold" target="_blank" rel="noopener noreferrer" style="text-decoration:underline;">@storytold</a>:</strong> Auto-added the moment upstream ships web builds — star on GitHub to follow!</div>
      <div class="coming-soon-tags">
        <span class="coming-pill">AniCraft (2D Animation)</span>
        <span class="coming-pill">FontCraft (Font Manager)</span>
        <span class="coming-pill">LoopCraft (Beat Maker)</span>
      </div>
    </div>

    <!-- Real iPad Pro Interactive Slideshow -->
    <section id="screenshots" class="showcase-section" aria-label="Running Live on iPad Pro">
      <div class="showcase-head">
        <h2>Running Live on iPad Pro</h2>
        <div class="slide-tabs" role="tablist" aria-label="Choose iPad Pro preview">
          <button type="button" class="slide-tab active" data-slide="0">ArtCraft Studio</button>
          <button type="button" class="slide-tab" data-slide="1">PdfCraft</button>
          <button type="button" class="slide-tab" data-slide="2">WordCraft</button>
          <button type="button" class="slide-tab" data-slide="3">PhotoCraft</button>
        </div>
      </div>
      <div id="ipadSlideshow" class="slideshow-card">
        <div id="slideshowStage" class="slideshow-stage" title="Click to view full size">
          <img class="slideshow-slide active" src="./screenshots/artcraft-studio-ipad.png?v={build_stamp}" alt="ArtCraft Studio All-in-One Launcher on iPad Pro" data-title="ArtCraft Studio (All-in-One)" data-sub="All 15 desktop apps inside 1 single sideload slot · 100% offline caching">
          <img class="slideshow-slide" src="./screenshots/pdfcraft-ipad.png?v={build_stamp}" alt="PdfCraft desktop PDF workbench on iPad Pro" data-title="PdfCraft — PDF Workbench" data-sub="Direct text editing, OCR, redaction, merge/split &amp; forms running edge-to-edge" loading="lazy">
          <img class="slideshow-slide" src="./screenshots/wordcraft-ipad.png?v={build_stamp}" alt="WordCraft desktop word processor on iPad Pro" data-title="WordCraft — Word Processor" data-sub="Full desktop Ribbon layout with native DOCX / ODT templates &amp; Magic Keyboard shortcuts" loading="lazy">
          <img class="slideshow-slide" src="./screenshots/photocraft-ipad.png?v={build_stamp}" alt="PhotoCraft desktop photo editor on iPad Pro" data-title="PhotoCraft — Layered Photo Editor" data-sub="Full desktop menu bar, PSD support, Apple Pencil double-tap &amp; Save to Files" loading="lazy">
          <button type="button" id="slidePrev" class="slide-nav-btn prev" aria-label="Previous screenshot">&#8249;</button>
          <button type="button" id="slideNext" class="slide-nav-btn next" aria-label="Next screenshot">&#8250;</button>
        </div>
        <div class="slideshow-footer">
          <div class="slideshow-meta">
            <strong id="slideTitle">ArtCraft Studio (All-in-One)</strong>
            <span id="slideSub">All 15 desktop apps inside 1 single sideload slot · 100% offline caching</span>
          </div>
          <div class="slide-dots" aria-label="Slideshow pagination">
            <button type="button" class="slide-dot active" data-slide="0" aria-label="Slide 1"></button>
            <button type="button" class="slide-dot" data-slide="1" aria-label="Slide 2"></button>
            <button type="button" class="slide-dot" data-slide="2" aria-label="Slide 3"></button>
            <button type="button" class="slide-dot" data-slide="3" aria-label="Slide 4"></button>
          </div>
        </div>
      </div>
    </section>
    <div id="shotLightbox" class="lightbox" role="dialog" aria-label="Screenshot Preview">
      <img id="shotLightboxImg" src="" alt="Full-size iPad Pro screenshot">
    </div>

    <!-- AltStore / SideStore / Feather 1-Tap Source Banner -->
    <section class="source-banner" aria-label="AltStore and SideStore Repository">
      <div class="source-banner-copy">
        <h3>1-Tap SideStore, AltStore &amp; Feather Source</h3>
        <p>Add our official repository once to install &amp; auto-update <strong>ArtCraft Studio (All-in-One)</strong> and all 15 standalone native iPadOS <code>.ipa</code> apps directly on your iPad.</p>
      </div>
      <div class="source-actions">
        <a class="source-btn primary" href="sidestore://source?url=https://milanista86.github.io/craft-ipad-apps/apps.json">Add to SideStore</a>
        <a class="source-btn" href="altstore://source?url=https://milanista86.github.io/craft-ipad-apps/apps.json">Add to AltStore</a>
        <button type="button" id="copySourceBtn" class="source-btn" data-url="https://milanista86.github.io/craft-ipad-apps/apps.json">Copy Source URL</button>
      </div>
    </section>

    <!-- 3-Way Setup Comparison -->
    <section class="compare-grid" aria-label="Compare installation options">
      <div class="compare-card featured">
        <div class="compare-head">
          <h3>All-in-One ArtCraft-iPad.ipa</h3>
          <span class="aio-pill">Recommended</span>
        </div>
        <ul class="compare-list">
          <li>✓ <strong>All 15 desktop apps in 1 slot</strong> (free Apple ID friendly)</li>
          <li>✓ Tiny <strong>~212 KB</strong> download; caches apps 100% offline on tap</li>
          <li>✓ True 0px fullscreen, haptics, Files Open-In &amp; Stage Manager</li>
        </ul>
      </div>
      <div class="compare-card">
        <div class="compare-head">
          <h3>Standalone .IPA Apps</h3>
          <span class="ver-pill">15 Separate Icons</span>
        </div>
        <ul class="compare-list">
          <li>✓ Dedicated Home Screen icon &amp; App Switcher card per app</li>
          <li>✓ 100% offline immediately out of the box</li>
          <li>✓ Best for paid Apple Developer accounts or top 2–3 daily apps</li>
        </ul>
      </div>
      <div class="compare-card">
        <div class="compare-head">
          <h3>Safari Home Screen PWA</h3>
          <span class="ver-pill">Zero PC Needed</span>
        </div>
        <ul class="compare-list">
          <li>✓ Instant 10-second install right from Safari (no sideloading)</li>
          <li>✓ Includes full Pro Touch Controls, <code>⌘ Pad</code> &amp; Keyboard Bar</li>
          <li>✓ Always runs the latest weekly Cloud Hub build</li>
        </ul>
      </div>
    </section>

    <!-- Compact 2-Column Guide & Features -->
    <section id="guide" class="info-grid">
      <div class="info-card">
        <div class="info-card-head">
          <h3>How to Install on iPad</h3>
          <span class="badge-community">All-in-One, Standalone or PWA</span>
        </div>
        <ul class="info-list">
          <li>
            <span class="step-dot">01</span>
            <div><strong>All-in-One Native App (Best for Free Apple IDs):</strong> Download <a href="https://github.com/Milanista86/craft-ipad-apps/releases/download/v1.0.0/ArtCraft-iPad.ipa" style="text-decoration: underline;"><strong>ArtCraft-iPad.ipa</strong></a> (or add our SideStore/AltStore source) to get all 15 apps in <strong>1 App ID slot</strong> with on-demand offline caching.</div>
          </li>
          <li>
            <span class="step-dot">02</span>
            <div><strong>Safari Home Screen (No PC):</strong> Tap <strong>Launch App</strong> on any card above in Safari, tap <strong>Share</strong>, and choose <strong>Add to Home Screen</strong> for an instant fullscreen icon.</div>
          </li>
          <li>
            <span class="step-dot">03</span>
            <div><strong>Zero-PC Weekly Updates:</strong> Synced every Sunday from <a href="https://github.com/storytold" target="_blank" rel="noopener noreferrer" style="text-decoration: underline;">@storytold</a>. Native <code>.ipa</code> apps include built-in SHA-256 offline OTA updates (tap <strong>⚙️ &rarr; 🔄</strong>) plus automatic SideStore/AltStore feeds.</div>
          </li>
        </ul>
      </div>

      <div class="info-card">
        <div class="info-card-head">
          <h3>iPadOS Touch &amp; Desktop Controls</h3>
          <span class="badge-community">Native iPadOS Engine</span>
        </div>
        <ul class="info-list">
          <li>
            <span class="step-dot">✦</span>
            <div><strong>Magic Keyboard, Mouse &amp; Stage Manager:</strong> Full desktop shortcuts, right-click, multi-window Stage Manager, external monitors, and automatic dock fade when a keyboard or mouse is connected.</div>
          </li>
          <li>
            <span class="step-dot">✦</span>
            <div><strong>Pro Touch &amp; Apple Pencil Controls:</strong> Hold-or-toggle <strong>⌘ Pad</strong> (<code>Shift</code>, <code>Ctrl</code>, <code>Alt</code>, <code>Space</code> + 1-tap Copy/Paste/Save/Fit/<code>⌘K</code>), <strong>2-finger drag</strong> Pan, <strong>2-finger pinch</strong> Zoom, <strong>long-press</strong> Right-Click (Pencil-safe), <strong>2/3-finger tap</strong> Undo/Redo, Apple Pencil double-tap, and native haptics.</div>
          </li>
          <li>
            <span class="step-dot">✦</span>
            <div><strong>Files App &ldquo;Open In&hellip;&rdquo; &amp; Streaming Exports:</strong> Open <code>.psd</code>, <code>.docx</code>, <code>.pdf</code>, <code>.svg</code> &amp; more directly from the iPad <strong>Files</strong> app, and export large projects cleanly with zero RAM spikes.</div>
          </li>
        </ul>
      </div>
    </section>

    <!-- Star Conversion Banner -->
    <section class="star-cta-banner" aria-label="Support on GitHub">
      <div class="star-cta-copy">
        <h3>Enjoying Desktop Apps on Your iPad?</h3>
        <p>This entire 15-app suite, automated weekly builder, and SideStore/AltStore source are 100% free and open source. Leaving a ⭐ on GitHub helps more iPad artists, students, and engineers discover it!</p>
      </div>
      <div class="source-actions">
        <a class="star-cta-btn" href="https://github.com/Milanista86/craft-ipad-apps" target="_blank" rel="noopener noreferrer">
          <span>⭐ Star on GitHub</span>
          <span id="footerStarCount"></span>
        </a>
        <button type="button" id="shareHubBtn" class="source-btn">Copy Share Link</button>
      </div>
    </section>

    <!-- Clean Attribution Footer -->
    <footer class="site-footer">
      <div>
        Unofficial, non-commercial iPadOS adaptation by <a href="https://github.com/Milanista86/craft-ipad-apps" target="_blank" rel="noopener noreferrer">@Milanista86</a> (<a href="https://www.faroukmsouty.com/">Farouk Almsouty</a>). All 15 core applications &amp; icons are created by <a href="https://getartcraft.com" target="_blank" rel="noopener noreferrer">ArtCraft (@storytold)</a> (MIT / Apache-2.0).
      </div>
      <div class="footer-links">
        <a href="https://getartcraft.com" target="_blank" rel="noopener noreferrer">Official ArtCraft Site</a> &middot;
        <a href="https://github.com/storytold" target="_blank" rel="noopener noreferrer">@storytold GitHub</a> &middot;
        <a href="https://github.com/Milanista86/craft-ipad-apps/releases" target="_blank" rel="noopener noreferrer">Download .IPA Suite</a>
      </div>
    </footer>
  </main>

  <script>
    (function() {{
      var root = document.documentElement;
      var toggleBtn = document.getElementById('themeToggle');
      var themeIcon = document.getElementById('themeIcon');
      var themeLabel = document.getElementById('themeLabel');
      function syncThemeUI() {{
        var current = root.getAttribute('data-theme') || 'dark';
        if (current === 'dark') {{
          themeIcon.textContent = '☀';
          themeLabel.textContent = 'Light';
        }} else {{
          themeIcon.textContent = '☾';
          themeLabel.textContent = 'Dark';
        }}
      }}
      syncThemeUI();
      if (toggleBtn) {{
        toggleBtn.addEventListener('click', function() {{
          var current = root.getAttribute('data-theme') || 'dark';
          var next = current === 'dark' ? 'light' : 'dark';
          root.setAttribute('data-theme', next);
          try {{ localStorage.setItem('artcraft_ipad_theme', next); }} catch (e) {{}}
          syncThemeUI();
        }});
      }}
      var filterBtns = document.querySelectorAll('.filter-btn');
      var searchInput = document.getElementById('appSearch');
      var cards = document.querySelectorAll('.app-card');
      var emptyState = document.getElementById('emptyState');
      var activeCat = 'all';
      function applyFilter() {{
        var q = (searchInput ? searchInput.value : '').trim().toLowerCase();
        var visibleCount = 0;
        cards.forEach(function(card) {{
          var catMatch = (activeCat === 'all') || (card.getAttribute('data-cat') === activeCat);
          var searchBlob = card.getAttribute('data-search') || '';
          var searchMatch = !q || searchBlob.indexOf(q) !== -1;
          var show = catMatch && searchMatch;
          card.style.display = show ? '' : 'none';
          if (show) visibleCount++;
        }});
        if (emptyState) {{
          emptyState.style.display = (visibleCount === 0) ? 'block' : 'none';
        }}
      }}
      filterBtns.forEach(function(btn) {{
        btn.addEventListener('click', function() {{
          filterBtns.forEach(function(b) {{ b.classList.remove('active'); }});
          btn.classList.add('active');
          activeCat = btn.getAttribute('data-filter') || 'all';
          applyFilter();
        }});
      }});
      if (searchInput) {{
        searchInput.addEventListener('input', applyFilter);
      }}
      var copySourceBtn = document.getElementById('copySourceBtn');
      if (copySourceBtn) {{
        copySourceBtn.addEventListener('click', function() {{
          var srcUrl = copySourceBtn.getAttribute('data-url') || '';
          if (navigator.clipboard && navigator.clipboard.writeText) {{
            navigator.clipboard.writeText(srcUrl).then(function() {{
              copySourceBtn.textContent = '✓ Copied URL';
              setTimeout(function() {{ copySourceBtn.textContent = 'Copy Source URL'; }}, 1800);
            }}).catch(function() {{
              window.prompt('Copy AltStore / SideStore Source URL:', srcUrl);
            }});
          }} else {{
            window.prompt('Copy AltStore / SideStore Source URL:', srcUrl);
          }}
        }});
      }}
      var slides = document.querySelectorAll('.slideshow-slide');
      var slideTabs = document.querySelectorAll('.slide-tab');
      var slideDots = document.querySelectorAll('.slide-dot');
      var slideTitleEl = document.getElementById('slideTitle');
      var slideSubEl = document.getElementById('slideSub');
      var slideshowCard = document.getElementById('ipadSlideshow');
      var slideshowStage = document.getElementById('slideshowStage');
      var slidePrev = document.getElementById('slidePrev');
      var slideNext = document.getElementById('slideNext');
      var lightbox = document.getElementById('shotLightbox');
      var lightboxImg = document.getElementById('shotLightboxImg');
      var activeSlide = 0;
      var slideTimer = null;

      function showSlide(index) {{
        if (!slides.length) return;
        activeSlide = (index + slides.length) % slides.length;
        slides.forEach(function(img, i) {{ img.classList.toggle('active', i === activeSlide); }});
        slideTabs.forEach(function(tab, i) {{ tab.classList.toggle('active', i === activeSlide); }});
        slideDots.forEach(function(dot, i) {{ dot.classList.toggle('active', i === activeSlide); }});
        var cur = slides[activeSlide];
        if (slideTitleEl && cur) slideTitleEl.textContent = cur.getAttribute('data-title') || '';
        if (slideSubEl && cur) slideSubEl.textContent = cur.getAttribute('data-sub') || '';
      }}
      function startSlideTimer() {{
        stopSlideTimer();
        slideTimer = setInterval(function() {{ showSlide(activeSlide + 1); }}, 3500);
      }}
      function stopSlideTimer() {{
        if (slideTimer) {{ clearInterval(slideTimer); slideTimer = null; }}
      }}
      if (slides.length) {{
        startSlideTimer();
        if (slideshowCard) {{
          slideshowCard.addEventListener('mouseenter', stopSlideTimer);
          slideshowCard.addEventListener('mouseleave', startSlideTimer);
        }}
        if (slidePrev) {{
          slidePrev.addEventListener('click', function(e) {{
            e.stopPropagation();
            showSlide(activeSlide - 1);
            startSlideTimer();
          }});
        }}
        if (slideNext) {{
          slideNext.addEventListener('click', function(e) {{
            e.stopPropagation();
            showSlide(activeSlide + 1);
            startSlideTimer();
          }});
        }}
        slideTabs.forEach(function(tab) {{
          tab.addEventListener('click', function() {{
            showSlide(parseInt(tab.getAttribute('data-slide') || '0', 10));
            startSlideTimer();
          }});
        }});
        slideDots.forEach(function(dot) {{
          dot.addEventListener('click', function() {{
            showSlide(parseInt(dot.getAttribute('data-slide') || '0', 10));
            startSlideTimer();
          }});
        }});
        if (slideshowStage) {{
          slideshowStage.addEventListener('click', function() {{
            var cur = slides[activeSlide];
            if (lightbox && lightboxImg && cur) {{
              lightboxImg.src = cur.getAttribute('src') || '';
              lightbox.classList.add('open');
              stopSlideTimer();
            }}
          }});
          var swipeX = null;
          slideshowStage.addEventListener('touchstart', function(e) {{
            if (e.touches && e.touches.length === 1) swipeX = e.touches[0].clientX;
          }}, {{ passive: true }});
          slideshowStage.addEventListener('touchend', function(e) {{
            if (swipeX === null || !e.changedTouches || !e.changedTouches.length) return;
            var dx = e.changedTouches[0].clientX - swipeX;
            swipeX = null;
            if (Math.abs(dx) > 40) {{
              showSlide(dx < 0 ? activeSlide + 1 : activeSlide - 1);
              startSlideTimer();
            }}
          }}, {{ passive: true }});
        }}
      }}
      var shareHubBtn = document.getElementById('shareHubBtn');
      if (shareHubBtn) {{
        shareHubBtn.addEventListener('click', function() {{
          var shareUrl = 'https://milanista86.github.io/craft-ipad-apps/';
          if (navigator.clipboard && navigator.clipboard.writeText) {{
            navigator.clipboard.writeText(shareUrl).then(function() {{
              shareHubBtn.textContent = '✓ Link Copied';
              setTimeout(function() {{ shareHubBtn.textContent = 'Copy Share Link'; }}, 1800);
            }}).catch(function() {{ window.prompt('Share Craft for iPadOS:', shareUrl); }});
          }} else {{
            window.prompt('Share Craft for iPadOS:', shareUrl);
          }}
        }});
      }}
      // Live GitHub Star Counter (cached 10 minutes in sessionStorage, graceful fallback)
      (function loadStarCount() {{
        function applyStars(n) {{
          if (typeof n !== 'number' || isNaN(n) || n <= 0) return;
          var h = document.getElementById('headerStarCount');
          var f = document.getElementById('footerStarCount');
          if (h) {{ h.textContent = String(n); h.style.display = 'inline-block'; }}
          if (f) {{ f.textContent = '(' + n + ')'; }}
        }}
        try {{
          var cached = JSON.parse(sessionStorage.getItem('craft_gh_stars') || 'null');
          if (cached && (Date.now() - cached.ts) < 600000) {{
            applyStars(cached.stars);
            return;
          }}
        }} catch (e) {{}}
        fetch('https://api.github.com/repos/Milanista86/craft-ipad-apps')
          .then(function(r) {{ return r.ok ? r.json() : null; }})
          .then(function(data) {{
            if (data && typeof data.stargazers_count === 'number') {{
              applyStars(data.stargazers_count);
              try {{ sessionStorage.setItem('craft_gh_stars', JSON.stringify({{ stars: data.stargazers_count, ts: Date.now() }})); }} catch (e) {{}}
            }}
          }})
          .catch(function() {{}});
      }})();
      if (lightbox) {{
        lightbox.addEventListener('click', function() {{
          lightbox.classList.remove('open');
          startSlideTimer();
        }});
      }}
      document.addEventListener('keydown', function(e) {{
        if (e.key === 'Escape' && lightbox && lightbox.classList.contains('open')) {{
          lightbox.classList.remove('open');
          startSlideTimer();
        }}
      }});
    }})();
  </script>
</body>
</html>
"""
    (out_root / "index.html").write_text(hub_html, encoding="utf-8")
def verify_site_output(out_root: Path):
    """Run strict CI smoke tests before publishing gh-pages-out/."""
    required_root = ["index.html", "apps.json", "artcraft-icon.png", ".nojekyll", ".gitattributes"]
    for name in required_root:
        if not (out_root / name).is_file():
            raise RuntimeError(f"Smoke test failed: missing root file {name}")

    source = json.loads((out_root / "apps.json").read_text(encoding="utf-8"))
    errs = altstore_gen.validate_altstore_source(source)
    if errs:
        raise RuntimeError("Smoke test failed: invalid apps.json:\n  - " + "\n  - ".join(errs))

    pages_prefix = altstore_gen.PAGES_BASE.rstrip("/") + "/"
    for app_entry in source.get("apps", []):
        shot_urls = list(app_entry.get("screenshotURLs", []))
        if isinstance(app_entry.get("screenshots"), dict):
            shot_urls.extend(
                item["imageURL"]
                for item in app_entry["screenshots"].get("ipad", [])
                if isinstance(item, dict) and "imageURL" in item
            )
        for u in shot_urls:
            if u.startswith(pages_prefix):
                rel_shot = u[len(pages_prefix):]
                shot_file = out_root / rel_shot
                if not shot_file.is_file() or shot_file.stat().st_size == 0:
                    raise RuntimeError(f"Smoke test failed: apps.json references missing screenshot {rel_shot}")

    for app in APPS:
        app_id = app["id"]
        app_dir = out_root / app_id
        for req in ("index.html", "icon.png", "apple-touch-icon.png", "manifest.json", "version.json"):
            p = app_dir / req
            if not p.is_file() or p.stat().st_size == 0:
                raise RuntimeError(f"Smoke test failed: missing or empty {app_id}/{req}")
        vdata = json.loads((app_dir / "version.json").read_text(encoding="utf-8"))
        for entry in vdata.get("files", []):
            if not (app_dir / entry["path"]).is_file():
                raise RuntimeError(f"Smoke test failed: version.json references missing file {app_id}/{entry['path']}")
        html = (app_dir / "index.html").read_text(encoding="utf-8")
        for m in re.finditer(r'"(\./[^"]+\.part-[^"]+)"', html):
            rel = m.group(1)[2:]
            if not (app_dir / rel).is_file():
                raise RuntimeError(f"Smoke test failed: index.html references missing chunk {app_id}/{rel}")

    total_bytes = sum(f.stat().st_size for f in out_root.rglob("*") if f.is_file())
    max_file = max((f for f in out_root.rglob("*") if f.is_file()), key=lambda p: p.stat().st_size)
    if max_file.stat().st_size > MAX_ALLOWED_FILE_BYTES:
        raise RuntimeError(f"Smoke test failed: {max_file.relative_to(out_root)} exceeds {MAX_ALLOWED_FILE_BYTES} bytes")
    if total_bytes > MAX_TOTAL_SITE_BYTES:
        raise RuntimeError(f"Smoke test failed: total site size {total_bytes / (1024 * 1024):.1f} MB exceeds 900 MB budget")
    print(
        f"Smoke test PASSED: {len(APPS)} apps + apps.json verified "
        f"(total: {total_bytes / (1024 * 1024):.2f} MB, largest: {max_file.relative_to(out_root)} "
        f"@ {max_file.stat().st_size / (1024 * 1024):.2f} MB)"
    )


def main():
    now_utc = datetime.datetime.now(datetime.timezone.utc)
    build_id = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    build_stamp = now_utc.strftime("%Y%m%d")
    synced_label = now_utc.strftime("%b %d, %Y")

    out_root = Path("gh-pages-out")
    shutil.rmtree(out_root, ignore_errors=True)
    out_root.mkdir(parents=True, exist_ok=True)
    (out_root / ".nojekyll").write_text("", encoding="utf-8")
    (out_root / ".gitattributes").write_text("* -text\n", encoding="utf-8")
    social_src = Path("assets/social-preview.png")
    if social_src.is_file():
        shutil.copy2(social_src, out_root / "social-preview.png")
    demo_gif_src = Path("assets/demo-ipad.gif")
    if demo_gif_src.is_file():
        shutil.copy2(demo_gif_src, out_root / "demo-ipad.gif")
    shots_src = Path("assets/screenshots")
    if shots_src.is_dir():
        shutil.copytree(shots_src, out_root / "screenshots", dirs_exist_ok=True)
    root_shots_src = Path("screenshots")
    if root_shots_src.is_dir():
        shutil.copytree(root_shots_src, out_root / "screenshots", dirs_exist_ok=True)
    altstore_gen.render_artcraft_icon(out_root / "artcraft-icon.png", size=512)

    versions_by_id = {}
    for app_meta in APPS:
        versions_by_id[app_meta["id"]] = process_app(app_meta, out_root, build_id=build_id, build_stamp=build_stamp)

    generate_hub_index(
        out_root,
        versions_by_id=versions_by_id,
        synced_label=synced_label,
        build_stamp=build_stamp,
    )

    altstore_source = altstore_gen.build_altstore_source(
        versions_by_id=versions_by_id,
        build_number=now_utc.strftime("%Y%m%d%H"),
    )
    (out_root / "apps.json").write_text(
        json.dumps(altstore_source, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )

    verify_site_output(out_root)
    print(f"Successfully built complete {len(APPS)}-app ArtCraft Suite for iPadOS in gh-pages-out/")


if __name__ == "__main__":
    main()
