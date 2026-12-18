//! The viewport's place in the primary screen's history, kept across an erase of that history.
//!
//! A program that repaints itself erases the scrollback and prints all of it again (`ESC[3J`, often with `ESC[H`
//! and `ESC[2J`, inside a synchronized update or not). The erase takes the rows the viewport's pin was in, so the
//! viewport falls to the bottom, and the rows printed again are new rows: a reader up in the history sees a jump.
//! An embedder putting the viewport back from its main thread loses the race with the renderer, which draws the
//! reprint at the bottom first.
//!
//! So the terminal notes the place as the erase starts (`terminal/ErasedPlace.zig`, from `Terminal.eraseDisplay`):
//! how far the viewport was from the top and from the bottom, and a hash of the text of its top rows. This file
//! takes the note over and puts the viewport back, under the terminal's lock, as the renderer takes a frame or
//! the embedder reads the scroll state (`resolve`):
//!
//! - Inside a synchronized update nothing is decided; the renderer draws nothing there anyway.
//! - Once the rows with the hashed text are back, the viewport goes to them: of several matches, to the one
//!   nearest where the place was, counted from the top or from the bottom.
//! - With no such rows, the count of rows above the bottom decides, when the history is long enough for it: at
//!   once when the erase came inside a synchronized update that has now ended, since the reprint is then whole;
//!   otherwise once `wait_cap_ms` has passed since the first frame held back.
//! - Until then the frame is held back (`frame` gives the wait), as inside a synchronized update, so the reprint
//!   is never drawn at the bottom first. When the wait is up and the history is too short, the place is dropped
//!   and the viewport stays where the erase left it, at the bottom.
//!
//! While a place is pending the embedder is told so and reads the scroll state as it was before the erase
//! (`reported`), so it lays out from a state that never went to the bottom. A scroll to a position in that time
//! (a finger dragging) doesn't move the viewport, whose rows aren't there: it moves the pending place by as many
//! rows (`aim`), so the finger decides where and the reprint decides when. A scroll to the bottom, typing, a
//! paste or a scroll gesture drops the place (`cancel`), as does a resize or the alternate screen.
//!
//! Guarded by the terminal's mutex. No row text is kept, only its hash.

const KeepPlace = @This();

const std = @import("std");
const terminal = @import("../terminal/main.zig");
const Terminal = terminal.Terminal;
const PageList = terminal.PageList;
const ErasedPlace = @import("../terminal/ErasedPlace.zig");
const RowHashes = ErasedPlace.RowHashes;
const key_rows = ErasedPlace.key_rows;

/// How long frames are held back for a reprint that came outside a synchronized update, from the first one held.
pub const wait_cap_ms: u64 = 150;

/// How far either side of where the place was the hashed rows are looked for.
const search_rows = 2048;

/// The place waiting for its rows; null for none.
pending: ?Place = null,

/// How many places were put back, wrapping. An embedder that sees it change knows the scroll state it reads is a
/// restored one: the same place, in a history that was printed again and may number its rows differently.
restores: u32 = 0,

pub const Place = struct {
    /// What the terminal noted as the erase started.
    erased: ErasedPlace,
    /// The row wanted, in the numbering before the erase: the noted offset until `aim` moves it.
    row: usize,
    /// The part of a row the viewport was scrolled by, taken from the renderer's state the first time the place is
    /// looked at, before anything resets it for a viewport at the bottom.
    cell_offset: ?f64 = null,
    /// When the first frame was held back.
    wait_from_ns: ?i96 = null,
};

pub const Scrollbar = struct {
    total: usize,
    offset: usize,
    len: usize,
    cell_offset: f64,
};

pub const Outcome = union(enum) {
    /// No place was pending.
    idle,
    /// The viewport is at its place again.
    restored,
    /// The place was given up; the viewport is where the terminal has it.
    dropped,
    /// The place's rows aren't back: the milliseconds left to wait, or null inside a synchronized update.
    waiting: ?u64,
};

/// Takes over a place the terminal noted since the last look. A new one replaces a pending one: it is only noted
/// for a viewport up in the history, which a pending place's viewport, at the bottom, is not.
fn adopt(self: *KeepPlace, t: *Terminal) void {
    const erased = t.erased_place orelse return;
    t.erased_place = null;
    self.pending = .{ .erased = erased, .row = erased.offset };
}

/// Drops a pending place: the viewport was moved some other way.
pub fn cancel(self: *KeepPlace, t: *Terminal) void {
    t.erased_place = null;
    self.pending = null;
}

/// A scroll to `row` and `cell_offset`, in the numbering before the erase, while a place is pending: the place
/// moves there and the viewport is left for `resolve`. False when the scroll is the caller's to do: with nothing
/// pending, or for a row at the bottom, which drops the place.
pub fn aim(self: *KeepPlace, t: *Terminal, row: usize, cell_offset: f64) bool {
    self.adopt(t);
    const place = &(self.pending orelse return false);
    if (row >= place.erased.total - place.erased.len) {
        self.pending = null;
        return false;
    }
    place.row = row;
    place.cell_offset = cell_offset;
    return true;
}

/// The scroll state to tell the embedder while a place is pending: the one before the erase, at the row wanted.
pub fn reported(self: *KeepPlace, t: *Terminal) ?Scrollbar {
    self.adopt(t);
    const place = self.pending orelse return null;
    return .{
        .total = place.erased.total,
        .offset = place.row,
        .len = place.erased.len,
        .cell_offset = place.cell_offset orelse 0,
    };
}

/// As a frame is taken or the scroll state read: `resolve` at the time now. The milliseconds to hold the frame
/// back for, or null to go on with it. Inside a synchronized update it is null too: the renderer holds its frames
/// there itself, and the update's end wakes it.
pub fn frame(self: *KeepPlace, t: *Terminal, io: std.Io, cell_offset: *f64) ?u64 {
    if (self.pending == null and t.erased_place == null) return null;
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    return switch (self.resolve(t, now, cell_offset)) {
        .waiting => |left| if (left) |wait| @max(1, wait) else null,
        .idle, .restored, .dropped => null,
    };
}

/// Puts the viewport back at a pending place whose rows are there, or says how long to wait for them, or drops
/// it. `cell_offset` is the renderer's part-row scroll: read the first time, and set when the place is put back.
pub fn resolve(self: *KeepPlace, t: *Terminal, now_ns: i96, cell_offset: *f64) Outcome {
    self.adopt(t);
    const place = &(self.pending orelse return .idle);
    const erased = &place.erased;
    if (place.cell_offset == null) place.cell_offset = cell_offset.*;

    if (t.screens.active_key != .primary) return self.drop();
    if (t.cols != erased.cols or t.rows != erased.rows) return self.drop();
    const pages = &t.screens.active.pages;
    if (pages.viewport != .active) return self.drop();
    if (t.modes.get(.synchronized_output)) return .{ .waiting = null };

    const from_ns = place.wait_from_ns orelse now_ns;
    place.wait_from_ns = from_ns;

    const bar = pages.scrollbar();
    if (bar.len != erased.len) return self.drop();
    const max_row = bar.total -| bar.len;
    const old_max = erased.total - erased.len;

    // By text: the rows hashed were at `offset`; the row wanted is as far from where they are now.
    if (erased.key_len > 0 and max_row > 0) find: {
        const from_bottom = old_max - erased.offset;
        const anchor = findRows(
            pages,
            erased.key[0..erased.key_len],
            .{ erased.offset, if (max_row >= from_bottom) max_row - from_bottom else null },
            max_row,
        ) orelse break :find;
        const row = if (place.row >= erased.offset)
            @min(anchor + (place.row - erased.offset), max_row)
        else
            anchor -| (erased.offset - place.row);
        // A reprint still coming hasn't yet printed the screen below a row at its end.
        if (row >= max_row and !erased.in_update) break :find;
        return self.restore(t, row, max_row, cell_offset);
    }

    // By count, once the reprint is whole or the wait is up.
    if (!erased.in_update) {
        const waited_ms: u64 = @intCast(@max(0, @divTrunc(now_ns - from_ns, std.time.ns_per_ms)));
        if (waited_ms < wait_cap_ms) return .{ .waiting = wait_cap_ms - waited_ms };
    }
    const above = old_max - place.row;
    if (max_row < above) return self.drop();
    return self.restore(t, max_row - above, max_row, cell_offset);
}

fn restore(self: *KeepPlace, t: *Terminal, row: usize, max_row: usize, cell_offset: *f64) Outcome {
    const place = self.pending.?;
    if (row < max_row) {
        t.scrollViewport(.{ .row = row });
        cell_offset.* = place.cell_offset orelse 0;
    } else {
        cell_offset.* = 0;
    }
    self.pending = null;
    self.restores +%= 1;
    return .restored;
}

fn drop(self: *KeepPlace) Outcome {
    self.pending = null;
    return .dropped;
}

/// The top row of the rows hashing to `key`, of those within `search_rows` of an expected row the one nearest
/// to one. A viewport can't start below `max_row`, so nor can a match.
fn findRows(pages: *const PageList, key: []const u64, expected: [2]?usize, max_row: usize) ?usize {
    var best: ?usize = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (expected) |maybe| {
        const center = maybe orelse continue;
        const first = @min(center -| search_rows, max_row);
        const last = @min(center +| search_rows, max_row);
        var window: [key_rows]u64 = @splat(0);
        var it = RowHashes.init(pages, first, last + key.len - 1);
        var y = first;
        while (it.next()) |row| : (y += 1) {
            std.mem.copyForwards(u64, window[0 .. key.len - 1], window[1..key.len]);
            window[key.len - 1] = row.hash;
            if (y - first + 1 < key.len) continue;
            if (!std.mem.eql(u64, window[0..key.len], key)) continue;
            const top = y + 1 - key.len;
            const distance = nearest(top, expected);
            if (distance < best_distance) {
                best = top;
                best_distance = distance;
            }
        }
    }
    return best;
}

fn nearest(row: usize, expected: [2]?usize) usize {
    var distance: usize = std.math.maxInt(usize);
    for (expected) |maybe| {
        const e = maybe orelse continue;
        distance = @min(distance, if (row > e) row - e else e - row);
    }
    return distance;
}

const testing = std.testing;

const erase = "\x1b[H\x1b[2J\x1b[3J";
const update_begin = "\x1b[?2026h";
const update_end = "\x1b[?2026l";
const ms = std.time.ns_per_ms;

/// A terminal with the renderer's part-row scroll beside it, as `renderer.State` has it.
const Harness = struct {
    t: Terminal,
    place: KeepPlace = .{},
    cell_offset: f64 = 0,

    fn init(options: Terminal.Options) !Harness {
        return .{ .t = try Terminal.init(testing.io, testing.allocator, options) };
    }

    fn deinit(self: *Harness) void {
        self.t.deinit(testing.allocator);
    }

    fn feed(self: *Harness, bytes: []const u8) void {
        var stream = self.t.vtStream();
        defer stream.deinit();
        stream.nextSlice(bytes);
    }

    /// Rows "line first" to "line last", from wherever the cursor is.
    fn lines(self: *Harness, first: usize, last: usize) !void {
        var buf: [32]u8 = undefined;
        for (first..last + 1) |i| {
            self.feed(try std.fmt.bufPrint(&buf, "line {d}", .{i}));
            if (i != last) self.feed("\r\n");
        }
    }

    /// A frame taken at `at_ms`: what the renderer's hook does before it reads the scrollbar.
    fn frameAt(self: *Harness, at_ms: i96) Outcome {
        const outcome = self.place.resolve(&self.t, at_ms * ms, &self.cell_offset);
        const bar = self.t.screens.active.pages.scrollbar();
        if (bar.offset >= bar.total -| bar.len) self.cell_offset = 0;
        return outcome;
    }

    /// The place pending, one the terminal noted and no frame has looked at yet included.
    fn pending(self: *Harness) ?Place {
        _ = self.place.reported(&self.t);
        return self.place.pending;
    }

    fn offset(self: *Harness) usize {
        return self.t.screens.active.pages.scrollbar().offset;
    }

    fn maxRow(self: *Harness) usize {
        const bar = self.t.screens.active.pages.scrollbar();
        return bar.total - bar.len;
    }

    fn aboveBottom(self: *Harness) usize {
        return self.maxRow() - self.offset();
    }

    /// The text of the viewport's top row.
    fn topText(self: *Harness, buf: []u8) []const u8 {
        const p = self.t.screens.active.pages.pin(.{ .viewport = .{} }).?;
        var n: usize = 0;
        for (p.cells(.all)) |cell| {
            const cp = cell.codepoint();
            buf[n] = if (cp == 0) ' ' else @intCast(cp);
            n += 1;
        }
        return std.mem.trimEnd(u8, buf[0..n], " ");
    }

    fn expectTop(self: *Harness, expected: []const u8) !void {
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(expected, self.topText(&buf));
    }
};

fn numbered() !Harness {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = null });
    errdefer h.deinit();
    try h.lines(1, 200);
    return h;
}

test "keep place: a repaint inside a synchronized update leaves the viewport on its rows" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    h.cell_offset = 0.25;
    try h.expectTop("line 121");

    h.feed(update_begin ++ erase);
    try testing.expectEqual(Outcome{ .waiting = null }, h.frameAt(0));
    try h.lines(1, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(3));
    try testing.expectEqual(@as(usize, 120), h.offset());
    try h.expectTop("line 121");
    try testing.expectEqual(@as(f64, 0.25), h.cell_offset);
    try testing.expectEqual(@as(u32, 1), h.place.restores);
    try testing.expect(h.pending() == null);
    try testing.expectEqual(Outcome.idle, h.frameAt(4));
}

test "keep place: a repaint with 40 more rows at its top keeps the rows, 40 further down" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(update_begin ++ erase);
    for (0..40) |_| h.feed("earlier\r\n");
    try h.lines(1, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try h.expectTop("line 121");
    try testing.expectEqual(@as(usize, 160), h.offset());
    try testing.expectEqual(@as(usize, 70), h.aboveBottom());
}

test "keep place: a repaint with 40 fewer rows at its top keeps the rows, 40 further up" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(update_begin ++ erase);
    try h.lines(41, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try h.expectTop("line 121");
    try testing.expectEqual(@as(usize, 80), h.offset());
    try testing.expectEqual(@as(usize, 70), h.aboveBottom());
}

test "keep place: a repaint with 2 more rows at its bottom keeps the rows and the offset" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(update_begin ++ erase);
    try h.lines(1, 202);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try h.expectTop("line 121");
    try testing.expectEqual(@as(usize, 120), h.offset());
}

test "keep place: a repaint split across feeds with no synchronized update holds frames until the rows are back" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(erase);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(1000));
    try h.lines(1, 100);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms - 8 }, h.frameAt(1008));
    // The rows are printed, with less than a screen below them: not yet a place a viewport can be.
    h.feed("\r\n");
    try h.lines(101, 125);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms - 16 }, h.frameAt(1016));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    h.feed("\r\n");
    try h.lines(126, 200);

    try testing.expectEqual(Outcome.restored, h.frameAt(1024));
    try testing.expectEqual(@as(usize, 120), h.offset());
    try h.expectTop("line 121");
}

test "keep place: an erase with no repaint drops the place at the cap and the viewport stays at the bottom" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(erase ++ "$ ");
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(0));
    try testing.expectEqual(Outcome{ .waiting = 50 }, h.frameAt(100));
    try testing.expectEqual(Outcome.dropped, h.frameAt(150));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expect(h.pending() == null);
    try testing.expectEqual(@as(u32, 0), h.place.restores);
    try testing.expectEqual(Outcome.idle, h.frameAt(151));
}

test "keep place: blank top rows are put back by their count above the bottom" {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = null });
    defer h.deinit();
    const print = struct {
        fn run(harness: *Harness, last: usize) !void {
            try harness.lines(1, 120);
            harness.feed("\r\n\r\n\r\n\r\n");
            try harness.lines(124, last);
        }
    }.run;
    try print(&h, 200);
    h.t.scrollViewport(.{ .row = 120 });
    try h.expectTop("");

    h.feed(update_begin ++ erase);
    try print(&h, 205);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try testing.expectEqual(@as(usize, 125), h.offset());
    try testing.expectEqual(@as(usize, 70), h.aboveBottom());
}

test "keep place: of top rows repeated four times, the repeat the viewport was on is the one it returns to" {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = null });
    defer h.deinit();
    const print = struct {
        fn run(harness: *Harness) !void {
            try harness.lines(1, 100);
            for (0..4) |_| harness.feed("\r\nalpha\r\nbeta\r\ngamma");
            harness.feed("\r\n");
            try harness.lines(113, 200);
        }
    }.run;
    try print(&h);
    // Rows 100 to 111 are the four repeats; the third starts at 106.
    h.t.scrollViewport(.{ .row = 106 });
    try h.expectTop("alpha");

    h.feed(update_begin ++ erase);
    try print(&h);
    h.feed(update_end);
    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try testing.expectEqual(@as(usize, 106), h.offset());

    // With 40 rows more at the top it is still the third, found by its distance from the bottom.
    h.feed(update_begin ++ erase);
    for (0..40) |_| h.feed("earlier\r\n");
    try print(&h);
    h.feed(update_end);
    try testing.expectEqual(Outcome.restored, h.frameAt(1));
    try testing.expectEqual(@as(usize, 146), h.offset());
    try h.expectTop("alpha");
}

test "keep place: with the history at its limit, a repaint that trims keeps the rows" {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = 1 });
    defer h.deinit();
    // Four pages of rows against a limit that keeps about one.
    const count = 4 * @as(usize, h.t.screens.active.pages.pages.first.?.capacity().rows);
    try h.lines(1, count);
    try testing.expect(h.maxRow() < count - 10);
    try testing.expect(h.maxRow() > 100);
    h.t.scrollViewport(.{ .row = h.maxRow() - 70 });
    var buf: [32]u8 = undefined;
    const top = try std.fmt.bufPrint(&buf, "line {d}", .{count - 79});
    try h.expectTop(top);

    h.feed(update_begin ++ erase);
    try h.lines(1, count);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try h.expectTop(top);
    try testing.expectEqual(@as(usize, 70), h.aboveBottom());
}

test "keep place: a scroll to a position while pending moves the place, not the viewport" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    const place = &h.place;

    h.feed(update_begin ++ erase);
    try testing.expectEqual(@as(usize, 120), place.reported(&h.t).?.offset);
    try testing.expectEqual(@as(usize, 200), place.reported(&h.t).?.total);
    // A finger drags ten rows up and half a row on, in the numbering it knows.
    try testing.expect(place.aim(&h.t, 110, 0.5));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expectEqual(@as(usize, 110), place.reported(&h.t).?.offset);
    try testing.expectEqual(@as(f64, 0.5), place.reported(&h.t).?.cell_offset);
    for (0..40) |_| h.feed("earlier\r\n");
    try h.lines(1, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try h.expectTop("line 111");
    try testing.expectEqual(@as(usize, 150), h.offset());
    try testing.expectEqual(@as(f64, 0.5), h.cell_offset);
    try testing.expect(place.reported(&h.t) == null);
    try testing.expect(!place.aim(&h.t, 100, 0));
}

test "keep place: a scroll to the bottom while pending drops the place" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    const place = &h.place;

    h.feed(update_begin ++ erase);
    try testing.expect(!place.aim(&h.t, 190, 0));
    try testing.expect(h.pending() == null);
    try h.lines(1, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.idle, h.frameAt(0));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expectEqual(@as(u32, 0), place.restores);
}

test "keep place: a viewport at the bottom is left to follow it, as with no place kept" {
    var h = try numbered();
    defer h.deinit();
    try testing.expect(h.t.screens.active.viewportIsBottom());

    h.feed(update_begin ++ erase);
    try testing.expect(h.pending() == null);
    try h.lines(1, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.idle, h.frameAt(0));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expectEqual(h.maxRow(), h.offset());
    try testing.expectEqual(@as(u32, 0), h.place.restores);

    // Nor on the alternate screen, which has no history.
    h.feed("\x1b[?1049h" ++ erase);
    try testing.expect(h.pending() == null);
}

test "keep place: a second erase before any frame keeps the first place" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(update_begin ++ erase);
    try h.lines(1, 200);
    h.feed(update_end ++ update_begin ++ erase);
    try h.lines(1, 200);
    h.feed(update_end);

    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    try testing.expectEqual(@as(usize, 120), h.offset());
    try h.expectTop("line 121");
}

test "keep place: a resize or the alternate screen while pending drops the place" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    h.feed(update_begin ++ erase ++ update_end ++ "\x1b[?1049h");
    try testing.expectEqual(Outcome.dropped, h.frameAt(0));
    h.feed("\x1b[?1049l" ++ erase);

    try h.lines(1, 200);
    h.t.scrollViewport(.{ .row = 120 });
    h.feed(erase);
    try testing.expect(h.pending() != null);
    try h.t.resize(testing.allocator, .{ .cols = 30, .rows = 10 });
    try testing.expectEqual(Outcome.dropped, h.frameAt(1));
}
