<p align="center">
  <img src="Kernel/Assets/aetheros-logo.png" alt="AetherOS" width="180">
</p>

<p align="center">
  <a href="https://github.com/ezvxxx/AetherOS"><img alt="GitHub stars" src="https://img.shields.io/github/stars/ezvxxx/AetherOS?style=flat&color=7c5cff"></a>
  <a href="https://github.com/ezvxxx/AetherOS/forks"><img alt="GitHub forks" src="https://img.shields.io/github/forks/ezvxxx/AetherOS?style=flat&color=7c5cff"></a>
  <a href="https://github.com/ezvxxx/AetherOS/issues"><img alt="GitHub issues" src="https://img.shields.io/github/issues/ezvxxx/AetherOS?style=flat&color=7c5cff"></a>
  <a href="LICENSE"><img alt="License: Apache 2.0" src="https://img.shields.io/badge/license-Apache--2.0-7c5cff"></a>
  <img alt="Written in Zig" src="https://img.shields.io/badge/language-Zig-F7A41D?logo=zig&logoColor=white">
  <img alt="x86-64" src="https://img.shields.io/badge/architecture-x86__64-555">
</p>

<p align="center"><strong>A small 64-bit operating system written in Zig.</strong><br>UEFI boot · graphical desktop · native apps</p>

---

## Quick links

[Build](#build-on-windows) · [Run in QEMU](#run-in-qemu) · [Features](#features) · [AetherLang example](#write-a-small-app)

## What is AetherOS?

AetherOS is an experimental x86-64 operating system with its own UEFI loader, a graphical desktop, and a collection of built-in apps. It is an active project and is best explored in QEMU.

## Features

- UEFI boot and a 64-bit Zig kernel
- Desktop with Files, Terminal, Text Editor, Settings, and other apps
- ext2/ext3, exFAT, FAT12/FAT16/FAT32 file and directory operations (long names, read/write, rename, delete); ext3 supports MBR/GPT partitions, internal or UUID-matched external journals, replay, and legacy JBD checksums; experimental native APFS support
- xHCI USB mass-storage hot-plug
- USB controller and storage details, plus a flush-before-eject action
- Drag files from Explorer into Text Editor, Image Viewer, Media Player, or Zip Tool
- Visual lock screen (password authentication is not implemented)
- Ethernet networking and an HTML/CSS browser
- AetherLang Studio with autocomplete, source diagnostics, API examples, preview, and Build & Run for `.ath` apps
- AetherLang SDK API 3 adds per-task mutable state, mouse/keyboard/timer event handlers, bounded conditionals and repeat blocks, plus per-app filesystem navigation and file operations
- Built-in Settings, System Info, Users, Network Status, and About apps are authored in `.aeth`, compiled to `.ath`, and embedded in the OS
- Basic `.sh` scripts with comments and sequential built-in commands

## Repository structure

```text
Kernel/        Kernel source (Arch, Apps, Boot, Drivers, Fs, Graphics, Memory,
               Network, Process, Shell, System, Ui, embedded Assets, ...)
ThirdParty/    Vendored dependencies (z2d, vp8, tinyh264, minimp3, riff, ...)
Examples/      Example AetherLang programs and user-mode ELF examples
Sdk/           Public SDK headers for user-mode programs
Tools/         Host-side Python build/helper scripts
Docs/          Documentation
Website/       Static landing page source (aether-os.lol)
Makefile       Linux/macOS build entry point
Build.ps1      Windows build entry point
```

## Build on Windows

Install Zig 0.17.x and `xorriso`, then run:

```powershell
.\Build.ps1 -Iso
```

The ISO is written to `build\aetheros.iso`.

## Run in QEMU

This uses OVMF UEFI firmware and the data images created by the build script:

```powershell
qemu-system-x86_64.exe -machine pc -cpu max -smp 4 -m 1024M `
  -drive if=pflash,format=raw,unit=0,readonly=on,file=build/uefi-code.fd `
  -drive if=pflash,format=raw,unit=1,file=build/uefi-vars.fd `
  -vga none -device VGA,edid=on,xres=1920,yres=1080 `
  -device qemu-xhci,id=xhci `
  -drive if=none,id=usbdata,file=build/aetheros-usb-data.img,format=raw `
  -device usb-storage,bus=xhci.0,drive=usbdata `
  -drive file=build/aether-disk-ext2.img,format=raw,if=ide,index=0 `
  -drive file=build/aether-disk.img,format=raw,if=ide,index=1 `
  -cdrom build/aetheros.iso -boot order=d
```

The QEMU command requests a 1920×1080 EDID mode from the standard VGA device. Secondary CPUs
perform parallel framebuffer copies and sleep between jobs. The desktop still
rasterizes on the CPU; 3D/virgl acceleration and multicore user-process scheduling
are not implemented. Use `-smp 1` for a single CPU, or replace the two graphics
device can be replaced with `-device virtio-vga,xres=1920,yres=1080` to use VirtIO GPU output; its firmware GOP may expose fewer display modes.

## Write a small app

Open **AetherLang Studio** and try this tiny example:

```aetherlang
app "Hello"

const std = @import("std");
const blue: u32 = 0x3456a4;

std.graphics.clear(0xf4f6fb);
std.ui.panel(20, 20, 260, 120, 0xffffff);
std.ui.label(36, 40, blue, "Hello from AetherOS!");
std.os.info(36, 72, blue);
```

Build it in Studio to create an `.ath` app.

See [the AetherLang SDK reference](Docs/aetherlang-api.md) for UI, OS, graphics, filesystem, package, and event APIs. Embedded app binaries are in `Kernel/Apps/builtin/`; rebuild them with `python Tools/build_builtin_apps.py`. Example AetherLang programs are in `Examples/aetherlang/`.

## Run a shell script

Create a `.sh` file in the current directory with one AetherOS command per line:

```sh
#!/bin/sh
# A tiny AetherOS script
echo Hello from a script
pwd
ls
```

Run it from Terminal with `sh hello.sh` (or `./hello.sh`). Scripts support blank lines, full-line comments, and up to 128 sequential commands. This is a small AetherOS command runner, not a complete POSIX shell: variables, pipes, redirection, and control-flow syntax are not supported.

## Run a user-mode ELF

Build the small freestanding example:

```powershell
.\Examples\build-user.ps1
```

Copy `build\hello.elf` to a FAT32 USB drive, connect it, then in AetherOS Terminal run:

```text
mount usb
run hello.elf
```

The first ELF loader accepts static x86-64 `ET_EXEC` files up to 1 MiB, with loadable segments linked at `0x8000000000`. Programs run in ring 3 with separate address spaces and W^X page permissions; writable executable segments are rejected. The initial `int 0x80` ABI provides `write`, `yield`, `exit`, `get_pid`, and `uptime_ticks`. Dynamic linking, libc, arguments, GUI calls, and preemptive multitasking are not implemented yet; programs must exit or yield cooperatively. `.ath` apps use a separate bounded bytecode sandbox with per-task state, not individual page tables.

## Project status

AetherOS is experimental and hardware support is still limited. USB hot-plug currently covers xHCI mass-storage devices; other USB device classes are not yet supported.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and the pull request workflow, and the [Code of Conduct](CODE_OF_CONDUCT.md) for community guidelines.
