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

    const State = enum { ground, prefix, inner, inner_esc };

    /// Feed `data`, calling `emit(ctx, bytes)` with the bytes to parse.
    pub fn feed(
        self: *Unwrapper,
        data: []const u8,
        ctx: anytype,
        comptime emit: fn (@TypeOf(ctx), []const u8) void,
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
                        if (self.matched == prefix.len) self.state = .inner;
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
                        '\\' => self.state = .ground,
                        else => {
                            // A lone ESC tmux would also pass on.
                            emit(ctx, &.{ esc, c });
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
