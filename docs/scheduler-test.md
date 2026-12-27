# Scheduler and memory protection test

Open Terminal and run `schedtest`. The test loads two static ELF64 images
through the normal ELF loader. One loops without making syscalls. The other
writes a message and exits. The test expects the spinner to be interrupted,
the witness to complete, and the spinner to be stopped at its wall deadline.
The timer is configured at approximately 100 Hz. A successful run reports
`PASS: busy loop preempted, witness ran, deadline enforced`.

The scheduler currently runs on the boot CPU. Deadlines are checked on timer
interrupts and syscall entry, so enforcement has tick granularity. Kernel
code is not preempted by this scheduler. The test does not establish
multicore scheduling or protection against a compromised kernel.

User mappings reject writable executable pages. Non-executable mappings
require NX support. Static ELF loading rejects writable executable segments
and dynamic linking. Floating-point and SSE state is saved across process
switches. The current FXSAVE implementation does not preserve AVX state.
