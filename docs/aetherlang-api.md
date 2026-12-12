# AetherLang SDK

AetherLang source (`.aeth`) compiles to AetherOS bytecode (`.ath`). AetherOS validates that bytecode and renders it in a managed app window. Built-in apps are stored as precompiled `.ath` binaries in `apps/builtin/` and embedded into the kernel; the system does not need their `.aeth` source at runtime. Run `python tools/build_builtin_apps.py` to reproducibly regenerate the built-in binaries.

## Imports and constants

```zig
app "System Monitor"
version "1.0.0"
icon 0x315fbd
permissions 0x0
window 640 440
redraw always

const ui = @import("ui");
const os = @import("os");
const gfx = @import("graphics");

const background: u32 = 0xf4f6fb;
const ink: u32 = 0x20242b;
```

Imported modules currently include `std`, `ui`, `os`, `fs`, and `graphics`. User libraries can be imported from `.alib` files in the current folder and can export constants.

## Current calls

| Module | Calls | Purpose |
|---|---|---|
| `ui` | `panel(x, y, w, h, color)` | Filled rectangle |
| `ui` | `roundedPanel(x, y, w, h, radius, color)` | Rounded filled panel |
| `ui` | `label(x, y, color, text)` | Draw text |
| `ui` | `border(x, y, w, h, color)` | Rectangle outline |
| `ui` | `divider(x1, y1, x2, y2, color)` | Draw a line |
| `ui` | `circle(cx, cy, radius, color)` | Draw a circle |
| `ui` | `button(id, x, y, w, h, color, label)` | Clickable button |
| `ui` | `textField(id, x, y, w, h, placeholder)` | Focusable ASCII text input |
| `os` | `notifyOnClick(id, text)` | Show a notification after a click |
| `os` | `copyOnClick(id, text)` | Copy text to the shared clipboard |
| `os` | `launchOnClick(id, appName)` | Launch a built-in app by visible name |
| `os` | `themeOnClick(id, "light" or "dark")` | Set the desktop theme |
| `os` | `every(milliseconds, message)` | Show a repeating background notification (1 second to 24 hours) |
| `os` | `info(x, y, color)` | OS, memory total, display, firmware, and storage state |
| `os` | `memory(x, y, color)` | Total and used memory |
| `os` | `devices(x, y, color)` | CPU, firmware, and detected USB controllers/ports |
| `os` | `network(x, y, color)` | Ethernet/DHCP status or IPv4 address |
| `os` | `clock(x, y, color)` | Current time and date |
| `os` | `account(x, y, color)` | Active account and home path |
| `fs` | `list(x, y, color)` | List the current directory |
| `fs` | `readText(x, y, color, filename)` | Render a text file from the current directory |
| `fs` | `writeOnClick(id, filename, text)` | Create or replace a file after a click |
| `fs` | `writeInputOnClick(buttonId, fieldId, filename)` | Save text input to a file |
| `fs` | `deleteOnClick(id, filename)` | Delete a file after a click |
| `graphics` | `clear(color)`, `rect(...)`, `outline(...)`, `line(...)`, `circle(...)`, `text(...)` | Drawing primitives |

`app`, `version`, `icon`, `permissions`, `background`, `window`, and `redraw` set package metadata. Permission bits are file read `0x1`, file write `0x2`, notifications `0x4`, clipboard `0x8`, app launch `0x10`, theme change `0x20`, and background timers `0x40`. Required permissions are inferred from used APIs and checked by the runtime. `background true` requests timer permission; timer apps can run while minimized or behind other windows. The Task Manager can pause, resume, or end a running app. Closing its window ends the task.

Each app may register up to four repeating notifications. The runtime checks timers from the normal kernel event loop; it does not create a separate thread or allow arbitrary background code. Intervals are bounded to 1 second through 24 hours.

Coordinates are relative to the app content area. Colors use `0xRRGGBB`. Drawing is clipped to the app window. Apps currently support buttons, ASCII text fields, and single-action click handlers; general conditionals and loops are not implemented.

Format version 1 remains readable. New builds use `.ath` format version 2, which stores app name, semantic version, icon color, permissions, requested window size, and SDK API version. The current SDK API version is 1.

## Example

```zig
app "Hello"

const ui = @import("ui");
const os = @import("os");
const gfx = @import("graphics");

gfx.clear(0xf4f6fb);
ui.roundedPanel(16, 16, 300, 96, 8, 0xffffff);
ui.label(30, 32, 0x20242b, "Hello from AetherOS");
os.memory(30, 58, 0x596273);
```

Interactive example sources are in `examples/aetherlang/`.
