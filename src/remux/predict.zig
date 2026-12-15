//! Local echo prediction for a pane, in the spirit of the idea from the mosh
//! paper (fresh code, no mosh source). When the round trip is long enough to
//! feel, keys the user types on the shell's command line are guessed onto the
//! screen right away, then checked against the real output as it arrives.
//!
//! This file is pure logic. The overlay that draws `guesses()` and the round
//! trip feed for `setRtt` live elsewhere.
//!
//! Epochs: a key the predictor does not understand (`other`: Return, Ctrl,
//! Esc, Tab), or a character whose cell width is not one, clears the guesses
//! and starts a new epoch, since the screen after it is unknowable. A guess
//! the real output contradicts, or one left unconfirmed past its expiry (a
//! password prompt with no output, say), clears every guess and turns
//! prediction off. Each guess carries the time it was typed for that expiry. Typed text is still tracked while off, and the
//! first confirm that shows it echoed with the cursor after it turns
//! prediction back on.

const std = @import("std");
const arrayRepeat = @import("array_repeat.zig").arrayRepeat;
const Allocator = std.mem.Allocator;
const unicode = @import("../unicode/main.zig");

/// Below this round trip the echo arrives fast enough that guessing only adds
/// flicker.
pub const prediction_min_rtt_ms: u32 = 30;

/// A guess unconfirmed for longer than 2 x RTT plus this margin counts as
/// a mismatch: the echo is not coming (a password prompt with no output).
pub const expiry_margin_ms: u64 = 50;

pub const Key = union(enum) { char: u21, backspace, left, right, other };

pub const Context = struct {
    alternate_screen: bool,
    cursor_row: u16,
    cursor_col: u16,
    cols: u16,
};

pub const ScreenView = struct {
    alternate_screen: bool,
    cursor_row: u16,
    cursor_col: u16,
    cellAt: *const fn (*const anyopaque, row: u16, col: u16) u21,
    ctx: *const anyopaque,
};

pub const Guess = struct { row: u16, col: u16, char: u21 };

pub const Cursor = struct { row: u16, col: u16 };

pub const Predictor = struct {
    alloc: Allocator,
    /// The typed text not yet seen in the real output, in typing order.
    /// While prediction is off these are tentative and not shown.
    items: std.ArrayList(Guess) = .empty,
    /// When each entry of `items` was typed, in milliseconds.
    born_ms: std.ArrayList(u64) = .empty,
    epoch: u32 = 0,
    /// Where the cursor will be once the typed keys are echoed. Null when
    /// nothing is pending, so the real cursor is the best guess.
    predicted: ?Cursor = null,
    /// The predicted cursor sits before the end of the typed text (after a
    /// left arrow). A character typed there inserts, which shifts cells this
    /// predictor cannot see, so it does not guess.
    mid_line: bool = false,
    /// Off after a mismatch, until echo is seen again.
    enabled: bool = true,
    rtt_ms: u32 = 0,

    pub fn init(alloc: Allocator) Predictor {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Predictor) void {
        self.items.deinit(self.alloc);
        self.born_ms.deinit(self.alloc);
        self.* = undefined;
    }

    /// A key the user typed for this pane. Returns whether a guess was made.
    pub fn typed(self: *Predictor, key: Key, ctx: Context, now_ms: u64) bool {
        if (ctx.alternate_screen) {
            self.newEpoch();
            return false;
        }

        const at: Cursor = self.predicted orelse .{
            .row = ctx.cursor_row,
            .col = ctx.cursor_col,
        };

        switch (key) {
            .other => {
                self.newEpoch();
                return false;
            },

            .char => |c| {
                if (self.mid_line or at.col + 1 >= ctx.cols or
                    unicode.codepointWidth(c) != 1)
                {
                    // Insert, wrap, or a cell width other than one: the
                    // screen after this is unknown.
                    self.newEpoch();
                    return false;
                }
                self.items.append(self.alloc, .{
                    .row = at.row,
                    .col = at.col,
                    .char = c,
                }) catch {
                    self.newEpoch();
                    return false;
                };
                self.born_ms.append(self.alloc, now_ms) catch {
                    _ = self.items.pop();
                    self.newEpoch();
                    return false;
                };
                self.predicted = .{ .row = at.row, .col = at.col + 1 };
                return self.showing();
            },

            .backspace => {
                // Only typed text we are still guessing can be taken back.
                const last = self.lastGuess() orelse {
                    self.newEpoch();
                    return false;
                };
                if (self.mid_line or last.row != at.row or last.col + 1 != at.col) {
                    self.newEpoch();
                    return false;
                }
                _ = self.items.pop();
                _ = self.born_ms.pop();
                self.predicted = .{ .row = last.row, .col = last.col };
                if (self.items.items.len == 0) self.predicted = null;
                return self.showing();
            },

            .left => {
                // Only back over text we typed, never into the prompt.
                const first = self.firstGuess() orelse {
                    self.newEpoch();
                    return false;
                };
                if (!self.showing() or first.row != at.row or at.col <= first.col) {
                    self.newEpoch();
                    return false;
                }
                self.predicted = .{ .row = at.row, .col = at.col - 1 };
                self.mid_line = true;
                return true;
            },

            .right => {
                // Only over text we typed; past it the shell keeps still.
                const last = self.lastGuess() orelse return false;
                if (!self.showing() or !self.mid_line or last.row != at.row or at.col > last.col) {
                    return false;
                }
                self.predicted = .{ .row = at.row, .col = at.col + 1 };
                if (at.col + 1 > last.col) self.mid_line = false;
                return true;
            },
        }
    }

    /// After each batch of real output is applied to the pane.
    pub fn confirm(self: *Predictor, screen: ScreenView) void {
        if (screen.alternate_screen) {
            self.newEpoch();
            return;
        }

        const cursor_at: Cursor = .{
            .row = screen.cursor_row,
            .col = screen.cursor_col,
        };

        var echoed_upto: ?Cursor = null;
        var i: usize = 0;
        while (i < self.items.items.len) {
            const g = self.items.items[i];
            const cell = screen.cellAt(screen.ctx, g.row, g.col);
            if (cell == g.char) {
                echoed_upto = .{ .row = g.row, .col = g.col + 1 };
                _ = self.items.orderedRemove(i);
                _ = self.born_ms.orderedRemove(i);
                continue;
            }

            // Still in flight if the cursor has not reached past it and
            // nothing else was drawn there.
            const passed = before(g, cursor_at);
            const overdrawn = cell != ' ' and cell != 0;
            if (passed or overdrawn) {
                self.mismatch();
                return;
            }
            i += 1;
        }

        // Echo seen again: the cursor sits after text the user typed.
        if (echoed_upto) |e| {
            if (!self.enabled and !cursorBefore(cursor_at, e)) self.enabled = true;
        }

        if (self.items.items.len == 0) {
            self.predicted = null;
            self.mid_line = false;
        }
    }

    /// Call periodically. A guess older than 2 x RTT plus the margin is
    /// treated as a mismatch, so an unechoed password never stays drawn.
    pub fn expire(self: *Predictor, now_ms: u64) void {
        const limit = 2 * @as(u64, self.rtt_ms) + expiry_margin_ms;
        for (self.born_ms.items) |born| {
            if (now_ms -| born > limit) {
                self.mismatch();
                return;
            }
        }
    }

    pub fn reset(self: *Predictor) void {
        self.newEpoch();
        self.enabled = true;
    }

    /// The guesses to draw, for the overlay.
    pub fn guesses(self: *const Predictor) []const Guess {
        if (!self.showing()) return &.{};
        return self.items.items;
    }

    /// Where the cursor should be drawn, or null to draw the real one.
    pub fn cursor(self: *const Predictor) ?Cursor {
        if (!self.showing()) return null;
        return self.predicted;
    }

    pub fn setRtt(self: *Predictor, rtt_ms: u32) void {
        self.rtt_ms = rtt_ms;
    }

    fn showing(self: *const Predictor) bool {
        return self.enabled and self.rtt_ms >= prediction_min_rtt_ms;
    }

    fn firstGuess(self: *const Predictor) ?Guess {
        if (self.items.items.len == 0) return null;
        return self.items.items[0];
    }

    fn lastGuess(self: *const Predictor) ?Guess {
        if (self.items.items.len == 0) return null;
        return self.items.items[self.items.items.len - 1];
    }

    fn newEpoch(self: *Predictor) void {
        self.items.clearRetainingCapacity();
        self.born_ms.clearRetainingCapacity();
        self.predicted = null;
        self.mid_line = false;
        self.epoch +%= 1;
    }

    fn mismatch(self: *Predictor) void {
        self.newEpoch();
        self.enabled = false;
    }
};

/// The guesses a renderer draws, copied out of a `Predictor` by whoever owns
/// it and read by the renderer under the terminal's lock. Fixed size, so
/// publishing never allocates; guesses past `capacity` are not drawn.
pub const Overlay = struct {
    pub const capacity = 256;

    items: [capacity]Guess = undefined,
    len: u16 = 0,
    cursor: ?Cursor = null,
    /// Changes whenever what is drawn changes.
    generation: u64 = 0,

    pub fn slice(self: *const Overlay) []const Guess {
        return self.items[0..self.len];
    }

    /// Copy what `predictor` shows. Returns whether it changed.
    pub fn publish(self: *Overlay, predictor: *const Predictor) bool {
        const shown = predictor.guesses();
        const n: u16 = @intCast(@min(shown.len, capacity));
        const next_cursor = predictor.cursor();
        if (n == self.len and std.meta.eql(next_cursor, self.cursor) and
            same(shown[0..n], self.slice())) return false;
        @memcpy(self.items[0..n], shown[0..n]);
        self.len = n;
        self.cursor = next_cursor;
        self.generation +%= 1;
        return true;
    }

    fn same(a: []const Guess, b: []const Guess) bool {
        for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    pub fn clear(self: *Overlay) bool {
        if (self.len == 0 and self.cursor == null) return false;
        self.len = 0;
        self.cursor = null;
        self.generation +%= 1;
        return true;
    }
};

/// Whether the guess cell lies strictly before the cursor in reading order,
/// meaning output has moved the cursor past it.
fn before(g: Guess, c: Cursor) bool {
    if (g.row != c.row) return g.row < c.row;
    return g.col < c.col;
}

fn cursorBefore(a: Cursor, b: Cursor) bool {
    if (a.row != b.row) return a.row < b.row;
    return a.col < b.col;
}

// Tests

const testing = std.testing;

/// A fake pane screen for tests: a small grid of codepoints and a cursor.
const FakeScreen = struct {
    cells: [4][20]u21 = arrayRepeat([_][20]u21{arrayRepeat([_]u21{' '}, 20)}, 4),
    row: u16 = 0,
    col: u16 = 0,
    alt: bool = false,

    fn cellAt(ctx: *const anyopaque, row: u16, col: u16) u21 {
        const self: *const FakeScreen = @ptrCast(@alignCast(ctx));
        return self.cells[row][col];
    }

    fn write(self: *FakeScreen, text: []const u8) void {
        for (text) |c| {
            self.cells[self.row][self.col] = c;
            self.col += 1;
        }
    }

    fn view(self: *const FakeScreen) ScreenView {
        return .{
            .alternate_screen = self.alt,
            .cursor_row = self.row,
            .cursor_col = self.col,
            .cellAt = cellAt,
            .ctx = self,
        };
    }

    fn context(self: *const FakeScreen) Context {
        return .{
            .alternate_screen = self.alt,
            .cursor_row = self.row,
            .cursor_col = self.col,
            .cols = 20,
        };
    }
};

fn testPredictor() Predictor {
    var p = Predictor.init(testing.allocator);
    p.setRtt(100);
    return p;
}

test "predict echo appears and confirms" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ");

    try testing.expect(p.typed(.{ .char = 'l' }, s.context(), 0));
    try testing.expect(p.typed(.{ .char = 's' }, s.context(), 0));
    try testing.expectEqualSlices(Guess, &.{
        .{ .row = 0, .col = 2, .char = 'l' },
        .{ .row = 0, .col = 3, .char = 's' },
    }, p.guesses());

    // Only the first echo has arrived so far.
    s.write("l");
    p.confirm(s.view());
    try testing.expectEqualSlices(Guess, &.{
        .{ .row = 0, .col = 3, .char = 's' },
    }, p.guesses());

    s.write("s");
    p.confirm(s.view());
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict off on alternate screen" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{ .alt = true };
    try testing.expect(!p.typed(.{ .char = 'j' }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict clears on switch to alternate" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ");
    try testing.expect(p.typed(.{ .char = 'v' }, s.context(), 0));
    try testing.expect(p.typed(.{ .char = 'i' }, s.context(), 0));

    // An editor took the screen before the echo was drawn.
    s.alt = true;
    p.confirm(s.view());
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict disables after mismatch until echo seen" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("Password: ");

    try testing.expect(p.typed(.{ .char = 'h' }, s.context(), 0));
    try testing.expect(p.typed(.{ .char = 'u' }, s.context(), 0));

    // Output arrives (the prompt redraws), but the typed text never shows.
    s.row = 1;
    s.col = 0;
    s.write("Sorry, try again.");
    p.confirm(s.view());
    try testing.expectEqual(@as(usize, 0), p.guesses().len);

    // Still at a password prompt: no guesses.
    s.row = 2;
    s.col = 0;
    s.write("Password: ");
    p.confirm(s.view());
    try testing.expect(!p.typed(.{ .char = 'x' }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);

    // Re-disable, then show echoed text: prediction comes back.
    var q = testPredictor();
    defer q.deinit();
    var t: FakeScreen = .{};
    t.write("Password: ");
    try testing.expect(q.typed(.{ .char = 'a' }, t.context(), 0));
    t.row = 1;
    t.col = 0;
    t.write("Sorry.");
    q.confirm(t.view());
    t.row = 2;
    t.col = 0;
    t.write("$ ");
    try testing.expect(!q.typed(.{ .char = 'l' }, t.context(), 0));
    t.write("l");
    q.confirm(t.view());
    try testing.expect(q.typed(.{ .char = 's' }, t.context(), 0));
    try testing.expectEqualSlices(Guess, &.{
        .{ .row = 2, .col = 3, .char = 's' },
    }, q.guesses());
}

test "predict skips when rtt short" {
    var p = Predictor.init(testing.allocator);
    defer p.deinit();
    p.setRtt(20);
    var s: FakeScreen = .{};
    try testing.expect(!p.typed(.{ .char = 'a' }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);

    p.setRtt(prediction_min_rtt_ms);
    try testing.expect(p.typed(.{ .char = 'a' }, s.context(), 0));
}

test "predict backspace and arrows on current line" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ");

    try testing.expect(p.typed(.{ .char = 'a' }, s.context(), 0));
    try testing.expect(p.typed(.{ .char = 'b' }, s.context(), 0));
    try testing.expect(p.typed(.{ .backspace = {} }, s.context(), 0));
    try testing.expectEqualSlices(Guess, &.{
        .{ .row = 0, .col = 2, .char = 'a' },
    }, p.guesses());
    try testing.expectEqual(Cursor{ .row = 0, .col = 3 }, p.cursor().?);

    // Left and right move the predicted cursor within the line.
    try testing.expect(p.typed(.{ .left = {} }, s.context(), 0));
    try testing.expectEqual(Cursor{ .row = 0, .col = 2 }, p.cursor().?);
    try testing.expect(p.typed(.{ .right = {} }, s.context(), 0));
    try testing.expectEqual(Cursor{ .row = 0, .col = 3 }, p.cursor().?);

    // Right past the end of the typed text is not predicted.
    try testing.expect(!p.typed(.{ .right = {} }, s.context(), 0));

    // Left at column zero is not predicted.
    var q = testPredictor();
    defer q.deinit();
    const t: FakeScreen = .{};
    try testing.expect(!q.typed(.{ .left = {} }, t.context(), 0));

    // Other keys clear the guesses and start a new epoch.
    try testing.expect(!p.typed(.{ .other = {} }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict stops at line end" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.col = 18;
    try testing.expect(p.typed(.{ .char = 'a' }, s.context(), 0));
    // The guess would land at col 19 == cols - 1.
    try testing.expect(!p.typed(.{ .char = 'b' }, s.context(), 0));
    s.col = 19;
    var q = testPredictor();
    defer q.deinit();
    try testing.expect(!q.typed(.{ .char = 'b' }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), q.guesses().len);
}

test "password prompt hides guesses after expiry" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("Password: ");
    try testing.expect(p.typed(.{ .char = 'h' }, s.context(), 1000));
    try testing.expect(p.typed(.{ .char = 'u' }, s.context(), 1010));

    // Not yet old enough: 2 x 100 ms + margin.
    p.expire(1000 + 2 * 100 + expiry_margin_ms);
    try testing.expectEqual(@as(usize, 2), p.guesses().len);

    // No output ever arrives.
    p.expire(1000 + 2 * 100 + expiry_margin_ms + 1);
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
    try testing.expect(p.cursor() == null);

    // Still off: more typing is not shown.
    try testing.expect(!p.typed(.{ .char = 'n' }, s.context(), 1500));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict left needs typed text" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ");

    // Nothing typed: left would move into the prompt.
    try testing.expect(!p.typed(.{ .left = {} }, s.context(), 0));
    try testing.expect(p.cursor() == null);

    try testing.expect(p.typed(.{ .char = 'a' }, s.context(), 0));
    try testing.expect(p.typed(.{ .left = {} }, s.context(), 0));
    try testing.expectEqual(Cursor{ .row = 0, .col = 2 }, p.cursor().?);

    // At the first guess's column: no further left.
    try testing.expect(!p.typed(.{ .left = {} }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict skips wide and combining characters" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ");
    try testing.expect(p.typed(.{ .char = 'a' }, s.context(), 0));
    // A wide CJK character clears and makes no guess.
    try testing.expect(!p.typed(.{ .char = 0x4E2D }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
    // A combining acute accent too.
    try testing.expect(!p.typed(.{ .char = 0x0301 }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict mismatch when a glyph is drawn over the guess" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("Password: ");
    try testing.expect(p.typed(.{ .char = 'h' }, s.context(), 0));
    // The program draws a mask over the cell and leaves the cursor in place.
    s.cells[0][10] = '*';
    p.confirm(s.view());
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
    try testing.expect(!p.typed(.{ .char = 'u' }, s.context(), 0));
}

test "predict refuses a char after a left arrow" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ");
    try testing.expect(p.typed(.{ .char = 'a' }, s.context(), 0));
    try testing.expect(p.typed(.{ .char = 'b' }, s.context(), 0));
    try testing.expect(p.typed(.{ .left = {} }, s.context(), 0));
    try testing.expect(!p.typed(.{ .char = 'x' }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
}

test "predict refuses backspace with nothing pending" {
    var p = testPredictor();
    defer p.deinit();
    var s: FakeScreen = .{};
    s.write("$ ls");
    try testing.expect(!p.typed(.{ .backspace = {} }, s.context(), 0));
    try testing.expectEqual(@as(usize, 0), p.guesses().len);
    try testing.expect(p.cursor() == null);
}

test "predict overlay publishes only changes" {
    var p = Predictor.init(testing.allocator);
    defer p.deinit();
    p.setRtt(200);
    var overlay: Overlay = .{};
    try testing.expect(!overlay.publish(&p));
    const ctx: Context = .{ .alternate_screen = false, .cursor_row = 0, .cursor_col = 2, .cols = 20 };
    try testing.expect(p.typed(.{ .char = 'a' }, ctx, 0));
    try testing.expect(overlay.publish(&p));
    try testing.expectEqual(1, overlay.slice().len);
    try testing.expectEqual(Cursor{ .row = 0, .col = 3 }, overlay.cursor.?);
    try testing.expect(!overlay.publish(&p));
    try testing.expect(overlay.clear());
    try testing.expect(!overlay.clear());
}
