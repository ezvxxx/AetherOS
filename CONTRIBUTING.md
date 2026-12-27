# Contributing to AetherOS

Thanks for your interest in contributing! AetherOS is an experimental x86-64 operating system written in Zig. This document describes how to set up a development environment and submit changes.

## Code of Conduct

By participating in this project you agree to abide by the [Code of Conduct](CODE_OF_CONDUCT.md).

## Getting started

### Prerequisites

- [Zig 0.17.x](https://ziglang.org/download/) on your `PATH`
- For ISO images: `xorriso`
- For running in QEMU: `qemu-system-x86_64` with OVMF firmware
- On Windows: PowerShell 7+ for `Build.ps1`; on Linux/macOS: `make`

### Building

```powershell
# Windows
.\Build.ps1 -Iso
```

```bash
# Linux / macOS
make iso
```

Both produce `build/aetheros.iso`. To build only the kernel ELF, use `make kernel` (Linux) or run `Build.ps1` without `-Iso` (Windows).

### Running

See the [QEMU instructions in the README](README.md#run-in-qemu).

## Repository layout

```text
Kernel/        Kernel source (PascalCase subfolders: Arch, Apps, Drivers, Fs,
               Graphics, Memory, Network, Process, Shell, System, Ui, ...)
ThirdParty/    Vendored dependencies (z2d, vp8, tinyh264, minimp3, riff, ...)
Examples/      Example AetherLang programs and user-mode ELF examples
Sdk/           Public SDK headers for user-mode programs
Tools/         Host-side Python build/helper scripts
Docs/          Documentation
Website/       Static landing page source
Makefile       Linux/macOS build entry point
Build.ps1      Windows build entry point
```

## Development workflow

1. **Fork and clone** the repository.
2. **Create a branch** for your change: `git checkout -b my-change`.
3. **Build** to verify your change compiles (`make kernel` is the fastest check).
4. **Commit** focused, logically separated changes with clear messages.
5. **Open a pull request** against `main` describing what changed and how you verified it.

## Coding conventions

- Write new code in **Zig**, matching the style of nearby files.
- Repository folders use **PascalCase** (`Kernel/Graphics`, not `kernel/graphics`); keep it that way for any new folders.
- Kernel code is freestanding: no libc, no heap unless you know what you are doing. Respect the existing bounded-allocation patterns.
- Do not commit build outputs (`build/` is gitignored).

## Reporting bugs

Use the [bug report issue template](.github/ISSUE_TEMPLATE/bug_report.md). Include what you expected to happen, what actually happened, and the hardware/QEMU setup if relevant.

## License

By contributing, you agree that your contributions will be licensed under the [Apache License 2.0](LICENSE).
