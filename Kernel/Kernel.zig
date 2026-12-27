const std = @import("std");
const cpu = @import("Arch/cpu.zig");
const smp = @import("Arch/smp.zig");
const virtio_gpu = @import("Drivers/virtio_gpu.zig");
const state = @import("System/state.zig");
const framebuffer = @import("Graphics/framebuffer.zig");
const boot_protocol = @import("Boot/info.zig");
const keyboard = @import("Drivers/keyboard.zig");
const mouse = @import("Drivers/mouse.zig");
const rtc = @import("Drivers/rtc.zig");
const ps2 = @import("Drivers/ps2.zig");
const e1000 = @import("Drivers/e1000.zig");
const wifi = @import("Drivers/wifi.zig");
const network = @import("Network/stack.zig");
const dns = @import("Network/dns.zig");
const tls = @import("Network/tls.zig");
const storage = @import("Fs/storage.zig");
const desktop = @import("Ui/desktop.zig");
const browser = @import("Ui/browser.zig");
const canvas = @import("Graphics/canvas.zig");
const screenshot = @import("Graphics/screenshot.zig");
const system_font = @import("Graphics/font.zig");
const pmm = @import("Memory/pmm.zig");
const heap = @import("Memory/heap.zig");
const vm = @import("Memory/vm.zig");
const interrupts = @import("Arch/interrupts.zig");
const panic_handler = @import("System/panic.zig");
const acpi = @import("Drivers/acpi.zig");
const usb = @import("Drivers/usb.zig");
const audio = @import("Drivers/audio.zig");
const accounts = @import("System/accounts.zig");
const notifications = @import("System/notifications.zig");
const game = @import("Ui/game.zig");
const pci = @import("Drivers/pci.zig");
const ata = @import("Drivers/ata.zig");
const media_player = @import("Apps/media_player.zig");
const aetherlang = @import("Apps/aetherlang.zig");
const brand = @import("Graphics/brand.zig");

pub const panic = panic_handler.panic;
var kernel_stack: [1024 * 1024]u8 align(16) = undefined;

pub export fn _start(info: *const boot_protocol.BootInfo) callconv(.c) noreturn {
    const stack_top = @intFromPtr(&kernel_stack) + kernel_stack.len;
    asm volatile (
        \\movq %[stack_top], %%rsp
        \\andq $-16, %%rsp
        \\call *%[entry]
        :
        : [stack_top] "r" (stack_top),
          [entry] "r" (@intFromPtr(&kernelMain)),
          [boot_info] "{rdi}" (info),
        : .{ .memory = true, .cc = true });
    unreachable;
}

fn kernelMain(info: *const boot_protocol.BootInfo) callconv(.c) noreturn {
    asm volatile ("cli");
    _ = tls.init;
    _ = tls.secureRandom;
    cpu.enableSse();
    if (info.magic != boot_protocol.magic) cpu.halt();
    state.fb = .{
        .address = @ptrFromInt(info.framebuffer),
        .width = info.width,
        .height = info.height,
        .pitch = info.pitch,
        .bpp = info.bpp,
        .memory_model = 1,
        .red_mask_size = info.red_mask_size,
        .red_mask_shift = info.red_mask_shift,
        .green_mask_size = info.green_mask_size,
        .green_mask_shift = info.green_mask_shift,
        .blue_mask_size = info.blue_mask_size,
        .blue_mask_shift = info.blue_mask_shift,
        .unused = @splat(0),
    };
    panic_handler.setFramebufferReady();
    if (state.fb.bpp != 32) cpu.halt();
    const raw = state.fb.address orelse cpu.halt();
    state.pixels = @ptrCast(@alignCast(raw));
    state.boot_is_uefi = info.firmware == 1;
    const regions = info.memory_regions[0..info.memory_region_count];
    const physical_ready = pmm.init(regions);
    const virtual_ready = vm.init(info.hhdm_offset);
    state.memory_ready = physical_ready and virtual_ready;
    acpi.init(info.acpi_rsdp);
    state.physical_memory_bytes = pmm.totalMemoryBytes();
    _ = canvas.initBackbuffer();
    _ = heap.allocate(64, 16);
    brand.init();
    state.boot_splash_visible = true;
    state.mouse_x = state.fb.width;
    state.mouse_y = state.fb.height;
    if (system_font.init()) {
        panic_handler.trace("font: Inter TTF loaded");
    } else {
        panic_handler.trace("font: Inter TTF failed; bitmap fallback active");
    }
    brand.drawBootSplash();
    state.mouse_x = state.fb.width / 2;
    state.mouse_y = state.fb.height / 2;
    panic_handler.trace("input: initializing PS/2");
    state.keyboard_ready = ps2.initKeyboard();
    state.mouse_ready = ps2.initMouse();
    interrupts.init();
    panic_handler.trace("ui: interrupts enabled");
    state.ethernet_present = e1000.init();
    state.ethernet_link_up = e1000.linkUp();
    pci.init();
    panic_handler.trace("storage: PCI inventory follows");
    panic_handler.trace(pci.describeDevices());
    wifi.init();
    panic_handler.trace(wifi.description());
    const sata_disks = ata.init();
    if (sata_disks != 0) {
        panic_handler.trace("storage: AHCI SATA disks detected");
    } else {
        panic_handler.trace("storage: AHCI found no usable SATA disks");
    }
    usb.init();
    panic_handler.trace(usb.description());
    panic_handler.trace("storage: mount start");
    state.fs_mounted = storage.mount();
    panic_handler.trace(if (!state.fs_mounted) "storage: no disk mounted" else if (storage.mountedKind() == .apfs) "storage: APFS volume mounted" else if (storage.mountedKind() == .ext3) "storage: ext3 volume mounted" else if (storage.mountedKind() == .ext2) "storage: ext2 mounted" else if (storage.mountedKind() == .exfat) "storage: exFAT volume mounted" else if (storage.mountedKind() == .fat12) "storage: FAT12 volume mounted" else if (storage.mountedKind() == .fat16) "storage: FAT16 volume mounted" else "storage: FAT32 mounted");
    state.fs_current_directory = storage.rootCluster();
    state.fs_current_path = @splat(0);
    state.fs_current_path[0] = '/';
    state.fs_current_path_len = 1;
    panic_handler.trace("accounts: initialization start");
    if (accounts.init()) {
        state.fs_entry_count = storage.listDirectory(state.fs_current_directory, &state.fs_entries);
        panic_handler.trace("accounts: home directory ready");
    } else {
        panic_handler.trace("accounts: home directory setup failed");
    }
    panic_handler.trace("ui: desktop init start");
    desktop.init();
    panic_handler.trace("ui: desktop init done");
    if (system_font.loadFirstInstalled(state.fs_entries[0..state.fs_entry_count])) {
        panic_handler.trace("font: storage TTF/OTF active (segoeui.ttf preferred)");
    }
    _ = audio.init();
    if (state.usb_controller_count != 0) notifications.show(usb.description());
    keyboard.refreshFilesystemListing();
    panic_handler.trace("ui: keyboard filesystem refresh done");
    if ((info.reserved & 1) != 0) smp.init();
    _ = virtio_gpu.init();
    var first_frame = true;
    var frame_trace_pending = true;
    while (true) {
        const is_first_frame = first_frame;
        var redraw = first_frame;
        first_frame = false;
        if (notifications.update()) redraw = true;
        if (aetherlang.pollBackgroundTasks()) redraw = true;
        const keyboard_changed = keyboard.pollKeyboard();
        const redraw_before_mouse = redraw;
        const was_dragging = state.dragging;
        const drag_index = state.active_window;
        const old_drag_window = if (drag_index >= 0) state.windows[@intCast(drag_index)] else state.Window{};
        const mouse_update = mouse.pollMouse();
        var non_mouse_redraw = redraw_before_mouse;
        if (usb.poll()) {
            redraw = true;
            non_mouse_redraw = true;
            // If the user was browsing removable media when it disappeared,
            // restore the original system volume before refreshing the UI.
            if (storage.usbSelected() and !usb.storageReady()) {
                desktop.usbStorageRemoved();
                state.fs_mounted = storage.isMounted();
                keyboard.refreshFilesystemListing();
            }
        }
        e1000.poll(network.onEthernetFrame);
        network.poll();
        dns.poll();
        redraw = mouse_update.desktop_changed or redraw;
        if (state.network_updated) {
            state.network_updated = false;
            redraw = true;
            non_mouse_redraw = true;
        }
        if (mouse_update.cursor_changed and !canvas.hasBackbuffer()) {
            redraw = true;
            non_mouse_redraw = true;
        }
        if (state.ethernet_present) {
            const link_up = e1000.linkUp();
            if (link_up != state.ethernet_link_up) {
                state.ethernet_link_up = link_up;
                notifications.show(if (link_up) "Ethernet connected" else "Ethernet disconnected");
                redraw = true;
                non_mouse_redraw = true;
            }
        }
        const structural_redraw = redraw;
        const game_changed = state.windows[7].open and !state.windows[7].minimized and game.update();
        const media_changed = state.windows[11].open and !state.windows[11].minimized and media_player.update();
        if (game_changed or media_changed) redraw = true;
        const clock_changed = rtc.updateClock();
        if (keyboard_changed) redraw = true;
        if (redraw) {
            if (frame_trace_pending) panic_handler.trace("ui: first frame draw start");
            if (is_first_frame and state.boot_splash_visible) brand.finishBootSplash();
            const active: usize = if (state.active_window >= 0) @intCast(state.active_window) else state.windows.len;
            const drag_window = if (drag_index >= 0 and drag_index == state.active_window) state.windows[@intCast(drag_index)] else state.Window{};
            const drag_only = mouse_update.desktop_changed and !non_mouse_redraw and !keyboard_changed and
                (!game_changed or drag_index == 7) and (!media_changed or drag_index == 11) and
                was_dragging and state.dragging and drag_index >= 0 and drag_index == state.active_window and
                old_drag_window.open and drag_window.open and canvas.hasBackbuffer() and desktop.canDrawDragRegion() and
                (old_drag_window.x != drag_window.x or old_drag_window.y != drag_window.y or old_drag_window.w != drag_window.w or old_drag_window.h != drag_window.h);
            const window_only = !structural_redraw and desktop.canDrawWindowRegion() and canvas.hasBackbuffer() and active < state.windows.len and
                ((keyboard_changed and keyboard.active_window_only_update and !game_changed and !media_changed) or
                (!keyboard_changed and game_changed and !media_changed and active == 7) or
                (!keyboard_changed and media_changed and !game_changed and active == 11));
            if (drag_only) {
                const left = @min(old_drag_window.x, drag_window.x);
                const top = @min(old_drag_window.y, drag_window.y);
                const right = @max(old_drag_window.x +| old_drag_window.w, drag_window.x +| drag_window.w);
                const bottom = @max(old_drag_window.y +| old_drag_window.h, drag_window.y +| drag_window.h);
                desktop.drawDesktopRegion(left, top, right - left, bottom - top);
                canvas.presentRegion(left, top, right - left, bottom - top);
            } else if (window_only) {
                const win = state.windows[active];
                desktop.drawWindowRegion(active);
                canvas.presentRegion(win.x, win.y, win.w, win.h);
            } else {
                desktop.drawDesktop();
                if (is_first_frame) canvas.presentFrame() else canvas.presentChangedFrame();
            }
            if (frame_trace_pending) {
                panic_handler.trace("ui: first frame presented");
                frame_trace_pending = false;
            }
        } else if (mouse_update.dock_changed and canvas.hasBackbuffer() and !state.screen_locked) {
            desktop.drawDockRegion();
        } else if (clock_changed and state.screen_locked) {
            desktop.drawDesktop();
            canvas.presentChangedFrame();
        }
        if (state.screenshot_requested) {
            state.screenshot_requested = false;
            var filename: [12]u8 = undefined;
            if (screenshot.save(&filename)) {
                var message: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&message, "Screenshot saved: {s}", .{filename[0..]}) catch "Screenshot saved";
                notifications.show(text);
            } else {
                notifications.show("Screenshot failed; check the disk");
            }
            desktop.drawDesktop();
            canvas.presentChangedFrame();
        }
        if (!redraw and mouse_update.cursor_changed) canvas.presentCursor();
        asm volatile ("hlt");
    }
}
