//! This structure caches the shaped cells for a given text run.
//!
//! At one point, shaping was the most expensive part of rendering text
//! (accounting for 96% of frame time on my machine). To speed it up, this
//! was introduced so that shaping results can be cached depending on the
//! run.
//!
//! The cache key is the text run. The text run builds its own hash value
//! based on the font, style, codepoint, etc. This just utilizes the hash that
//! the text run provides.
pub const Cache = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const font = @import("../main.zig");
const CacheTable = @import("../../datastruct/main.zig").CacheTable;

const log = std.log.scoped(.font_shaper_cache);

/// Context for cache table.
const CellCacheTableContext = struct {
    pub fn hash(self: *const CellCacheTableContext, key: u64) u64 {
        _ = self;
        return key;
    }
    pub fn eql(self: *const CellCacheTableContext, a: u64, b: u64) bool {
        _ = self;
        return a == b;
    }
};

/// Cache table for run hash -> shaped cells.
const CellCacheTable = CacheTable(
    u64,
    []font.shape.Cell,
    CellCacheTableContext,

    // 16,384 runs: a full redraw reprints a transcript of a few thousand rows
    // whose text was shaped before the clear, and each row is usually one or
    // a few runs, so a reprint mostly hits the cache instead of reshaping
    // through CoreText. About 400 KB, allocated on the first put.
    2048,
    // 8 items per bucket to give decent resiliency to important runs.
    8,
);

/// The cache table of shaped cells; null until the first put. The table is
/// too large to pass by value or keep on a thread's stack.
map: ?*CellCacheTable = null,

pub fn init() Cache {
    return .{};
}

pub fn deinit(self: *Cache, alloc: Allocator) void {
    self.clear(alloc);
    if (self.map) |map| alloc.destroy(map);
    self.map = null;
}

/// Get the shaped cells for the given text run,
/// or null if they are not in the cache.
pub fn get(self: *Cache, run: font.shape.TextRun) ?[]const font.shape.Cell {
    const map = self.map orelse return null;
    return map.get(run.hash);
}

/// Insert the shaped cells for the given text run into the cache.
///
/// The cells will be duplicated.
pub fn put(
    self: *Cache,
    alloc: Allocator,
    run: font.shape.TextRun,
    cells: []const font.shape.Cell,
) Allocator.Error!void {
    const map = self.map orelse map: {
        const map = try alloc.create(CellCacheTable);
        map.* = .{ .context = .{} };
        self.map = map;
        break :map map;
    };
    const copy = try alloc.dupe(font.shape.Cell, cells);
    const evicted = map.put(run.hash, copy);
    if (evicted) |kv| {
        alloc.free(kv.value);
    }
}

fn clear(self: *Cache, alloc: Allocator) void {
    const map = self.map orelse return;
    for (map.buckets, map.lengths) |b, l| {
        for (b[0..l]) |kv| {
            alloc.free(kv.value);
        }
    }
    map.clear();
}

test Cache {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c = Cache.init();
    defer c.deinit(alloc);

    var run: font.shape.TextRun = undefined;
    run.hash = 1;
    try testing.expect(c.get(run) == null);
    try c.put(alloc, run, &.{
        .{ .x = 0, .glyph_index = 0 },
        .{ .x = 1, .glyph_index = 1 },
    });

    const actual = c.get(run).?;
    try testing.expect(actual.len == 2);
}

test "a reprint of 4000 rows stays cached" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c = Cache.init();
    defer c.deinit(alloc);

    // Run hashes are well mixed; stand in with a multiplicative hash.
    var run: font.shape.TextRun = undefined;
    for (0..4000) |i| {
        run.hash = @as(u64, i +% 1) *% 0x9E3779B97F4A7C15;
        try c.put(alloc, run, &.{.{ .x = 0, .glyph_index = @intCast(i) }});
    }
    var hits: usize = 0;
    for (0..4000) |i| {
        run.hash = @as(u64, i +% 1) *% 0x9E3779B97F4A7C15;
        if (c.get(run) != null) hits += 1;
    }
    try testing.expect(hits >= 3960);
}

test "an empty cache allocates nothing" {
    const testing = std.testing;
    var c = Cache.init();
    defer c.deinit(testing.allocator);
    var run: font.shape.TextRun = undefined;
    run.hash = 7;
    try testing.expect(c.get(run) == null);
    try testing.expect(c.map == null);
}
