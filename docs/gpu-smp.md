# VirtIO GPU and SMP

The current implementation adds native VirtIO PCI GPU 2D scanout and secondary
CPU workers for full-frame copies. It does not implement virgl/3D, GPU shader
rasterization, or parallel scheduling of user processes. The existing process
scheduler and UI rasterizer continue to run on the boot CPU.

## Graphics

For the most reliable UEFI 1920×1080 mode, use `-vga none -device VGA,edid=on,xres=1920,yres=1080`. The VirtIO GPU's firmware GOP may expose fewer modes; use `-vga none -device virtio-vga,xres=1920,yres=1080` when VirtIO scanout is preferred. The driver
negotiates VIRTIO_F_VERSION_1, configures a split control virtqueue, creates a
2D resource, attaches guest backing memory, selects an enabled scanout, and
submits fenced transfer/flush commands. Partial desktop and cursor updates send
bounded rectangles. Resolution comes from the firmware framebuffer. Resources
currently support up to 32 MiB of backing memory with RGB/BGR 32-bit pixels.
System Info reports `VirtIO GPU 2D` only after successful activation.

Reference: [VIRTIO 1.2, GPU device and PCI transport](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html).

Without a VirtIO device, the firmware GOP/VESA path remains available. GPU queue
errors are reported to the serial log. Reset/recovery after runtime device
failure and display hot-plug are not implemented.

## Multicore

Use `-smp 4`. ACPI MADT lists processors; the driver sends xAPIC INIT/SIPI,
transitions each secondary CPU into 64-bit mode on its own stack, and uses
release/acquire mailboxes for disjoint memory-copy work. The boot CPU joins each
copy before modifying its source again. Secondary CPUs sleep with HLT between
jobs and wake through an IPI. This currently supports up to 16 CPUs with 8-bit
xAPIC IDs. x2APIC CPU entries are not supported.

The UEFI loader reserves physical page 0x8000 for the trampoline and mailbox.
If firmware cannot reserve it, secondary CPU startup is skipped. Physical memory
allocation excludes the first MiB. APs use the shared kernel page tables; their
jobs must not change mappings, allocate memory, call device drivers, or invoke
the single-CPU process scheduler.

## Runtime verification

QEMU checks use `-snapshot` so host data images are preserved. Inspect serial
output with `-serial file:build/runtime.log` and System Info inside the desktop.
A successful four-CPU VirtIO boot should report:

- `smp: secondary CPUs online; parallel graphics copies enabled`
- `virtio-gpu: 2D scanout active`
- `ui: first frame presented`

Also check `-smp 1` with standard VGA: it should reach the desktop with the
firmware framebuffer. A desktop screenshot and opening Files with Athr+E check
both initial scanout and subsequent redraws. QMP `info registers -a` can confirm
secondary CPUs return to HLT between jobs.
