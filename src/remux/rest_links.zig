//! The web addresses and file paths on screen that VoiceMux opens with a
//! tap, so the renderer can colour them at rest. This is a port of the
//! app's own rule (TerminalWebLink and TerminalPreviewTapTarget in
//! VoiceMux), and both are tested against the same examples,
//! rest_links_vectors.json, so what is coloured and what a tap opens
//! agree.
//!
//! The screen is a grid of cells: a codepoint each, ' ' for an empty cell
//! and 0 for the second cell of a wide character. A run of characters
//! that fills its row's last column continues on the next row when that
//! row starts, past any indent, with the same kind of character: a
//! terminal's soft wrap and a program's own (Ink's) wrap alike.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Cell = struct {
    row: usize,
    col: usize,
};

/// A link's first and last cells, inclusive, in reading order.
pub const Span = struct {
    start: Cell,
    end: Cell,
};

/// The second cell of a wide character.
pub const spacer: u21 = 0;

/// Printable ASCII but space and those RFC 3986 leaves out.
pub fn isUrlChar(c: u21) bool {
    if (c <= 0x20 or c >= 0x7F) return false;
    return std.mem.indexOfScalar(u8, "\"<>\\^`{|}", @intCast(c)) == null;
}

/// Characters a printed path runs through; anything else ends it.
pub fn isPathChar(c: u21) bool {
    if (c == spacer) return true;
    if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C) return false;
    if (c == 0x2502) return false; // │
    if (c < 0x80) return std.mem.indexOfScalar(u8, "\"'`()[]{}<>|,;", @intCast(c)) == null;
    return !isUnicodeSpace(c);
}

fn isUnicodeSpace(c: u21) bool {
    return switch (c) {
        0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// A run of cells of one kind, joined over the rows it wraps onto.
const Run = struct {
    chars: std.ArrayList(u21) = .empty,
    cells: std.ArrayList(Cell) = .empty,

    fn deinit(self: *Run, alloc: Allocator) void {
        self.chars.deinit(alloc);
        self.cells.deinit(alloc);
    }

    fn clear(self: *Run) void {
        self.chars.clearRetainingCapacity();
        self.cells.clearRetainingCapacity();
    }
};

/// Every link on `grid`, in reading order: addresses first found, then paths
/// that no address covers.
pub fn find(alloc: Allocator, grid: []const []const u21) ![]Span {
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(alloc);
    if (grid.len == 0 or grid[0].len == 0) return spans.toOwnedSlice(alloc);

    try scan(alloc, grid, isUrlCharOrSpacerless, &spans, urlsIn);
    const urls = spans.items.len;
    var paths: std.ArrayList(Span) = .empty;
    defer paths.deinit(alloc);
    try scan(alloc, grid, isPathWordChar, &paths, pathIn);
    for (paths.items) |path| {
        for (spans.items[0..urls]) |url| {
            if (overlaps(path, url)) break;
        } else try spans.append(alloc, path);
    }
    return spans.toOwnedSlice(alloc);
}

/// A path character a tap's word runs through: Ghostty's word also stops at
/// `:` and `$`, so `src/a.swift:42` names `src/a.swift`.
fn isPathWordChar(c: u21) bool {
    return c != ':' and c != '$' and isPathChar(c);
}

fn isUrlCharOrSpacerless(c: u21) bool {
    return isUrlChar(c);
}

fn before(a: Cell, b: Cell) bool {
    return a.row < b.row or (a.row == b.row and a.col < b.col);
}

fn overlaps(a: Span, b: Span) bool {
    return !before(a.end, b.start) and !before(b.end, a.start);
}

/// Walk the grid's runs of `isPart` characters, joined over wraps, and hand
/// each to `matcher`.
fn scan(
    alloc: Allocator,
    grid: []const []const u21,
    comptime isPart: fn (u21) bool,
    out: *std.ArrayList(Span),
    comptime matcher: fn (Allocator, *const Run, *std.ArrayList(Span)) Allocator.Error!void,
) !void {
    const cols = grid[0].len;
    var run: Run = .{};
    defer run.deinit(alloc);

    var row: usize = 0;
    var col: usize = 0;
    // Where the next row's run starts when the current one continues there.
    var continued: ?usize = null;
    while (row < grid.len) {
        if (continued) |start| {
            col = start;
            continued = null;
        } else {
            if (run.chars.items.len > 0) try matcher(alloc, &run, out);
            run.clear();
            while (col < cols and !isPart(grid[row][col])) col += 1;
            if (col == cols) {
                row += 1;
                col = 0;
                continue;
            }
        }
        while (col < cols and isPart(grid[row][col])) : (col += 1) {
            if (grid[row][col] == spacer) continue;
            try run.chars.append(alloc, grid[row][col]);
            try run.cells.append(alloc, .{ .row = row, .col = col });
        }
        if (col == cols and row + 1 < grid.len) {
            // The run fills its row: it continues if the next row starts,
            // past an indent, with the same kind of character.
            const next = grid[row + 1];
            var start: usize = 0;
            while (start < cols and next[start] == ' ') start += 1;
            if (start < cols and next[start] != spacer and isPart(next[start]) and
                !isSentenceBreak(grid[row][cols - 1], next[start..])) continued = start;
        }
        if (col >= cols) {
            row += 1;
            col = 0;
        }
    }
    if (run.chars.items.len > 0) try matcher(alloc, &run, out);
}

/// Whether `span` starts its first row at that row's first character: it
/// may go on from a row above, past the grid.
pub fn startsRow(grid: []const []const u21, span: Span) bool {
    if (span.start.row != 0) return false;
    for (grid[0][0..span.start.col]) |c| if (c != ' ') return false;
    return true;
}

/// Whether a row ending in `end` and the next row starting `start` (past
/// any indent) are a sentence's end and the next's start, not a path a wrap
/// cut: punctuation ending the row, then a capital starting a word
/// (`directory.` then `I'm` or `The`). Such rows aren't joined. The app's
/// `TerminalPreviewTapTarget.isSentenceBreak`.
pub fn isSentenceBreak(end: u21, start: []const u21) bool {
    if (end >= 0x80 or std.mem.indexOfScalar(u8, ".!?,;:", @intCast(end)) == null) return false;
    if (start.len == 0 or !isUpper(start[0])) return false;
    if (start.len < 2 or start[1] == spacer) return true;
    const following = start[1];
    return isLetter(following) or following == '\'' or following == 0x2019 or following == ' ' or
        following == '\t' or isUnicodeSpace(following);
}

fn isUpper(c: u21) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 0xC0 and c <= 0xDE and c != 0xD7) or
        (c >= 0x391 and c <= 0x3A9) or (c >= 0x410 and c <= 0x42F);
}

fn lower(c: u21) u21 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn startsWithAt(chars: []const u21, at: usize, prefix: []const u8) bool {
    if (at + prefix.len > chars.len) return false;
    for (prefix, 0..) |p, i| if (lower(chars[at + i]) != p) return false;
    return true;
}

/// `address` without the punctuation that ends a sentence around it, nor
/// closing brackets it never opened: its new length.
fn trimmedLen(address: []const u21) usize {
    var len = address.len;
    while (len > 0) {
        const last = address[len - 1];
        if (last < 0x80 and std.mem.indexOfScalar(u8, ".,:;!?'\"*", @intCast(last)) != null) {
            len -= 1;
            continue;
        }
        const open: u21 = switch (last) {
            ')' => '(',
            ']' => '[',
            else => break,
        };
        var closes: usize = 0;
        var opens: usize = 0;
        for (address[0..len]) |c| {
            if (c == last) closes += 1;
            if (c == open) opens += 1;
        }
        if (closes <= opens) break;
        len -= 1;
    }
    return len;
}

/// The http(s) addresses in a run of URL characters, each up to the next.
fn urlsIn(alloc: Allocator, run: *const Run, out: *std.ArrayList(Span)) Allocator.Error!void {
    const chars = run.chars.items;
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(alloc);
    for (0..chars.len) |i| {
        if (startsWithAt(chars, i, "http://") or startsWithAt(chars, i, "https://")) {
            try starts.append(alloc, i);
        }
    }
    if (starts.items.len == 0) return localIn(alloc, run, out);
    for (starts.items, 0..) |start, index| {
        const limit = if (index + 1 < starts.items.len) starts.items[index + 1] else chars.len;
        const len = trimmedLen(chars[start..limit]);
        if (!hasHost(chars[start..][0..len])) continue;
        try out.append(alloc, .{ .start = run.cells.items[start], .end = run.cells.items[start + len - 1] });
    }
}

/// A local address printed with no scheme, as dev servers print one:
/// `localhost:5173`, `127.0.0.1:8080/app`. The run is all of it, past
/// opening and closing punctuation; `12:30` or `a:b` is none.
fn localIn(alloc: Allocator, run: *const Run, out: *std.ArrayList(Span)) Allocator.Error!void {
    const chars = run.chars.items;
    var start: usize = 0;
    while (start < chars.len and (chars[start] == '(' or chars[start] == '[' or chars[start] == '\'')) start += 1;
    const len = trimmedLen(chars[start..]);
    if (len == 0 or !isLocalAddress(chars[start..][0..len])) return;
    try out.append(alloc, .{ .start = run.cells.items[start], .end = run.cells.items[start + len - 1] });
}

fn isLocalAddress(value: []const u21) bool {
    var end: usize = 0;
    while (end < value.len and value[end] != '/' and value[end] != '?' and value[end] != '#') end += 1;
    const authority = value[0..end];
    const colon = std.mem.indexOfScalar(u21, authority, ':') orelse return false;
    if (std.mem.indexOfScalarPos(u21, authority, colon + 1, ':') != null) return false;
    const port = authority[colon + 1 ..];
    if (port.len == 0 or port.len > 5) return false;
    var number: u32 = 0;
    for (port) |c| {
        if (c < '0' or c > '9') return false;
        number = number * 10 + (c - '0');
    }
    if (number < 1 or number > 65535) return false;
    var host = authority[0..colon];
    if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    return isLoopbackHost(host);
}

/// `localhost`, `0.0.0.0` or `127.x.x.x`: the app's `connectHost`.
fn isLoopbackHost(host: []const u21) bool {
    var buf: [64]u8 = undefined;
    if (host.len == 0 or host.len > buf.len) return false;
    for (host, 0..) |c, i| {
        if (c >= 0x80) return false;
        buf[i] = @intCast(lower(c));
    }
    const name = buf[0..host.len];
    if (std.mem.eql(u8, name, "localhost") or std.mem.eql(u8, name, "0.0.0.0")) return true;
    var octets = std.mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    while (octets.next()) |octet| : (count += 1) {
        if (octet.len == 0) return false;
        for (octet) |c| if (c < '0' or c > '9') return false;
        const n = std.fmt.parseInt(u8, octet, 10) catch return false;
        if (count == 0 and n != 127) return false;
    }
    return count == 4;
}

/// Whether an address has a host: something between `//` and the path,
/// past any user and port.
fn hasHost(address: []const u21) bool {
    const slashes = std.mem.indexOfScalar(u21, address, '/') orelse return false;
    var rest = address[slashes + 2 ..];
    var end: usize = 0;
    while (end < rest.len and rest[end] != '/' and rest[end] != '?' and rest[end] != '#') end += 1;
    rest = rest[0..end];
    if (std.mem.lastIndexOfScalar(u21, rest, '@')) |at| rest = rest[at + 1 ..];
    if (rest.len > 0 and rest[0] == '[') return rest.len > 2;
    if (std.mem.indexOfScalar(u21, rest, ':')) |colon| rest = rest[0..colon];
    return rest.len > 0;
}

/// The path a run of path characters names, if it reads as one.
fn pathIn(alloc: Allocator, run: *const Run, out: *std.ArrayList(Span)) Allocator.Error!void {
    const chars = run.chars.items;
    var len = chars.len;
    // Punctuation that ends a sentence (the rest of the app's set already
    // ends a run of path characters).
    while (len > 0 and (chars[len - 1] == '.' or chars[len - 1] == '!' or chars[len - 1] == '?')) len -= 1;
    if (len == 0 or !looksLikePath(chars[0..len])) return;
    try out.append(alloc, .{ .start = run.cells.items[0], .end = run.cells.items[len - 1] });
}

fn isLetter(c: u21) bool {
    // Past ASCII, a character counts as a letter: names in other scripts.
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c >= 0x80;
}

/// Whether a word reads as a file path: the app's `looksLikePath`.
pub fn looksLikePath(path: []const u21) bool {
    // `~/` names the user's home; `~user` and a bare `~` aren't links.
    if (path.len >= 2 and path[0] == '~' and path[1] == '/') return looksLikePath(path[1..]);
    if (path.len == 0 or path[0] == '~' or path[0] == '-') return false;
    if (std.mem.indexOfScalar(u21, path, ':') != null) return false;
    const last = path[path.len - 1];
    if (path[0] == '/') return path.len > 1 and last != '/';
    const has_slash = std.mem.indexOfScalar(u21, path, '/') != null;
    if (has_slash and last == '/') return false;
    const name = path[if (std.mem.lastIndexOfScalar(u21, path, '/')) |s| s + 1 else 0..];
    var stem = name;
    var ext: []const u21 = &.{};
    if (std.mem.lastIndexOfScalar(u21, name, '.')) |dot| {
        if (dot > 0 and dot + 1 < name.len) {
            stem = name[0..dot];
            ext = name[dot + 1 ..];
        }
    }
    var ext_has_letter = false;
    for (ext) |c| ext_has_letter = ext_has_letter or isLetter(c);
    const has_extension = ext.len > 0 and ext.len <= 12 and ext_has_letter and stem.len > 0;
    if (has_slash) {
        if (has_extension) return true;
        if (path.len >= 2 and path[0] == '.' and path[1] == '/') return true;
        if (path.len >= 3 and path[0] == '.' and path[1] == '.' and path[2] == '/') return true;
        var parts: usize = 0;
        var parts_it = std.mem.tokenizeScalar(u21, path, '/');
        while (parts_it.next()) |_| parts += 1;
        if (parts > 2) return true;
        return name.len > 0 and name[0] >= 'A' and name[0] <= 'Z';
    }
    // A bare name needs a real extension: `README.md`, not `v1.2` or `e.g`;
    // a one-letter one is lower case (`main.c`) or a capital one in use
    // (`analysis.R`), not the `I` of `directory.I` a sentence's wrap joins.
    const real_extension = ext.len != 1 or !isUpper(ext[0]) or
        std.mem.indexOfScalar(u8, "CHRSMDFZ", @intCast(ext[0])) != null;
    var stem_has_letter = false;
    for (stem) |c| stem_has_letter = stem_has_letter or isLetter(c);
    return has_extension and real_extension and stem.len >= 2 and stem_has_letter;
}

const testing = std.testing;

/// A link's text: its cells from first to last, past the indent of the rows
/// it wraps onto.
fn spanText(alloc: Allocator, grid: []const []const u21, span: Span) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var row = span.start.row;
    var col = span.start.col;
    while (true) {
        const c = grid[row][col];
        if (c != ' ' and c != spacer) {
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(c, &buf);
            try text.appendSlice(alloc, buf[0..n]);
        }
        if (row == span.end.row and col == span.end.col) break;
        col += 1;
        if (col == grid[row].len) {
            row += 1;
            col = 0;
        }
    }
    return text.toOwnedSlice(alloc);
}

test "the shared examples: what is coloured is what a tap opens" {
    const Vectors = struct {
        about: []const u8,
        cases: []const struct {
            name: []const u8,
            cols: usize,
            rows: []const []const u8,
            links: []const []const u8,
        },
    };
    const alloc = testing.allocator;
    const parsed = try std.json.parseFromSlice(Vectors, alloc, @embedFile("rest_links_vectors.json"), .{});
    defer parsed.deinit();

    for (parsed.value.cases) |case| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const grid = try a.alloc([]u21, case.rows.len);
        for (case.rows, grid) |text, *row| {
            row.* = try a.alloc(u21, case.cols);
            @memset(row.*, ' ');
            var it = (try std.unicode.Utf8View.init(text)).iterator();
            var col: usize = 0;
            while (it.nextCodepoint()) |c| : (col += 1) row.*[col] = c;
        }
        const spans = try find(a, grid);
        var found: std.ArrayList([]const u8) = .empty;
        for (spans) |span| try found.append(a, try spanText(a, grid, span));
        std.mem.sort([]const u8, found.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        const expected = try a.dupe([]const u8, case.links);
        std.mem.sort([]const u8, expected, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        testing.expectEqual(expected.len, found.items.len) catch |err| {
            std.debug.print("case \"{s}\": found {d} links\n", .{ case.name, found.items.len });
            for (found.items) |f| std.debug.print("  {s}\n", .{f});
            return err;
        };
        for (expected, found.items) |e, f| testing.expectEqualStrings(e, f) catch |err| {
            std.debug.print("case \"{s}\"\n", .{case.name});
            return err;
        };
    }
}
