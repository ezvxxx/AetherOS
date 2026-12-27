//! Embedded AetherLang example programs, exposed as a Zig module so the
//! kernel can @embedFile them without escaping its package path.
pub const hello = @embedFile("aetherlang/hello.aeth");
pub const file_workspace = @embedFile("aetherlang/file_workspace.aeth");
pub const state_events = @embedFile("aetherlang/state_events.aeth");
