"""Rebuild AetherOS's embedded .ath applications deterministically."""
from pathlib import Path
import struct

OUT = Path(__file__).resolve().parents[1] / "apps" / "builtin"
OUT.mkdir(parents=True, exist_ok=True)


def u16(value):
    return struct.pack("<H", value)


def u32(value):
    return struct.pack("<I", value)


def clear(color):
    return bytes([1]) + u32(color)


def text(x, y, color, value):
    raw = value.encode("ascii")
    if len(raw) > 120:
        raise ValueError(".ath labels are limited to 120 bytes")
    return bytes([3]) + u16(x) + u16(y) + u32(color) + bytes([len(raw)]) + raw


def panel(x, y, width, height, radius, color):
    return bytes([12]) + b"".join(u16(v) for v in (x, y, width, height, radius)) + u32(color)


def os_call(op, x, y, color):
    return bytes([op]) + u16(x) + u16(y) + u32(color)


def button(widget_id, x, y, width, height, color, label):
    raw = label.encode("ascii")
    return bytes([16, widget_id]) + b"".join(u16(v) for v in (x, y, width, height)) + u32(color) + bytes([len(raw)]) + raw


def theme_action(widget_id, dark):
    return bytes([22, widget_id, int(dark)])


def app(name, version, icon, permissions, width, height, instructions, redraw_on_event=False):
    name_bytes = name.encode("ascii")
    if not 1 <= len(name_bytes) <= 32 or len(instructions) > 255:
        raise ValueError("invalid built-in app metadata")
    code = b"".join(instructions)
    header = bytearray(57)
    header[0:4] = b"ATH\x02"
    header[4:6] = u16(len(code))
    header[6] = len(instructions)
    header[7] = len(name_bytes)
    header[8:8 + len(name_bytes)] = name_bytes
    header[40:43] = bytes(int(part) for part in version.split("."))
    header[43:47] = u32(icon)
    header[47:51] = u32(permissions)
    header[51:53] = u16(width)
    header[53:55] = u16(height)
    header[55] = 1  # AetherLang SDK API version
    header[56] = int(redraw_on_event)
    return bytes(header) + code


INK = 0x20242B
MUTED = 0x596273
CARD = 0xFFFFFF
ACCENT = 0x315FBD
BACKGROUND = 0xF4F6FB

APPS = {
    "system_info.ath": app("System Info", "1.0.0", 0x32919E, 0, 640, 470, [
        clear(BACKGROUND), panel(14, 12, 568, 46, 8, ACCENT), text(30, 30, CARD, "System Information"),
        panel(14, 68, 568, 102, 8, CARD), os_call(7, 28, 82, INK),
        panel(14, 178, 275, 82, 8, CARD), os_call(13, 28, 192, INK),
        panel(299, 178, 283, 82, 8, CARD), os_call(15, 313, 192, INK),
        panel(14, 268, 568, 92, 8, CARD), os_call(14, 28, 282, MUTED),
        panel(14, 366, 568, 70, 8, CARD), text(28, 378, MUTED, "Network connection"), os_call(8, 28, 400, ACCENT),
    ]),
    "users.ath": app("Users", "1.0.0", 0x419D7B, 0, 640, 440, [
        clear(BACKGROUND), panel(14, 12, 568, 46, 8, ACCENT), text(30, 30, CARD, "Users and account"),
        panel(14, 68, 568, 132, 8, CARD), text(30, 84, MUTED, "Current local account"), os_call(15, 30, 112, INK),
        panel(14, 210, 568, 78, 8, CARD), text(30, 226, MUTED, "Account management"),
        text(30, 250, INK, "Create: useradd NAME    Switch: su NAME"),
        text(30, 278, MUTED, "Account files are stored on the data disk."),
    ]),
    "network_status.ath": app("Network Status", "1.0.0", 0x358F9E, 0, 640, 440, [
        clear(BACKGROUND), panel(14, 12, 568, 46, 8, ACCENT), text(30, 30, CARD, "Network Status"),
        panel(14, 68, 568, 96, 8, CARD), text(30, 84, MUTED, "Ethernet connection"), os_call(8, 30, 112, INK),
        panel(14, 174, 568, 100, 8, CARD), text(30, 190, MUTED, "Detected hardware"), os_call(14, 30, 218, INK),
        panel(14, 284, 568, 72, 8, CARD), text(30, 300, MUTED, "System clock"), os_call(9, 30, 324, INK),
    ], redraw_on_event=True),
    "about.ath": app("About AetherOS", "1.0.0", 0x5C6BB0, 0, 640, 440, [
        clear(BACKGROUND), panel(14, 12, 568, 46, 8, ACCENT), text(30, 30, CARD, "About AetherOS"),
        panel(14, 68, 568, 210, 8, CARD), text(30, 88, INK, "AetherOS"),
        text(30, 118, MUTED, "A 64-bit operating system written in Zig."),
        text(30, 150, MUTED, "Native apps use the AetherLang .ath format."),
        text(30, 182, MUTED, "UEFI boot, graphical desktop, and local storage."),
        text(30, 214, MUTED, "Experimental software for learning and development."),
        panel(14, 288, 568, 100, 8, CARD), os_call(7, 30, 300, ACCENT),
    ]),
    "settings.ath": app("Settings", "1.0.0", 0x69707C, 1 << 5, 640, 440, [
        clear(BACKGROUND), panel(14, 12, 568, 46, 8, ACCENT), text(30, 30, CARD, "Personalization"),
        panel(14, 68, 568, 112, 8, CARD), text(30, 84, MUTED, "Choose the desktop theme"),
        button(1, 30, 112, 220, 48, 0xE2E2E2, "Light theme"),
        button(2, 270, 112, 220, 48, 0x38383A, "Dark theme"),
        theme_action(1, False), theme_action(2, True),
        panel(14, 194, 568, 94, 8, CARD), text(30, 214, INK, "Wallpapers are preserved when themes change."),
        text(30, 246, MUTED, "More settings will arrive in later SDK versions."),
    ]),
}

for filename, binary in APPS.items():
    (OUT / filename).write_bytes(binary)
print(f"Rebuilt {len(APPS)} embedded AetherLang apps in {OUT}")
