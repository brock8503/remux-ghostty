//! A pane's kitty graphics uploads, kept so they can be sent to its terminal
//! again.
//!
//! A program inside tmux uploads an image through passthrough once, and the
//! pane's terminal keeps it. A recapture or hydration erases the terminal's
//! screen, which deletes its images, and a reconnect starts a new terminal;
//! tmux keeps no passthrough data, so the placeholder cells it captures come
//! back pointing at nothing. `Cache` keeps each completed upload, as the
//! unwrapped kitty commands, so the viewer can send them to the terminal
//! again after it hydrates.
//!
//! Only uploads that draw nothing when sent again are kept: virtual
//! placements (`U=1`, Unicode placeholders) and plain transmits (`a=t`). An
//! upload that places the image at the cursor would draw it there again. The
//! first chunk of each is rewritten to `q=2`, so sending it again produces no
//! reply to the program. A delete of an image's id, or of all images, drops it.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const esc = 0x1b;

pub const Cache = struct {
    /// Completed uploads, oldest first.
    entries: std.ArrayList(Entry) = .empty,
    /// The upload whose chunks are still arriving.
    pending: ?Entry = null,
    /// Bytes kept, across `entries`.
    total: usize = 0,
    /// A chunked upload has begun (`m=1`) and its last chunk hasn't come,
    /// whether or not it's kept: the viewer keeps tmux from pausing the pane
    /// meanwhile.
    upload_open: bool = false,

    /// The most bytes a pane keeps; the oldest uploads go first.
    pub const limit: usize = 32 * 1024 * 1024;

    pub const Entry = struct {
        id: u32,
        /// The upload's kitty commands, each `ESC _ G ... ESC \`, in order.
        data: std.ArrayList(u8) = .empty,

        fn deinit(self: *Entry, alloc: Allocator) void {
            self.data.deinit(alloc);
        }
    };

    pub fn deinit(self: *Cache, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
        if (self.pending) |*pending| pending.deinit(alloc);
        self.* = .{};
    }

    pub fn count(self: *const Cache) usize {
        return self.entries.items.len;
    }

    /// Read one unwrapped kitty command, `ESC _ G <control> ; <payload> ESC \`
    /// or without a payload. Anything else is ignored.
    pub fn note(self: *Cache, alloc: Allocator, command: []const u8) Allocator.Error!void {
        const parsed = Command.parse(command) orelse return;
        self.upload_open = parsed.more;
        switch (parsed.action) {
            'd' => return self.delete(alloc, parsed),
            't', 'T' => {},
            // A chunk after the first carries only `m` (and perhaps `q`).
            0 => if (parsed.id == null and self.pending != null) {
                try self.pending.?.data.appendSlice(alloc, command);
                if (!parsed.more) try self.complete(alloc);
                return;
            },
            else => return,
        }
        if (self.pending) |*pending| {
            pending.deinit(alloc);
            self.pending = null;
        }
        const id = parsed.id orelse return;
        if (parsed.action == 'T' and !parsed.virtual) return;
        var entry: Entry = .{ .id = id };
        errdefer entry.deinit(alloc);
        try appendQuiet(alloc, &entry.data, command, parsed);
        self.pending = entry;
        if (!parsed.more) try self.complete(alloc);
    }

    /// The rest of the upload in flight won't come: tmux dropped it.
    pub fn cut(self: *Cache, alloc: Allocator) void {
        if (self.pending) |*pending| {
            pending.deinit(alloc);
            self.pending = null;
        }
        self.upload_open = false;
    }

    /// The kept uploads, oldest first, to send to the terminal again.
    pub fn replay(self: *const Cache, context: anytype, comptime send: fn (@TypeOf(context), []const u8) void) void {
        for (self.entries.items) |entry| send(context, entry.data.items);
    }

    /// Takes `other`'s uploads, as a new client's pane takes an old one's.
    pub fn adopt(self: *Cache, alloc: Allocator, other: *Cache) Allocator.Error!void {
        if (other.pending) |*pending| {
            pending.deinit(alloc);
            other.pending = null;
        }
        for (other.entries.items) |entry| {
            try self.insert(alloc, entry);
        }
        other.entries.clearRetainingCapacity();
        other.entries.deinit(alloc);
        other.* = .{};
    }

    fn complete(self: *Cache, alloc: Allocator) Allocator.Error!void {
        const entry = self.pending orelse return;
        self.pending = null;
        try self.insert(alloc, entry);
    }

    /// Keeps `entry`, in place of an earlier upload of its id, and lets the
    /// oldest go while past the limit. Takes ownership of `entry`.
    fn insert(self: *Cache, alloc: Allocator, entry: Entry) Allocator.Error!void {
        var owned = entry;
        errdefer owned.deinit(alloc);
        self.remove(alloc, owned.id);
        if (owned.data.items.len > limit) {
            owned.deinit(alloc);
            return;
        }
        try self.entries.append(alloc, owned);
        self.total += owned.data.items.len;
        while (self.total > limit and self.entries.items.len > 0) {
            var oldest = self.entries.orderedRemove(0);
            self.total -= oldest.data.items.len;
            oldest.deinit(alloc);
        }
    }

    fn remove(self: *Cache, alloc: Allocator, id: u32) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (self.entries.items[i].id == id) {
                var gone = self.entries.orderedRemove(i);
                self.total -= gone.data.items.len;
                gone.deinit(alloc);
            } else i += 1;
        }
    }

    fn delete(self: *Cache, alloc: Allocator, command: Command) void {
        switch (command.delete) {
            'a', 'A' => {
                for (self.entries.items) |*entry| entry.deinit(alloc);
                self.entries.clearRetainingCapacity();
                self.total = 0;
            },
            'i', 'I' => if (command.id) |id| self.remove(alloc, id),
            else => {},
        }
    }

    /// `command` with `q=2` at the end of its control keys, so sending it
    /// again produces no reply.
    fn appendQuiet(alloc: Allocator, out: *std.ArrayList(u8), command: []const u8, parsed: Command) Allocator.Error!void {
        try out.appendSlice(alloc, command[0..parsed.control_end]);
        try out.appendSlice(alloc, ",q=2");
        try out.appendSlice(alloc, command[parsed.control_end..]);
    }
};

/// The keys of a kitty graphics command that the cache reads.
const Command = struct {
    action: u8 = 0,
    id: ?u32 = null,
    more: bool = false,
    virtual: bool = false,
    delete: u8 = 'a',
    /// Where the control keys end: the `;` before the payload, or the ESC.
    control_end: usize,

    fn parse(command: []const u8) ?Command {
        if (command.len < 5 or command[0] != esc or command[1] != '_' or command[2] != 'G') return null;
        const body_end = std.mem.lastIndexOfScalar(u8, command, esc) orelse return null;
        if (body_end < 3) return null;
        const control_end = std.mem.indexOfScalarPos(u8, command[0..body_end], 3, ';') orelse body_end;
        var result: Command = .{ .control_end = control_end };
        var keys = std.mem.splitScalar(u8, command[3..control_end], ',');
        while (keys.next()) |pair| {
            if (pair.len < 3 or pair[1] != '=') continue;
            const value = pair[2..];
            switch (pair[0]) {
                'a' => result.action = value[0],
                'i' => result.id = std.fmt.parseInt(u32, value, 10) catch null,
                'm' => result.more = value[0] == '1',
                'U' => result.virtual = value[0] == '1',
                'd' => result.delete = value[0],
                else => {},
            }
        }
        // A first chunk with no action transmits and displays (kitty's default).
        if (result.action == 0 and result.id != null) result.action = 'T';
        return result;
    }
};

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    fn send(self: *Collect, bytes: []const u8) void {
        self.out.appendSlice(testing.allocator, bytes) catch @panic("OOM");
    }
};

test "a virtual placement upload in chunks is kept, quiet" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=7,f=100,m=1;AAAA\x1b\\");
    try testing.expectEqual(@as(usize, 0), cache.count());
    try cache.note(testing.allocator, "\x1b_Gm=0;BBBB\x1b\\");
    try testing.expectEqual(@as(usize, 1), cache.count());

    var c: Collect = .{};
    defer c.out.deinit(testing.allocator);
    cache.replay(&c, Collect.send);
    try testing.expectEqualStrings("\x1b_Ga=T,U=1,i=7,f=100,m=1,q=2;AAAA\x1b\\\x1b_Gm=0;BBBB\x1b\\", c.out.items);
}

test "an upload placed at the cursor is not kept" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try cache.note(testing.allocator, "\x1b_Ga=T,i=3,f=100;AAAA\x1b\\");
    try testing.expectEqual(@as(usize, 0), cache.count());
    try cache.note(testing.allocator, "\x1b_Ga=t,i=4,f=100;AAAA\x1b\\");
    try testing.expectEqual(@as(usize, 1), cache.count());
}

test "a delete drops the image, and a new upload of an id replaces it" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=7;AAAA\x1b\\");
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=8;AAAA\x1b\\");
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=7;BBBB\x1b\\");
    try testing.expectEqual(@as(usize, 2), cache.count());
    try cache.note(testing.allocator, "\x1b_Ga=d,d=I,i=8\x1b\\");
    try testing.expectEqual(@as(usize, 1), cache.count());
    try testing.expectEqual(@as(u32, 7), cache.entries.items[0].id);
    try cache.note(testing.allocator, "\x1b_Ga=d,d=A\x1b\\");
    try testing.expectEqual(@as(usize, 0), cache.count());
}

test "an upload cut off by another is dropped" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=7,m=1;AAAA\x1b\\");
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=9;CCCC\x1b\\");
    try testing.expectEqual(@as(usize, 1), cache.count());
    try testing.expectEqual(@as(u32, 9), cache.entries.items[0].id);
}

test "an upload is open from its first chunk until its last" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try testing.expect(!cache.upload_open);
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=7,f=100,m=1;AAAA\x1b\\");
    try testing.expect(cache.upload_open);
    try cache.note(testing.allocator, "\x1b_Gm=1;BBBB\x1b\\");
    try testing.expect(cache.upload_open);
    try cache.note(testing.allocator, "\x1b_Gm=0;CCCC\x1b\\");
    try testing.expect(!cache.upload_open);

    // One placed at the cursor isn't kept, but it's open all the same.
    try cache.note(testing.allocator, "\x1b_Ga=T,i=3,m=1;AAAA\x1b\\");
    try testing.expect(cache.upload_open);
}

test "an upload cut short is no longer open and isn't kept" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try cache.note(testing.allocator, "\x1b_Ga=T,U=1,i=7,f=100,m=1;AAAA\x1b\\");
    cache.cut(testing.allocator);
    try testing.expect(!cache.upload_open);
    // A last chunk that comes anyway completes nothing.
    try cache.note(testing.allocator, "\x1b_Gm=0;CCCC\x1b\\");
    try testing.expectEqual(@as(usize, 0), cache.count());
}

test "adopting another cache takes its uploads" {
    var old: Cache = .{};
    defer old.deinit(testing.allocator);
    var new: Cache = .{};
    defer new.deinit(testing.allocator);
    try old.note(testing.allocator, "\x1b_Ga=T,U=1,i=7;AAAA\x1b\\");
    try new.adopt(testing.allocator, &old);
    try testing.expectEqual(@as(usize, 1), new.count());
    try testing.expectEqual(@as(usize, 0), old.count());
}
