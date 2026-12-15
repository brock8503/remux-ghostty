//! Decides when a renderer wakeup renders: at once, or after the rest of a
//! minimum frame interval. During a burst of output (a tmux pane reprinting
//! its history sends hundreds of wakeups a second) this caps frame updates at
//! one per interval, and each update covers every row dirtied since the last
//! one. A wakeup after a quiet interval renders at once, so typed echo isn't
//! delayed.
const std = @import("std");
const testing = std.testing;

pub const Decision = union(enum) {
    /// Render now.
    now,
    /// Render after this many milliseconds; arm the coalescing timer.
    after_ms: u64,
    /// A coalesced render is already pending; it will cover this wakeup.
    pending,
};

/// `now_ms` and `last_render_ms` come from the same monotonic clock.
/// `interval_ms` zero renders on every wakeup, as before.
pub fn decide(
    now_ms: i64,
    last_render_ms: ?i64,
    interval_ms: u32,
    timer_pending: bool,
) Decision {
    if (timer_pending) return .pending;
    if (interval_ms == 0) return .now;
    const last = last_render_ms orelse return .now;
    const elapsed = now_ms - last;
    if (elapsed < 0 or elapsed >= interval_ms) return .now;
    return .{ .after_ms = @intCast(@as(i64, interval_ms) - elapsed) };
}

test "a wakeup after a quiet interval renders at once" {
    try testing.expectEqual(Decision.now, decide(100, null, 8, false));
    try testing.expectEqual(Decision.now, decide(100, 80, 8, false));
    try testing.expectEqual(Decision.now, decide(100, 92, 8, false));
}

test "a wakeup inside the interval waits for its rest" {
    try testing.expectEqual(Decision{ .after_ms = 5 }, decide(103, 100, 8, false));
    try testing.expectEqual(Decision.pending, decide(104, 100, 8, true));
}

test "interval zero keeps rendering on every wakeup" {
    try testing.expectEqual(Decision.now, decide(101, 100, 0, false));
}

test "a clock that went backwards renders at once" {
    try testing.expectEqual(Decision.now, decide(90, 100, 8, false));
}

test "100 wakeups in 10 ms render at most 3 times" {
    var renders: usize = 0;
    var last: ?i64 = null;
    var timer_at: ?i64 = null;
    var wakeup: usize = 0;
    var t: i64 = 1_000;
    while (t <= 1_010) : (t += 1) {
        // The coalescing timer fires before the wakeups of its millisecond.
        if (timer_at) |at| if (t >= at) {
            renders += 1;
            last = t;
            timer_at = null;
        };
        var i: usize = 0;
        while (i < 10 and wakeup < 100) : (i += 1) {
            wakeup += 1;
            switch (decide(t, last, 8, timer_at != null)) {
                .now => {
                    renders += 1;
                    last = t;
                },
                .after_ms => |ms| timer_at = t + @as(i64, @intCast(ms)),
                .pending => {},
            }
        }
    }
    if (timer_at != null) renders += 1;
    try testing.expectEqual(@as(usize, 100), wakeup);
    try testing.expect(renders <= 3);
    try testing.expect(renders >= 2);
}
