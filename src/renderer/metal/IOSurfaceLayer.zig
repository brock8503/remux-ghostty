//! A wrapper around a CALayer with a utility method
//! for settings its `contents` to an IOSurface.
const IOSurfaceLayer = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc");
const macos = @import("macos");

const IOSurface = macos.iosurface.IOSurface;
const frame_rows = @import("../../remux/frame_rows.zig");
const frame_signpost = @import("../../remux/frame_signpost.zig");

const log = std.log.scoped(.IOSurfaceLayer);

/// We subclass CALayer with a custom display handler, we only need
/// to make the subclass once, and then we can use it as a singleton.
var Subclass: ?objc.Class = null;

/// The underlying CALayer
layer: objc.Object,

pub fn init() !IOSurfaceLayer {
    // The layer returned by `[CALayer layer]` is autoreleased, which means
    // that at the end of the current autorelease pool it will be deallocated
    // if it isn't retained, so we retain it here manually an extra time.
    const layer = (try getSubclass()).msgSend(
        objc.Object,
        objc.sel("layer"),
        .{},
    ).retain();
    errdefer layer.release();

    // The layer gravity is set to top-left so that the contents aren't
    // stretched during resize operations before a new frame has been drawn.
    layer.setProperty("contentsGravity", macos.animation.kCAGravityTopLeft);

    layer.setInstanceVariable("display_cb", .{ .value = null });
    layer.setInstanceVariable("display_ctx", .{ .value = null });

    return .{ .layer = layer };
}

pub fn release(self: *IOSurfaceLayer) void {
    // The layer may be retained by the view after we release our reference.
    // Clear the callback first so that a later display pass can't access the
    // renderer that owned this wrapper after it has been freed.
    self.setDisplayCallback(null, null);
    self.layer.release();
}

/// Sets the layer's `contents` to the provided IOSurface.
///
/// Makes sure to do so on the main thread to avoid visual artifacts.
pub inline fn setSurface(self: *IOSurfaceLayer, surface: *IOSurface, rows: frame_rows.FrameRows) !void {
    // We retain the surface to make sure it's not GC'd
    // before we can set it as the contents of the layer.
    //
    // We release in the callback after setting the contents.
    surface.retain();
    // NOTE: Since `self.layer` is passed as an `objc.c.id`, it's
    //       automatically retained when the block is copied, so we
    //       don't need to retain it ourselves like with the surface.

    // The frame waits from here until the main queue sets the layer's
    // contents, and the next frame can start waiting before it ends.
    const signpost_id = frame_signpost.generate();
    frame_signpost.begin("Main queue", signpost_id);

    var block = SetSurfaceBlock.init(.{
        .layer = self.layer.value,
        .surface = surface,
        .rows = rows,
        .signpost_id = signpost_id,
    }, &setSurfaceCallback);

    // We check if we're on the main thread and run the block directly if so.
    const NSThread = objc.getClass("NSThread").?;
    if (NSThread.msgSend(bool, "isMainThread", .{})) {
        setSurfaceCallback(&block);
    } else {
        // NOTE: The block will be copied when we pass it to dispatch_async,
        //       and then automatically be deallocated by the objc runtime
        //       once it's executed.

        macos.dispatch.dispatch_async(
            @ptrCast(macos.dispatch.queue.getMain()),
            @ptrCast(&block),
        );
    }
}

/// Sets the layer's `contents` to the provided IOSurface.
///
/// Does not ensure this happens on the main thread.
pub inline fn setSurfaceSync(self: *IOSurfaceLayer, surface: *IOSurface, rows: frame_rows.FrameRows) void {
    frame_rows.publish(self.layer, rows);
    self.layer.setProperty("contents", surface);
}

const SetSurfaceBlock = objc.Block(struct {
    layer: objc.c.id,
    surface: *IOSurface,
    rows: frame_rows.FrameRows,
    signpost_id: frame_signpost.Id,
}, .{}, void);

fn setSurfaceCallback(
    block: *const SetSurfaceBlock.Context,
) callconv(.c) void {
    const layer = objc.Object.fromId(block.layer);
    const surface: *IOSurface = block.surface;

    // See explanation of why we retain and release in `setSurface`.
    defer surface.release();
    frame_signpost.end("Main queue", block.signpost_id);

    // We check to see if the surface is the appropriate size for
    // the layer, if it's not then we discard it. This is because
    // asynchronously drawn frames can sometimes finish just after
    // a synchronously drawn frame during a resize, and if we don't
    // discard the improperly sized surface it creates jank.
    const bounds = layer.getProperty(macos.graphics.Rect, "bounds");
    const scale = layer.getProperty(f64, "contentsScale");
    const width: usize = @intFromFloat(bounds.size.width * scale);
    const height: usize = @intFromFloat(bounds.size.height * scale);
    if (width != surface.getWidth() or height != surface.getHeight()) {
        log.debug(
            "setSurfaceCallback(): surface is wrong size for layer, discarding. surface = {d}x{d}, layer = {d}x{d}",
            .{ surface.getWidth(), surface.getHeight(), width, height },
        );
        frame_signpost.event("Discard frame", block.signpost_id);
        return;
    }

    frame_rows.publish(layer, block.rows);
    layer.setProperty("contents", surface);
    frame_signpost.event("Set contents", block.signpost_id);
}

pub const DisplayCallback = ?*align(8) const fn (?*anyopaque) void;

pub fn setDisplayCallback(
    self: *IOSurfaceLayer,
    display_cb: DisplayCallback,
    display_ctx: ?*anyopaque,
) void {
    // remux: the renderer thread sets the callback while Core Animation
    // may call `display` on the main thread. Publish the context before
    // the callback, and clear the callback before the context, so a
    // display pass never sees a callback without its context.
    if (display_cb != null) {
        self.layer.setInstanceVariable("display_ctx", objc.Object.fromId(display_ctx));
        self.layer.setInstanceVariable("display_cb", objc.Object.fromId(@constCast(display_cb)));
    } else {
        self.layer.setInstanceVariable("display_cb", objc.Object.fromId(@constCast(display_cb)));
        self.layer.setInstanceVariable("display_ctx", objc.Object.fromId(display_ctx));
    }
}

fn getSubclass() error{ObjCFailed}!objc.Class {
    if (Subclass) |c| return c;

    const CALayer =
        objc.getClass("CALayer") orelse return error.ObjCFailed;

    var subclass =
        objc.allocateClassPair(CALayer, "IOSurfaceLayer") orelse return error.ObjCFailed;
    errdefer objc.disposeClassPair(subclass);

    if (!subclass.addIvar("display_cb")) return error.ObjCFailed;
    if (!subclass.addIvar("display_ctx")) return error.ObjCFailed;

    subclass.replaceMethod("display", struct {
        fn display(target: objc.c.id, sel: objc.c.SEL) callconv(.c) void {
            _ = sel;
            const self = objc.Object.fromId(target);
            const display_cb: DisplayCallback = @ptrFromInt(@intFromPtr(
                self.getInstanceVariable("display_cb").value,
            ));
            const cb = display_cb orelse return;
            // remux: a pass between the two ivar writes of
            // setDisplayCallback can see a callback with no context yet;
            // drawing then would dereference a null renderer.
            const ctx = self.getInstanceVariable("display_ctx").value orelse return;
            cb(@ptrCast(ctx));
        }
    }.display);

    // Disable all animations for this layer by returning null for all actions.
    subclass.replaceMethod("actionForKey:", struct {
        fn actionForKey(
            target: objc.c.id,
            sel: objc.c.SEL,
            key: objc.c.id,
        ) callconv(.c) objc.c.id {
            _ = target;
            _ = sel;
            _ = key;
            return objc.getClass("NSNull").?.msgSend(objc.c.id, "null", .{});
        }
    }.actionForKey);

    objc.registerClassPair(subclass);

    Subclass = subclass;

    return subclass;
}

var remux_test_display_calls: usize = 0;
var remux_test_display_ctx: ?*anyopaque = null;
fn remuxTestDisplay(ctx: ?*anyopaque) align(8) void {
    remux_test_display_calls += 1;
    remux_test_display_ctx = ctx;
}

test "remux: display skips a callback whose context is not set yet" {
    var layer = try IOSurfaceLayer.init();
    defer layer.release();
    remux_test_display_calls = 0;

    // The torn state a display pass can see mid-setDisplayCallback.
    layer.layer.setInstanceVariable("display_cb", objc.Object.fromId(@constCast(@as(DisplayCallback, @ptrCast(&remuxTestDisplay)))));
    layer.layer.msgSend(void, objc.sel("display"), .{});
    try std.testing.expectEqual(@as(usize, 0), remux_test_display_calls);

    var marker: u8 = 0;
    layer.setDisplayCallback(@ptrCast(&remuxTestDisplay), @ptrCast(&marker));
    layer.layer.msgSend(void, objc.sel("display"), .{});
    try std.testing.expectEqual(@as(usize, 1), remux_test_display_calls);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&marker)), remux_test_display_ctx);

    layer.setDisplayCallback(null, null);
    layer.layer.msgSend(void, objc.sel("display"), .{});
    try std.testing.expectEqual(@as(usize, 1), remux_test_display_calls);
}
