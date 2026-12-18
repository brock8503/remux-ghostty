//! Code this fork adds to Ghostty for Remux. It lives here, apart from
//! upstream's files, so syncing with upstream rarely touches it.

pub const Runtime = @import("Runtime.zig");
pub const Shared = @import("Shared.zig");
pub const TerminalSurface = @import("TerminalSurface.zig");
pub const FollowLimit = @import("follow_limit.zig");
pub const KeepPlace = @import("keep_place.zig");
pub const frame_rows = @import("frame_rows.zig");
pub const link = @import("link.zig");
pub const predict = @import("predict.zig");
pub const rest_links = @import("rest_links.zig");
pub const terminal_config = @import("terminal_config.zig");
pub const tmux = @import("tmux.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
