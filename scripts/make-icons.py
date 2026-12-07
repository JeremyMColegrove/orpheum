#!/usr/bin/env python3
"""Builds every app icon and Top Shelf image from the SVG sources in Design/AppIcon.

    python3 scripts/make-icons.py

Writes the asset catalogs into Apps/iOSApp, Apps/MacApp and Apps/TVApp, plus the in-app logo in DesignSystem. Edit the SVGs, then run this again.
SVGs are rendered with the system WebKit (scripts/render-svg.swift), so nothing needs installing.
"""
import json
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "Design/AppIcon"
BUILD = ROOT / ".build/icons"
RENDERER = BUILD / "render-svg"


def compile_renderer():
    BUILD.mkdir(parents=True, exist_ok=True)
    script = ROOT / "scripts/render-svg.swift"
    if not RENDERER.exists() or RENDERER.stat().st_mtime < script.stat().st_mtime:
        subprocess.run(["swiftc", "-O", str(script), "-o", str(RENDERER)], check=True)


def render(svg: Path, out: Path, w: int, h: int, opaque: bool = False):
    out.parent.mkdir(parents=True, exist_ok=True)
    cmd = [str(RENDERER), str(svg), str(out), str(w), str(h)] + (["opaque"] if opaque else [])
    subprocess.run(cmd, check=True)


def write_json(path: Path, data: dict):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2) + "\n")


INFO = {"author": "xcode", "version": 1}


def fresh_catalog(app: str) -> Path:
    catalog = ROOT / "Apps" / app / "Assets.xcassets"
    if catalog.exists():
        shutil.rmtree(catalog)
    write_json(catalog / "Contents.json", {"info": INFO})
    return catalog


# ---------- iOS: one full-bleed, opaque 1024 square; the system applies the mask ----------

def ios():
    iconset = fresh_catalog("iOSApp") / "AppIcon.appiconset"
    render(SRC / "Orpheum-iOS-1024.svg", iconset / "AppIcon-1024.png", 1024, 1024, opaque=True)
    write_json(iconset / "Contents.json", {
        "images": [{"filename": "AppIcon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
        "info": INFO,
    })


# ---------- macOS: the same art inside Apple's rounded-square grid (824 of 1024, with a soft shadow) ----------

def mac_svg() -> Path:
    art = (SRC / "Orpheum-iOS-1024.svg").read_text()
    # Nest the iOS artwork in the macOS icon grid. The inner <svg> keeps its own viewBox and ids.
    inner = re.sub(r'<svg ', '<svg x="100" y="100" width="824" height="824" ', art, count=1)
    wrapped = f'''<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="1024" height="1024" viewBox="0 0 1024 1024">
<defs>
  <clipPath id="mac-shape"><rect x="100" y="100" width="824" height="824" rx="185"/></clipPath>
  <filter id="mac-shadow" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="14"/></filter>
</defs>
<rect x="100" y="112" width="824" height="824" rx="185" fill="#000" fill-opacity="0.35" filter="url(#mac-shadow)"/>
<g clip-path="url(#mac-shape)">{inner}</g>
<rect x="100.5" y="100.5" width="823" height="823" rx="185" fill="none" stroke="#FFFFFF" stroke-opacity="0.08"/>
</svg>'''
    out = BUILD / "Orpheum-macOS-1024.svg"
    out.write_text(wrapped)
    return out


def mac():
    iconset = fresh_catalog("MacApp") / "AppIcon.appiconset"
    svg = mac_svg()
    images = []
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = size * scale
            name = f"AppIcon-{size}@{scale}x.png"
            render(svg, iconset / name, px, px)
            images.append({"filename": name, "idiom": "mac", "scale": f"{scale}x", "size": f"{size}x{size}"})
    write_json(iconset / "Contents.json", {"images": images, "info": INFO})


# ---------- tvOS: the flat icon (as the two layers tvOS requires) plus Top Shelf images ----------

def top_shelf_svg(width: int, height: int) -> Path:
    """The tvOS artwork re-framed for a wide banner: background widened, reel kept centred."""
    art = (SRC / "Orpheum-tvOS-1280x768.svg").read_text()
    view_h = 960 * 1.25  # pull back a little so the reel sits comfortably in the shorter banner
    view_w = view_h * width / height
    art = re.sub(r'width="\d+" height="\d+" viewBox="[^"]+"',
                 f'width="{width}" height="{height}" viewBox="{-view_w / 2:.1f} {-view_h / 2:.1f} {view_w:.1f} {view_h:.1f}"',
                 art, count=1)
    # Stretch the background to the full width of the banner.
    art = art.replace('<rect x="-900" y="-600" width="1800" height="1200"',
                      f'<rect x="{-view_w:.0f}" y="{-view_h:.0f}" width="{2 * view_w:.0f}" height="{2 * view_h:.0f}"')
    # The icon's film strip stops just past the icon's edge; carry it on off the side of the banner.
    art = art.replace("C 360 470, 620 430, 900 330", "C 360 470, 620 430, 900 330 S 1700 170, 2600 250")
    out = BUILD / f"Orpheum-TopShelf-{width}x{height}.svg"
    out.write_text(art)
    return out


# tvOS requires a layered icon (two to five layers). Orpheum's icon is flat (no
# layers or 3D effect): the whole artwork is the back layer and the front layer is fully transparent,
# so nothing separates when the icon is focused; the system only lifts and tilts it as one card.
LAYERS = ("Front", "Back")  # listed front to back, as Xcode expects


def transparent_svg(w: int, h: int) -> Path:
    out = BUILD / f"transparent-{w}x{h}.svg"
    out.write_text(f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}"></svg>')
    return out


def image_stack(stack: Path, base: int, scales):
    write_json(stack / "Contents.json", {"info": INFO, "layers": [{"filename": f"{l}.imagestacklayer"} for l in LAYERS]})
    w, h = base
    for layer in LAYERS:
        layer_dir = stack / f"{layer}.imagestacklayer"
        write_json(layer_dir / "Contents.json", {"info": INFO})
        imageset = layer_dir / "Content.imageset"
        images = []
        for scale in scales:
            name = f"{layer}@{scale}x.png"
            if layer == "Back":
                # The back layer must be opaque: the flat artwork.
                render(SRC / "Orpheum-tvOS-1280x768.svg", imageset / name, w * scale, h * scale, opaque=True)
            else:
                render(transparent_svg(w * scale, h * scale), imageset / name, w * scale, h * scale)
            images.append({"filename": name, "idiom": "tv", "scale": f"{scale}x"})
        write_json(imageset / "Contents.json", {"images": images, "info": INFO})


def top_shelf(imageset: Path, w: int, h: int):
    images = []
    for scale in (1, 2):
        name = f"TopShelf-{w}x{h}@{scale}x.png"
        render(top_shelf_svg(w, h), imageset / name, w * scale, h * scale, opaque=True)
        images.append({"filename": name, "idiom": "tv", "scale": f"{scale}x"})
    write_json(imageset / "Contents.json", {"images": images, "info": INFO})


def tvos():
    brand = fresh_catalog("TVApp") / "App Icon & Top Shelf Image.brandassets"
    image_stack(brand / "App Icon.imagestack", (400, 240), (1, 2))
    image_stack(brand / "App Icon - App Store.imagestack", (1280, 768), (1,))
    top_shelf(brand / "Top Shelf Image.imageset", 1920, 720)
    top_shelf(brand / "Top Shelf Image Wide.imageset", 2320, 720)
    write_json(brand / "Contents.json", {
        "assets": [
            {"filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"},
            {"filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
            {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"},
            {"filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"},
        ],
        "info": INFO,
    })


# ---------- In-app logo: the iOS icon artwork, drawn by DesignSystem's LogoMark (largest use: 160 pt on tvOS) ----------

def in_app_logo():
    catalog = ROOT / "Packages/DesignSystem/Sources/DesignSystem/Resources/Brand.xcassets"
    if catalog.exists():
        shutil.rmtree(catalog)
    write_json(catalog / "Contents.json", {"info": INFO})
    imageset = catalog / "LogoMark.imageset"
    images = []
    for scale in (1, 2, 3):
        name = f"LogoMark@{scale}x.png"
        render(SRC / "Orpheum-iOS-1024.svg", imageset / name, 160 * scale, 160 * scale, opaque=True)
        images.append({"filename": name, "idiom": "universal", "scale": f"{scale}x"})
    write_json(imageset / "Contents.json", {"images": images, "info": INFO})


if __name__ == "__main__":
    compile_renderer()
    ios()
    mac()
    tvos()
    in_app_logo()
    print("Icons written to Apps/iOSApp, Apps/MacApp, Apps/TVApp and the DesignSystem package.")
