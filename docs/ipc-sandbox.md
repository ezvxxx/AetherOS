# Process isolation and IPC

The ring-3 ELF loader uses separate address spaces and rejects writable executable segments. User pointers are checked against mapped regions. This is a foundation, not a complete hardened sandbox.

## System calls (int 0x80)

Place the syscall number in RAX and arguments in RDI, RSI, RDX.

* 6: send(pid, buffer, length). Messages contain 1–64 bytes. Returns the length, -1 for denied or invalid, or -2 when the queue is full.
* 7: receive(buffer, capacity, optional_sender_u32_pointer). Returns the message length, -1 for invalid access, or -2 when empty. A failed receive leaves the message queued.

Queues hold eight messages per process. Both endpoints must opt in to IPC and belong to the active scheduler batch. The synchronous ELF runner disables IPC by default. Kernel callers may use runElfWithIpc to opt in. Multi-process ELF batch launching and service discovery remain future work. The built-in two-process demo enables IPC.

Processes still lack a complete syscall capability policy, resource quotas, preemptive scheduling and a hardened sandbox lifecycle. Do not treat this as Chromium-ready isolation.
