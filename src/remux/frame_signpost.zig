//! Signposts that follow a frame from a scroll or terminal change to the layer that shows it, for the
//! Points of Interest track in Instruments: the main thread's scroll, the render thread's update and
//! draw, the GPU, and the wait for the main queue to set the layer's contents. Each one costs a check
//! of whether signposts are being recorded when they aren't. Other platforms compile them away.
const std = @import("std");
const builtin = @import("builtin");
const macos = @import("macos");

const supported = builtin.target.os.tag.isDarwin();

const subsystem = "com.mitchellh.ghostty";

/// Pairs an interval's begin with its end. Intervals of one name that can overlap (frames in flight,
/// surfaces drawing on their own threads) need distinct ids.
pub const Id = enum(u64) {
    null = 0,
    _,
};

/// A new id, for an interval that can overlap others of its name. Null while nothing records.
pub fn generate() Id {
    if (comptime supported) return Darwin.generate();
    return .null;
}

/// The id of the object at `ptr`, for intervals that don't overlap for the same object.
pub fn forPointer(ptr: *const anyopaque) Id {
    if (comptime supported) return Darwin.forPointer(ptr);
    return .null;
}

pub fn begin(comptime name: [:0]const u8, id: Id) void {
    if (comptime supported) Darwin.emit(name, id, .interval_begin);
}

pub fn end(comptime name: [:0]const u8, id: Id) void {
    if (comptime supported) Darwin.emit(name, id, .interval_end);
}

pub fn event(comptime name: [:0]const u8, id: Id) void {
    if (comptime supported) Darwin.emit(name, id, .event);
}

const Darwin = struct {
    const signpost = macos.os.signpost;

    var log_handle: std.atomic.Value(?*macos.os.Log) = .init(null);

    fn recordingLog() ?*macos.os.Log {
        const log = log_handle.load(.acquire) orelse create: {
            signpost.init();
            const created = macos.os.Log.create(subsystem, signpost.Category.points_of_interest);
            if (log_handle.cmpxchgStrong(null, created, .acq_rel, .acquire)) |existing| {
                created.release();
                break :create existing.?;
            }
            break :create created;
        };
        return if (signpost.enabled(log)) log else null;
    }

    fn generate() Id {
        const log = recordingLog() orelse return .null;
        return @fromBackingInt(@backingInt(signpost.Id.generate(log)));
    }

    fn forPointer(ptr: *const anyopaque) Id {
        const log = recordingLog() orelse return .null;
        return @fromBackingInt(@backingInt(signpost.Id.forPointer(log, @constCast(ptr))));
    }

    fn emit(comptime name: [:0]const u8, id: Id, typ: signpost.Type) void {
        if (id == .null) return;
        const log = recordingLog() orelse return;
        const signpost_id: signpost.Id = @fromBackingInt(@backingInt(id));
        switch (typ) {
            .interval_begin => signpost.intervalBegin(log, signpost_id, name),
            .interval_end => signpost.intervalEnd(log, signpost_id, name),
            .event => signpost.emitEvent(log, signpost_id, name),
        }
    }
};
