//! A row of the primary screen the viewport stops at rather than follow the bottom past it.
//!
//! The embedder can show the viewport's rows offset within a taller view: rows `n` below the top of a frame drawn at
//! the bottom. Output then moves those rows up the frame, and once a burst moves them past its top no frame drawn at
//! the bottom has them. Moving the viewport up from the embedder's main thread loses the race with the renderer,
//! which draws the burst at the bottom first. A limit set ahead, at the top row the embedder shows, is applied under
//! the terminal's lock as the renderer takes the frame: the viewport stops at that row, so the first frame with the
//! burst is drawn there.
//!
//! The limit is used once: when it stops the viewport it goes, and the viewport keeps the row as a pin, as a scroll
//! there would. Guarded by the terminal's mutex.

const FollowLimit = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const Terminal = terminal.Terminal;
const PageList = terminal.PageList;
const Pin = PageList.Pin;

/// The limit's row, tracked in the primary screen's pages as output moves it; null for none.
pin: ?*Pin = null,

/// Sets the limit at `row`, counted from the top of the primary screen's history as a scrollbar's offset counts, or
/// clears it for null. True when a limit is set: not with the alternate screen active, whose rows have no history,
/// nor for a row past the screen's end.
pub fn set(self: *FollowLimit, t: *Terminal, row: ?usize) Allocator.Error!bool {
    self.clear(t);
    const value = row orelse return false;
    if (t.screens.active_key != .primary) return false;
    const pages = &t.screens.active.pages;
    const y = std.math.cast(u32, value) orelse return false;
    const p = pages.pin(.{ .screen = .{ .y = y } }) orelse return false;
    self.pin = try pages.trackPin(p);
    return true;
}

/// Clears the limit.
pub fn clear(self: *FollowLimit, t: *Terminal) void {
    const p = self.pin orelse return;
    self.pin = null;
    const primary = t.screens.get(.primary) orelse return;
    primary.pages.untrackPin(p);
}

/// Before a frame is taken or the scroll state is read: with the primary screen's viewport following its bottom and
/// the bottom's top row past the limit's, the viewport goes to the limit's row and the limit goes. A limit whose row
/// went out of the history goes too. True when it stopped the viewport.
pub fn apply(self: *FollowLimit, t: *Terminal) bool {
    const p = self.pin orelse return false;
    if (p.garbage) {
        self.clear(t);
        return false;
    }
    if (t.screens.active_key != .primary) return false;
    const screen = t.screens.active;
    if (screen.pages.viewport != .active) return false;
    const limit_row = rowOf(&screen.pages, p.*) orelse return false;
    const top_row = rowOf(&screen.pages, screen.pages.getTopLeft(.active)) orelse return false;
    if (top_row <= limit_row) return false;
    screen.scroll(.{ .pin = p.* });
    self.clear(t);
    return true;
}

fn rowOf(pages: *const PageList, p: Pin) ?usize {
    const point = pages.pointFromPin(.screen, p) orelse return null;
    return point.screen.y;
}

const testing = std.testing;

fn testTerminal(rows: u16) !Terminal {
    return try Terminal.init(testing.io, testing.allocator, .{ .cols = 10, .rows = rows, .max_scrollback_bytes = null });
}

fn feed(t: *Terminal, bytes: []const u8) void {
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice(bytes);
}

fn lines(t: *Terminal, first: usize, count: usize) !void {
    var buf: [32]u8 = undefined;
    for (first..first + count) |i| feed(t, try std.fmt.bufPrint(&buf, "\r\n{d}", .{i}));
}

fn offset(t: *Terminal) usize {
    return t.screens.active.pages.scrollbar().offset;
}

fn maxRow(t: *Terminal) usize {
    const bar = t.screens.active.pages.scrollbar();
    return bar.total - bar.len;
}

test "follow limit: output past the limit's row stops the viewport there, once" {
    var t = try testTerminal(5);
    defer t.deinit(testing.allocator);
    try lines(&t, 1, 20);
    const bottom = maxRow(&t);
    var limit: FollowLimit = .{};
    defer limit.clear(&t);

    try testing.expect(try limit.set(&t, bottom + 2));
    // Two rows: the bottom's top reaches the limit's row and follows on.
    try lines(&t, 21, 2);
    try testing.expect(!limit.apply(&t));
    try testing.expectEqual(bottom + 2, offset(&t));
    try testing.expect(t.screens.active.viewportIsBottom());

    // A burst past it: the viewport stops at the row, and keeps it as more comes.
    try lines(&t, 23, 30);
    try testing.expect(limit.apply(&t));
    try testing.expectEqual(bottom + 2, offset(&t));
    try testing.expect(!t.screens.active.viewportIsBottom());
    try testing.expect(limit.pin == null);
    try lines(&t, 53, 10);
    try testing.expect(!limit.apply(&t));
    try testing.expectEqual(bottom + 2, offset(&t));
}

test "follow limit: a viewport the user moved, or the alternate screen, is left alone" {
    var t = try testTerminal(5);
    defer t.deinit(testing.allocator);
    try lines(&t, 1, 20);
    const bottom = maxRow(&t);
    var limit: FollowLimit = .{};
    defer limit.clear(&t);

    try testing.expect(try limit.set(&t, bottom));
    t.scrollViewport(.{ .row = 3 });
    try lines(&t, 21, 10);
    try testing.expect(!limit.apply(&t));
    try testing.expectEqual(@as(usize, 3), offset(&t));
    try testing.expect(limit.pin != null);

    t.scrollViewport(.bottom);
    feed(&t, "\x1b[?1049h");
    try testing.expect(!try limit.set(&t, 0));
    try testing.expect(!limit.apply(&t));
    feed(&t, "\x1b[?1049l");
}

test "follow limit: cleared, the bottom is followed again" {
    var t = try testTerminal(5);
    defer t.deinit(testing.allocator);
    try lines(&t, 1, 20);
    var limit: FollowLimit = .{};
    try testing.expect(try limit.set(&t, maxRow(&t)));
    try testing.expect(!try limit.set(&t, null));
    try testing.expect(limit.pin == null);
    try lines(&t, 21, 10);
    try testing.expect(!limit.apply(&t));
    try testing.expect(t.screens.active.viewportIsBottom());
}
