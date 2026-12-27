"""Regenerate built-in icon pixels from assets/app-icons SVGs.

Requires: python -m pip install resvg-py pillow
The generated binary is checked in. Normal OS builds need no Python packages.
"""
from pathlib import Path
from io import BytesIO
from PIL import Image
import resvg_py

ROOT = Path(__file__).resolve().parents[1]
NAMES = (
    "files", "settings", "terminal", "editor", "system", "browser",
    "image_viewer", "game", "accounts", "aether_studio", "aether_runtime",
    "media_player", "zip_tool", "task_manager", "network_status", "about",
    "calculator", "package_manager", "clipboard_history", "disk_manager",
)

SYSTEM_NAMES = ("wifi", "wifi_off", "volume", "volume_muted", "notification", "ethernet", "battery")

def main():
    data = bytearray()
    for name in NAMES:
        source = ROOT / "Kernel" / "Assets" / "app-icons" / (name + ".svg")
        png = resvg_py.svg_to_bytes(svg_path=str(source), width=64, height=64, skip_system_fonts=True)
        image = Image.open(BytesIO(png)).convert("RGBA")
        for r, g, b, a in image.getdata():
            data.extend((a, b, g, r))
    (ROOT / "Kernel" / "Assets" / "app-icons" / "icons.rgba").write_bytes(data)
    system = bytearray()
    for name in SYSTEM_NAMES:
        source = ROOT / "Kernel" / "Assets" / "system-icons" / (name + ".svg")
        png = resvg_py.svg_to_bytes(svg_path=str(source), width=64, height=64, skip_system_fonts=True)
        image = Image.open(BytesIO(png)).convert("RGBA")
        for r, g, b, a in image.getdata():
            system.extend((a, b, g, r))
    (ROOT / "Kernel" / "Assets" / "system-icons" / "icons.rgba").write_bytes(system)
    print(f"Generated {len(NAMES)} icons ({len(data)} bytes)")

if __name__ == "__main__":
    main()
