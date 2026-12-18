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
//!   otherwise once the history has stopped growing: no row was added for `wait_cap_ms`, or, when none was added
//!   at all, for `wait_first_ms` after the erase. A reprint outside a synchronized update can stream in for a
//!   second or two (through tmux control mode the update's markers never reach us), and while its rows keep
//!   coming the history is half printed and a count from its bottom means nothing, so only rows about as far from
//!   the top as they were are taken for the place. A history that never stops growing is taken for whole `wait_max_ms`
//!   after the erase.
//! - Until then the frame is held back (`frame` gives the wait), as inside a synchronized update, so the reprint
//!   is never drawn at the bottom first. When the wait is up and the history is too short, the place is dropped
//!   and the viewport stays where the erase left it, at the bottom.
//!
//! While a place is pending the embedder is told so and reads the scroll state as it was before the erase
//! (`reported`), so it lays out from a state that never went to the bottom. A scroll to a position in that time
//! (a finger dragging) doesn't move the viewport, whose rows aren't there: it moves the pending place by as many
//! rows (`aim`), so the finger decides where and the reprint decides when; a wheel or trackpad scroll moves it
//! by its rows likewise (`aimBy`). A scroll to the bottom drops the place and goes to the bottom of what is
//! printed; typing and a paste drop it (`cancel`), as do a resize and the alternate screen. Presses, selection
//! and hover are the embedder's to ignore meanwhile: the rows under the pointer aren't the ones on screen. With
//! the renderer scrolling to the bottom on output no place is kept at all (`follows_output`).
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

/// How long the history must have gone without a new row, after an erase outside a synchronized update, for its
/// reprint to be taken for whole; frames are held back meanwhile. Counted from the last row added, so nothing that
/// wakes the renderer in between makes the wait longer; before the first one, `wait_first_ms` is waited instead.
pub const wait_cap_ms: u64 = 150;

/// How long after an erase outside a synchronized update its reprint's first row is waited for, before the history
/// is taken for one that won't grow. Through tmux control mode the first part of a reprint was measured to come
/// 162 ms after the erase; an erase that no reprint follows (a shell's `clear`, scrolled up) holds the frames back
/// this long.
pub const wait_first_ms: u64 = 500;

/// The longest a reprint outside a synchronized update is waited for, counted from the erase, however its
/// history grows. A reprint of some 800 rows was measured to stream in over 1.5 to 2 s, so this leaves room for
/// one somewhat longer; past it a program that prints without end (a build log after a `clear`) would hold the
/// frames back, and the screen still, for as long as it ran.
pub const wait_max_ms: u64 = 2500;

/// How far either side of where the place was, counted from the top and from the bottom, the hashed rows are
/// looked for: at most about 2048 rows read under the lock for a frame.
const search_rows = 512;

/// The place waiting for its rows; null for none.
pending: ?Place = null,

/// The renderer scrolls to the bottom on output (`scroll-to-bottom = output`), which would undo a place put back:
/// none is kept, so `restores` never counts a place the viewport isn't at.
follows_output: bool = false,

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
    /// The rows there were at the last look outside a synchronized update, the screen's own to begin with, and
    /// when a look last found more of them, the erase to begin with: the reprint is still coming while that is
    /// less than `wait_cap_ms` ago (`wait_first_ms` before any row came). Rows are timed by the look that finds
    /// them, the nearest known under the lock.
    seen_total: usize,
    grew_ns: i96,
    /// A look found a row added since the erase: the reprint has begun, and only the quiet window is waited for.
    grown: bool = false,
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

/// What a scroll while a place may be pending came to.
pub const Aim = enum {
    /// Nothing was pending: the scroll is the caller's to do.
    none,
    /// The pending place moved; the viewport is left for `resolve`.
    moved,
    /// The scroll was to the bottom: the place is dropped, and the caller scrolls to the bottom of what is
    /// printed now, since the row asked for is in the numbering before the erase.
    bottom,

    /// The scroll changed what the embedder reads or the renderer is waiting on, so the renderer is woken.
    pub fn changes(self: Aim) bool {
        return self != .none;
    }
};

/// Takes over a place the terminal noted since the last look. A new one replaces a pending one: it is only noted
/// for a viewport up in the history, which a pending place's viewport, at the bottom, is not.
fn adopt(self: *KeepPlace, t: *Terminal) void {
    const erased = t.erased_place orelse return;
    t.erased_place = null;
    if (self.follows_output) return;
    self.pending = .{
        .erased = erased,
        .row = erased.offset,
        .seen_total = erased.len,
        .grew_ns = erased.at_ns,
    };
}

/// Drops a pending place: the viewport was moved some other way.
pub fn cancel(self: *KeepPlace, t: *Terminal) void {
    t.erased_place = null;
    self.pending = null;
}

/// A scroll to `row` and `cell_offset`, in the numbering before the erase, while a place is pending: the place
/// moves there and the viewport is left for `resolve`. A row at the bottom drops the place.
pub fn aim(self: *KeepPlace, t: *Terminal, row: usize, cell_offset: f64) Aim {
    self.adopt(t);
    const place = &(self.pending orelse return .none);
    if (row >= place.erased.total - place.erased.len) {
        self.pending = null;
        return .bottom;
    }
    place.row = row;
    place.cell_offset = cell_offset;
    return .moved;
}

/// A scroll by `delta` whole rows, down for positive, while a place is pending: from the place wanted, not from
/// the bottom the erase left the viewport at.
pub fn aimBy(self: *KeepPlace, t: *Terminal, delta: isize) Aim {
    self.adopt(t);
    const place = self.pending orelse return .none;
    const row = if (delta < 0) place.row -| @abs(delta) else place.row +| @abs(delta);
    return self.aim(t, row, 0);
}

/// Sets whether the renderer scrolls to the bottom on output. Set, a pending place is dropped.
pub fn setFollowsOutput(self: *KeepPlace, t: *Terminal, value: bool) void {
    self.follows_output = value;
    if (value) self.cancel(t);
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

/// As a frame is taken or the scroll state read: `resolve` at the time now. When the frame is to be held back,
/// the time to take it again, on the clock of `std.Io.Timestamp.now(io, .awake)`; null to go on with the frame.
/// Inside a synchronized update it is null too: the renderer holds its frames there itself, and the update's end
/// wakes it.
pub fn frame(self: *KeepPlace, t: *Terminal, io: std.Io, cell_offset: *f64) ?i96 {
    if (self.pending == null and t.erased_place == null) return null;
    return self.frameAt(t, std.Io.Timestamp.now(io, .awake).nanoseconds, cell_offset);
}

/// `frame` at a given time.
pub fn frameAt(self: *KeepPlace, t: *Terminal, now_ns: i96, cell_offset: *f64) ?i96 {
    return switch (self.resolve(t, now_ns, cell_offset)) {
        .waiting => |left| if (left) |wait| now_ns + @as(i96, wait) * std.time.ns_per_ms else null,
        .idle, .restored, .dropped => null,
    };
}

/// The milliseconds a renderer waits before it takes a held frame again: until `retry_ns` (from `frame`), and at
/// least one. Asked again later it gives less, so a wait armed again never goes past the time.
pub fn retryDelayMs(retry_ns: i96, now_ns: i96) u64 {
    const left = @divTrunc(retry_ns - now_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    return @intCast(std.math.clamp(left, 1, @as(i96, wait_cap_ms)));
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

    const bar = pages.scrollbar();
    if (bar.len != erased.len) return self.drop();
    const max_row = bar.total -| bar.len;
    const old_max = erased.total - erased.len;

    // The reprint is whole when the synchronized update it came in has ended, and taken for whole when the
    // history has been quiet for the wait, or at the longest wait. Before that the history is still growing:
    // only its top is where it will stay.
    if (bar.total > place.seen_total) {
        place.grew_ns = now_ns;
        place.grown = true;
    }
    place.seen_total = bar.total;
    const waited_ms = msSince(erased.at_ns, now_ns);
    const quiet_ms = msSince(place.grew_ns, now_ns);
    const window = if (place.grown) wait_cap_ms else wait_first_ms;
    const whole = erased.in_update or quiet_ms >= window or waited_ms >= wait_max_ms;

    // By text: the rows hashed were at `offset`; the row wanted is as far from where they are now.
    if (erased.key_len > 0 and max_row > 0) find: {
        const key = erased.key[0..erased.key_len];
        const from_bottom = old_max - erased.offset;
        const anchor = (if (whole)
            findRows(
                pages,
                key,
                .{ erased.offset, if (max_row >= from_bottom) max_row - from_bottom else null },
                search_rows,
                max_row,
            )
        else
            // A count from the bottom of a history half printed points anywhere, and rows that repeat (a
            // separator, a prompt) would be taken for the place there: only rows about as far from the top as
            // they were count yet.
            findRows(pages, key, .{ erased.offset, null }, erased.len, max_row)) orelse break :find;
        const row = if (place.row >= erased.offset)
            @min(anchor + (place.row - erased.offset), max_row)
        else
            anchor -| (erased.offset - place.row);
        // A reprint still coming hasn't yet printed the screen below a row at its end.
        if (row >= max_row and !whole) break :find;
        return self.restore(t, row, max_row, cell_offset);
    }

    // By count, once the reprint is whole.
    if (!whole) return .{ .waiting = @min(window - quiet_ms, wait_max_ms - waited_ms) };
    const above = old_max - place.row;
    if (max_row < above) return self.drop();
    return self.restore(t, max_row - above, max_row, cell_offset);
}

fn msSince(from_ns: i96, now_ns: i96) u64 {
    return @intCast(@max(0, @divTrunc(now_ns - from_ns, std.time.ns_per_ms)));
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

/// The top row of the rows hashing to `key`, of those within `reach` rows of an expected row the one nearest to
/// one. A viewport can't start below `max_row`, so nor can a match.
fn findRows(pages: *const PageList, key: []const u64, expected: [2]?usize, reach: usize, max_row: usize) ?usize {
    var best: ?usize = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (expected) |maybe| {
        const center = maybe orelse continue;
        const first = @min(center -| reach, max_row);
        const last = @min(center +| reach, max_row);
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
    /// The time an erase fed next is noted at.
    clock_ms: i96 = 0,

    fn init(options: Terminal.Options) !Harness {
        return .{ .t = try Terminal.init(testing.io, testing.allocator, options) };
    }

    fn deinit(self: *Harness) void {
        self.t.deinit(testing.allocator);
    }

    fn feed(self: *Harness, bytes: []const u8) void {
        var stream = self.t.vtStream();
        defer stream.deinit();
        const noted = self.t.erased_place != null;
        stream.nextSlice(bytes);
        if (!noted) if (self.t.erased_place) |*erased| {
            erased.at_ns = self.clock_ms * ms;
        };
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

    h.clock_ms = 1000;
    h.feed(erase);
    try testing.expectEqual(Outcome{ .waiting = wait_first_ms }, h.frameAt(1000));
    try h.lines(1, 100);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(1008));
    // The rows are printed, with less than a screen below them: not yet a place a viewport can be.
    h.feed("\r\n");
    try h.lines(101, 125);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(1016));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    h.feed("\r\n");
    try h.lines(126, 200);

    try testing.expectEqual(Outcome.restored, h.frameAt(1024));
    try testing.expectEqual(@as(usize, 120), h.offset());
    try h.expectTop("line 121");
}

test "keep place: an erase with no repaint drops the place at the first row's wait, the viewport at the bottom" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(erase ++ "$ ");
    try testing.expectEqual(Outcome{ .waiting = wait_first_ms }, h.frameAt(0));
    try testing.expectEqual(Outcome{ .waiting = wait_first_ms - 100 }, h.frameAt(100));
    try testing.expectEqual(Outcome.dropped, h.frameAt(wait_first_ms));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expect(h.pending() == null);
    try testing.expectEqual(@as(u32, 0), h.place.restores);
    try testing.expectEqual(Outcome.idle, h.frameAt(wait_first_ms + 1));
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
    try testing.expectEqual(Aim.moved, place.aim(&h.t, 110, 0.5));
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
    try testing.expectEqual(Aim.none, place.aim(&h.t, 100, 0));
}

test "keep place: a scroll to the bottom while pending drops the place" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    const place = &h.place;

    h.feed(update_begin ++ erase);
    try testing.expectEqual(Aim.bottom, place.aim(&h.t, 190, 0));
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

/// Rows `first` up to `end` of a history of numbered lines in which rows 30 to 32 and 106 to 108 are the same
/// three lines, as a separator or a prompt block repeats.
fn blockRows(h: *Harness, first: usize, end: usize) !void {
    var buf: [32]u8 = undefined;
    for (first..end) |row| {
        if (row != first) h.feed("\r\n");
        h.feed(switch (row) {
            30, 106 => "alpha",
            31, 107 => "beta",
            32, 108 => "gamma",
            else => try std.fmt.bufPrint(&buf, "line {d}", .{row + 1}),
        });
    }
}

test "keep place: outside a synchronized update, a repeat of the top rows printed first isn't taken for them" {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = null });
    defer h.deinit();
    try blockRows(&h, 0, 200);
    h.t.scrollViewport(.{ .row = 106 });
    try h.expectTop("alpha");

    // Half printed again: the first block is there, where the count from the bottom of so far would look.
    h.feed(erase);
    try blockRows(&h, 0, 100);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(8));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    h.feed("\r\n");
    try blockRows(&h, 100, 200);

    try testing.expectEqual(Outcome.restored, h.frameAt(16));
    try testing.expectEqual(@as(usize, 106), h.offset());
    try h.expectTop("alpha");
}

test "keep place: once quiet, rows moved by a reprint outside a synchronized update are found from the bottom" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(erase);
    for (0..40) |_| h.feed("earlier\r\n");
    try h.lines(1, 200);
    // The rows are back, 40 further down than a count from the top says: not taken before the reprint is whole.
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(10));
    try testing.expectEqual(Outcome{ .waiting = 1 }, h.frameAt(159));
    try testing.expectEqual(Outcome.restored, h.frameAt(160));
    try h.expectTop("line 121");
    try testing.expectEqual(@as(usize, 160), h.offset());
}

test "keep place: the first row's wait is counted from the erase, whenever the first frame comes" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.clock_ms = 1000;
    h.feed(erase);
    // Nothing looked for 499 ms: one millisecond is left, not 500.
    try testing.expectEqual(Outcome{ .waiting = 1 }, h.frameAt(1000 + wait_first_ms - 1));
    try testing.expectEqual(Outcome.dropped, h.frameAt(1000 + wait_first_ms));

    try h.lines(1, 200);
    h.t.scrollViewport(.{ .row = 120 });
    h.clock_ms = 2000;
    h.feed(erase);
    try testing.expectEqual(Outcome.dropped, h.frameAt(2000 + wait_first_ms + 250));
}

test "keep place: a reprint streamed for longer than the quiet window is waited for until its rows are back" {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = null });
    defer h.deinit();
    try h.lines(1, 800);
    h.t.scrollViewport(.{ .row = 452 });
    h.cell_offset = 0.25;
    try h.expectTop("line 453");

    // 800 rows over 1200 ms, some every 50 ms, with no synchronized update: the place's rows come after 650 ms.
    h.clock_ms = 1000;
    h.feed(erase);
    try testing.expectEqual(Outcome{ .waiting = wait_first_ms }, h.frameAt(1000));
    var printed: usize = 0;
    var restored_at: ?i96 = null;
    for (1..25) |step| {
        const at: i96 = 1000 + 50 * @as(i96, @intCast(step));
        const last = @min(800, step * 34);
        if (printed > 0) h.feed("\r\n");
        try h.lines(printed + 1, last);
        printed = last;
        switch (h.frameAt(at)) {
            .waiting => |left| {
                try testing.expect(restored_at == null);
                try testing.expectEqual(@as(?u64, wait_cap_ms), left);
                try testing.expect(h.t.screens.active.viewportIsBottom());
            },
            .restored => {
                try testing.expect(restored_at == null);
                restored_at = at;
            },
            .idle => try testing.expect(restored_at != null),
            .dropped => return error.PlaceDropped,
        }
    }
    // As soon as the rows and a screen below them were printed, well past the quiet window after the erase.
    try testing.expectEqual(@as(?i96, 1700), restored_at);
    try testing.expectEqual(@as(usize, 452), h.offset());
    try h.expectTop("line 453");
    try testing.expectEqual(@as(f64, 0.25), h.cell_offset);
    try testing.expectEqual(@as(u32, 1), h.place.restores);
}

test "keep place: a reprint that stops short of the place is dropped once it has been quiet, not at the erase's cap" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    h.feed(erase);
    try h.lines(1, 30);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(50));
    h.feed("\r\n");
    try h.lines(31, 60);
    try testing.expectEqual(Outcome{ .waiting = wait_cap_ms }, h.frameAt(100));
    // Nothing more comes. 150 ms after the erase the history had grown 50 ms before: still waited for.
    try testing.expectEqual(Outcome{ .waiting = 100 }, h.frameAt(150));
    try testing.expectEqual(Outcome{ .waiting = 1 }, h.frameAt(249));
    try testing.expectEqual(Outcome.dropped, h.frameAt(250));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expect(h.pending() == null);
    try testing.expectEqual(@as(u32, 0), h.place.restores);
}

test "keep place: a reprint whose first row comes later than the quiet window is still waited for" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    // Through tmux control mode the reprint's first part came 162 ms after the erase: nothing printed yet is
    // not a reprint that has stopped.
    h.clock_ms = 1000;
    h.feed(erase);
    try testing.expectEqual(Outcome{ .waiting = wait_first_ms }, h.frameAt(1000));
    try testing.expectEqual(Outcome{ .waiting = wait_first_ms - 160 }, h.frameAt(1160));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try h.lines(1, 200);

    try testing.expectEqual(Outcome.restored, h.frameAt(1170));
    try testing.expectEqual(@as(usize, 120), h.offset());
    try h.expectTop("line 121");
}

test "keep place: a reprint that never stops growing is decided at the longest wait" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });

    // Rows that aren't the place's, ten every 50 ms, without end.
    h.clock_ms = 1000;
    h.feed(erase);
    var at: i96 = 1050;
    while (at < 1000 + wait_max_ms) : (at += 50) {
        for (0..10) |_| h.feed("other\r\n");
        // Woken again within the quiet window, and never past the longest wait.
        const left: u64 = @intCast(@min(wait_cap_ms, 1000 + wait_max_ms - at));
        try testing.expectEqual(Outcome{ .waiting = left }, h.frameAt(at));
        try testing.expectEqual(@as(?i96, (at + left) * ms), h.place.frameAt(&h.t, at * ms, &h.cell_offset));
    }
    for (0..10) |_| h.feed("other\r\n");
    // Taken for whole though it grew just now: the count above the bottom decides.
    try testing.expectEqual(Outcome.restored, h.frameAt(1000 + wait_max_ms));
    try testing.expectEqual(@as(usize, 70), h.aboveBottom());
    try testing.expect(h.pending() == null);
}

test "keep place: a frame held back says when to take it again, and none is held inside a synchronized update" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    h.clock_ms = 1000;

    // Outside an update: held until the first row's wait, an absolute time however often it is asked.
    h.feed(erase);
    try testing.expectEqual(@as(?i96, 1500 * ms), h.place.frameAt(&h.t, 1000 * ms, &h.cell_offset));
    try testing.expectEqual(@as(?i96, 1500 * ms), h.place.frameAt(&h.t, 1060 * ms, &h.cell_offset));
    try testing.expect(h.pending() != null);
    // Rows back: the frame goes on, at the place.
    try h.lines(1, 200);
    try testing.expectEqual(@as(?i96, null), h.place.frameAt(&h.t, 1070 * ms, &h.cell_offset));
    try testing.expectEqual(@as(usize, 120), h.offset());

    // Inside an update no time is given: the renderer's own check holds the frame, and the place stays.
    h.feed(update_begin ++ erase);
    try testing.expectEqual(@as(?i96, null), h.place.frameAt(&h.t, 1080 * ms, &h.cell_offset));
    try testing.expect(h.pending() != null);
    // With nothing pending the frame goes on.
    try h.lines(1, 200);
    h.feed(update_end);
    try testing.expectEqual(@as(?i96, null), h.place.frameAt(&h.t, 1090 * ms, &h.cell_offset));
    try testing.expectEqual(@as(?i96, null), h.place.frameAt(&h.t, 1100 * ms, &h.cell_offset));
    try testing.expectEqual(@as(u32, 2), h.place.restores);
}

test "keep place: the wait before a held frame is taken again shrinks to the time, and is never none" {
    try testing.expectEqual(@as(u64, 150), retryDelayMs(1150 * ms, 1000 * ms));
    try testing.expectEqual(@as(u64, 90), retryDelayMs(1150 * ms, 1060 * ms));
    // Armed again by some other wake, it still ends at the same time.
    try testing.expectEqual(@as(u64, 1), retryDelayMs(1150 * ms, 1149 * ms + 500_000));
    try testing.expectEqual(@as(u64, 1), retryDelayMs(1150 * ms, 1150 * ms));
    try testing.expectEqual(@as(u64, 1), retryDelayMs(1150 * ms, 9000 * ms));
    try testing.expectEqual(@as(u64, wait_cap_ms), retryDelayMs(9000 * ms, 1000 * ms));
}

test "keep place: a scroll by rows while pending moves the place from where it was" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    h.cell_offset = 0.5;

    h.feed(update_begin ++ erase);
    try testing.expectEqual(Aim.moved, h.place.aimBy(&h.t, -3));
    try testing.expectEqual(@as(usize, 117), h.place.reported(&h.t).?.offset);
    try testing.expectEqual(@as(f64, 0), h.place.reported(&h.t).?.cell_offset);
    try testing.expectEqual(Aim.moved, h.place.aimBy(&h.t, -500));
    try testing.expectEqual(@as(usize, 0), h.place.reported(&h.t).?.offset);
    try testing.expectEqual(Aim.moved, h.place.aimBy(&h.t, 189));
    try testing.expectEqual(Aim.bottom, h.place.aimBy(&h.t, 1));
    try testing.expect(h.pending() == null);
    try testing.expectEqual(Aim.none, h.place.aimBy(&h.t, -1));
}

test "keep place: with the renderer following output no place is kept and none is counted" {
    var h = try numbered();
    defer h.deinit();
    h.t.scrollViewport(.{ .row = 120 });
    h.place.setFollowsOutput(&h.t, true);

    h.feed(update_begin ++ erase);
    try testing.expect(h.pending() == null);
    try testing.expect(h.t.erased_place == null);
    try h.lines(1, 200);
    h.feed(update_end);
    try testing.expectEqual(Outcome.idle, h.frameAt(0));
    try testing.expect(h.t.screens.active.viewportIsBottom());
    try testing.expectEqual(@as(u32, 0), h.place.restores);

    // Set while a place is pending, the place goes.
    h.place.setFollowsOutput(&h.t, false);
    h.t.scrollViewport(.{ .row = 120 });
    h.feed(update_begin ++ erase);
    try testing.expect(h.pending() != null);
    h.place.setFollowsOutput(&h.t, true);
    try testing.expect(h.pending() == null);
}

test "keep place: the rows read for a frame stay within the search's reach" {
    var h = try Harness.init(.{ .cols = 20, .rows = 10, .max_scrollback_bytes = null });
    defer h.deinit();
    try h.lines(1, 3000);
    h.t.scrollViewport(.{ .row = 2000 });

    // 600 rows more at the top and 600 at the bottom: the rows are past the reach of both counts.
    h.feed(update_begin ++ erase);
    for (0..600) |_| h.feed("earlier\r\n");
    try h.lines(1, 3600);
    h.feed(update_end);
    try testing.expectEqual(Outcome.restored, h.frameAt(0));
    // So the count above the bottom decided.
    try testing.expectEqual(@as(usize, 990), h.aboveBottom());
    try h.expectTop("line 2601");
}

test "keep place: a scroll that moves a pending place or drops it at the bottom wakes the renderer" {
    try testing.expect(Aim.moved.changes());
    // Dropped, the held frame is taken now, not when the wait for the place would have ended.
    try testing.expect(Aim.bottom.changes());
    try testing.expect(!Aim.none.changes());
}
