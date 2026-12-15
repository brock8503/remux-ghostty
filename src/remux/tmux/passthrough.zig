//! Unwraps tmux passthrough sequences in a pane's output.
//!
//! Programs running inside tmux wrap sequences meant for the outer terminal
//! (Kitty graphics, for example) as `ESC P tmux; <inner> ESC \`, doubling
//! every ESC in `<inner>`. A control-mode client receives a pane's output
//! as the program wrote it, so the wrapper reaches the pane's parser, which
//! ignores it. `Unwrapper` strips the wrapper and undoubles the ESCs, so the
//! inner sequence runs as if the program had written it directly.
//!
//! The inner bytes go through the same parser as any other pane output, so
//! a program can do nothing through passthrough that it could not already do
//! by writing the sequence unwrapped.

const std = @import("std");
const testing = std.testing;

const esc = 0x1b;
const prefix = "Ptmux;";

pub const Unwrapper = struct {
    state: State = .ground,
    /// How much of `prefix` has matched after an ESC in ground.
    matched: u8 = 0,
    /// What the pane's passthroughs have done, for diagnostics.
    stats: Stats = .{},

    pub const Stats = struct {
        /// Passthroughs started and ended.
        begins: u32 = 0,
        ends: u32 = 0,
        /// A lone ESC inside a passthrough (another sequence's, not a doubled
        /// one or the terminator): the inner sequence it lands in gets the
        /// other sequence's bytes as data, so an image upload is garbled.
        foreign_escapes: u32 = 0,
        /// Up to 32 bytes of output around the first foreign ESC: what broke
        /// in, for diagnostics.
        first_break: [32]u8 = undefined,
        first_break_len: u8 = 0,

        /// The bytes around the first foreign ESC.
        pub fn firstBreak(self: *const Stats) []const u8 {
            return self.first_break[0..self.first_break_len];
        }

        fn noteBreak(self: *Stats, data: []const u8, at: usize) void {
            self.foreign_escapes +|= 1;
            if (self.foreign_escapes != 1) return;
            const start = at -| 16;
            const end = @min(data.len, start + self.first_break.len);
            @memcpy(self.first_break[0 .. end - start], data[start..end]);
            self.first_break_len = @intCast(end - start);
        }
    };

    /// Whether a passthrough is open: its data so far is unwrapped and the
    /// rest is still to come.
    pub fn isInside(self: *const Unwrapper) bool {
        return self.state == .inner or self.state == .inner_esc;
    }

    /// Back to ground for a fresh start of the pane's output, keeping the
    /// counts.
    pub fn reset(self: *Unwrapper) void {
        self.state = .ground;
        self.matched = 0;
    }

    const State = enum { ground, prefix, inner, inner_esc };

    /// Feed `data`, calling `emit(ctx, bytes)` with the bytes to parse.
    pub fn feed(
        self: *Unwrapper,
        data: []const u8,
        ctx: anytype,
        comptime emit: fn (@TypeOf(ctx), []const u8) void,
    ) void {
        self.feedEnds(data, ctx, emit, null);
    }

    /// As `feed`, also calling `ended(ctx)` as each passthrough ends, after
    /// the last of its bytes.
    pub fn feedEnds(
        self: *Unwrapper,
        data: []const u8,
        ctx: anytype,
        comptime emit: fn (@TypeOf(ctx), []const u8) void,
        comptime ended: ?fn (@TypeOf(ctx)) void,
    ) void {
        var i: usize = 0;
        while (i < data.len) {
            switch (self.state) {
                .ground => {
                    const start = i;
                    while (i < data.len and data[i] != esc) i += 1;
                    if (i > start) emit(ctx, data[start..i]);
                    if (i < data.len) {
                        self.state = .prefix;
                        self.matched = 0;
                        i += 1;
                    }
                },
                .prefix => {
                    const c = data[i];
                    if (c == prefix[self.matched]) {
                        self.matched += 1;
                        i += 1;
                        if (self.matched == prefix.len) {
                            self.state = .inner;
                            self.stats.begins +|= 1;
                        }
                    } else {
                        // Not a passthrough: give back what was held and
                        // read this byte again in ground.
                        emit(ctx, &.{esc});
                        if (self.matched > 0) emit(ctx, prefix[0..self.matched]);
                        self.state = .ground;
                    }
                },
                .inner => {
                    const start = i;
                    while (i < data.len and data[i] != esc) i += 1;
                    if (i > start) emit(ctx, data[start..i]);
                    if (i < data.len) {
                        self.state = .inner_esc;
                        i += 1;
                    }
                },
                .inner_esc => {
                    const c = data[i];
                    i += 1;
                    switch (c) {
                        esc => {
                            emit(ctx, &.{esc});
                            self.state = .inner;
                        },
                        '\\' => {
                            self.state = .ground;
                            self.stats.ends +|= 1;
                            if (ended) |f| f(ctx);
                        },
                        else => {
                            // A lone ESC, another program's sequence
                            // landing inside this one. tmux drops the ESC
                            // and keeps the byte as passthrough data, so
                            // the inner sequence goes on (its data now
                            // garbled) and nothing after the break shows
                            // as text. Do the same.
                            self.stats.noteBreak(data, i - 1);
                            emit(ctx, &.{c});
                            self.state = .inner;
                        },
                    }
                },
            }
        }
    }
};

const Collect = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    fn emit(self: *Collect, bytes: []const u8) void {
        self.out.appendSlice(testing.allocator, bytes) catch @panic("OOM");
    }
};

fn expectUnwrap(chunks: []const []const u8, expected: []const u8) !void {
    var u: Unwrapper = .{};
    var c: Collect = .{};
    defer c.out.deinit(testing.allocator);
    for (chunks) |chunk| u.feed(chunk, &c, Collect.emit);
    try testing.expectEqualStrings(expected, c.out.items);
}

test "passthrough unwraps and undoubles ESC" {
    try expectUnwrap(&.{"a\x1bPtmux;\x1b\x1b_Gx\x1b\x1b\\\x1b\\b"}, "a\x1b_Gx\x1b\\b");
}

test "passthrough split at every byte" {
    const input = "a\x1bPtmux;\x1b\x1b_Gx\x1b\x1b\\\x1b\\b";
    var chunks: [input.len][]const u8 = undefined;
    for (0..input.len) |i| chunks[i] = input[i..][0..1];
    try expectUnwrap(&chunks, "a\x1b_Gx\x1b\\b");
}

test "other escapes pass through unchanged" {
    try expectUnwrap(&.{"\x1b[2J\x1bP1q#0\x1b\\\x1bPtmuX"}, "\x1b[2J\x1bP1q#0\x1b\\\x1bPtmuX");
    try expectUnwrap(&.{ "\x1bPtm", "x" }, "\x1bPtmx");
}

test "a lone ESC inside a passthrough is dropped, as tmux drops it" {
    // tmux keeps the byte after a lone ESC as passthrough data and drops the ESC, so the inner sequence goes on.
    try expectUnwrap(&.{"\x1bPtmux;\x1b\x1b_Gab\x1b[31mcd\x1b\x1b\\\x1b\\e"}, "\x1b_Gab[31mcd\x1b\\e");
}

test "passthrough counts begins, ends and foreign escapes" {
    var u: Unwrapper = .{};
    var c: Collect = .{};
    defer c.out.deinit(testing.allocator);
    u.feed("\x1bPtmux;\x1b\x1b_Gx\x1b\x1b\\\x1b\\", &c, Collect.emit);
    try testing.expectEqual(@as(u32, 1), u.stats.begins);
    try testing.expectEqual(@as(u32, 1), u.stats.ends);
    try testing.expectEqual(@as(u32, 0), u.stats.foreign_escapes);
    try testing.expect(!u.isInside());

    u.feed("\x1bPtmux;\x1b\x1b_Gab", &c, Collect.emit);
    try testing.expect(u.isInside());
    // Another program's sequence lands inside the open passthrough.
    u.feed("\x1b[2K", &c, Collect.emit);
    try testing.expectEqual(@as(u32, 1), u.stats.foreign_escapes);
    try testing.expectEqualStrings("\x1b[2K", u.stats.firstBreak());

    u.reset();
    try testing.expect(!u.isInside());
    try testing.expectEqual(@as(u32, 2), u.stats.begins);
}
