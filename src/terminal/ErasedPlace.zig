//! Where the primary screen's viewport was when the history under it was erased.
//!
//! Erasing the scrollback (`ESC[3J`) takes the rows a viewport up in the history was pinned to, so the viewport
//! falls to the bottom, and rows a program prints again afterwards are new rows. This is the record of the place
//! lost, noted as the erase starts: how far the viewport was from the top and the bottom, and a hash of the text
//! of its top rows. The terminal only notes it; whoever shows the terminal may read it, put the viewport back
//! when the rows are printed again, and clear it. No row text is kept.

const ErasedPlace = @This();

const std = @import("std");
const size = @import("size.zig");
const PageList = @import("PageList.zig");
const Terminal = @import("Terminal.zig");

/// The viewport's top rows whose text is hashed.
pub const key_rows = 3;

/// Fewer characters than this in those rows say too little to find them by.
const min_key_chars = 4;

cols: size.CellCountInt,
rows: size.CellCountInt,
/// The scrollbar as the erase started.
total: usize,
offset: usize,
len: usize,
/// Hashes of the text of the rows from `offset` down (`RowHashes`); `key_len` is 0 when they say too little.
key: [key_rows]u64 = @splat(0),
key_len: usize = 0,
/// The erase came inside a synchronized update, whose end says what is printed again is whole.
in_update: bool,
/// When the erase came, on the clock of `std.Io.Timestamp.now(io, .awake)`.
at_ns: i96,

/// Notes the viewport's place in `t.erased_place` as the history is about to be erased. Nothing is noted on the
/// alternate screen or for a viewport at the bottom, and a place noted before stays in that case.
pub fn note(t: *Terminal) void {
    if (t.screens.active_key != .primary) return;
    const pages = &t.screens.active.pages;
    if (pages.viewport == .active) return;
    const bar = pages.scrollbar();
    if (bar.total <= bar.len or bar.offset >= bar.total - bar.len) return;

    var place: ErasedPlace = .{
        .cols = t.cols,
        .rows = t.rows,
        .total = bar.total,
        .offset = bar.offset,
        .len = bar.len,
        .in_update = t.modes.get(.synchronized_output),
        .at_ns = std.Io.Timestamp.now(t.io(), .awake).nanoseconds,
    };
    const count = @min(key_rows, bar.len);
    var chars: usize = 0;
    var it = RowHashes.init(pages, bar.offset, bar.offset + count - 1);
    var i: usize = 0;
    while (it.next()) |row| : (i += 1) {
        place.key[i] = row.hash;
        chars += row.chars;
    }
    if (i == count and chars >= min_key_chars) place.key_len = count;
    t.erased_place = place;
}

/// The text of rows `first` to `last` of the screen, hashed a row at a time. Whitespace and empty cells don't
/// count, so a row hashes the same however it is padded.
pub const RowHashes = struct {
    it: ?PageList.RowIterator,

    pub const Row = struct { hash: u64, chars: usize };

    pub fn init(pages: *const PageList, first: usize, last: usize) RowHashes {
        const top = std.math.cast(u32, first) orelse return .{ .it = null };
        const bottom = std.math.cast(u32, last) orelse return .{ .it = null };
        if (pages.pin(.{ .screen = .{ .y = top } }) == null) return .{ .it = null };
        if (pages.pin(.{ .screen = .{ .y = bottom } }) == null) return .{ .it = null };
        return .{ .it = pages.rowIterator(
            .right_down,
            .{ .screen = .{ .y = top } },
            .{ .screen = .{ .y = bottom } },
        ) };
    }

    pub fn next(self: *RowHashes) ?Row {
        const it = &(self.it orelse return null);
        const p = it.next() orelse return null;
        var row: Row = .{ .hash = 0xcbf29ce484222325, .chars = 0 };
        for (p.cells(.all)) |cell| {
            const cp = cell.codepoint();
            if (cp == 0 or cp == ' ' or cp == '\t' or cp == 0xA0) continue;
            row.hash = (row.hash ^ cp) *% 0x100000001b3;
            row.chars += 1;
        }
        return row;
    }
};

test "erased place: noted for a viewport up in the history, not for one at the bottom" {
    const testing = std.testing;
    var t = try Terminal.init(testing.io, testing.allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = null });
    defer t.deinit(testing.allocator);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("aa\r\nbb\r\ncc\r\ndd\r\nee\r\nff\x1b[3J");
    try testing.expect(t.erased_place == null);

    stream.nextSlice("aa\r\nbb\r\ncc\r\ndd\r\nee\r\nff");
    t.scrollViewport(.{ .row = 1 });
    const total = t.screens.active.pages.scrollbar().total;
    stream.nextSlice("\x1b[3J");
    const place = t.erased_place.?;
    try testing.expectEqual(@as(usize, 1), place.offset);
    try testing.expectEqual(total, place.total);
    try testing.expectEqual(@as(usize, 3), place.key_len);
    try testing.expect(!place.in_update);
    try testing.expect(place.at_ns <= std.Io.Timestamp.now(testing.io, .awake).nanoseconds);
    try testing.expect(t.screens.active.viewportIsBottom());
}
