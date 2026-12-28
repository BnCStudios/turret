//! Small policy checks a host can run before it lets a tool call through.
//!
//! Every guard is a pure function of its arguments. The caller supplies the
//! time and keeps the state. Whatever is not clearly allowed is denied.

pub const json_depth = @import("json_depth.zig");
pub const spend_cap = @import("spend_cap.zig");
pub const rate_window = @import("rate_window.zig");
pub const tool_call = @import("tool_call.zig");

test {
    _ = json_depth;
    _ = spend_cap;
    _ = rate_window;
    _ = tool_call;
}
