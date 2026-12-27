# AetherOS POSIX subset

Static x86-64 ELF programs can invoke the POSIX subset with `int 0x81`.
Put the Linux x86-64 syscall number in RAX and arguments in RDI, RSI and RDX.
Results are in RAX. Errors are negative errno values. The existing native
`int 0x80` ABI remains available.

| Number | Operation |
| --- | --- |
| 0, 1 | read, write |
| 2, 3 | open, close |
| 8 | lseek |
| 82, 83, 84, 87 | rename, mkdir, rmdir, unlink |
| 24 | sched_yield |
| 39, 110, 186 | getpid, getppid, gettid |
| 60, 231 | exit, exit_group |
| 228 | clock_gettime (CLOCK_MONOTONIC) |

Descriptors 1 and 2 write to the terminal capture. Descriptor 0 currently
returns EOF. Files are resolved from the mounted volume root. The supported
open flags are O_RDONLY, O_WRONLY, O_RDWR, O_CREAT, O_EXCL, O_TRUNC and
O_APPEND. Filesystem read and write require separate launch capabilities.
Write is denied by default. Regular files are limited to 64 KiB and 13 open
file descriptors per process. Files are read and rewritten through the
existing whole-file filesystem interfaces. The directory lookup currently
examines up to 64 entries per directory.

The C header is in `sdk/posix/aether_posix.h`. Its wrappers return raw
results. There is no libc, errno variable, dynamic linker, Linux binary
compatibility, fork, threads, signals, mmap or network socket ABI yet.
The monotonic clock has approximately 10 ms resolution. File permissions
and ownership are not yet implemented by this interface.
Rename supports moves within the same directory only. Directory creation
modes are ignored. A kernel launcher must explicitly grant
`Capability.fs_write` for write operations.

Build the smoke test with

```powershell
zig build-exe examples/posix-test.S -target x86_64-freestanding-none -O ReleaseSmall -fstrip -fentry=_start ("-T" + (Resolve-Path examples/user.ld).Path) "-femit-bin=build/posix-test.elf"
```

Copy the ELF onto a mounted AetherOS disk and run `run posix-test.elf`.
It checks identity, monotonic time, output and ENOSYS handling.
The separate `examples/posix-file-test.S` exercises create, write, seek,
read, close and unlink. It requires a launcher granting write access and
creates then removes `/AETHERPT.TMP` on the mounted volume.
