"""Rebuild AetherOS's embedded .ath applications deterministically."""
from pathlib import Path
import ast
import re
import struct

OUT = Path(__file__).resolve().parents[1] / "Kernel" / "Apps" / "builtin"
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


def divider(x1, y1, x2, y2, color):
    return bytes([4]) + b"".join(u16(v) for v in (x1, y1, x2, y2)) + u32(color)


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
    header[55] = 3  # AetherLang SDK API version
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
    if re.fullmatch(r"[A-Za-z_]\w*", token):
        return token
    return int(token, 0)


def compile_source(path):
    name, version, icon, permissions = "", "1.0.0", 0x315FBD, 0
    width, height, redraw_on_event = 640, 440, False
    instructions = []
    variables = {}
    constants = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip().removesuffix(";").strip()
        const_match = re.fullmatch(r"const\s+([A-Za-z_]\w*)\s*:\s*u(?:8|16|32)\s*=\s*(0[xX][0-9a-fA-F]+|\d+)", line)
        if const_match:
            constants[const_match.group(1)] = int(const_match.group(2), 0)
        match = re.fullmatch(r"var\s+([A-Za-z_]\w*)\s*:\s*u(?:8|16|32)\s*=\s*(0[xX][0-9a-fA-F]+|\d+)", line)
        if match:
            if match.group(1) in variables or len(variables) == 16:
                raise ValueError(f"invalid app state declaration in {path.name}: {line}")
            variables[match.group(1)] = (len(variables), int(match.group(2), 0))
    # Mutable state is initialized before the first draw/event pass.
    for slot, initial in variables.values():
        instructions.append(bytes([33, slot]) + u32(initial))
    branches = []
    os_ops = {"info": 7, "network": 8, "clock": 9, "list": 10, "memory": 13, "devices": 14, "account": 15}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip().removesuffix(";").strip()
        if not line or line.startswith("//") or line.startswith(("const ", "var ", "import ")):
            continue
        if line == "}":
            if not branches:
                raise ValueError(f"unmatched conditional close in {path.name}")
            branch_index = branches.pop()
            branch = bytearray(instructions[branch_index])
            branch[7] = len(instructions) - branch_index - 1
            if branch[7] > 255:
                raise ValueError(f"conditional body too large in {path.name}")
            instructions[branch_index] = bytes(branch)
            continue
        if line.startswith("if ") and line.endswith("{"):
            match = re.fullmatch(r"if\s+([A-Za-z_]\w*)\s*(==|!=)\s*(0[xX][0-9a-fA-F]+|\d+)\s*\{", line)
            if not match or match.group(1) not in variables:
                raise ValueError(f"invalid state condition in {path.name}: {line}")
            slot = variables[match.group(1)][0]
            expected = int(match.group(3), 0)
            instructions.append(bytes([34, slot, int(match.group(2) == "!=")]) + u32(expected) + b"\0")
            branches.append(len(instructions) - 1)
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
        args = [constants.get(item, item) if isinstance(item, str) else item for item in args]
        if call == "clear" and len(args) == 1:
            instructions.append(clear(args[0]))
        elif call == "panel" and len(args) == 5:
            instructions.append(bytes([2]) + b"".join(u16(v) for v in args[:4]) + u32(args[4]))
        elif call == "roundedPanel" and len(args) == 6:
            instructions.append(panel(*args[:5], args[5]))
        elif call == "divider" and len(args) == 5:
            instructions.append(divider(*args))
        elif call == "label" and len(args) == 4:
            instructions.append(text(*args))
        elif call == "button" and len(args) == 7:
            instructions.append(button(*args[:6], args[6]))
        elif call == "themeOnClick" and len(args) == 2:
            instructions.append(bytes([22, args[0], int(args[1] == "dark")]))
            permissions |= 1 << 5
        elif call == "launchOnClick" and len(args) == 2:
            raw = args[1].encode("ascii")
            if not raw or len(raw) > 120:
                raise ValueError(f"invalid launch target in {path.name}")
            instructions.append(bytes([18, args[0], len(raw)]) + raw)
            permissions |= 1 << 2
        elif call == "wallpaperModeOnClick" and len(args) == 2:
            if args[1] not in ("fill", "stretch"):
                raise ValueError(f"invalid wallpaper mode in {path.name}")
            instructions.append(bytes([37, args[0], int(args[1] == "stretch")]))
            permissions |= 1 << 5
        elif call == "desktopIconSizeOnClick" and len(args) == 2:
            if args[1] not in (32, 44, 56):
                raise ValueError(f"invalid desktop icon size in {path.name}")
            instructions.append(bytes([38, args[0], args[1]]))
            permissions |= 1 << 5
        elif call in ("dockSizeOnClick", "desktopSpacingOnClick", "clockFormatOnClick", "cursorSizeOnClick") and len(args) == 2:
            op, valid = {
                "dockSizeOnClick": (39, (80, 100, 120)),
                "desktopSpacingOnClick": (40, (0, 1, 2)),
                "clockFormatOnClick": (41, (0, 1)),
                "cursorSizeOnClick": (42, (29, 34, 39)),
            }[call]
            if args[1] not in valid:
                raise ValueError(f"invalid {call} value in {path.name}")
            instructions.append(bytes([op, args[0], args[1]]))
            permissions |= 1 << 5
        elif call == "setOnClick" and len(args) == 3:
            if args[1] not in variables:
                raise ValueError(f"unknown state variable in {path.name}: {args[1]}")
            instructions.append(bytes([31, args[0], variables[args[1]][0]]) + u32(args[2]))
        elif call == "number" and len(args) == 4:
            if args[3] not in variables:
                raise ValueError(f"unknown state variable in {path.name}: {args[3]}")
            instructions.append(bytes([30]) + u16(args[0]) + u16(args[1]) + u32(args[2]) + bytes([variables[args[3]][0]]))
        elif call in os_ops and len(args) == 3:
            instructions.append(os_call(os_ops[call], *args))
        else:
            raise ValueError(f"unsupported built-in SDK call in {path.name}: {line}")
    if branches:
        raise ValueError(f"unclosed conditional in {path.name}")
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
