//! `a ** n` from before Zig 0.17, which removed the operator: `a` (an array,
//! or a pointer to one such as a string literal) repeated `n` times.

const std = @import("std");

pub fn Repeated(comptime T: type, comptime n: usize) type {
    const Array = switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
    const info = @typeInfo(Array).array;
    return [info.len * n]info.child;
}

pub fn arrayRepeat(a: anytype, comptime n: usize) Repeated(@TypeOf(a), n) {
    @setEvalBranchQuota(100_000);
    const array = switch (@typeInfo(@TypeOf(a))) {
        .pointer => a.*,
        else => a,
    };
    var out: Repeated(@TypeOf(a), n) = undefined;
    for (0..n) |i| {
        for (array, 0..) |item, j| out[i * array.len + j] = item;
    }
    return out;
}

test "arrayRepeat repeats a string and an array" {
    const testing = std.testing;
    try testing.expectEqualStrings("abab", &arrayRepeat("ab", 2));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 1, 2, 1, 2 }, &arrayRepeat([_]u8{ 1, 2 }, 3));
}
