# Process isolation and IPC

The ring-3 ELF loader uses separate address spaces and rejects writable executable segments. User pointers are checked against mapped regions. This is a foundation, not a complete hardened sandbox.

## System calls (int 0x80)

Place the syscall number in RAX and arguments in RDI, RSI, RDX.

* 6: send(pid, buffer, length). Messages contain 1–64 bytes. Returns the length, -1 for denied or invalid, or -2 when the queue is full.
* 7: receive(buffer, capacity, optional_sender_u32_pointer). Returns the message length, -1 for invalid access, or -2 when empty. A failed receive leaves the message queued.

Queues hold eight messages per process. Both endpoints need the IPC capability and must belong to the active batch.

## Launch and capabilities

Kernel callers can use runElfBatch with up to four static ELF64 images. Each Launch specifies a capability mask and Limits. runElf uses the default mask without IPC. runElfWithIpc can enable IPC for a single process.

Capabilities cover output, cooperative yield, identity, clock and IPC. Unknown syscalls and calls without the required capability return -1. Exit is always permitted.

Limits bound ELF mapped pages including the stack, syscall count, and per-process output bytes. Invalid launch policies are rejected. A process that exhausts its syscall budget is stopped. Output also shares the global 512-byte capture buffer.

The boot CPU PIT preempts ring-3 processes on each approximately 10 ms tick. The wall_ticks limit measures elapsed ticks from batch launch and includes time spent waiting. Expiration stops a process on the next timer interrupt or syscall. Kernel-mode work is not preempted. FXSAVE/FXRSTOR preserves x87 and SSE state across timer and syscall switches. AVX/XSAVE context management is not implemented.

Separate address spaces and W^X mappings provide basic isolation. This is not a hardened Chromium sandbox. SMP process scheduling, dynamic linking, service discovery, comprehensive hardware isolation and security auditing remain outstanding.
