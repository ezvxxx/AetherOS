# AetherLang SDK

AetherLang source files use `.aeth`. **AetherLang Studio** compiles them into portable `.ath` packages. The kernel validates each package before starting it, assigns a PID, enforces declared permissions, and renders it in a managed window. The runtime is bounded: a package is limited to 4 KiB of bytecode, 16 clickable widgets, 8 text fields, 4 background timers, and 8 concurrent app tasks.

The current compiler emits SDK API **2** packages. The runtime continues to load API 1 packages. Built-in System Info, Users, Network Status, About, and Settings are authored as `.aeth` in `apps/builtin_src/`, then compiled to `.ath` and embedded in the kernel. Regenerate their images with `python tools/build_builtin_apps.py`.

## Minimal app

```zig
app "Hello AetherOS"
version "1.0.0"
icon 0x315fbd
window 480 320

const ui = @import("ui");
const os = @import("os");
const gfx = @import("graphics");

const background: u32 = 0xf4f6fb;
const ink: u32 = 0x20242b;

gfx.clear(background);
ui.roundedPanel(16, 16, 448, 100, 12, 0xffffff);
ui.label(32, 34, ink, "Hello from a compiled .ath app");
os.clock(32, 66, ink);
```

Open **AetherLang Studio**, edit a `.aeth` source file, and select **Build**. The output is an `.ath` executable package. You can save it to disk and launch it from Files.

## Package declarations

| Declaration | Meaning |
|---|---|
| `app "Name"` | Package/window name, up to 32 bytes |
| `version "1.2.3"` | Three numeric version components |
| `icon 0x315fbd` | App icon color in `0xRRGGBB` |
| `permissions 0x7f` | Explicit permissions; used API permissions are also inferred |
| `window 640 440` | Requested content size; each dimension must be at least 240×160 |
| `background true` / `background false` | Request or revoke background timer execution |
| `redraw on_event` / `redraw always` | Package redraw hint |

`const` values support integer literals and quoted strings, optionally with a type annotation. Imports support the built-in modules below and `.alib` constant libraries in the current directory. The syntax resembles Zig, but this is a small line-oriented app language: arbitrary Zig expressions, general-purpose functions, conditionals, loops, heap access, and pointers are not implemented.

## Built-in modules

Coordinates are relative to the app content area. Colors are `0xRRGGBB`. Drawing is clipped to the window.

### `ui`

| Call | Effect |
|---|---|
| `panel(x, y, w, h, color)` | Filled rectangle |
| `roundedPanel(x, y, w, h, radius, color)` | Rounded filled panel |
| `label(x, y, color, text)` | Draw text |
| `border(x, y, w, h, color)` | Rectangle outline |
| `divider(x1, y1, x2, y2, color)` | Line |
| `circle(cx, cy, radius, color)` | Filled circle |
| `button(id, x, y, w, h, color, label)` | Interactive button; IDs are 0–255 |
| `textField(id, x, y, w, h, placeholder)` | Focusable, bounded ASCII text field |
| `notifyOnClick(id, text)` | Show a notification when a matching button is clicked |
| `launchOnClick(id, appName)` | Launch a built-in app by its visible name |
| `copyOnClick(id, text)` | Copy text to the system clipboard |
| `themeOnClick(id, "light" or "dark")` | Change the desktop theme |
| `every(milliseconds, message)` | Repeating notification timer; 1 second to 24 hours |

For an action to fire, its action ID must match an interactive button ID. A text field captures typed ASCII, Backspace, and Escape. Click actions run in the kernel event loop; they do not start threads.

### `os`

| Call | Effect |
|---|---|
| `info(x, y, color)` | OS, memory total, display, firmware, and storage details |
| `memory(x, y, color)` | Memory total and usage |
| `devices(x, y, color)` | CPU, firmware, USB controller and port information |
| `network(x, y, color)` | Ethernet/DHCP state or IPv4 address |
| `clock(x, y, color)` | Current time and date |
| `account(x, y, color)` | Active account and home path |
| `notifyOnClick`, `copyOnClick`, `launchOnClick`, `themeOnClick`, `every` | Same behavior as their `ui` aliases |

`std.info`, `std.network`, `std.clock`, `std.fileList`, and `std.readText` are retained as compatibility aliases.

### `fs`

Filesystem calls use the app task's own working-directory handle. A new task starts in the directory active when it was launched. Each task keeps an independent directory stack, up to 15 nested levels.

| Call | Effect |
|---|---|
| `list(x, y, color)` | Render entries in the task's current directory |
| `readText(x, y, color, filename)` | Render a text file in the task's current directory |
| `writeOnClick(id, filename, text)` | Create/replace a file after a button click |
| `writeInputOnClick(buttonId, fieldId, filename)` | Save a text field after a button click |
| `writeFieldsOnClick(buttonId, filenameFieldId, contentFieldId)` | Save one text field's content under the filename entered in another field |
| `deleteOnClick(id, filename)` | Delete a file or directory entry after a click |
| `makeDirectoryOnClick(id, name)` / `mkdirOnClick(id, name)` | Create a directory after a click |
| `renameOnClick(id, oldName, newName)` | Rename an entry after a click |
| `changeDirectoryOnClick(id, name)` / `cdOnClick(id, name)` | Enter a child directory; use `".."` to go to its parent |

File writes, deletes, directory creation, and rename require the filesystem write permission. Directory listing, reading, and navigation require filesystem read permission. Filenames are single path components (no slash or backslash); operations are confined to the task's current directory. The active mounted filesystem provides the actual storage implementation.

## Permission bits

The compiler infers required bits from calls and adds them to the package. The runtime validates permissions before accepting a package and checks them again before privileged actions.

| Bit | Constant | Capability |
|---:|---|---|
| `0x01` | `permission_fs_read` | List/read/navigate files |
| `0x02` | `permission_fs_write` | Create, overwrite, rename, or delete entries |
| `0x04` | `permission_notify` | Notifications |
| `0x08` | `permission_clipboard` | Clipboard write |
| `0x10` | `permission_app_launch` | Launch built-in apps |
| `0x20` | `permission_theme` | Change desktop theme |
| `0x40` | `permission_background` | Keep bounded timers active while minimized |

## Interactive filesystem example

See [`examples/aetherlang/file_workspace.aeth`](../examples/aetherlang/file_workspace.aeth). It demonstrates listing, text input, saving a file, creating a folder, changing into it, and returning to the parent. Add these permission bits to package metadata if you want to declare them explicitly; the compiler also infers them from the calls.

## Current platform boundary

The SDK exposes safe drawing, basic inputs, notifications, clipboard/theme actions, timers, system information, and filesystem operations. Browser rendering/networking, image and media decoding, archive compression, text-editor behavior, and device drivers still have substantial kernel-side implementations in Zig. This release does **not** claim those native applications have been ported to AetherLang. Porting them requires SDK services for long-running I/O, richer event/state handling, and the corresponding native backends; the `.ath` sandbox intentionally does not expose arbitrary hardware or memory access.
