"""Rebuild AetherOS's embedded .ath applications deterministically."""
from pathlib import Path
import ast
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
    header[55] = 2  # AetherLang SDK API version
    header[56] = int(redraw_on_event)
    return bytes(header) + code


def split_arguments(source):
    result, start, quoted, escaped, depth = [], 0, False, False, 0
    for index, char in enumerate(source):
        if quoted:
            if char == '"' and not escaped:
                quoted = False
            escaped = char == "\\" and not escaped
            if char != "\\":
                escaped = False
        elif char == '"':
            quoted = True
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        elif char == "," and depth == 0:
            result.append(source[start:index].strip())
            start = index + 1
    tail = source[start:].strip()
    if tail:
        result.append(tail)
    return result


def value(token):
    token = token.strip()
    if token.startswith('"'):
        return ast.literal_eval(token)
    return int(token, 0)


def compile_source(path):
    name, version, icon, permissions = "", "1.0.0", 0x315FBD, 0
    width, height, redraw_on_event = 640, 440, False
    instructions = []
    os_ops = {"info": 7, "network": 8, "clock": 9, "list": 10, "memory": 13, "devices": 14, "account": 15}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line.endswith(";"):
            line = line[:-1].rstrip()
        if not line or line.startswith("//") or line.startswith("const "):
            continue
        if line.startswith("app "):
            name = value(line[4:])
            continue
        if line.startswith("version "):
            version = value(line[8:])
            continue
        if line.startswith("icon "):
            icon = value(line[5:])
            continue
        if line.startswith("permissions "):
            permissions = value(line[12:])
            continue
        if line.startswith("window "):
            width, height = (int(part, 0) for part in line[7:].split())
            continue
        if line == "redraw on_event":
            redraw_on_event = True
            continue
        if line.startswith("redraw "):
            continue
        open_paren = line.find("(")
        if open_paren < 0 or not line.endswith(")"):
            raise ValueError(f"unsupported AetherLang statement in {path.name}: {line}")
        call = line[:open_paren].split(".")[-1]
        args = [value(item) for item in split_arguments(line[open_paren + 1:-1])]
        if call == "clear" and len(args) == 1:
            instructions.append(clear(args[0]))
        elif call == "panel" and len(args) == 5:
            instructions.append(bytes([2]) + b"".join(u16(v) for v in args[:4]) + u32(args[4]))
        elif call == "roundedPanel" and len(args) == 6:
            instructions.append(panel(*args[:5], args[5]))
        elif call == "label" and len(args) == 4:
            instructions.append(text(*args))
        elif call == "button" and len(args) == 7:
            instructions.append(button(*args[:6], args[6]))
        elif call == "themeOnClick" and len(args) == 2:
            instructions.append(bytes([22, args[0], int(args[1] == "dark")]))
            permissions |= 1 << 5
        elif call in os_ops and len(args) == 3:
            instructions.append(os_call(os_ops[call], *args))
        else:
            raise ValueError(f"unsupported built-in SDK call in {path.name}: {line}")
    return app(name, version, icon, permissions, width, height, instructions, redraw_on_event)


INK = 0x20242B
MUTED = 0x596273
CARD = 0xFFFFFF
ACCENT = 0x315FBD
BACKGROUND = 0xF4F6FB

SOURCE = Path(__file__).resolve().parents[1] / "apps" / "builtin_src"
sources = sorted(SOURCE.glob("*.aeth"))
for source in sources:
    (OUT / f"{source.stem}.ath").write_bytes(compile_source(source))
print(f"Compiled {len(sources)} AetherLang built-ins from {SOURCE} into {OUT}")
