//! Renderer surface over one retained terminal supplied by its caller.
pub const TerminalSurface = @This();

const std = @import("std");
const arrayRepeat = @import("array_repeat.zig").arrayRepeat;
const global = @import("../global.zig");
const builtin = @import("builtin");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const font = @import("../font/main.zig");
const input = @import("../input.zig");
const rendererpkg = @import("../renderer.zig");
const Runtime = @import("Runtime.zig");
const Shared = @import("Shared.zig");
const terminal_link = @import("link.zig");
const sizepkg = @import("../renderer/size.zig");
const SurfaceMouse = @import("../surface_mouse.zig");
const terminal = @import("../terminal/main.zig");
const kitty_placeholders = @import("kitty_placeholders.zig");
const terminal_config = @import("terminal_config.zig");
const unicode = @import("../unicode/main.zig");

const log = std.log.scoped(.terminal_surface);

alloc: std.mem.Allocator,
runtime: Runtime,
size: rendererpkg.Size,
shared: *Shared,
write_sink: ?WriteSink,
macos_option_as_alt: input.OptionAsAlt,
/// See `plainLegacyEvent`. Fixed at creation by the host.
plain_legacy_keys: bool,
shift_enter_line_feed: bool,
vt_kam_allowed: bool,
selection_clear_on_typing: bool,
scroll_to_bottom_on_keystroke: bool,
mouse_reporting: bool,
interaction_config: InteractionConfig,
interaction: Interaction,
explicit_padding: rendererpkg.Padding,
padding_balance: sizepkg.PaddingBalance,
/// Scheduling hint shared with terminal producers. Terminal contents remain
/// synchronized by Shared.mutex.
visible: std.atomic.Value(bool),
focused: bool,
/// Presentation rows drawn below the canonical grid. See `setBottomOverscanRows`.
bottom_overscan_rows: u16 = 0,
/// Presentation rows drawn above the canonical grid. See `setTopOverscanRows`.
top_overscan_rows: u16 = 0,

/// Synchronous admission boundary for already encoded terminal input. The
/// callback borrows `data` only until it returns and must copy or enqueue it
/// before returning true. It runs outside Shared.mutex and must not reenter a
/// TerminalSurface operation.
pub const WriteSink = struct {
    ptr: *anyopaque,
    callback: *const fn (ptr: *anyopaque, data: []const u8) bool,

    fn write(self: WriteSink, data: []const u8) bool {
        return self.callback(self.ptr, data);
    }
};

/// Result of terminal-aware input admission.
pub const InputResult = enum(c_int) {
    sent,
    consumed_no_output,
    not_accepted,
    unavailable,
    invalid_input,
    out_of_memory,
};

/// Scheme-less loopback host:port spans (`127.0.0.1:8000`, `localhost:5173`)
/// are selectable link targets on retained terminal surfaces. The configured
/// URL regex requires a scheme or a slash, so without this supplement word
/// selection splits such spans at the colon.
pub const loopback_host_port_regex =
    "(?<![\\w.\\-])(?:localhost|127(?:\\.\\d{1,3}){3}|0\\.0\\.0\\.0|\\[::1\\]):\\d{1,5}(?!\\d)(?:/[\\w\\-.~:/?#@!$&*+;=%]*)?";

const InteractionConfig = struct {
    word_chars: []const u21,
    click_repeat_interval: u64,
    scroll_multiplier: configpkg.Config.MouseScrollMultiplier,
    links: terminal_link.Set,

    fn init(
        alloc: std.mem.Allocator,
        config: *const configpkg.Config,
    ) !InteractionConfig {
        const word_chars = try alloc.dupe(
            u21,
            config.@"selection-word-chars".codepoints,
        );
        errdefer alloc.free(word_chars);

        // Configured links come first so schemed URL matches keep precedence
        // over the loopback supplement.
        var link_items: std.ArrayList(input.Link) = .empty;
        defer link_items.deinit(alloc);
        try link_items.appendSlice(alloc, config.link.links.items);
        try link_items.append(alloc, .{
            .regex = loopback_host_port_regex,
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        });

        return .{
            .word_chars = word_chars,
            .click_repeat_interval = @as(u64, config.@"click-repeat-interval") * 1_000_000,
            .scroll_multiplier = config.@"mouse-scroll-multiplier",
            .links = try terminal_link.Set.fromConfig(
                alloc,
                link_items.items,
            ),
        };
    }

    fn deinit(self: *InteractionConfig, alloc: std.mem.Allocator) void {
        self.links.deinit(alloc);
        alloc.free(self.word_chars);
        self.* = undefined;
    }
};

const Interaction = struct {
    pointer: ?input.mouse_encode.Event.Pos = null,
    mods: input.Mods = .{},
    gesture: terminal.SelectionGesture = .init,
    local_left_pressed: bool = false,
    reported_pressed: std.bit_set.Static(input.MouseButton.max + 1) = .empty,
    last_reported_cell: ?terminal.point.Coordinate = null,
    pressure_stage: input.MousePressureStage = .none,
    pending_scroll_x: f64 = 0,
    pending_scroll_y: f64 = 0,
};

pub const ScrollRoute = enum(c_int) {
    viewport,
    alternate_screen_cursor,
    remote_mouse,
};

pub const Scrollbar = struct {
    total: usize,
    offset: usize,
    len: usize,
    cell_offset: f64,
};

pub const InteractionState = struct {
    scrollbar: Scrollbar,
    route: ScrollRoute,
    mouse_captured: bool,
    has_selection: bool,
    /// The viewport's place is kept across an erase of the history and its rows aren't back yet
    /// (`remux/keep_place.zig`): `scrollbar` is the one before the erase, at the place wanted.
    place_pending: bool = false,
    /// How many kept places were put back, wrapping. When it changes, `scrollbar` is a restored one.
    place_restores: u32 = 0,
};

pub const SelectionEndpoint = enum(c_int) {
    start = 0,
    end = 1,
};

pub const CellGeometry = extern struct {
    x_px: f64 = 0,
    y_px: f64 = 0,
    width_px: u32 = 0,
    height_px: u32 = 0,
    visible: bool = false,
};

pub const SelectionSnapshot = extern struct {
    start: CellGeometry = .{},
    end: CellGeometry = .{},
    active: bool = false,
    rectangle: bool = false,
};

const ScrollPosition = struct {
    row: usize,
    cell_offset: f64,
};

pub const Options = struct {
    alloc: std.mem.Allocator,
    device: *rendererpkg.Device,
    config: *const configpkg.Config,
    rt_surface: *apprt.RendererSurface,
    shared: *Shared,
    prepared_layout: *Runtime.PreparedLayout,
    event_sink: rendererpkg.EventSink,
    write_sink: ?WriteSink = null,
    macos_option_as_alt: input.OptionAsAlt = .false,
    visible: bool = true,
    focused: bool = true,
    plain_legacy_keys: bool = false,
    shift_enter_line_feed: bool = false,
};

pub const UpdateConfigOptions = struct {
    config: *const configpkg.Config,
    prepared_layout: *Runtime.PreparedLayout,
    macos_option_as_alt: input.OptionAsAlt,
};

/// Initialize in stable caller-owned storage and start the renderer thread.
/// The renderer surface, font-grid set, and event-sink context are borrowed and
/// must outlive this surface. Config and derived font config are consumed only
/// during this call. The prepared layout is transferred on success and remains
/// caller-owned on failure. The retained Shared terminal and its mutex remain
/// valid through deinit.
pub fn init(self: *TerminalSurface, opts: Options) !font.Metrics {
    var interaction_config = try InteractionConfig.init(opts.alloc, opts.config);
    errdefer interaction_config.deinit(opts.alloc);

    const shared = opts.shared.retain();
    errdefer shared.release();
    setFollowsOutput(shared, opts.config.@"scroll-to-bottom".output);

    try shared.claimRenderer();
    errdefer shared.releaseRenderer();

    shared.mutex.lockUncancelable(global.io());
    terminal_config.applyColorDefaults(
        opts.alloc,
        &shared.terminal,
        terminal_config.colorDefaults(opts.config),
    );
    shared.mutex.unlock(global.io());

    self.* = .{
        .alloc = opts.alloc,
        .runtime = undefined,
        .size = undefined,
        .shared = shared,
        .write_sink = opts.write_sink,
        .macos_option_as_alt = opts.macos_option_as_alt,
        .plain_legacy_keys = opts.plain_legacy_keys,
        .shift_enter_line_feed = opts.shift_enter_line_feed,
        .vt_kam_allowed = opts.config.@"vt-kam-allowed",
        .selection_clear_on_typing = opts.config.@"selection-clear-on-typing",
        .scroll_to_bottom_on_keystroke = opts.config.@"scroll-to-bottom".keystroke,
        .mouse_reporting = opts.config.@"mouse-reporting",
        .interaction_config = interaction_config,
        .interaction = .{},
        .explicit_padding = opts.prepared_layout.explicit_padding,
        .padding_balance = opts.prepared_layout.padding_balance,
        .visible = .init(opts.visible),
        .focused = opts.focused,
    };

    const metrics = try self.runtime.init(.{
        .alloc = opts.alloc,
        .device = opts.device,
        .config = opts.config,
        .rt_surface = opts.rt_surface,
        .terminal = &shared.terminal,
        .mutex = &shared.mutex,
        .prediction = &shared.prediction,
        .follow_limit = &shared.follow_limit,
        .keep_place = &shared.keep_place,
        .prepared_layout = opts.prepared_layout,
        .size = &self.size,
        .event_sink = opts.event_sink,
        .visible = opts.visible,
        .focused = opts.focused,
    });
    errdefer self.runtime.deinit();

    try self.runtime.start();
    return metrics;
}

/// Re-snapshot application configuration without replacing terminal, renderer,
/// platform surface, or interaction state. All fallible derivation completes
/// before messages or canonical terminal state are committed.
pub fn updateConfig(
    self: *TerminalSurface,
    opts: UpdateConfigOptions,
) !void {
    var interaction_config = try InteractionConfig.init(self.alloc, opts.config);
    errdefer interaction_config.deinit(self.alloc);

    const renderer_message = try rendererpkg.Message.initChangeConfig(
        self.alloc,
        opts.config,
    );

    const prepared = opts.prepared_layout.*;
    const defaults = terminal_config.colorDefaults(opts.config);

    self.shared.mutex.lockUncancelable(global.io());
    terminal_config.applyColorDefaults(self.alloc, &self.shared.terminal, defaults);
    self.shared.mutex.unlock(global.io());

    var old_interaction_config = self.interaction_config;
    self.interaction_config = interaction_config;
    self.macos_option_as_alt = opts.macos_option_as_alt;
    self.vt_kam_allowed = opts.config.@"vt-kam-allowed";
    self.selection_clear_on_typing = opts.config.@"selection-clear-on-typing";
    self.scroll_to_bottom_on_keystroke = opts.config.@"scroll-to-bottom".keystroke;
    setFollowsOutput(self.shared, opts.config.@"scroll-to-bottom".output);
    self.mouse_reporting = opts.config.@"mouse-reporting";
    self.explicit_padding = prepared.explicit_padding;
    self.padding_balance = prepared.padding_balance;
    self.size = prepared.size;
    self.syncTerminalCellPixels();
    old_interaction_config.deinit(self.alloc);

    self.runtime.setFontGrid(prepared.font_grid_key, prepared.font_grid);
    opts.prepared_layout.owned = false;
    _ = self.runtime.thread.mailbox.push(global.io(), renderer_message, .{ .forever = {} });
    _ = self.runtime.thread.mailbox.push(global.io(), .{ .resize = prepared.size }, .{ .forever = {} });
    self.runtime.thread.wakeup.notify() catch |err| {
        // The update is fully admitted at this point. Match the main Surface
        // config path: a lost notification is diagnostic, not a false report
        // that callers could interpret as a rolled-back config change.
        log.warn("failed to notify renderer of config change err={}", .{err});
    };
}

pub fn deinit(self: *TerminalSurface) void {
    self.runtime.stop();
    self.deinitInteraction();
    self.runtime.deinit();
    self.shared.releaseRenderer();
    self.shared.release();
    self.interaction_config.deinit(self.alloc);
}

fn deinitInteraction(self: *TerminalSurface) void {
    self.shared.mutex.lockUncancelable(global.io());
    self.interaction.gesture.deinit(&self.shared.terminal);
    self.interaction = .{};
    // The limit was this surface's: a terminal outliving it, shown by another, follows its bottom.
    self.shared.follow_limit.clear(&self.shared.terminal);
    self.shared.keep_place.cancel(&self.shared.terminal);
    self.shared.mutex.unlock(global.io());
}

/// Force a draw from the calling thread without rebuilding terminal state.
pub fn drawFrame(self: *TerminalSurface) !void {
    try self.runtime.renderer.drawFrame(true);
}

/// Ask the renderer thread to rebuild and publish a frame without changing
/// this surface's visibility or focus state.
pub fn requestFrame(self: *TerminalSurface) !void {
    try self.queueAndWake(.request_frame);
}

/// Notify the renderer that canonical terminal state changed. This may be
/// called by a terminal producer after publishing its changes under
/// Shared.mutex.
pub fn terminalChanged(self: *TerminalSurface) !void {
    if (!self.visible.load(.monotonic)) return;
    try self.runtime.thread.wakeup.notify();
}

/// Submit a visibility change. Calls to presentation setters and resize must
/// be serialized by the presentation owner. Visibility is stored before the
/// wake so concurrent terminal producers cannot miss the transition. Callers
/// may retry the same value if notification fails.
pub fn setVisible(self: *TerminalSurface, visible: bool) !void {
    self.visible.store(visible, .monotonic);
    try self.queueAndWake(.{ .visible = visible });
}

/// Submit a focus change. Calls must be serialized with other presentation
/// setters and resize.
pub fn setFocused(self: *TerminalSurface, focused: bool) !void {
    if (self.focused == focused) return;
    try self.queueAndWake(.{ .focus = focused });
    self.focused = focused;
}

/// Resize renderer presentation without changing canonical terminal geometry.
/// Calls must be serialized with the presentation setters.
pub fn resize(self: *TerminalSurface, screen: rendererpkg.ScreenSize) !void {
    if (self.size.screen.equals(screen)) return;

    var size = self.size;
    size.screen = screen;
    if (self.padding_balance == .false) {
        size.padding = self.explicit_padding;
    } else {
        size.balancePadding(self.explicit_padding, self.padding_balance);
    }

    try self.queueAndWake(.{ .resize = size });
    self.size = size;
    self.syncTerminalCellPixels();
}

/// Give the terminal this surface's cell size in pixels. tmux sizes the
/// terminal in cells only, and Kitty images need pixel geometry to place.
fn syncTerminalCellPixels(self: *TerminalSurface) void {
    const cell = self.size.cell;
    if (cell.width == 0 or cell.height == 0) return;
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    const t = &self.shared.terminal;
    t.width_px = std.math.mul(u32, t.cols, cell.width) catch std.math.maxInt(u32);
    t.height_px = std.math.mul(u32, t.rows, cell.height) catch std.math.maxInt(u32);
}

/// Draw `rows` presentation rows below the canonical grid, for a host that
/// lays its own chrome over the bottom of the surface. While scrolled back
/// they show the history below the viewport; at the bottom they stay blank.
/// The canonical terminal geometry is unchanged.
pub fn setBottomOverscanRows(self: *TerminalSurface, rows: u16) !void {
    if (self.bottom_overscan_rows == rows) return;
    try self.queueAndWake(.{ .bottom_overscan_rows = rows });
    self.bottom_overscan_rows = rows;
}

/// Draw `rows` presentation rows above the canonical grid, for a host that
/// lays its own chrome over the top of the surface. They show the history
/// above the viewport where there is any and are blank otherwise, so the
/// canonical grid's first row starts `rows` cells below the top padding.
/// Pointer, selection, link and image points, and cursor and selection
/// geometry, account for them. The canonical terminal geometry is unchanged.
pub fn setTopOverscanRows(self: *TerminalSurface, rows: u16) !void {
    if (self.top_overscan_rows == rows) return;
    try self.queueAndWake(.{ .top_overscan_rows = rows });
    self.top_overscan_rows = rows;
}

/// The surface size as the pointer sees it: the top overscan rows are part
/// of the top padding, so grid row 0 is the canonical grid's first row.
fn pointerSize(self: *const TerminalSurface) rendererpkg.Size {
    var size = self.size;
    size.padding.top +|= std.math.mul(u32, self.top_overscan_rows, size.cell.height) catch
        std.math.maxInt(u32);
    return size;
}

pub fn desiredGridSize(self: *const TerminalSurface) rendererpkg.GridSize {
    return self.size.grid();
}

/// Return the terminal interaction state from one synchronized snapshot.
pub fn interactionState(self: *TerminalSurface) InteractionState {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    return self.normalizeAndSnapshotInteractionLocked();
}

/// Snapshot the canonical selection in the current presentation viewport.
pub fn selectionSnapshot(self: *TerminalSurface) SelectionSnapshot {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    return self.selectionSnapshotLocked();
}

/// Snapshot the active screen's logical cursor-cell geometry in the current
/// presentation viewport.
pub fn cursorGeometry(self: *TerminalSurface) CellGeometry {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    return self.cursorGeometryLocked();
}

/// Replace the composition text drawn over the cursor, as
/// `Surface.preeditCallback` does for a process-owning surface. Null or empty
/// text clears it. This is presentation only: nothing is written to the write
/// sink, terminal contents are unchanged, and the selection is left to the
/// host, which owns the composition. Invalid UTF-8 is invalid input and keeps
/// the previous text. The new text is published before a wake can fail.
pub fn setPreedit(self: *TerminalSurface, text: ?[]const u8) !void {
    const next = try preeditFromUtf8(self.alloc, text orelse "");
    const previous = previous: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());
        const previous = self.runtime.state.preedit;
        if (previous == null and next == null) return;
        self.runtime.state.preedit = next;
        self.shared.terminal.flags.dirty.preedit = true;
        break :previous previous;
    };
    if (previous) |preedit| preedit.deinit(self.alloc);
    try self.terminalChanged();
}

/// The renderer's preedit for UTF-8 text, built as `Surface.preeditCallback`
/// builds it: one entry per codepoint with a cell width, and null when no
/// codepoint has one.
fn preeditFromUtf8(
    alloc: std.mem.Allocator,
    text: []const u8,
) !?rendererpkg.State.Preedit {
    const view = std.unicode.Utf8View.init(text) catch
        return error.InvalidInput;
    var codepoints: std.ArrayList(rendererpkg.State.Preedit.Codepoint) = .empty;
    defer codepoints.deinit(alloc);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const width: usize = @intCast(unicode.table.get(cp).width);
        // The renderer draws preedit one cell run per codepoint, so a
        // zero-width codepoint has nowhere to go.
        if (width <= 0) continue;
        try codepoints.append(alloc, .{ .codepoint = cp, .wide = width >= 2 });
    }
    if (codepoints.items.len == 0) return null;
    return .{ .codepoints = try codepoints.toOwnedSlice(alloc) };
}

/// Select the canonical Ghostty word at a presentation point. An unwritten
/// cell clears the selection. The committed snapshot is filled before a wake
/// can fail.
pub fn selectWord(
    self: *TerminalSurface,
    x: f64,
    y: f64,
    out: *SelectionSnapshot,
) !void {
    const changed = changed: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());

        if (self.placePendingLocked()) {
            out.* = self.selectionSnapshotLocked();
            break :changed false;
        }

        const pin = self.selectionPinLocked(x, y) catch |err| {
            out.* = self.selectionSnapshotLocked();
            return err;
        };
        const screen = self.shared.terminal.screens.active;
        const selection = if (pin) |value|
            screen.selectWord(
                value,
                self.interaction_config.word_chars,
            )
        else
            null;
        const did_change = self.applySelectionLocked(selection) catch |err| {
            out.* = self.selectionSnapshotLocked();
            return err;
        };
        out.* = self.selectionSnapshotLocked();
        break :changed did_change;
    };

    if (changed) try self.terminalChanged();
}

/// Select a configured or OSC 8 link at a presentation point. A successful
/// no-match leaves the canonical selection untouched. `out_target` is owned by
/// this surface only for OSC 8, whose target can differ from visible text.
pub fn selectLink(
    self: *TerminalSurface,
    x: f64,
    y: f64,
    out: *SelectionSnapshot,
    out_matched: *bool,
    out_target: *?[:0]const u8,
) !void {
    out_matched.* = false;
    out_target.* = null;
    const changed = changed: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());

        if (self.placePendingLocked()) {
            out.* = self.selectionSnapshotLocked();
            break :changed false;
        }

        const pin = self.selectionPinLocked(x, y) catch |err| {
            out.* = self.selectionSnapshotLocked();
            return err;
        } orelse {
            out.* = self.selectionSnapshotLocked();
            break :changed false;
        };
        const screen = self.shared.terminal.screens.active;
        var selection: terminal.Selection = undefined;
        var target: ?[:0]const u8 = null;
        if (terminal_link.selectHyperlink(pin)) |hyperlink| {
            selection = hyperlink.selection;
            target = self.alloc.dupeSentinel(u8, hyperlink.uri, 0) catch |err| {
                out.* = self.selectionSnapshotLocked();
                return err;
            };
        } else if (self.interaction_config.links.matchAtPin(
            self.alloc,
            screen,
            pin,
            null,
        ) catch |err| {
            out.* = self.selectionSnapshotLocked();
            return err;
        }) |configured| {
            selection = configured.selection;
        } else {
            out.* = self.selectionSnapshotLocked();
            break :changed false;
        }
        errdefer if (target) |value| self.alloc.free(value);

        const changed = self.applySelectionLocked(selection) catch |err| {
            out.* = self.selectionSnapshotLocked();
            return err;
        };
        out.* = self.selectionSnapshotLocked();
        out_matched.* = true;
        out_target.* = target;
        break :changed changed;
    };

    if (changed) self.terminalChanged() catch |err| {
        if (out_target.*) |target| self.alloc.free(target);
        out_target.* = null;
        out_matched.* = false;
        return err;
    };
}

/// A caller-owned RGBA8 copy of a kitty image's pixels.
pub const ImageCopy = struct {
    width: u32,
    height: u32,
    /// width * height * 4 bytes, allocated with the allocator passed to
    /// imageAt.
    rgba: []u8,
};

pub const ImageAtError = error{ InvalidInput, OutOfMemory };

/// Copy the kitty image whose placement covers a presentation point,
/// converted to RGBA8. The point uses the same space as selectLink and
/// follows the scrolled viewport. Overlapping placements resolve to the
/// highest z, then the most recently transmitted image. When no
/// placement covers the point, a unicode placeholder cell there resolves
/// to the image it draws. Pending images never match.
/// Returns null when nothing covers the point.
pub fn imageAt(
    self: *TerminalSurface,
    alloc: std.mem.Allocator,
    x: f64,
    y: f64,
) ImageAtError!?ImageCopy {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());

    const pin = try self.selectionPinLocked(x, y) orelse return null;
    const t = &self.shared.terminal;
    const pages = &t.screens.active.pages;
    const point_y: i64 = pages.pointFromPin(.screen, pin).?.screen.y;
    const point_x: i64 = pin.x;
    const storage = &t.screens.active.kitty_images;

    var best: ?terminal.kitty.graphics.Image = null;
    var best_z: i32 = 0;
    var it = storage.placements.iterator();
    while (it.next()) |kv| {
        const p = kv.value_ptr;
        const origin: struct { pin: *const terminal.Pin, h: i32 = 0, v: i32 = 0 } =
            switch (p.location) {
                .pin => |value| .{ .pin = value },
                .virtual => continue,
                .relative => |rel| origin: {
                    const chain = storage.resolveChain(rel) orelse continue;
                    switch (chain.root.location) {
                        .pin => |value| break :origin .{
                            .pin = value,
                            .h = chain.horizontal_offset,
                            .v = chain.vertical_offset,
                        },
                        .virtual, .relative => continue,
                    }
                },
            };
        if (origin.pin.garbage) continue;
        const image = storage.imageById(kv.key_ptr.image_id) orelse continue;
        if (image.data.isPending()) continue;

        // The same geometry the renderer uses in prepKittyPlacement.
        const grid = p.gridSize(image, t);
        if (grid.cols == 0 or grid.rows == 0) continue;
        const origin_y = pages.pointFromPin(.screen, origin.pin.*) orelse continue;
        const top: i64 = @as(i64, origin_y.screen.y) + origin.v;
        const left: i64 = @as(i64, origin.pin.x) + origin.h;
        if (point_y < top or point_y >= top + grid.rows) continue;
        if (point_x < left or point_x >= left + grid.cols) continue;

        if (best) |current| {
            if (p.z < best_z) continue;
            if (p.z == best_z and image.generation <= current.generation) continue;
        }
        best = image;
        best_z = p.z;
    }

    const image = best orelse placeholderImageAt(t, pin) orelse return null;
    const bytes = image.data.bytes() orelse return null;
    const rgba = try terminal.kitty.graphics.pixel.rgbaFromFormat(
        alloc,
        image.format,
        bytes,
    );
    return .{ .width = image.width, .height = image.height, .rgba = rgba };
}

/// Unicode placeholder cells in the viewport whose image isn't stored: the
/// cells of one image id, as the smallest box of viewport cells that holds
/// them. tmux keeps a pane's placeholder text but never its kitty uploads,
/// so a pane recaptured after its upload was lost shows these as blank.
pub const MissingImage = extern struct {
    image_id: u32,
    col: u32,
    row: u32,
    cols: u32,
    rows: u32,
};

/// Fill `out` with the viewport's placeholder runs whose image isn't in the
/// store, merged per image id, top to bottom. Returns how many were found,
/// which may be more than `out` holds; past `out`, runs no longer merge, so
/// the count only says there are more. An image still uploading counts as
/// stored.
pub fn missingImages(self: *TerminalSurface, out: []MissingImage) usize {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());

    const screen = self.shared.terminal.screens.active;
    const pages = &screen.pages;
    const storage = &screen.kitty_images;
    const bottom_right = pages.getBottomRight(.viewport) orelse return 0;
    var top_left = pages.getTopLeft(.viewport);
    top_left.x = 0;

    var count: usize = 0;
    var it = kitty_placeholders.placementIterator(top_left, bottom_right);
    runs: while (it.next()) |vp| {
        if (storage.imageById(vp.image_id) != null) continue;
        const point = pages.pointFromPin(.viewport, vp.pin) orelse continue;
        const row: u32 = @intCast(point.viewport.y);
        const col: u32 = @intCast(point.viewport.x);
        for (out[0..@min(count, out.len)]) |*box| {
            if (box.image_id != vp.image_id) continue;
            const right = @max(box.col + box.cols, col + vp.width);
            const bottom = @max(box.row + box.rows, row + 1);
            box.col = @min(box.col, col);
            box.row = @min(box.row, row);
            box.cols = right - box.col;
            box.rows = bottom - box.row;
            continue :runs;
        }
        if (count < out.len) out[count] = .{
            .image_id = vp.image_id,
            .col = col,
            .row = row,
            .cols = vp.width,
            .rows = 1,
        };
        count += 1;
    }
    return count;
}

/// The image drawn by the unicode placeholder run covering pin, using the
/// same placeholder decoding as the renderer. Requires the virtual
/// placement the run refers to, as drawing does. Caller holds the lock.
fn placeholderImageAt(
    t: *const terminal.Terminal,
    pin: terminal.Pin,
) ?terminal.kitty.graphics.Image {
    const kitty_unicode = terminal.kitty.graphics.unicode;
    if (!pin.rowAndCell().row.kitty_virtual_placeholder) return null;
    if (pin.rowAndCell().cell.codepoint() != kitty_unicode.placeholder) return null;

    const storage = &t.screens.active.kitty_images;
    var row_start = pin;
    row_start.x = 0;
    var it = kitty_placeholders.placementIterator(row_start, row_start);
    while (it.next()) |vp| {
        if (pin.x < vp.pin.x or pin.x >= vp.pin.x + vp.width) continue;
        _ = storage.placeholderTarget(vp.image_id, vp.placement_id) orelse
            return null;
        const image = storage.imageById(vp.image_id) orelse return null;
        if (image.data.isPending()) return null;
        return image;
    }
    return null;
}

/// Move one role-stable canonical endpoint to a presentation point. Crossing
/// the other endpoint preserves the endpoint roles and selection direction.
pub fn setSelectionEndpoint(
    self: *TerminalSurface,
    endpoint: SelectionEndpoint,
    x: f64,
    y: f64,
    out: *SelectionSnapshot,
) !void {
    const changed = changed: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());

        if (self.placePendingLocked()) {
            out.* = self.selectionSnapshotLocked();
            break :changed false;
        }

        const screen = self.shared.terminal.screens.active;
        var selection = screen.selection orelse {
            out.* = self.selectionSnapshotLocked();
            return error.InvalidInput;
        };
        const pin = (self.selectionPinLocked(x, y) catch |err| {
            out.* = self.selectionSnapshotLocked();
            return err;
        }) orelse {
            out.* = self.selectionSnapshotLocked();
            return error.InvalidInput;
        };
        const target = switch (endpoint) {
            .start => selection.startPtr(),
            .end => selection.endPtr(),
        };
        if (target.*.eql(pin)) {
            out.* = self.selectionSnapshotLocked();
            break :changed false;
        }

        target.* = pin;
        // The selection is already tracked. Reinstalling the same tracked
        // pins marks selection damage without allocating replacement pins.
        screen.select(selection) catch unreachable;
        out.* = self.selectionSnapshotLocked();
        break :changed true;
    };

    if (changed) try self.terminalChanged();
}

/// Clear the canonical selection. This is idempotent.
pub fn clearSelection(
    self: *TerminalSurface,
    out: *SelectionSnapshot,
) !void {
    const changed = changed: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());
        const did_change = self.clearSelectionLocked();
        out.* = self.selectionSnapshotLocked();
        break :changed did_change;
    };

    if (changed) try self.terminalChanged();
}

/// Scroll to an absolute row plus fractional cell offset. The canonical
/// terminal viewport and renderer presentation offset are published together.
/// The output is filled before any notification failure is returned. Repeating
/// the same position is a no-op; retry a failed wake with `terminalChanged`.
pub fn scrollToPosition(
    self: *TerminalSurface,
    row: usize,
    cell_offset: f64,
    out: *InteractionState,
) !void {
    std.debug.assert(std.math.isFinite(cell_offset));

    self.shared.mutex.lockUncancelable(global.io());
    // The embedder moves the viewport itself: a follow limit set for the place it showed goes.
    self.shared.follow_limit.clear(&self.shared.terminal);
    // With a place kept across an erase still pending, the viewport's rows aren't there to scroll: the place
    // moves instead, in the numbering before the erase the embedder still has, and the read below puts the
    // viewport there if the rows have come. A scroll to the bottom drops the place; its row is in the old
    // numbering too, so the viewport goes to the bottom of what is printed now, not to that row.
    if (self.shared.keep_place.reported(&self.shared.terminal)) |pending| {
        const wanted = normalizeScrollPosition(row, cell_offset, scrollbarMaxRow(.{
            .total = pending.total,
            .offset = pending.offset,
            .len = pending.len,
            .cell_offset = 0,
        }));
        const aimed = self.shared.keep_place.aim(&self.shared.terminal, wanted.row, wanted.cell_offset);
        if (aimed != .none) {
            if (aimed == .bottom) {
                self.shared.terminal.scrollViewport(.bottom);
                self.runtime.state.scroll_cell_offset = 0;
            }
            out.* = self.normalizeAndSnapshotInteractionLocked();
            self.shared.mutex.unlock(global.io());
            return self.terminalChanged();
        }
    }
    const before = self.normalizeAndSnapshotInteractionLocked();
    const max_row = scrollbarMaxRow(before.scrollbar);
    const position = normalizeScrollPosition(row, cell_offset, max_row);
    const row_changed = position.row != before.scrollbar.offset;
    const fraction_changed = position.cell_offset !=
        self.runtime.state.scroll_cell_offset;

    if (row_changed) {
        self.shared.terminal.scrollViewport(.{ .row = position.row });
    }
    self.runtime.state.scroll_cell_offset = position.cell_offset;
    out.* = self.normalizeAndSnapshotInteractionLocked();
    self.shared.mutex.unlock(global.io());

    if (row_changed or fraction_changed) try self.terminalChanged();
}

/// Sets the row the viewport stops at rather than follow the bottom past it, counted as a scrollbar's offset counts,
/// or clears it for null (`remux/follow_limit.zig`). The limit is used once, and goes when the viewport is moved
/// any other way first. True when a limit is set. Nothing is drawn differently until output takes the bottom past
/// the row, so this doesn't wake the renderer.
pub fn setFollowLimit(self: *TerminalSurface, row: ?usize) !bool {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    return try self.shared.follow_limit.set(&self.shared.terminal, row);
}

/// With the renderer scrolling to the bottom on output, no place is kept across an erase: it would be undone.
fn setFollowsOutput(shared: *Shared, value: bool) void {
    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    shared.keep_place.setFollowsOutput(&shared.terminal, value);
}

/// A place kept across an erase is pending (`remux/keep_place.zig`): the viewport is at the bottom of a history
/// half printed, whose rows no frame shows. A press, a selection or a hover would land on those rows rather than
/// the ones on screen, so they are ignored until the place is put back or dropped, about 150 ms at most outside a
/// synchronized update.
fn placePendingLocked(self: *TerminalSurface) bool {
    const term = &self.shared.terminal;
    // Put back first when its rows have come or its wait is up, as a frame or a read of the scroll state would:
    // with no frame taken since (the renderer paused, say), the pointer isn't ignored for longer than the place
    // is really pending.
    _ = self.shared.keep_place.frame(term, global.io(), &self.runtime.state.scroll_cell_offset);
    return self.shared.keep_place.reported(term) != null;
}

fn normalizeAndSnapshotInteractionLocked(
    self: *TerminalSurface,
) InteractionState {
    const term = &self.shared.terminal;
    // A place kept across an erase is put back for this read as for the next frame, when its rows are there.
    _ = self.shared.keep_place.frame(term, global.io(), &self.runtime.state.scroll_cell_offset);
    // A follow limit output went past stops the viewport for this read as for the next frame.
    if (self.shared.follow_limit.apply(term)) self.runtime.state.scroll_cell_offset = 0;
    const screen = term.screens.active;
    const scrollbar = screen.pages.scrollbar();
    const max_row = if (scrollbar.total > scrollbar.len)
        scrollbar.total - scrollbar.len
    else
        0;
    if (scrollbar.offset >= max_row) {
        self.runtime.state.scroll_cell_offset = 0;
    }
    const mouse_captured = self.mouse_reporting and
        term.flags.mouse_event != .none;

    const kept = self.shared.keep_place.reported(term);
    return .{
        .scrollbar = if (kept) |place| .{
            .total = place.total,
            .offset = place.offset,
            .len = place.len,
            .cell_offset = place.cell_offset,
        } else .{
            .total = scrollbar.total,
            .offset = scrollbar.offset,
            .len = scrollbar.len,
            .cell_offset = self.runtime.state.scroll_cell_offset,
        },
        .place_pending = kept != null,
        .place_restores = self.shared.keep_place.restores,
        .route = if (mouse_captured)
            .remote_mouse
        else if (term.screens.active_key == .alternate and
            term.flags.mouse_event == .none and
            term.modes.get(.mouse_alternate_scroll))
            .alternate_screen_cursor
        else
            .viewport,
        .mouse_captured = mouse_captured,
        .has_selection = screen.selection != null,
    };
}

fn scrollbarMaxRow(scrollbar: Scrollbar) usize {
    return if (scrollbar.total > scrollbar.len)
        scrollbar.total - scrollbar.len
    else
        0;
}

fn saturatedFloatToUsize(value: f64) usize {
    if (!std.math.isFinite(value) or value <= 0) return 0;
    const max_float: f64 = @floatFromInt(std.math.maxInt(usize));
    if (value >= max_float) return std.math.maxInt(usize);
    return @intFromFloat(value);
}

fn normalizeScrollPosition(
    row: usize,
    cell_offset: f64,
    max_row: usize,
) ScrollPosition {
    std.debug.assert(std.math.isFinite(cell_offset));

    var normalized_row = row;
    var fraction = cell_offset;
    if (fraction < 0 or fraction >= 1) {
        const carry = @floor(fraction);
        fraction -= carry;
        if (carry > 0) {
            const carry_usize = saturatedFloatToUsize(carry);
            normalized_row = if (carry_usize >
                std.math.maxInt(usize) - normalized_row)
                std.math.maxInt(usize)
            else
                normalized_row + carry_usize;
        } else if (carry < 0) {
            const carry_usize = saturatedFloatToUsize(-carry);
            if (carry_usize > normalized_row) {
                return .{ .row = 0, .cell_offset = 0 };
            }
            normalized_row -= carry_usize;
        }
    }

    normalized_row = @min(normalized_row, max_row);
    if (normalized_row >= max_row) {
        return .{ .row = max_row, .cell_offset = 0 };
    }
    return .{ .row = normalized_row, .cell_offset = fraction };
}

const PointerSnapshot = struct {
    event: input.mouse_encode.Event,
    opts: input.mouse_encode.Options,
    last_cell: ?terminal.point.Coordinate,
};

/// Update the interaction pointer and modifiers, continue a local
/// left-selection drag, or report one remote motion event. The host serializes
/// this with the other presentation operations.
pub fn pointerPosition(
    self: *TerminalSurface,
    x: f64,
    y: f64,
    mods: input.Mods,
) InputResult {
    if (!self.validPointerCoordinates(x, y)) {
        return .invalid_input;
    }

    var changed = false;
    var snapshot: ?PointerSnapshot = null;
    self.shared.mutex.lockUncancelable(global.io());
    if (self.placePendingLocked()) return self.finishInteractionLocked(false, .not_accepted);
    const term = &self.shared.terminal;
    const pos: input.mouse_encode.Event.Pos = .{
        .x = @floatCast(x),
        .y = @floatCast(y),
    };
    self.interaction.pointer = pos;
    self.interaction.mods = mods.binding();
    if (self.remoteMouseLocked()) {
        self.cancelLocalGestureLocked();
        var opts: input.mouse_encode.Options = .fromTerminal(term, self.pointerSize());
        opts.any_button_pressed = self.interaction.reported_pressed.count() != 0;
        snapshot = .{
            .event = .{
                .action = .motion,
                .button = self.firstReportedButtonLocked(),
                .mods = mods,
                .pos = pos,
            },
            .opts = opts,
            .last_cell = self.interaction.last_reported_cell,
        };
    } else {
        self.clearRemoteStateLocked();
        if (self.interaction.local_left_pressed) {
            if (self.pointerPinLocked(x, y)) |pin| {
                if (self.interaction.gesture.drag(term, .{
                    .pin = pin,
                    .xpos = x,
                    .ypos = y,
                    .rectangle = SurfaceMouse.isRectangleSelectState(mods),
                    .word_boundary_codepoints = self.interaction_config.word_chars,
                    .geometry = .{
                        .columns = self.pointerSize().grid().columns,
                        .cell_width = self.size.cell.width,
                        .padding_left = self.size.padding.left,
                        .screen_height = self.size.screen.height,
                    },
                })) |selection| {
                    changed = self.applySelectionLocked(selection) catch {
                        self.cancelLocalGestureLocked();
                        self.shared.mutex.unlock(global.io());
                        if (changed) self.committedStateChanged();
                        return .out_of_memory;
                    } or changed;
                }
            }
        }
    }
    self.shared.mutex.unlock(global.io());

    if (changed) self.committedStateChanged();
    var report = snapshot orelse return .consumed_no_output;
    const admission = self.admitMouseReport(&report);
    if (admission.result == .sent) {
        self.shared.mutex.lockUncancelable(global.io());
        self.interaction.last_reported_cell = admission.last_cell;
        self.shared.mutex.unlock(global.io());
    }
    return admission.result;
}

/// Submit a mouse button transition. Remote transitions are committed only
/// after the complete encoding is accepted. Local interaction accepts the left
/// button only and delegates selection semantics to SelectionGesture.
pub fn mouseButton(
    self: *TerminalSurface,
    state: input.MouseButtonState,
    button: input.MouseButton,
    mods: input.Mods,
) InputResult {
    if (button == .unknown or button == .ten or button == .eleven) {
        return .not_accepted;
    }
    var changed = false;
    var snapshot: ?PointerSnapshot = null;
    var reported_pressed = std.bit_set.Static(input.MouseButton.max + 1).empty;

    self.shared.mutex.lockUncancelable(global.io());
    // A release still goes through, so a button pressed before the erase doesn't stay down.
    if (state == .press and self.placePendingLocked()) {
        return self.finishInteractionLocked(false, .not_accepted);
    }
    const term = &self.shared.terminal;
    self.interaction.mods = mods.binding();
    if (self.remoteMouseLocked()) {
        self.cancelLocalGestureLocked();
        const pos = self.interaction.pointer orelse {
            return self.finishInteractionLocked(changed, .not_accepted);
        };
        reported_pressed = self.interaction.reported_pressed;
        const index: usize = @intCast(@backingInt(button));
        switch (state) {
            .press => reported_pressed.set(index),
            .release => reported_pressed.unset(index),
        }
        var opts: input.mouse_encode.Options = .fromTerminal(term, self.pointerSize());
        opts.any_button_pressed = reported_pressed.count() != 0;
        snapshot = .{
            .event = .{
                .action = switch (state) {
                    .press => .press,
                    .release => .release,
                },
                .button = button,
                .mods = mods,
                .pos = pos,
            },
            .opts = opts,
            .last_cell = self.interaction.last_reported_cell,
        };
    } else {
        self.clearRemoteStateLocked();
        if (button != .left) {
            return self.finishInteractionLocked(changed, .not_accepted);
        }

        switch (state) {
            .press => {
                if (self.interaction.local_left_pressed) {
                    return self.finishInteractionLocked(
                        changed,
                        .consumed_no_output,
                    );
                }
                const pointer = self.interaction.pointer orelse {
                    return self.finishInteractionLocked(
                        changed,
                        .not_accepted,
                    );
                };
                const pin = self.pointerPinLocked(pointer.x, pointer.y) orelse {
                    return self.finishInteractionLocked(
                        changed,
                        .not_accepted,
                    );
                };
                const now = std.Io.Timestamp.now(global.io(), .awake);
                const selection = self.interaction.gesture.press(term, .{
                    .time = now,
                    .pin = pin,
                    .xpos = pointer.x,
                    .ypos = pointer.y,
                    .max_distance = @floatFromInt(self.size.cell.width),
                    .repeat_interval = self.interaction_config.click_repeat_interval,
                    .word_boundary_codepoints = self.interaction_config.word_chars,
                }) catch {
                    return self.finishInteractionLocked(
                        changed,
                        .out_of_memory,
                    );
                };
                changed = (self.applySelectionLocked(selection) catch {
                    self.interaction.gesture.reset(term);
                    return self.finishInteractionLocked(
                        changed,
                        .out_of_memory,
                    );
                }) or changed;
                self.interaction.local_left_pressed = true;
            },
            .release => {
                if (!self.interaction.local_left_pressed) {
                    return self.finishInteractionLocked(
                        changed,
                        .consumed_no_output,
                    );
                }
                const pin = if (self.interaction.pointer) |pointer|
                    self.pointerPinLocked(pointer.x, pointer.y)
                else
                    null;
                self.interaction.gesture.release(term, .{ .pin = pin });
                self.interaction.local_left_pressed = false;
            },
        }
    }
    self.shared.mutex.unlock(global.io());

    var report = snapshot orelse {
        if (changed) self.committedStateChanged();
        return .consumed_no_output;
    };
    const admission = self.admitMouseReport(&report);
    if (admission.result == .sent or
        admission.result == .consumed_no_output)
    {
        self.shared.mutex.lockUncancelable(global.io());
        if (admission.result == .sent) {
            self.interaction.last_reported_cell = admission.last_cell;
        }
        self.interaction.reported_pressed = reported_pressed;
        changed = self.clearSelectionLocked() or changed;
        self.shared.mutex.unlock(global.io());
    }
    if (changed) self.committedStateChanged();
    return admission.result;
}

fn finishInteractionLocked(
    self: *TerminalSurface,
    changed: bool,
    result: InputResult,
) InputResult {
    self.shared.mutex.unlock(global.io());
    if (changed) self.committedStateChanged();
    return result;
}

/// Handle local pressure selection. Pressure is never reported remotely.
pub fn mousePressure(
    self: *TerminalSurface,
    stage: input.MousePressureStage,
    pressure: f64,
) InputResult {
    if (!std.math.isFinite(pressure)) return .invalid_input;

    var changed = false;
    self.shared.mutex.lockUncancelable(global.io());
    if (stage != .none and self.placePendingLocked()) {
        return self.finishInteractionLocked(false, .not_accepted);
    }
    const term = &self.shared.terminal;
    if (stage == .none) {
        self.interaction.pressure_stage = .none;
    } else if (self.remoteMouseLocked()) {
        self.cancelLocalGestureLocked();
        self.interaction.pressure_stage = stage;
    } else if (stage != self.interaction.pressure_stage) {
        self.interaction.pressure_stage = stage;
        if (stage == .deep and self.interaction.local_left_pressed) {
            if (self.interaction.gesture.deepPress(term, .{
                .word_boundary_codepoints = self.interaction_config.word_chars,
            })) |selection| {
                changed = self.applySelectionLocked(selection) catch {
                    self.interaction.local_left_pressed = false;
                    self.shared.mutex.unlock(global.io());
                    return .out_of_memory;
                };
            }
        }
    }
    self.shared.mutex.unlock(global.io());

    if (changed) self.committedStateChanged();
    return .consumed_no_output;
}

fn validPointerCoordinates(
    self: *const TerminalSurface,
    x: f64,
    y: f64,
) bool {
    return validPointerCoordinate(x, self.size.padding.left) and
        validPointerCoordinate(y, self.pointerSize().padding.top);
}

fn validPointerCoordinate(value: f64, padding: u32) bool {
    if (!std.math.isFinite(value)) return false;
    // 2^31 - 128 is the largest f32 below the positive i32 boundary.
    // Validate the rounded terminal-space value too because the mouse encoder
    // subtracts padding before converting SGR-pixel coordinates to i32.
    const max_surface_f32: f64 = 2_147_483_520;
    if (value < -max_surface_f32 or value > max_surface_f32) return false;
    const narrowed: f32 = @floatCast(value);
    const terminal_value = @as(f64, @floatCast(narrowed)) -
        @as(f64, @floatFromInt(padding));
    const rounded = @round(terminal_value);
    return rounded >= @as(f64, @floatFromInt(std.math.minInt(i32))) and
        rounded <= @as(f64, @floatFromInt(std.math.maxInt(i32)));
}

fn rendererPointLocked(
    self: *const TerminalSurface,
    x: f64,
    y: f64,
) ?terminal.point.Coordinate {
    if (x < 0 or y < 0 or
        x > @as(f64, @floatFromInt(self.size.screen.width)) or
        y > @as(f64, @floatFromInt(self.size.screen.height))) return null;
    const size = self.pointerSize();
    const grid = (rendererpkg.Coordinate{ .surface = .{ .x = x, .y = y } })
        .convert(.grid, size).grid;
    if (self.runtime.state.scroll_cell_offset == 0) {
        return .{ .x = grid.x, .y = grid.y };
    }

    const cell_height: f64 = @floatFromInt(self.size.cell.height);
    const grid_height = @as(f64, @floatFromInt(size.grid().rows)) *
        cell_height;
    const terminal_y = @min(
        grid_height,
        @max(
            0,
            y - @as(f64, @floatFromInt(size.padding.top)),
        ),
    );
    const row_float = terminal_y / cell_height +
        self.runtime.state.scroll_cell_offset;
    if (row_float > @as(f64, @floatFromInt(std.math.maxInt(u32)))) {
        return null;
    }
    return .{ .x = grid.x, .y = @intFromFloat(@floor(row_float)) };
}

/// Resolve presentation pixels through the fractional viewport offset. A
/// positive offset exposes the next terminal row at the bottom; PageList is the
/// authority on whether that row exists.
fn pointerPinLocked(
    self: *const TerminalSurface,
    x_value: anytype,
    y_value: anytype,
) ?terminal.Pin {
    const x: f64 = @floatCast(x_value);
    const y: f64 = @floatCast(y_value);
    const viewport = self.rendererPointLocked(x, y) orelse return null;
    const pages = &self.shared.terminal.screens.active.pages;
    // In the top overscan rows the point is in the history above the
    // viewport, or on nothing when there is none.
    if (self.rowsAboveViewportLocked(y)) |above| {
        var top = pages.pin(.{ .viewport = .{ .x = viewport.x, .y = 0 } }) orelse
            return null;
        top = top.up(above) orelse return null;
        return top;
    }
    return pages.pin(.{
        .viewport = viewport,
    });
}

/// How many rows above the viewport's top row a point in the top overscan
/// rows is, or null when it is not above the canonical grid.
fn rowsAboveViewportLocked(self: *const TerminalSurface, y: f64) ?usize {
    if (self.top_overscan_rows == 0) return null;
    const cell_height: f64 = @floatFromInt(self.size.cell.height);
    if (!(cell_height > 0)) return null;
    const grid_top: f64 = @floatFromInt(self.pointerSize().padding.top);
    const row = (y - grid_top) / cell_height + self.runtime.state.scroll_cell_offset;
    if (row >= 0) return null;
    const above = @ceil(-row);
    if (above > @as(f64, @floatFromInt(self.top_overscan_rows)) + 1) return null;
    return @intFromFloat(above);
}

fn selectionPinLocked(
    self: *const TerminalSurface,
    x: f64,
    y: f64,
) error{InvalidInput}!?terminal.Pin {
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or
        x < 0 or y < 0 or
        x >= @as(f64, @floatFromInt(self.size.screen.width)) or
        y >= @as(f64, @floatFromInt(self.size.screen.height)))
    {
        return error.InvalidInput;
    }
    return self.pointerPinLocked(x, y);
}

fn selectionSnapshotLocked(self: *const TerminalSurface) SelectionSnapshot {
    const screen = self.shared.terminal.screens.active;
    const selection = screen.selection orelse return .{};
    return .{
        .start = self.cellGeometryLocked(selection.start()),
        .end = self.cellGeometryLocked(selection.end()),
        .active = true,
        .rectangle = selection.rectangle,
    };
}

fn cursorGeometryLocked(self: *const TerminalSurface) CellGeometry {
    const screen = self.shared.terminal.screens.active;
    const cursor = screen.cursor;
    const scrollbar = screen.pages.scrollbar();
    const active_top = scrollbar.total - scrollbar.len;
    const cursor_row = std.math.add(
        usize,
        active_top,
        cursor.y,
    ) catch return .{};
    if (cursor_row < scrollbar.offset) return .{};
    const viewport_y = cursor_row - scrollbar.offset;

    return self.cellGeometryAtViewportCoordinateLocked(.{
        .x = cursor.x,
        .y = std.math.cast(u32, viewport_y) orelse return .{},
    });
}

fn cellGeometryLocked(
    self: *const TerminalSurface,
    pin: terminal.Pin,
) CellGeometry {
    const pages = &self.shared.terminal.screens.active.pages;
    if (pages.pointFromPin(.viewport, pin)) |point| {
        return self.cellGeometryAtViewportCoordinateLocked(point.viewport);
    }
    // A pin in the history drawn in the top overscan rows.
    if (self.top_overscan_rows == 0) return .{};
    const pin_y = (pages.pointFromPin(.screen, pin) orelse return .{}).screen.y;
    const top = pages.getTopLeft(.viewport);
    const top_y = (pages.pointFromPin(.screen, top) orelse return .{}).screen.y;
    if (pin_y >= top_y) return .{};
    return self.cellGeometryAtRowLocked(
        pin.x,
        -@as(f64, @floatFromInt(top_y - pin_y)),
    );
}

fn cellGeometryAtViewportCoordinateLocked(
    self: *const TerminalSurface,
    coord: terminal.point.Coordinate,
) CellGeometry {
    return self.cellGeometryAtRowLocked(coord.x, @floatFromInt(coord.y));
}

/// Geometry of the cell at column `col` and viewport row `row`, negative
/// in the history drawn in the top overscan rows.
fn cellGeometryAtRowLocked(
    self: *const TerminalSurface,
    col: anytype,
    row: f64,
) CellGeometry {
    const cell_width: f64 = @floatFromInt(self.size.cell.width);
    const cell_height: f64 = @floatFromInt(self.size.cell.height);
    const size = self.pointerSize();
    const grid = size.grid();
    const left: f64 = @floatFromInt(self.size.padding.left);
    const grid_top: f64 = @floatFromInt(size.padding.top);
    // Rows drawn start at the top padding, above the top overscan rows.
    const top: f64 = @floatFromInt(self.size.padding.top);
    const right = left + @as(f64, @floatFromInt(grid.columns)) * cell_width;
    const bottom = grid_top + @as(f64, @floatFromInt(grid.rows)) * cell_height;
    const x = left + @as(f64, @floatFromInt(col)) * cell_width;
    const y = grid_top +
        (row - self.runtime.state.scroll_cell_offset) * cell_height;
    if (x >= right or x + cell_width <= left or
        y >= bottom or y + cell_height <= top) return .{};

    return .{
        .x_px = x,
        .y_px = y,
        .width_px = self.size.cell.width,
        .height_px = self.size.cell.height,
        .visible = true,
    };
}

fn applySelectionLocked(
    self: *TerminalSurface,
    selection: ?terminal.Selection,
) std.mem.Allocator.Error!bool {
    const screen = self.shared.terminal.screens.active;
    if (screen.selection) |current| {
        if (selection) |next| {
            if (current.eql(next)) return false;
        }
    } else if (selection == null) return false;
    try screen.select(selection);
    return true;
}

fn remoteMouseLocked(self: *const TerminalSurface) bool {
    return self.mouse_reporting and
        self.shared.terminal.flags.mouse_event != .none;
}

fn cancelLocalGestureLocked(self: *TerminalSurface) void {
    if (self.interaction.local_left_pressed or
        self.interaction.gesture.left_click_count != 0)
    {
        self.interaction.gesture.reset(&self.shared.terminal);
        self.interaction.local_left_pressed = false;
    }
}

fn clearRemoteStateLocked(self: *TerminalSurface) void {
    self.interaction.reported_pressed = .empty;
    self.interaction.last_reported_cell = null;
}

fn firstReportedButtonLocked(
    self: *const TerminalSurface,
) ?input.MouseButton {
    const index = self.interaction.reported_pressed.findFirstSet() orelse
        return null;
    return @fromBackingInt(@as(c_int, @intCast(index)));
}

const MouseAdmission = struct {
    result: InputResult,
    last_cell: ?terminal.point.Coordinate,
};

fn admitMouseReport(
    self: *TerminalSurface,
    snapshot: *PointerSnapshot,
) MouseAdmission {
    const sink = self.write_sink orelse return .{
        .result = .unavailable,
        .last_cell = snapshot.last_cell,
    };
    var candidate_last = snapshot.last_cell;
    snapshot.opts.last_cell = &candidate_last;

    var stack: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&stack);
    input.mouse_encode.encode(
        &writer,
        snapshot.event,
        snapshot.opts,
    ) catch return .{
        .result = .not_accepted,
        .last_cell = snapshot.last_cell,
    };
    const encoded = writer.buffered();
    if (encoded.len == 0) return .{
        .result = .consumed_no_output,
        .last_cell = snapshot.last_cell,
    };
    if (!sink.write(encoded)) return .{
        .result = .not_accepted,
        .last_cell = snapshot.last_cell,
    };
    return .{ .result = .sent, .last_cell = candidate_last };
}

fn committedStateChanged(self: *TerminalSurface) void {
    self.terminalChanged() catch |err| {
        // The canonical mutation has already happened. Reporting failure would
        // invite the host to replay input or a relative interaction.
        log.err("failed to wake renderer after committed state change err={}", .{err});
    };
}

fn clearSelectionLocked(self: *TerminalSurface) bool {
    const screen = self.shared.terminal.screens.active;
    if (screen.selection != null) {
        screen.clearSelection();
        return true;
    }
    return false;
}

const ScrollAmount = struct {
    delta: isize = 0,
    pending: f64,

    fn magnitude(self: ScrollAmount) usize {
        return @abs(self.delta);
    }
};

const ScrollSnapshot = struct {
    route: ScrollRoute,
    x: ScrollAmount,
    y: ScrollAmount,
    pointer: ?input.mouse_encode.Event.Pos,
    mods: input.Mods,
    opts: input.mouse_encode.Options,
    last_cell: ?terminal.point.Coordinate,
    any_button_pressed: bool,
    cursor_keys: bool,
};

/// Normalize and route one host scroll event. Remote wheel reports and
/// alternate-screen cursor sequences are each admitted as one callback payload.
pub fn scroll(
    self: *TerminalSurface,
    xoff: f64,
    yoff: f64,
    scroll_mods: input.ScrollMods,
) InputResult {
    return self.scrollWithPointer(xoff, yoff, scroll_mods, null);
}

/// Scroll with the pointer at (x, y) and the keyboard modifiers `mods`. Both
/// become the pointer's, as with pointerPosition, but no motion is reported
/// for the move: a touch scroll carries the finger's cell in each wheel
/// report without moving a pointer, so a program that scrolls only the
/// region under the pointer follows the finger, and no hover or motion
/// handling runs on the way.
pub fn scrollAt(
    self: *TerminalSurface,
    xoff: f64,
    yoff: f64,
    scroll_mods: input.ScrollMods,
    x: f64,
    y: f64,
    mods: input.Mods,
) InputResult {
    if (!self.validPointerCoordinates(x, y)) {
        return .invalid_input;
    }
    return self.scrollWithPointer(xoff, yoff, scroll_mods, .{
        .pos = .{ .x = @floatCast(x), .y = @floatCast(y) },
        .mods = mods,
    });
}

/// A scroll gesture begins: travel an earlier gesture left short of a cell is
/// dropped, so the gesture's first step comes after a whole cell of its own
/// travel, in its own direction. A coast continues its drag's gesture.
pub fn beginScrollGesture(self: *TerminalSurface) void {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    self.interaction.pending_scroll_x = 0;
    self.interaction.pending_scroll_y = 0;
}

const ScrollPointer = struct {
    pos: input.mouse_encode.Event.Pos,
    mods: input.Mods,
};

fn scrollWithPointer(
    self: *TerminalSurface,
    xoff: f64,
    yoff: f64,
    scroll_mods: input.ScrollMods,
    pointer: ?ScrollPointer,
) InputResult {
    if (!std.math.isFinite(xoff) or !std.math.isFinite(yoff)) {
        return .invalid_input;
    }

    var changed = false;
    var snapshot: ScrollSnapshot = undefined;
    self.shared.mutex.lockUncancelable(global.io());
    const term = &self.shared.terminal;
    const x = normalizeScrollAxis(
        xoff,
        self.interaction.pending_scroll_x,
        self.size.cell.width,
        if (scroll_mods.precision) 1 else 0,
        scroll_mods.precision,
    ) catch {
        self.shared.mutex.unlock(global.io());
        return .invalid_input;
    };
    const y_multiplier = if (scroll_mods.precision)
        self.interaction_config.scroll_multiplier.precision
    else
        self.interaction_config.scroll_multiplier.discrete;
    const normalized_yoff = if (comptime builtin.target.os.tag.isDarwin())
        if (!scroll_mods.precision and yoff != 0)
            if (yoff > 0) @max(yoff, 1) else @min(yoff, -1)
        else
            yoff
    else
        yoff;
    const y = normalizeScrollAxis(
        normalized_yoff,
        self.interaction.pending_scroll_y,
        self.size.cell.height,
        y_multiplier,
        scroll_mods.precision,
    ) catch {
        self.shared.mutex.unlock(global.io());
        return .invalid_input;
    };
    const interaction_state = self.normalizeAndSnapshotInteractionLocked();

    snapshot = .{
        .route = interaction_state.route,
        .x = x,
        .y = y,
        .pointer = if (pointer) |given| given.pos else self.interaction.pointer,
        .mods = if (pointer) |given| given.mods.binding() else self.interaction.mods,
        .opts = .fromTerminal(term, self.pointerSize()),
        .last_cell = self.interaction.last_reported_cell,
        .any_button_pressed = self.interaction.reported_pressed.count() != 0,
        .cursor_keys = term.modes.get(.cursor_keys),
    };

    switch (snapshot.route) {
        .viewport => {
            self.clearRemoteStateLocked();
            self.commitScrollPointerLocked(pointer);
            self.interaction.pending_scroll_x = x.pending;
            self.interaction.pending_scroll_y = y.pending;
            if (y.delta != 0) {
                const screen = term.screens.active;
                const scrollbar = screen.pages.scrollbar();
                const max_offset = scrollbarMaxRow(.{
                    .total = scrollbar.total,
                    .offset = scrollbar.offset,
                    .len = scrollbar.len,
                    .cell_offset = 0,
                });
                const terminal_delta = -y.delta;
                self.shared.follow_limit.clear(term);
                // With a place kept across an erase pending, the viewport is at the bottom of a history half
                // printed: the rows scrolled are counted from the place, which moves. Down to the bottom the
                // place goes, and the viewport is at the bottom already. Either way the renderer is woken: a
                // frame held back for the place is taken now it is gone.
                const aimed = self.shared.keep_place.aimBy(term, terminal_delta);
                if (aimed.changes()) {
                    changed = true;
                } else if ((terminal_delta < 0 and scrollbar.offset > 0) or
                    (terminal_delta > 0 and scrollbar.offset < max_offset))
                {
                    term.scrollViewport(.{ .delta = terminal_delta });
                    changed = true;
                }
                if (self.runtime.state.scroll_cell_offset != 0) {
                    self.runtime.state.scroll_cell_offset = 0;
                    changed = true;
                }
            }
        },
        .alternate_screen_cursor, .remote_mouse => {},
    }

    if (snapshot.route != .viewport and
        snapshot.x.delta == 0 and
        snapshot.y.delta == 0)
    {
        switch (snapshot.route) {
            .alternate_screen_cursor => self.clearRemoteStateLocked(),
            .remote_mouse => self.cancelLocalGestureLocked(),
            .viewport => unreachable,
        }
        self.commitScrollPointerLocked(pointer);
        self.interaction.pending_scroll_x = snapshot.x.pending;
        self.interaction.pending_scroll_y = snapshot.y.pending;
        self.shared.mutex.unlock(global.io());
        return .consumed_no_output;
    }
    self.shared.mutex.unlock(global.io());

    if (snapshot.route == .viewport) {
        if (changed) self.committedStateChanged();
        return .consumed_no_output;
    }
    const admission: MouseAdmission = switch (snapshot.route) {
        .alternate_screen_cursor => .{
            .result = self.admitAlternateScroll(snapshot),
            .last_cell = snapshot.last_cell,
        },
        .remote_mouse => self.admitRemoteScroll(&snapshot),
        .viewport => unreachable,
    };
    // An invalid scroll leaves the pointer and the remainder as they were. A
    // valid one the program's side refuses still moves the pointer. Wheel
    // reports never become the cell that dedupes motion reports.
    if (admission.result != .invalid_input) {
        var selection_changed = false;
        self.shared.mutex.lockUncancelable(global.io());
        switch (snapshot.route) {
            .alternate_screen_cursor => self.clearRemoteStateLocked(),
            .remote_mouse => self.cancelLocalGestureLocked(),
            .viewport => unreachable,
        }
        self.commitScrollPointerLocked(pointer);
        // A wheel report at another cell than the last reported motion leaves
        // that cell stale: forget it, so a move back to it still reports.
        if (snapshot.route == .remote_mouse and admission.result == .sent and
            !std.meta.eql(self.interaction.last_reported_cell, admission.last_cell))
        {
            self.interaction.last_reported_cell = null;
        }
        if (admission.result == .sent or admission.result == .consumed_no_output) {
            self.interaction.pending_scroll_x = snapshot.x.pending;
            self.interaction.pending_scroll_y = snapshot.y.pending;
            if (snapshot.route == .remote_mouse or snapshot.y.delta != 0) {
                selection_changed = self.clearSelectionLocked();
            }
        }
        self.shared.mutex.unlock(global.io());
        if (selection_changed) self.committedStateChanged();
    }
    return admission.result;
}

fn commitScrollPointerLocked(self: *TerminalSurface, pointer: ?ScrollPointer) void {
    const given = pointer orelse return;
    self.interaction.pointer = given.pos;
    self.interaction.mods = given.mods.binding();
}

fn normalizeScrollAxis(
    offset: f64,
    pending: f64,
    cell_size_int: u32,
    multiplier: f64,
    precision: bool,
) error{InvalidInput}!ScrollAmount {
    if (offset == 0) return .{ .pending = pending };
    const cell_size: f64 = @floatFromInt(cell_size_int);
    if (!precision and multiplier == 0) {
        const amount = @round(offset);
        const min: f64 = @floatFromInt(std.math.minInt(isize));
        const max_exclusive = -min;
        if (amount <= min or amount >= max_exclusive) {
            return error.InvalidInput;
        }
        return .{ .delta = @intFromFloat(amount), .pending = pending };
    }
    const adjusted = if (precision)
        offset * multiplier
    else
        offset * cell_size * multiplier;
    if (!std.math.isFinite(adjusted)) return error.InvalidInput;
    const total = pending + adjusted;
    if (!std.math.isFinite(total)) return error.InvalidInput;
    const amount = @trunc(total / cell_size);
    const min: f64 = @floatFromInt(std.math.minInt(isize));
    const max_exclusive = -min;
    if (amount <= min or amount >= max_exclusive) {
        return error.InvalidInput;
    }
    const delta: isize = @intFromFloat(amount);
    var remainder = total - amount * cell_size;
    if (remainder >= cell_size or remainder <= -cell_size) {
        remainder = @rem(total, cell_size);
    }
    std.debug.assert(@abs(remainder) < cell_size);
    return .{ .delta = delta, .pending = remainder };
}

const RepeatedChunk = struct {
    bytes: []const u8 = &.{},
    count: usize = 0,
};

fn admitAlternateScroll(
    self: *TerminalSurface,
    snapshot: ScrollSnapshot,
) InputResult {
    if (snapshot.y.delta == 0) return .consumed_no_output;
    const sequence: []const u8 = if (snapshot.cursor_keys)
        if (snapshot.y.delta > 0) "\x1bOA" else "\x1bOB"
    else if (snapshot.y.delta > 0)
        "\x1b[A"
    else
        "\x1b[B";
    return self.admitRepeated(.{
        .{ .bytes = sequence, .count = snapshot.y.magnitude() },
        .{},
    });
}

fn admitRemoteScroll(
    self: *TerminalSurface,
    snapshot: *ScrollSnapshot,
) MouseAdmission {
    const pos = snapshot.pointer orelse return .{
        .result = .not_accepted,
        .last_cell = snapshot.last_cell,
    };
    var candidate_last = snapshot.last_cell;
    snapshot.opts.last_cell = &candidate_last;
    snapshot.opts.any_button_pressed = snapshot.any_button_pressed;

    var y_buf: [64]u8 = undefined;
    var y_writer: std.Io.Writer = .fixed(&y_buf);
    if (snapshot.y.delta != 0) {
        input.mouse_encode.encode(&y_writer, .{
            .button = if (snapshot.y.delta > 0) .four else .five,
            .action = .press,
            .mods = snapshot.mods,
            .pos = pos,
        }, snapshot.opts) catch return .{
            .result = .not_accepted,
            .last_cell = snapshot.last_cell,
        };
    }

    var x_buf: [64]u8 = undefined;
    var x_writer: std.Io.Writer = .fixed(&x_buf);
    if (snapshot.x.delta != 0) {
        input.mouse_encode.encode(&x_writer, .{
            .button = if (snapshot.x.delta > 0) .six else .seven,
            .action = .press,
            .mods = snapshot.mods,
            .pos = pos,
        }, snapshot.opts) catch return .{
            .result = .not_accepted,
            .last_cell = snapshot.last_cell,
        };
    }

    const y_encoded = y_writer.buffered();
    const x_encoded = x_writer.buffered();
    if (y_encoded.len == 0 and x_encoded.len == 0) {
        return .{
            .result = .consumed_no_output,
            .last_cell = snapshot.last_cell,
        };
    }
    const result = self.admitRepeated(.{
        .{ .bytes = y_encoded, .count = snapshot.y.magnitude() },
        .{ .bytes = x_encoded, .count = snapshot.x.magnitude() },
    });
    return .{
        .result = result,
        .last_cell = if (result == .sent)
            candidate_last
        else
            snapshot.last_cell,
    };
}

fn admitRepeated(
    self: *TerminalSurface,
    chunks: [2]RepeatedChunk,
) InputResult {
    var len: usize = 0;
    for (chunks) |chunk| {
        const chunk_len = std.math.mul(usize, chunk.bytes.len, chunk.count) catch
            return .invalid_input;
        len = std.math.add(usize, len, chunk_len) catch return .invalid_input;
    }
    if (len == 0) return .consumed_no_output;
    const sink = self.write_sink orelse return .unavailable;

    var stack: [256]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |value| self.alloc.free(value);
    const encoded = if (len <= stack.len) stack[0..len] else encoded: {
        heap = self.alloc.alloc(u8, len) catch return .out_of_memory;
        break :encoded heap.?;
    };

    var offset: usize = 0;
    for (chunks) |chunk| {
        const chunk_len = chunk.bytes.len * chunk.count;
        fillRepeated(encoded[offset..][0..chunk_len], chunk.bytes);
        offset += chunk_len;
    }
    std.debug.assert(offset == encoded.len);
    return if (sink.write(encoded)) .sent else .not_accepted;
}

fn fillRepeated(dest: []u8, pattern: []const u8) void {
    if (dest.len == 0) return;
    std.debug.assert(pattern.len != 0 and dest.len % pattern.len == 0);
    @memcpy(dest[0..pattern.len], pattern);
    var filled = pattern.len;
    while (filled < dest.len) {
        const copy_len = @min(filled, dest.len - filled);
        @memcpy(dest[filled..][0..copy_len], dest[0..copy_len]);
        filled += copy_len;
    }
}

pub const SelectedTextError = error{ NoSelection, OutOfMemory };

/// Copy selected text while holding Shared.mutex. The caller owns the returned
/// sentinel slice and must release it through freeSelectedText.
pub fn selectedText(self: *TerminalSurface) SelectedTextError![:0]const u8 {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    const screen = self.shared.terminal.screens.active;
    const selection = screen.selection orelse return error.NoSelection;
    return screen.selectionString(self.alloc, .{
        .sel = selection,
        .trim = false,
    });
}

pub fn freeSelectedText(
    self: *TerminalSurface,
    text: [:0]const u8,
) void {
    self.alloc.free(text);
}

pub const ViewportRowsError = error{ MidUpdate, OutOfMemory };

/// Copy the rows the viewport shows as plain text while holding
/// Shared.mutex: one line per whole row of the grid, soft wraps kept as
/// separate lines, rows at the end with no written cells left out. Comparing two copies shows how far a program
/// moved what it draws, so inside a synchronized update (mode 2026) this
/// returns MidUpdate rather than a half-drawn copy. The caller owns the
/// returned sentinel slice and releases it through freeSelectedText.
pub fn viewportRows(self: *TerminalSurface) ViewportRowsError![:0]const u8 {
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    const term = &self.shared.terminal;
    if (term.modes.get(.synchronized_output)) return error.MidUpdate;
    const screen = term.screens.active;
    var builder: std.Io.Writer.Allocating = .init(self.alloc);
    defer builder.deinit();
    if (screen.pages.getBottomRight(.viewport)) |bottom_right| {
        // After a reflow the viewport pin can sit mid-row; the copy starts at
        // the row's first column, as the renderer draws it. The pins are
        // already ordered, so the formatter takes them as they are rather than
        // ordering a selection, which walks the history from its start.
        var top_left = screen.pages.getTopLeft(.viewport);
        top_left.x = 0;
        var formatter: terminal.formatter.PageListFormatter = .init(&screen.pages, .{
            .emit = .plain,
            .unwrap = false,
            .trim = false,
        });
        formatter.top_left = top_left;
        formatter.bottom_right = bottom_right;
        formatter.format(&builder.writer) catch return error.OutOfMemory;
    }
    return builder.toOwnedSliceSentinel(0);
}

pub const ScreenRowsError = error{ MidUpdate, OutOfMemory, TooManyRows };

/// The most rows one `screenRows` copies, so a call holds Shared.mutex briefly and allocates a bounded copy.
pub const max_screen_rows: u32 = 512;

/// Copy `count` rows of the active screen as plain text, from row `first_row` counted from the top of the history
/// (`first_row` as `terminal.Scrollbar.offset` counts a viewport's top), while holding Shared.mutex: in the format of
/// `viewportRows`, one line per whole row, rows at the end with no written cells left out. A range past the screen's
/// end gives the rows there are, and one starting past it none. Rows dropped off the top of a full scrollback move the
/// numbering up while the total stays. Over `max_screen_rows` rows is TooManyRows; inside a synchronized update
/// (mode 2026), MidUpdate. The caller owns the returned sentinel slice and releases it through freeSelectedText.
pub fn screenRows(self: *TerminalSurface, first_row: u64, count: u32) ScreenRowsError![:0]const u8 {
    if (count > max_screen_rows) return error.TooManyRows;
    self.shared.mutex.lockUncancelable(global.io());
    defer self.shared.mutex.unlock(global.io());
    const term = &self.shared.terminal;
    if (term.modes.get(.synchronized_output)) return error.MidUpdate;
    const pages = &term.screens.active.pages;
    var builder: std.Io.Writer.Allocating = .init(self.alloc);
    defer builder.deinit();
    const max_y = std.math.maxInt(u32);
    if (count > 0 and first_row <= max_y) top: {
        const top_left = pages.pin(.{ .screen = .{ .y = @intCast(first_row) } }) orelse break :top;
        const last_row = first_row + count - 1;
        const last = if (last_row <= max_y) pages.pin(.{ .screen = .{ .y = @intCast(last_row) } }) else null;
        var bottom_right = last orelse pages.getBottomRight(.screen) orelse break :top;
        bottom_right.x = bottom_right.node.cols() - 1;
        var formatter: terminal.formatter.PageListFormatter = .init(pages, .{
            .emit = .plain,
            .unwrap = false,
            .trim = false,
        });
        formatter.top_left = top_left;
        formatter.bottom_right = bottom_right;
        formatter.format(&builder.writer) catch return error.OutOfMemory;
    }
    return builder.toOwnedSliceSentinel(0);
}

/// Filter modifiers for native text translation. The original modifiers must
/// still be passed to `key` so terminal encoding can apply Alt semantics.
pub fn keyTranslationMods(
    self: *const TerminalSurface,
    mods: input.Mods,
) input.Mods {
    return mods.translation(self.macos_option_as_alt);
}

/// Encode and synchronously admit one key event. Terminal modes are
/// snapshotted under Shared.mutex; encoding and the write callback are
/// lock-free. Local selection and viewport effects are applied only after the
/// sink accepts the complete encoding.
pub fn key(
    self: *TerminalSurface,
    event: input.KeyEvent,
) InputResult {
    var plain = false;
    const encoding_opts: input.key_encode.Options = opts: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());

        if (self.vt_kam_allowed and
            self.shared.terminal.modes.get(.disable_keyboard))
        {
            return .consumed_no_output;
        }

        var opts: input.key_encode.Options = .fromTerminal(
            &self.shared.terminal,
        );
        opts.macos_option_as_alt = self.macos_option_as_alt;
        plain = self.plain_legacy_keys and
            opts.kitty_flags.int() == 0 and
            !opts.modify_other_keys_state_2 and
            !self.shared.terminal.flags.modify_other_keys_1;
        break :opts opts;
    };

    const sink = self.write_sink orelse return .unavailable;
    const encoded_event = if (plain)
        plainLegacyEvent(event, self.shift_enter_line_feed)
    else
        event;

    // This matches the established process-surface fast path and contains
    // ordinary legacy and Kitty key encodings without allocation.
    var stack: [38]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&stack);
    input.key_encode.encode(&writer, encoded_event, encoding_opts) catch |err| switch (err) {
        error.WriteFailed => return self.keyLong(sink, encoded_event, encoding_opts),
    };

    const encoded = writer.buffered();
    if (encoded.len == 0) return .not_accepted;
    if (!sink.write(encoded)) return .not_accepted;

    self.acceptedKey(event.key);
    return .sent;
}

/// The key as a plain terminal sees it, for a pane that asked for no keyboard
/// protocol. xterm and tmux have no form for Ctrl or Shift on Escape and
/// Enter, or for Ctrl on Tab, and back-tab has one form whatever else is held,
/// so those modifiers are dropped and the ordinary encoder writes the rest,
/// Alt's ESC and committed text included. With `shift_enter_line_feed`,
/// Shift+Enter is the line feed key, Ctrl+J.
fn plainLegacyEvent(event: input.KeyEvent, shift_enter_line_feed: bool) input.KeyEvent {
    var plain = event;
    if (event.mods.super) return plain;
    switch (event.key) {
        .escape => {
            plain.mods.ctrl = false;
            plain.mods.shift = false;
        },
        .tab => {
            plain.mods.ctrl = false;
            if (event.mods.shift) plain.mods.alt = false;
        },
        .enter => {
            const line_feed = shift_enter_line_feed and
                event.mods.shift and !event.mods.ctrl and !carriesText(event.utf8);
            plain.mods.shift = false;
            plain.mods.ctrl = line_feed;
            if (line_feed) {
                plain.key = .key_j;
                plain.utf8 = "";
                plain.unshifted_codepoint = 'j';
            }
        },
        else => {},
    }
    return plain;
}

/// Text on an Enter key is an input method's commit, which the encoder sends
/// in place of the key; a lone control character is the key's own. This is the
/// encoder's `isControlUtf8` rule, pinned by a test against the encoder.
fn carriesText(utf8: []const u8) bool {
    return utf8.len > 0 and !(utf8.len == 1 and std.ascii.isControl(utf8[0]));
}

fn keyLong(
    self: *TerminalSurface,
    sink: WriteSink,
    event: input.KeyEvent,
    encoding_opts: input.key_encode.Options,
) InputResult {
    // Count first so the rare fallback performs exactly one allocation and
    // never resizes. Encoding has no side effects.
    var counter: std.Io.Writer.Discarding = .init(&.{});
    input.key_encode.encode(
        &counter.writer,
        event,
        encoding_opts,
    ) catch unreachable;
    const len = std.math.cast(usize, counter.fullCount()) orelse
        return .out_of_memory;
    if (len == 0) return .not_accepted;

    const encoded = self.alloc.alloc(u8, len) catch return .out_of_memory;
    defer self.alloc.free(encoded);
    var writer: std.Io.Writer = .fixed(encoded);
    input.key_encode.encode(&writer, event, encoding_opts) catch unreachable;
    std.debug.assert(writer.buffered().len == encoded.len);

    if (!sink.write(encoded)) return .not_accepted;
    self.acceptedKey(event.key);
    return .sent;
}

/// Synchronously admit already-committed text without key encoding or paste
/// transformation. This is for software-keyboard and IME commits that have no
/// physical key event. The caller's bytes are borrowed through the synchronous
/// sink and may contain arbitrary values, including NUL and control bytes.
pub fn committedText(
    self: *TerminalSurface,
    data: []const u8,
) InputResult {
    if (data.len == 0) return .consumed_no_output;

    self.shared.mutex.lockUncancelable(global.io());
    const keyboard_disabled = self.vt_kam_allowed and
        self.shared.terminal.modes.get(.disable_keyboard);
    self.shared.mutex.unlock(global.io());
    if (keyboard_disabled) return .consumed_no_output;

    const sink = self.write_sink orelse return .unavailable;
    if (!sink.write(data)) return .not_accepted;

    self.acceptedTyping(false);
    return .sent;
}

/// Transform and synchronously admit one paste as a single callback payload.
/// Empty paste is a consumed no-op. Unchanged unbracketed input is borrowed
/// directly; framing or byte transformation performs one combined allocation.
pub fn paste(
    self: *TerminalSurface,
    data: []const u8,
) InputResult {
    if (data.len == 0) return .consumed_no_output;
    const sink = self.write_sink orelse return .unavailable;

    const encoding_opts: input.paste.Options = opts: {
        self.shared.mutex.lockUncancelable(global.io());
        defer self.shared.mutex.unlock(global.io());
        break :opts .fromTerminal(&self.shared.terminal);
    };

    const vecs = input.paste.encode(data, encoding_opts) catch |err| switch (err) {
        error.MutableRequired => return self.pasteAllocated(
            sink,
            data,
            encoding_opts,
        ),
    };

    // The only allocation-free contiguous representation is an unchanged,
    // unbracketed body.
    if (vecs[0].len == 0 and vecs[2].len == 0) {
        if (!sink.write(vecs[1])) return .not_accepted;
        self.acceptedPaste();
        return .sent;
    }

    return self.pasteAllocated(sink, data, encoding_opts);
}

fn pasteAllocated(
    self: *TerminalSurface,
    sink: WriteSink,
    data: []const u8,
    encoding_opts: input.paste.Options,
) InputResult {
    const fence_len: usize = if (encoding_opts.bracketed) 6 else 0;
    const framed_len = std.math.add(
        usize,
        data.len,
        2 * fence_len,
    ) catch return .out_of_memory;

    const encoded = self.alloc.alloc(u8, framed_len) catch return .out_of_memory;
    defer self.alloc.free(encoded);
    const body = encoded[fence_len .. fence_len + data.len];
    @memcpy(body, data);

    const vecs = input.paste.encode(body, encoding_opts);
    std.debug.assert(vecs[0].len == fence_len);
    std.debug.assert(vecs[2].len == fence_len);
    @memcpy(encoded[0..fence_len], vecs[0]);
    @memcpy(encoded[fence_len + data.len ..], vecs[2]);

    if (!sink.write(encoded)) return .not_accepted;
    self.acceptedPaste();
    return .sent;
}

fn acceptedKey(self: *TerminalSurface, key_value: input.Key) void {
    if (key_value.modifier()) return;

    self.acceptedTyping(key_value == .escape);
}

fn acceptedTyping(
    self: *TerminalSurface,
    force_selection_clear: bool,
) void {
    var changed = false;
    self.shared.mutex.lockUncancelable(global.io());
    const screen = self.shared.terminal.screens.active;
    if ((self.selection_clear_on_typing or force_selection_clear) and
        screen.selection != null)
    {
        screen.clearSelection();
        changed = true;
    }
    if (self.scroll_to_bottom_on_keystroke) {
        self.shared.follow_limit.clear(&self.shared.terminal);
        self.shared.keep_place.cancel(&self.shared.terminal);
        if (!screen.viewportIsBottom()) {
            self.shared.terminal.scrollViewport(.bottom);
            changed = true;
        }
        if (self.runtime.state.scroll_cell_offset != 0) {
            self.runtime.state.scroll_cell_offset = 0;
            changed = true;
        }
    }
    self.shared.mutex.unlock(global.io());

    if (changed) self.committedStateChanged();
}

fn acceptedPaste(self: *TerminalSurface) void {
    var changed = false;
    self.shared.mutex.lockUncancelable(global.io());
    self.shared.follow_limit.clear(&self.shared.terminal);
    self.shared.keep_place.cancel(&self.shared.terminal);
    if (!self.shared.terminal.screens.active.viewportIsBottom()) {
        self.shared.terminal.scrollViewport(.bottom);
        changed = true;
    }
    if (self.runtime.state.scroll_cell_offset != 0) {
        self.runtime.state.scroll_cell_offset = 0;
        changed = true;
    }
    self.shared.mutex.unlock(global.io());

    if (changed) self.committedStateChanged();
}

fn queueAndWake(self: *TerminalSurface, message: rendererpkg.Message) !void {
    _ = self.runtime.thread.mailbox.push(global.io(), message, .{ .forever = {} });
    try self.runtime.thread.wakeup.notify();
}

const TestSink = struct {
    shared: *Shared,
    accept: bool = true,
    calls: usize = 0,
    lock_was_free: bool = false,
    last_ptr: ?[*]const u8 = null,
    data: [4096]u8 = undefined,
    len: usize = 0,

    fn writeSink(self: *TestSink) WriteSink {
        return .{ .ptr = self, .callback = write };
    }

    fn write(ptr: *anyopaque, data: []const u8) bool {
        const self: *TestSink = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.last_ptr = data.ptr;
        self.len = data.len;
        @memcpy(self.data[0..data.len], data);
        self.lock_was_free = self.shared.mutex.tryLock();
        if (self.lock_was_free) self.shared.mutex.unlock(global.io());
        return self.accept;
    }
};

fn testSurface(
    alloc: std.mem.Allocator,
    shared: *Shared,
    write_sink: ?WriteSink,
) TerminalSurface {
    var result: TerminalSurface = .{
        .alloc = alloc,
        .runtime = undefined,
        .size = undefined,
        .shared = shared,
        .write_sink = write_sink,
        .macos_option_as_alt = .false,
        .plain_legacy_keys = false,
        .shift_enter_line_feed = false,
        .vt_kam_allowed = false,
        .selection_clear_on_typing = true,
        .scroll_to_bottom_on_keystroke = true,
        .mouse_reporting = true,
        .interaction_config = .{
            .word_chars = &.{},
            .click_repeat_interval = 500 * std.time.ns_per_ms,
            .scroll_multiplier = .{},
            .links = .{ .links = &.{} },
        },
        .interaction = .{},
        .explicit_padding = undefined,
        .padding_balance = undefined,
        // Headless tests suppress renderer notification after verifying the
        // terminal-side effects published before it.
        .visible = .init(false),
        .focused = true,
    };
    result.runtime.state = .{
        .terminal = &shared.terminal,
        .mutex = &shared.mutex,
    };
    result.size = .{
        .screen = .{ .width = 100, .height = 60 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{},
    };
    result.interaction_config.word_chars = &[_]u21{ ' ', '\t' };
    return result;
}

fn testFeed(shared: *Shared, bytes: []const u8) void {
    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    var stream = shared.terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(bytes);
}

test "terminal surface config derivation failure does not partially commit" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();

    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();
    try testing.expect(config.@"selection-word-chars".codepoints.len > 0);

    const before_background = shared.terminal.colors.background;
    const before_foreground = shared.terminal.colors.foreground;
    const before_cursor = shared.terminal.colors.cursor;
    const before_palette = shared.terminal.colors.palette;

    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });
    var surface = testSurface(failing.allocator(), shared, null);
    var prepared: Runtime.PreparedLayout = undefined;
    try testing.expectError(error.OutOfMemory, surface.updateConfig(.{
        .config = &config,
        .prepared_layout = &prepared,
        .macos_option_as_alt = .false,
    }));

    try testing.expectEqualDeep(before_background, shared.terminal.colors.background);
    try testing.expectEqualDeep(before_foreground, shared.terminal.colors.foreground);
    try testing.expectEqualDeep(before_cursor, shared.terminal.colors.cursor);
    try testing.expectEqualDeep(before_palette, shared.terminal.colors.palette);
}

fn setTestSelectionAndViewport(shared: *Shared) !void {
    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    const screen = shared.terminal.screens.active;
    const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?;
    try screen.select(terminal.Selection.init(pin, pin, false));
    shared.terminal.scrollViewport(.top);
}

fn testCompressionActivity(shared: *Shared) u64 {
    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    return shared.terminal.compressionActivity();
}

test "terminal surface key admission contract" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var tracking = testing.FailingAllocator.init(testing.allocator, .{});
    var surface = testSurface(tracking.allocator(), shared, sink.writeSink());
    const letter: input.KeyEvent = .{
        .key = .key_a,
        .utf8 = "a",
        .unshifted_codepoint = 'a',
    };

    try testing.expectEqual(InputResult.sent, surface.key(.{
        .key = .arrow_up,
    }));
    try testing.expectEqualStrings("\x1b[A", sink.data[0..sink.len]);
    try testing.expect(sink.lock_was_free);
    try testing.expectEqual(@as(usize, 0), tracking.allocations);

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.cursor_keys, true);
    shared.mutex.unlock(global.io());
    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.key(.{
        .key = .arrow_up,
    }));
    try testing.expectEqualStrings("\x1bOA", sink.data[0..sink.len]);

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.disable_keyboard, true);
    shared.mutex.unlock(global.io());
    surface.vt_kam_allowed = true;
    sink.calls = 0;
    try testing.expectEqual(InputResult.consumed_no_output, surface.key(.{
        .key = .arrow_up,
    }));
    try testing.expectEqual(@as(usize, 0), sink.calls);
    surface.write_sink = null;
    try testing.expectEqual(InputResult.consumed_no_output, surface.key(.{}));
    surface.write_sink = sink.writeSink();

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.disable_keyboard, false);
    shared.mutex.unlock(global.io());
    sink.calls = 0;
    try testing.expectEqual(InputResult.not_accepted, surface.key(.{}));
    try testing.expectEqual(@as(usize, 0), sink.calls);

    try setTestSelectionAndViewport(shared);
    shared.mutex.lockUncancelable(global.io());
    surface.runtime.state.scroll_cell_offset = 0.5;
    shared.mutex.unlock(global.io());
    sink.accept = false;
    try testing.expectEqual(InputResult.not_accepted, surface.key(letter));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
        try testing.expectEqual(
            @as(f64, 0.5),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    sink.accept = true;
    try testing.expectEqual(InputResult.sent, surface.key(letter));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection == null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .active);
        try testing.expectEqual(
            @as(f64, 0),
            surface.runtime.state.scroll_cell_offset,
        );
    }
    const compression_before_noop_key = testCompressionActivity(shared);
    try testing.expectEqual(InputResult.sent, surface.key(letter));
    try testing.expectEqual(
        compression_before_noop_key,
        testCompressionActivity(shared),
    );

    var unavailable = testSurface(testing.allocator, shared, null);
    try testing.expectEqual(InputResult.unavailable, unavailable.key(letter));
    try testing.expectEqual(InputResult.unavailable, unavailable.key(.{}));

    // Escape clears even when selection-clear-on-typing is disabled.
    try setTestSelectionAndViewport(shared);
    surface.selection_clear_on_typing = false;
    surface.scroll_to_bottom_on_keystroke = false;
    try testing.expectEqual(InputResult.sent, surface.key(.{
        .key = .escape,
    }));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection == null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
    }

    surface.macos_option_as_alt = .true;
    const original: input.Mods = .{ .alt = true };
    const translated = surface.keyTranslationMods(original);
    if (comptime builtin.target.os.tag.isDarwin()) {
        try testing.expect(!translated.alt);
        try testing.expectEqual(InputResult.sent, surface.key(.{
            .key = .key_b,
            .mods = original,
            .utf8 = "b",
            .unshifted_codepoint = 'b',
        }));
        try testing.expectEqualStrings("\x1bb", sink.data[0..sink.len]);
    } else {
        try testing.expect(translated.alt);
    }

    const long = &arrayRepeat("x", 128);
    try testing.expectEqual(InputResult.sent, surface.key(.{ .utf8 = long }));
    try testing.expectEqualStrings(long, sink.data[0..sink.len]);
    try testing.expectEqual(@as(usize, 1), tracking.allocations);
    try testing.expectEqual(@as(usize, 1), tracking.deallocations);
}

test "terminal surface plain legacy keys" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());

    const Case = struct { key: input.Key, mods: input.Mods = .{}, utf8: []const u8 = "", want: []const u8 };
    const ctrl: input.Mods = .{ .ctrl = true };
    const shift: input.Mods = .{ .shift = true };
    const alt: input.Mods = .{ .alt = true };
    const ctrl_shift: input.Mods = .{ .ctrl = true, .shift = true };
    const ctrl_alt: input.Mods = .{ .ctrl = true, .alt = true };
    const alt_shift: input.Mods = .{ .alt = true, .shift = true };
    const expectKeys = struct {
        fn run(s: *TerminalSurface, sk: *TestSink, cases: []const Case) !void {
            for (cases) |c| {
                try testing.expectEqual(InputResult.sent, s.key(.{ .key = c.key, .mods = c.mods, .utf8 = c.utf8 }));
                try testing.expectEqualStrings(c.want, sk.data[0..sk.len]);
            }
        }
    }.run;
    const setLevel1 = struct {
        fn run(sh: *Shared, on: bool) void {
            sh.mutex.lockUncancelable(global.io());
            defer sh.mutex.unlock(global.io());
            sh.terminal.flags.modify_other_keys_1 = on;
        }
    }.run;

    // Off, the ordinary encoder's fixterms forms stand.
    try expectKeys(&surface, &sink, &.{
        .{ .key = .escape, .mods = ctrl, .want = "\x1b[27;5;27~" },
        .{ .key = .enter, .mods = shift, .want = "\x1b[27;2;13~" },
    });

    surface.plain_legacy_keys = true;
    surface.shift_enter_line_feed = true;
    surface.macos_option_as_alt = .true;
    try expectKeys(&surface, &sink, &.{
        .{ .key = .escape, .mods = ctrl, .want = "\x1b" },
        .{ .key = .escape, .mods = shift, .want = "\x1b" },
        .{ .key = .escape, .mods = ctrl_alt, .want = "\x1b\x1b" },
        .{ .key = .tab, .mods = ctrl, .want = "\t" },
        .{ .key = .tab, .mods = shift, .want = "\x1b[Z" },
        .{ .key = .tab, .mods = ctrl_shift, .want = "\x1b[Z" },
        .{ .key = .tab, .mods = alt_shift, .want = "\x1b[Z" },
        .{ .key = .tab, .mods = ctrl_alt, .want = "\x1b\t" },
        .{ .key = .enter, .mods = shift, .want = "\n" },
        .{ .key = .enter, .mods = alt_shift, .want = "\x1b\n" },
        .{ .key = .enter, .mods = ctrl, .want = "\r" },
        .{ .key = .enter, .mods = ctrl_shift, .want = "\r" },
        .{ .key = .enter, .mods = alt, .want = "\x1b\r" },
        // An input method's commit on the key is sent as before.
        .{ .key = .enter, .mods = shift, .utf8 = "한", .want = "한" },
        .{ .key = .escape, .mods = ctrl, .utf8 = "한", .want = "한" },
    });
    try testing.expectEqual(InputResult.not_accepted, surface.key(.{
        .action = .release,
        .key = .enter,
        .mods = shift,
    }));

    surface.shift_enter_line_feed = false;
    try expectKeys(&surface, &sink, &.{
        .{ .key = .enter, .mods = shift, .want = "\r" },
        .{ .key = .enter, .mods = alt_shift, .want = "\x1b\r" },
    });

    // At modifyOtherKeys level 1 the encoder's forms are that level's, as tmux
    // sends them to such a pane.
    setLevel1(shared, true);
    try expectKeys(&surface, &sink, &.{
        .{ .key = .escape, .mods = ctrl, .want = "\x1b[27;5;27~" },
        .{ .key = .escape, .mods = shift, .want = "\x1b[27;2;27~" },
        .{ .key = .tab, .mods = ctrl, .want = "\x1b[27;5;9~" },
        .{ .key = .enter, .mods = shift, .want = "\x1b[27;2;13~" },
        .{ .key = .enter, .mods = ctrl, .want = "\x1b[27;5;13~" },
    });
    setLevel1(shared, false);

    // A program that asked for a keyboard protocol gets that protocol.
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        shared.terminal.screens.active.kitty_keyboard.push(.{ .disambiguate = true });
    }
    try expectKeys(&surface, &sink, &.{.{ .key = .escape, .mods = ctrl, .want = "\x1b[27;5u" }});
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        shared.terminal.screens.active.kitty_keyboard.push(.disabled);
        shared.terminal.flags.modify_other_keys_2 = true;
    }
    try expectKeys(&surface, &sink, &.{.{ .key = .escape, .mods = ctrl, .want = "\x1b[27;5;27~" }});
}

test "terminal surface text check matches the encoder's" {
    const testing = std.testing;
    for ([_][]const u8{ "", "\r", "\n", "\x1b", "\x7f", "a", "한", "ab" }) |utf8| {
        var buf: [16]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try input.key_encode.encode(&writer, .{ .key = .enter, .utf8 = utf8 }, .{});
        const sends_text = !std.mem.eql(u8, writer.buffered(), "\r");
        try testing.expectEqual(sends_text, carriesText(utf8));
    }
}

test "terminal surface committed text admission contract" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var tracking = testing.FailingAllocator.init(testing.allocator, .{});
    var surface = testSurface(tracking.allocator(), shared, sink.writeSink());

    try setTestSelectionAndViewport(shared);
    var unavailable = testSurface(testing.allocator, shared, null);
    try testing.expectEqual(
        InputResult.consumed_no_output,
        unavailable.committedText(""),
    );
    try testing.expectEqual(
        InputResult.unavailable,
        unavailable.committedText("text"),
    );
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
    }

    const arbitrary = [_]u8{ 'a', 0, 0x03, 0xf0, 0x9f, 0x98, 0x80 };
    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.bracketed_paste, true);
    shared.mutex.unlock(global.io());
    try testing.expectEqual(
        InputResult.sent,
        surface.committedText(&arbitrary),
    );
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualSlices(u8, &arbitrary, sink.data[0..sink.len]);
    try testing.expect(sink.last_ptr.? == &arbitrary);
    try testing.expect(sink.lock_was_free);
    try testing.expectEqual(@as(usize, 0), tracking.allocations);

    try setTestSelectionAndViewport(shared);
    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.disable_keyboard, true);
    surface.runtime.state.scroll_cell_offset = 0.5;
    shared.mutex.unlock(global.io());
    surface.vt_kam_allowed = true;
    surface.write_sink = null;
    sink.calls = 0;
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.committedText("blocked"),
    );
    try testing.expectEqual(@as(usize, 0), sink.calls);
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
        try testing.expectEqual(
            @as(f64, 0.5),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    surface.vt_kam_allowed = false;
    try testing.expectEqual(
        InputResult.unavailable,
        surface.committedText("not gated"),
    );

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.disable_keyboard, false);
    shared.mutex.unlock(global.io());
    surface.write_sink = sink.writeSink();
    sink.accept = false;
    try testing.expectEqual(
        InputResult.not_accepted,
        surface.committedText("rejected"),
    );
    try testing.expectEqual(@as(usize, 1), sink.calls);
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
        try testing.expectEqual(
            @as(f64, 0.5),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    // Committed Escape is text, not a physical Escape key, so it does not
    // receive the key operation's unconditional Escape selection behavior.
    sink.accept = true;
    surface.selection_clear_on_typing = false;
    surface.scroll_to_bottom_on_keystroke = false;
    try testing.expectEqual(InputResult.sent, surface.committedText("\x1b"));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
        try testing.expectEqual(
            @as(f64, 0.5),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    surface.selection_clear_on_typing = true;
    try testing.expectEqual(InputResult.sent, surface.committedText("clear"));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection == null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
        try testing.expectEqual(
            @as(f64, 0.5),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    try setTestSelectionAndViewport(shared);
    shared.mutex.lockUncancelable(global.io());
    surface.runtime.state.scroll_cell_offset = 0.5;
    shared.mutex.unlock(global.io());
    surface.selection_clear_on_typing = false;
    surface.scroll_to_bottom_on_keystroke = true;
    try testing.expectEqual(InputResult.sent, surface.committedText("scroll"));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .active);
        try testing.expectEqual(
            @as(f64, 0),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    const activity = testCompressionActivity(shared);
    try testing.expectEqual(InputResult.sent, surface.committedText("no-op"));
    try testing.expectEqual(activity, testCompressionActivity(shared));
    try testing.expectEqual(@as(usize, 0), tracking.allocations);
}

test "terminal surface paste admission contract" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var tracking = testing.FailingAllocator.init(testing.allocator, .{});
    var surface = testSurface(tracking.allocator(), shared, sink.writeSink());

    try setTestSelectionAndViewport(shared);
    try testing.expectEqual(InputResult.consumed_no_output, surface.paste(""));
    try testing.expectEqual(@as(usize, 0), sink.calls);
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
    }
    var unavailable = testSurface(testing.allocator, shared, null);
    try testing.expectEqual(InputResult.consumed_no_output, unavailable.paste(""));
    try testing.expectEqual(InputResult.unavailable, unavailable.paste("plain"));

    const unchanged = "plain";
    try testing.expectEqual(InputResult.sent, surface.paste(unchanged));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings(unchanged, sink.data[0..sink.len]);
    try testing.expect(sink.last_ptr.? == unchanged.ptr);
    try testing.expect(sink.lock_was_free);
    try testing.expectEqual(@as(usize, 0), tracking.allocations);
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .active);
    }
    const compression_before_noop_paste = testCompressionActivity(shared);
    try testing.expectEqual(InputResult.sent, surface.paste(unchanged));
    try testing.expectEqual(
        compression_before_noop_paste,
        testCompressionActivity(shared),
    );

    try setTestSelectionAndViewport(shared);
    shared.mutex.lockUncancelable(global.io());
    surface.runtime.state.scroll_cell_offset = 0.5;
    shared.mutex.unlock(global.io());
    sink.accept = false;
    try testing.expectEqual(InputResult.not_accepted, surface.paste(unchanged));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
        try testing.expect(shared.terminal.screens.active.pages.viewport == .top);
        try testing.expectEqual(
            @as(f64, 0.5),
            surface.runtime.state.scroll_cell_offset,
        );
    }
    sink.accept = true;

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.bracketed_paste, true);
    shared.mutex.unlock(global.io());
    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.paste("a\nb\x00c"));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[200~a\nb c\x1b[201~", sink.data[0..sink.len]);
    try testing.expectEqual(@as(usize, 1), tracking.allocations);
    try testing.expectEqual(@as(usize, 1), tracking.deallocations);
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expectEqual(
            @as(f64, 0),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.modes.set(.bracketed_paste, false);
    shared.mutex.unlock(global.io());
    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.paste("a\nb\x03c"));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("a\rb c", sink.data[0..sink.len]);
    try testing.expectEqual(@as(usize, 2), tracking.allocations);
    try testing.expectEqual(@as(usize, 2), tracking.deallocations);

    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });
    surface.alloc = failing.allocator();
    sink.calls = 0;
    try testing.expectEqual(InputResult.out_of_memory, surface.paste("line\n"));
    try testing.expectEqual(@as(usize, 0), sink.calls);
}

test "terminal surface interaction state and position scrolling" {
    const testing = std.testing;

    try testing.expectEqualDeep(
        ScrollPosition{ .row = 0, .cell_offset = 0 },
        normalizeScrollPosition(0, -0.25, 10),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 0, .cell_offset = 0.75 },
        normalizeScrollPosition(1, -0.25, 10),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 3, .cell_offset = 0.25 },
        normalizeScrollPosition(1, 2.25, 10),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 9, .cell_offset = 0.75 },
        normalizeScrollPosition(10, -0.25, 10),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 10, .cell_offset = 0 },
        normalizeScrollPosition(std.math.maxInt(usize), -0.25, 10),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 10, .cell_offset = 0 },
        normalizeScrollPosition(
            std.math.maxInt(usize),
            std.math.floatMax(f64),
            10,
        ),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 0, .cell_offset = 0 },
        normalizeScrollPosition(
            std.math.maxInt(usize),
            -std.math.floatMax(f64),
            10,
        ),
    );
    const usize_boundary: f64 = @floatFromInt(std.math.maxInt(usize));
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 0, .cell_offset = 0 },
        normalizeScrollPosition(
            std.math.maxInt(usize),
            -usize_boundary,
            10,
        ),
    );
    try testing.expectEqual(
        std.math.maxInt(usize),
        saturatedFloatToUsize(usize_boundary),
    );
    try testing.expectEqualDeep(
        ScrollPosition{ .row = 10, .cell_offset = 0 },
        normalizeScrollPosition(0, usize_boundary, 10),
    );

    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        var stream = shared.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("0\r\n1\r\n2\r\n3\r\n4\r\n5");
    }

    var state = surface.interactionState();
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);
    try testing.expectEqual(@as(f64, 0), state.scrollbar.cell_offset);
    try testing.expectEqual(ScrollRoute.viewport, state.route);
    try testing.expect(!state.mouse_captured);
    try testing.expect(!state.has_selection);

    try surface.scrollToPosition(1, -0.25, &state);
    try testing.expectEqual(@as(usize, 0), state.scrollbar.offset);
    try testing.expectEqual(@as(f64, 0.75), state.scrollbar.cell_offset);
    const activity = testCompressionActivity(shared);
    var retry_state: InteractionState = undefined;
    try surface.scrollToPosition(0, 0.75, &retry_state);
    try testing.expectEqualDeep(state, retry_state);
    try testing.expectEqual(activity, testCompressionActivity(shared));

    try surface.scrollToPosition(
        std.math.maxInt(usize),
        std.math.floatMax(f64),
        &state,
    );
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);
    try testing.expectEqual(@as(f64, 0), state.scrollbar.cell_offset);

    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        var stream = shared.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[?1049h");
        const screen = shared.terminal.screens.active;
        const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?;
        try screen.select(terminal.Selection.init(pin, pin, false));
    }
    state = surface.interactionState();
    try testing.expectEqual(ScrollRoute.alternate_screen_cursor, state.route);
    try testing.expect(!state.mouse_captured);
    try testing.expect(state.has_selection);

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .normal;
    surface.runtime.state.scroll_cell_offset = 0.5;
    shared.mutex.unlock(global.io());
    state = surface.interactionState();
    try testing.expectEqual(ScrollRoute.remote_mouse, state.route);
    try testing.expect(state.mouse_captured);
    try testing.expectEqual(@as(f64, 0), state.scrollbar.cell_offset);
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expectEqual(
            @as(f64, 0),
            surface.runtime.state.scroll_cell_offset,
        );
    }

    surface.mouse_reporting = false;
    state = surface.interactionState();
    try testing.expectEqual(ScrollRoute.viewport, state.route);
    try testing.expect(!state.mouse_captured);
}

test "terminal surface selection snapshot follows viewport and active screen" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size = .{
        .screen = .{ .width = 104, .height = 64 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .top = 2, .bottom = 2, .left = 2, .right = 2 },
    };

    try testing.expect(!surface.selectionSnapshot().active);
    testFeed(shared, "zero\r\none\r\ntwo\r\nthree\r\nfour\r\nfive");
    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        const screen = shared.terminal.screens.active;
        shared.terminal.scrollViewport(.top);
        try screen.select(terminal.Selection.init(
            screen.pages.pin(.{ .screen = .{ .x = 0, .y = 0 } }).?,
            screen.pages.pin(.{ .screen = .{ .x = 2, .y = 3 } }).?,
            true,
        ));
    }

    var snapshot = surface.selectionSnapshot();
    try testing.expect(snapshot.active);
    try testing.expect(snapshot.rectangle);
    try testing.expect(snapshot.start.visible);
    try testing.expectEqual(@as(f64, 2), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 2), snapshot.start.y_px);
    try testing.expect(!snapshot.end.visible);

    surface.runtime.state.scroll_cell_offset = 0.5;
    snapshot = surface.selectionSnapshot();
    try testing.expect(snapshot.start.visible);
    try testing.expectEqual(@as(f64, -8), snapshot.start.y_px);
    // The renderer materializes one row beyond the viewport for this peek.
    try testing.expect(snapshot.end.visible);
    try testing.expectEqual(@as(f64, 22), snapshot.end.x_px);
    try testing.expectEqual(@as(f64, 52), snapshot.end.y_px);

    testFeed(shared, "\x1b[?1049hALT");
    try testing.expect(!surface.selectionSnapshot().active);
    surface.runtime.state.scroll_cell_offset = 0;
    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        const screen = shared.terminal.screens.active;
        try screen.select(terminal.Selection.init(
            screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?,
            screen.pages.pin(.{ .active = .{ .x = 2, .y = 0 } }).?,
            false,
        ));
    }
    snapshot = surface.selectionSnapshot();
    try testing.expect(snapshot.active);
    try testing.expectEqual(@as(f64, 2), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 22), snapshot.end.x_px);

    testFeed(shared, "\x1b[?1049l");
    snapshot = surface.selectionSnapshot();
    // Ghostty clears the destination screen's prior selection on a switch.
    try testing.expect(!snapshot.active);
}

test "terminal surface cursor geometry follows viewport and active screen" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size = .{
        .screen = .{ .width = 104, .height = 64 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .top = 2, .bottom = 2, .left = 2, .right = 2 },
    };

    var geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 2), geometry.x_px);
    try testing.expectEqual(@as(f64, 2), geometry.y_px);
    try testing.expectEqual(@as(u32, 10), geometry.width_px);
    try testing.expectEqual(@as(u32, 20), geometry.height_px);

    testFeed(shared, "\x1b[3;4H");
    geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 32), geometry.x_px);
    try testing.expectEqual(@as(f64, 42), geometry.y_px);

    surface.runtime.state.scroll_cell_offset = 0.5;
    geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 32), geometry.y_px);

    surface.runtime.state.scroll_cell_offset = 0;
    testFeed(shared, "\r\nzero\r\none\r\ntwo\r\nthree\r\nfour\r\nfive");
    shared.mutex.lockUncancelable(global.io());
    shared.terminal.scrollViewport(.top);
    shared.mutex.unlock(global.io());
    geometry = surface.cursorGeometry();
    try testing.expect(!geometry.visible);
    try testing.expectEqualDeep(CellGeometry{}, geometry);

    testFeed(shared, "\x1b[2;3H");
    shared.mutex.lockUncancelable(global.io());
    const scrollbar = shared.terminal.screens.active.pages.scrollbar();
    shared.terminal.scrollViewport(.{ .row = scrollbar.total - scrollbar.len - 1 });
    shared.mutex.unlock(global.io());
    geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 22), geometry.x_px);
    try testing.expectEqual(@as(f64, 42), geometry.y_px);

    surface.runtime.state.scroll_cell_offset = 0.5;
    testFeed(shared, "\x1b[3;3H");
    geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 22), geometry.x_px);
    try testing.expectEqual(@as(f64, 52), geometry.y_px);

    surface.runtime.state.scroll_cell_offset = 0;
    testFeed(shared, "\x1b[?1049h\x1b[2;3H");
    geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 22), geometry.x_px);
    try testing.expectEqual(@as(f64, 22), geometry.y_px);
}

test "terminal surface preedit is presentation only" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());
    defer if (surface.runtime.state.preedit) |preedit|
        preedit.deinit(testing.allocator);

    // A wide codepoint takes two cells; a combining mark has no cell.
    try surface.setPreedit("n\u{4f60}\u{0301}");
    var preedit = surface.runtime.state.preedit.?;
    try testing.expectEqual(@as(usize, 2), preedit.codepoints.len);
    try testing.expectEqual(@as(u21, 'n'), preedit.codepoints[0].codepoint);
    try testing.expect(!preedit.codepoints[0].wide);
    try testing.expectEqual(@as(u21, 0x4f60), preedit.codepoints[1].codepoint);
    try testing.expect(preedit.codepoints[1].wide);
    try testing.expectEqual(@as(usize, 3), preedit.width());
    try testing.expect(shared.terminal.flags.dirty.preedit);

    shared.terminal.flags.dirty.preedit = false;
    try testing.expectError(error.InvalidInput, surface.setPreedit("\xff"));
    preedit = surface.runtime.state.preedit.?;
    try testing.expectEqual(@as(usize, 2), preedit.codepoints.len);
    try testing.expect(!shared.terminal.flags.dirty.preedit);

    try surface.setPreedit("");
    try testing.expect(surface.runtime.state.preedit == null);
    try testing.expect(shared.terminal.flags.dirty.preedit);

    // Clearing nothing, or text with nothing to draw, changes nothing.
    shared.terminal.flags.dirty.preedit = false;
    try surface.setPreedit(null);
    try surface.setPreedit("\u{0301}");
    try testing.expect(surface.runtime.state.preedit == null);
    try testing.expect(!shared.terminal.flags.dirty.preedit);

    try testing.expectEqual(@as(usize, 0), sink.calls);
    try testing.expectEqual(@as(u16, 0), shared.terminal.screens.active.cursor.x);
}

test "terminal surface preedit conversion matches upstream's" {
    // preeditFromUtf8 copies the conversion in Surface.preeditCallback, which
    // belongs to a process-owning surface. If this check fails, upstream's
    // conversion changed: update preeditFromUtf8 to match, then copy
    // upstream's new text here.
    const upstream = @embedFile("../Surface.zig");
    const conversion =
        \\    // We convert the UTF-8 text to codepoints.
        \\    const view = try std.unicode.Utf8View.init(text);
        \\    var it = view.iterator();
        \\
        \\    // Allocate the codepoints slice
        \\    const Codepoint = rendererpkg.State.Preedit.Codepoint;
        \\    var codepoints: std.ArrayList(Codepoint) = .empty;
        \\    defer codepoints.deinit(self.alloc);
        \\    while (it.nextCodepoint()) |cp| {
        \\        const width: usize = @intCast(unicode.table.get(cp).width);
        \\
        \\        // I've never seen a preedit text with a zero-width character. In
        \\        // theory its possible but we can't really handle it right now.
        \\        // Let's just ignore it.
        \\        if (width <= 0) continue;
        \\
        \\        try codepoints.append(
        \\            self.alloc,
        \\            .{ .codepoint = cp, .wide = width >= 2 },
        \\        );
        \\    }
        \\
        \\    // If we have no codepoints, then we're done.
        \\    if (codepoints.items.len == 0) {
        \\        try self.queueRender();
        \\        return;
        \\    }
        \\
        \\    self.renderer_state.preedit = .{
        \\        .codepoints = try codepoints.toOwnedSlice(self.alloc),
        \\    };
    ;
    try std.testing.expect(std.mem.indexOf(u8, upstream, conversion) != null);
}

test "terminal surface word selection is local and refreshes after reflow" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());
    surface.size.screen.width = 200;
    testFeed(shared, "hello\x1b[41m \x1b[0mworld.foo");
    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .normal;
    shared.mutex.unlock(global.io());

    surface.interaction_config.word_chars = &[_]u21{ ' ', '\t', '.' };
    var snapshot: SelectionSnapshot = undefined;
    try surface.selectWord(75, 5, &snapshot);
    try testing.expect(snapshot.active);
    try testing.expectEqual(@as(f64, 60), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 100), snapshot.end.x_px);
    try testing.expectEqual(@as(usize, 0), sink.calls);

    surface.interaction_config.word_chars = &[_]u21{ ' ', '\t' };
    try surface.selectWord(75, 5, &snapshot);
    try testing.expectEqual(@as(f64, 140), snapshot.end.x_px);
    try surface.selectWord(55, 5, &snapshot);
    try testing.expect(snapshot.active);
    try testing.expectEqual(@as(f64, 50), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 50), snapshot.end.x_px);
    try testing.expectEqual(@as(usize, 0), sink.calls);

    try surface.selectWord(75, 5, &snapshot);
    try surface.selectWord(5, 45, &snapshot);
    try testing.expect(!snapshot.active);

    try surface.selectWord(75, 5, &snapshot);
    try testing.expectError(
        error.InvalidInput,
        surface.selectWord(std.math.nan(f64), 5, &snapshot),
    );
    try testing.expect(snapshot.active);
    try testing.expectError(
        error.InvalidInput,
        surface.selectWord(200, 5, &snapshot),
    );
    try testing.expect(snapshot.active);

    shared.mutex.lockUncancelable(global.io());
    try shared.terminal.resize(testing.allocator, .{ .cols = 10, .rows = 3 });
    shared.mutex.unlock(global.io());
    snapshot = surface.selectionSnapshot();
    try testing.expect(snapshot.active);
    try testing.expectEqual(@as(f64, 40), snapshot.end.x_px);
    try testing.expectEqual(@as(f64, 20), snapshot.end.y_px);
    try testing.expectEqual(@as(usize, 0), sink.calls);
}

test "terminal surface viewport rows are one line per row of the active screen" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 8,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    testFeed(shared, "one\r\ntwo\r\nabcdefghij");
    const primary = try surface.viewportRows();
    defer surface.freeSelectedText(primary);
    try testing.expectEqualStrings("two\nabcdefgh\nij", primary);

    testFeed(shared, "\x1b[?1049h\x1b[2;1Halt");
    const alternate = try surface.viewportRows();
    defer surface.freeSelectedText(alternate);
    try testing.expectEqualStrings("\nalt", alternate);

    testFeed(shared, "\x1b[?2026h\x1b[1;1Hhalf");
    try testing.expectError(error.MidUpdate, surface.viewportRows());
    testFeed(shared, "\x1b[?2026l");
    const complete = try surface.viewportRows();
    defer surface.freeSelectedText(complete);
    try testing.expectEqualStrings("half\nalt", complete);
}

test "terminal surface screen rows read by row from the history's top, as a frame's scroll offset counts" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 8,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    testFeed(shared, "l0\r\nl1\r\nl2\r\nl3\r\nl4\r\nl5");
    // The viewport at the bottom, by its own scroll offset, reads as the viewport does.
    shared.mutex.lockUncancelable(global.io());
    const scrollbar = shared.terminal.screens.active.pages.scrollbar();
    shared.mutex.unlock(global.io());
    try testing.expectEqual(@as(usize, 3), scrollbar.offset);
    const by_offset = try surface.screenRows(scrollbar.offset, @intCast(scrollbar.len));
    defer surface.freeSelectedText(by_offset);
    const viewport = try surface.viewportRows();
    defer surface.freeSelectedText(viewport);
    try testing.expectEqualStrings(viewport, by_offset);
    try testing.expectEqualStrings("l3\nl4\nl5", by_offset);

    // From the history into the active area.
    const across = try surface.screenRows(1, 4);
    defer surface.freeSelectedText(across);
    try testing.expectEqualStrings("l1\nl2\nl3\nl4", across);

    // Past the end: the rows there are, or none.
    const past = try surface.screenRows(4, 10);
    defer surface.freeSelectedText(past);
    try testing.expectEqualStrings("l4\nl5", past);
    const none = try surface.screenRows(100, 3);
    defer surface.freeSelectedText(none);
    try testing.expectEqualStrings("", none);
    const huge = try surface.screenRows(std.math.maxInt(u64), 3);
    defer surface.freeSelectedText(huge);
    try testing.expectEqualStrings("", huge);

    // The cap.
    try testing.expectError(error.TooManyRows, surface.screenRows(0, max_screen_rows + 1));
    const capped = try surface.screenRows(0, max_screen_rows);
    defer surface.freeSelectedText(capped);
    try testing.expectEqualStrings("l0\nl1\nl2\nl3\nl4\nl5", capped);

    // Inside a synchronized update the rows are half drawn.
    testFeed(shared, "\x1b[?2026h\x1b[1;1Hhalf");
    try testing.expectError(error.MidUpdate, surface.screenRows(0, 3));
    testFeed(shared, "\x1b[?2026l");
    const complete = try surface.screenRows(3, 1);
    defer surface.freeSelectedText(complete);
    try testing.expectEqualStrings("half", complete);
}

test "terminal surface link selection preserves no-match and target ownership" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 8,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size.screen.width = 80;

    var links = try terminal_link.Set.fromConfig(testing.allocator, &.{.{
        .regex = "https://[^ ]+",
        .action = .{ .open = {} },
        .highlight = .{ .hover_mods = .{ .ctrl = true } },
    }});
    defer links.deinit(testing.allocator);
    surface.interaction_config.links = links;

    testFeed(shared, "xxhttps://example.com ");
    var snapshot: SelectionSnapshot = undefined;
    var matched: bool = undefined;
    var target: ?[:0]const u8 = undefined;
    try surface.selectLink(25, 25, &snapshot, &matched, &target);
    try testing.expect(matched);
    try testing.expect(snapshot.active);
    try testing.expect(target == null);
    const selected = try surface.selectedText();
    defer surface.freeSelectedText(selected);
    try testing.expectEqualStrings("https://example.com", selected);

    const before = snapshot;
    try surface.selectLink(65, 45, &snapshot, &matched, &target);
    try testing.expect(!matched);
    try testing.expectEqualDeep(before, snapshot);
    try testing.expect(target == null);

    const surface_alloc = surface.alloc;
    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });
    surface.alloc = failing.allocator();
    try testing.expectError(
        error.OutOfMemory,
        surface.selectLink(25, 25, &snapshot, &matched, &target),
    );
    surface.alloc = surface_alloc;
    try testing.expectEqualDeep(before, snapshot);
    try testing.expect(!matched);
    try testing.expect(target == null);
}

test "terminal surface selects scheme-less loopback host:port spans" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 26,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size.screen.width = 260;

    var links = try terminal_link.Set.fromConfig(testing.allocator, &.{.{
        .regex = loopback_host_port_regex,
        .action = .{ .open = {} },
        .highlight = .{ .always = {} },
    }});
    defer links.deinit(testing.allocator);
    surface.interaction_config.links = links;

    testFeed(shared, "srv on 127.0.0.1:8000, ok");
    var snapshot: SelectionSnapshot = undefined;
    var matched: bool = undefined;
    var target: ?[:0]const u8 = undefined;
    try surface.selectLink(125, 10, &snapshot, &matched, &target);
    try testing.expect(matched);
    try testing.expect(target == null);
    const selected = try surface.selectedText();
    defer surface.freeSelectedText(selected);
    try testing.expectEqualStrings("127.0.0.1:8000", selected);

    // Text after the span stays ordinary; the comma is not over-captured.
    try surface.selectLink(235, 10, &snapshot, &matched, &target);
    try testing.expect(!matched);
    try testing.expect(target == null);
}

test "terminal surface OSC 8 link selection takes precedence over configured links" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size.screen.width = 50;

    var links = try terminal_link.Set.fromConfig(testing.allocator, &.{.{
        .regex = "https://[^ ]+",
        .action = .{ .open = {} },
        .highlight = .{ .always = {} },
    }});
    defer links.deinit(testing.allocator);
    surface.interaction_config.links = links;

    shared.mutex.lockUncancelable(global.io());
    try shared.terminal.screens.active.startHyperlink(
        "https://example.com/target",
        null,
    );
    try shared.terminal.screens.active.testWriteString("https://a");
    shared.terminal.screens.active.endHyperlink();
    shared.mutex.unlock(global.io());

    var snapshot: SelectionSnapshot = undefined;
    var matched: bool = undefined;
    var target: ?[:0]const u8 = undefined;
    try surface.selectLink(5, 25, &snapshot, &matched, &target);
    try testing.expect(matched);
    try testing.expect(snapshot.active);
    try testing.expectEqual(@as(f64, 0), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 0), snapshot.start.y_px);
    try testing.expectEqual(@as(f64, 30), snapshot.end.x_px);
    try testing.expectEqual(@as(f64, 20), snapshot.end.y_px);
    try testing.expectEqualStrings(
        "https://example.com/target",
        target.?,
    );
    surface.freeSelectedText(target.?);

    const selected = try surface.selectedText();
    defer surface.freeSelectedText(selected);
    try testing.expectEqualStrings("https://a", selected);

    var cleared: SelectionSnapshot = undefined;
    try surface.clearSelection(&cleared);
    const xev = @import("../global.zig").xev;
    var closed_wakeup = try xev.Async.init();
    closed_wakeup.deinit();
    surface.runtime.thread.wakeup = closed_wakeup;
    surface.visible.store(true, .monotonic);
    var wake_failed = false;
    surface.selectLink(5, 25, &snapshot, &matched, &target) catch {
        wake_failed = true;
    };
    try testing.expect(wake_failed);
    try testing.expect(!matched);
    try testing.expect(snapshot.active);
    try testing.expect(target == null);
}

test "terminal surface selection endpoints preserve roles and allocation" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    testFeed(shared, "abc defgh");

    const initial_pins = shared.terminal.screens.active.pages.countTrackedPins();
    var snapshot: SelectionSnapshot = undefined;
    try surface.selectWord(15, 5, &snapshot);
    try testing.expectEqual(
        initial_pins + 2,
        shared.terminal.screens.active.pages.countTrackedPins(),
    );

    try surface.setSelectionEndpoint(.start, 55, 5, &snapshot);
    try testing.expectEqual(@as(f64, 50), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 20), snapshot.end.x_px);
    try testing.expectEqual(
        initial_pins + 2,
        shared.terminal.screens.active.pages.countTrackedPins(),
    );
    try surface.setSelectionEndpoint(.end, 75, 5, &snapshot);
    try testing.expectEqual(@as(f64, 50), snapshot.start.x_px);
    try testing.expectEqual(@as(f64, 70), snapshot.end.x_px);

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.screens.active.selection.?.rectangle = true;
    shared.terminal.screens.active.dirty.selection = false;
    shared.mutex.unlock(global.io());
    try surface.setSelectionEndpoint(.end, 75, 5, &snapshot);
    try testing.expect(snapshot.rectangle);
    shared.mutex.lockUncancelable(global.io());
    try testing.expect(!shared.terminal.screens.active.dirty.selection);
    shared.mutex.unlock(global.io());

    try testing.expectError(
        error.InvalidInput,
        surface.setSelectionEndpoint(.end, 100, 5, &snapshot),
    );
    try testing.expect(snapshot.active);
    try testing.expectEqual(@as(f64, 70), snapshot.end.x_px);

    try surface.clearSelection(&snapshot);
    try testing.expect(!snapshot.active);
    try testing.expectEqual(
        initial_pins,
        shared.terminal.screens.active.pages.countTrackedPins(),
    );
    shared.mutex.lockUncancelable(global.io());
    shared.terminal.screens.active.dirty.selection = false;
    shared.mutex.unlock(global.io());
    try surface.clearSelection(&snapshot);
    shared.mutex.lockUncancelable(global.io());
    try testing.expect(!shared.terminal.screens.active.dirty.selection);
    shared.mutex.unlock(global.io());
    try testing.expectError(
        error.InvalidInput,
        surface.setSelectionEndpoint(.start, 5, 5, &snapshot),
    );
    try testing.expect(!snapshot.active);

    const xev = @import("../global.zig").xev;
    var closed_wakeup = try xev.Async.init();
    closed_wakeup.deinit();
    surface.runtime.thread.wakeup = closed_wakeup;
    surface.visible.store(true, .monotonic);
    var wake_failed = false;
    surface.selectWord(15, 5, &snapshot) catch {
        wake_failed = true;
    };
    try testing.expect(wake_failed);
    try testing.expect(snapshot.active);
    try testing.expect(shared.terminal.screens.active.selection != null);
}

test "terminal surface local pointer selection pressure and text ownership" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var tracking = testing.FailingAllocator.init(testing.allocator, .{});
    var surface = testSurface(tracking.allocator(), shared, null);

    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        var stream = shared.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("hello world");
    }

    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.pointerPosition(5, 5, .{}),
    );
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.mouseButton(.press, .left, .{}),
    );
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.pointerPosition(25, 5, if (comptime builtin.target.os.tag.isDarwin())
            .{ .alt = true }
        else
            .{ .ctrl = true, .alt = true }),
    );
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        const selection = shared.terminal.screens.active.selection.?;
        try testing.expect(selection.rectangle);
    }
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.mouseButton(.release, .left, .{}),
    );

    const surface_alloc = surface.alloc;
    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });
    surface.alloc = failing.allocator();
    try testing.expectError(error.OutOfMemory, surface.selectedText());
    surface.alloc = surface_alloc;

    const drag_text = try surface.selectedText();
    try testing.expect(drag_text.len != 0);
    surface.freeSelectedText(drag_text);
    try testing.expect(tracking.allocations != 0);
    try testing.expectEqual(tracking.allocations, tracking.deallocations);

    shared.mutex.lockUncancelable(global.io());
    surface.interaction.gesture.reset(&shared.terminal);
    shared.mutex.unlock(global.io());
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.pointerPosition(15, 5, .{}),
    );
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.mouseButton(.press, .left, .{}),
    );
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.mousePressure(.deep, 1),
    );
    const word = try surface.selectedText();
    defer surface.freeSelectedText(word);
    try testing.expectEqualStrings("hello", word);
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.mousePressure(.none, 0),
    );
    try testing.expectEqual(input.MousePressureStage.none, surface.interaction.pressure_stage);

    shared.mutex.lockUncancelable(global.io());
    surface.runtime.state.scroll_cell_offset = 0.5;
    try testing.expectEqual(
        @as(u32, 1),
        surface.rendererPointLocked(5, 15).?.y,
    );
    const fractional_pin = surface.pointerPinLocked(5, 15).?;
    const fractional_point = shared.terminal.screens.active.pages
        .pointFromPin(.viewport, fractional_pin).?;
    surface.size.screen.height = 70;
    surface.size.padding.bottom = 10;
    try testing.expectEqual(
        @as(u32, 3),
        surface.rendererPointLocked(5, 70).?.y,
    );
    shared.mutex.unlock(global.io());
    try testing.expectEqual(@as(u32, 1), fractional_point.coord().y);

    // A live press owns a tracked pin. TerminalSurface teardown must release it
    // while Shared and its terminal are still alive.
    _ = surface.mouseButton(.release, .left, .{});
    _ = surface.mouseButton(.press, .left, .{});
    try testing.expect(surface.interaction.gesture.left_click_pin != null);
    surface.deinitInteraction();
    try testing.expect(surface.interaction.gesture.left_click_pin == null);
    try testing.expect(!surface.interaction.local_left_pressed);
}

test "terminal surface remote mouse admission and rejection state" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var tracking = testing.FailingAllocator.init(testing.allocator, .{});
    var surface = testSurface(tracking.allocator(), shared, sink.writeSink());

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .any;
    shared.terminal.flags.mouse_format = .sgr;
    shared.mutex.unlock(global.io());

    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{}));
    try testing.expectEqualStrings("\x1b[<35;1;1M", sink.data[0..sink.len]);
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expect(sink.lock_was_free);
    try testing.expect(surface.runtime.state.mouse.point == null);
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.pointerPosition(5, 5, .{}),
    );
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqual(@as(usize, 0), tracking.allocations);

    try testing.expectEqual(
        InputResult.not_accepted,
        surface.mouseButton(.press, .ten, .{}),
    );
    try testing.expectEqual(
        InputResult.not_accepted,
        surface.mouseButton(.press, .eleven, .{}),
    );
    try testing.expect(!surface.interaction.reported_pressed.isSet(
        @backingInt(input.MouseButton.ten),
    ));
    try testing.expect(!surface.interaction.reported_pressed.isSet(
        @backingInt(input.MouseButton.eleven),
    ));
    try testing.expectEqual(@as(usize, 1), sink.calls);

    sink.accept = false;
    try testing.expectEqual(
        InputResult.not_accepted,
        surface.pointerPosition(15, 5, .{}),
    );
    try testing.expectEqual(@as(f32, 15), surface.interaction.pointer.?.x);
    try testing.expect(surface.runtime.state.mouse.point == null);
    sink.accept = true;
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(15, 5, .{}));

    try setTestSelectionAndViewport(shared);
    sink.accept = false;
    try testing.expectEqual(
        InputResult.not_accepted,
        surface.mouseButton(.press, .left, .{}),
    );
    try testing.expect(!surface.interaction.reported_pressed.isSet(
        @backingInt(input.MouseButton.left),
    ));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection != null);
    }

    sink.accept = true;
    try testing.expectEqual(
        InputResult.sent,
        surface.mouseButton(.press, .left, .{ .ctrl = true }),
    );
    try testing.expect(surface.interaction.mods.ctrl);
    try testing.expect(!surface.runtime.state.mouse.mods.ctrl);
    try testing.expect(surface.interaction.reported_pressed.isSet(
        @backingInt(input.MouseButton.left),
    ));
    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        try testing.expect(shared.terminal.screens.active.selection == null);
    }

    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(0, 1, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings(
        &arrayRepeat("\x1b[<80;2;1M", 3),
        sink.data[0..sink.len],
    );
    try testing.expect(sink.lock_was_free);
    try testing.expectEqual(
        InputResult.sent,
        surface.mouseButton(.release, .left, .{ .ctrl = true }),
    );
    try testing.expect(!surface.interaction.reported_pressed.isSet(
        @backingInt(input.MouseButton.left),
    ));
    try testing.expectEqual(@as(usize, 0), tracking.allocations);
}

test "terminal surface scroll routing concatenation and remainders" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .normal;
    shared.terminal.flags.mouse_format = .sgr;
    shared.mutex.unlock(global.io());
    try testing.expectEqual(InputResult.consumed_no_output, surface.pointerPosition(5, 5, .{}));

    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(0, 2, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqual(@as(usize, 6 * "\x1b[<64;1;1M".len), sink.len);

    sink.calls = 0;
    const darwin_subtick = surface.scroll(0, 0.1, .{});
    if (comptime builtin.target.os.tag.isDarwin()) {
        try testing.expectEqual(InputResult.sent, darwin_subtick);
        try testing.expectEqual(@as(usize, 1), sink.calls);
        try testing.expectEqual(@as(usize, 3 * "\x1b[<64;1;1M".len), sink.len);
    } else {
        try testing.expectEqual(InputResult.consumed_no_output, darwin_subtick);
        try testing.expectEqual(@as(usize, 0), sink.calls);
        try testing.expectApproxEqAbs(
            @as(f64, 6),
            surface.interaction.pending_scroll_y,
            0.0001,
        );
        surface.interaction.pending_scroll_y = 0;
    }

    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(1, 0, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[<66;1;1M", sink.data[0..sink.len]);

    surface.interaction.pending_scroll_y = 0;
    sink.accept = false;
    try testing.expectEqual(
        InputResult.not_accepted,
        surface.scroll(0, 20, .{ .precision = true }),
    );
    try testing.expectEqual(@as(f64, 0), surface.interaction.pending_scroll_y);
    sink.accept = true;

    sink.calls = 0;
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.scroll(0, 5, .{ .precision = true }),
    );
    try testing.expectEqual(@as(f64, 5), surface.interaction.pending_scroll_y);
    try testing.expectEqual(@as(usize, 0), sink.calls);
    try testing.expectEqual(
        InputResult.sent,
        surface.scroll(0, 15, .{ .precision = true }),
    );
    try testing.expectEqual(@as(f64, 0), surface.interaction.pending_scroll_y);
    try testing.expectEqual(@as(usize, 1), sink.calls);

    // A new gesture in the other direction gets its first step after one cell of its own travel, whatever the
    // previous gesture left over.
    sink.calls = 0;
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.scroll(0, 15, .{ .precision = true }),
    );
    try testing.expectEqual(@as(f64, 15), surface.interaction.pending_scroll_y);
    surface.beginScrollGesture();
    try testing.expectEqual(
        InputResult.sent,
        surface.scroll(0, -20, .{ .precision = true }),
    );
    try testing.expectEqual(@as(f64, 0), surface.interaction.pending_scroll_y);
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[<65;1;1M", sink.data[0..sink.len]);

    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        shared.terminal.flags.mouse_event = .none;
        var stream = shared.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[?1049h");
        const screen = shared.terminal.screens.active;
        const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?;
        try screen.select(terminal.Selection.init(pin, pin, false));
    }
    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(0, 2, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings(&arrayRepeat("\x1b[A", 6), sink.data[0..sink.len]);
    shared.mutex.lockUncancelable(global.io());
    try testing.expect(shared.terminal.screens.active.selection == null);
    shared.mutex.unlock(global.io());

    shared.mutex.lockUncancelable(global.io());
    {
        defer shared.mutex.unlock(global.io());
        var stream = shared.terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice("\x1b[?1049l0\r\n1\r\n2\r\n3\r\n4");
        surface.runtime.state.scroll_cell_offset = 0.5;
    }
    const activity = testCompressionActivity(shared);
    try testing.expectEqual(InputResult.consumed_no_output, surface.scroll(0, -1, .{}));
    try testing.expectEqual(@as(f64, 0), surface.runtime.state.scroll_cell_offset);
    try testing.expectEqual(activity, testCompressionActivity(shared));
    const noop_activity = testCompressionActivity(shared);
    try testing.expectEqual(InputResult.consumed_no_output, surface.scroll(0, -1, .{}));
    try testing.expectEqual(noop_activity, testCompressionActivity(shared));

    try testing.expectEqual(
        InputResult.invalid_input,
        surface.scroll(std.math.floatMax(f64), 0, .{}),
    );

    const isize_min: f64 = @floatFromInt(std.math.minInt(isize));
    try testing.expectError(
        error.InvalidInput,
        normalizeScrollAxis(isize_min, 0, 1, 1, true),
    );
    try testing.expectError(
        error.InvalidInput,
        normalizeScrollAxis(-isize_min, 0, 1, 1, true),
    );
}

test "terminal surface pointer and pressure validation" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    try testing.expectEqual(
        InputResult.invalid_input,
        surface.pointerPosition(std.math.nan(f64), 0, .{}),
    );
    try testing.expectEqual(
        InputResult.invalid_input,
        surface.pointerPosition(2_147_483_648, 0, .{}),
    );
    try testing.expectEqual(
        InputResult.invalid_input,
        surface.mousePressure(.normal, std.math.inf(f64)),
    );
    try testing.expectEqual(
        InputResult.not_accepted,
        surface.mouseButton(.press, .left, .{ .ctrl = true }),
    );
    try testing.expect(surface.interaction.mods.ctrl);
    try testing.expect(!surface.runtime.state.mouse.mods.ctrl);
    try testing.expect(validPointerCoordinate(2_147_483_520, 0));
    try testing.expect(!validPointerCoordinate(2_147_483_648, 0));
    try testing.expect(!validPointerCoordinate(-2_147_483_520, 256));
}

test "terminal surface scroll at a pointer position reports there without motion" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .any;
    shared.terminal.flags.mouse_format = .sgr;
    shared.mutex.unlock(global.io());

    // Any-motion tracking reports a pointer move.
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{}));
    try testing.expectEqualStrings("\x1b[<35;1;1M", sink.data[0..sink.len]);

    // A scroll at another cell reports the wheel there and nothing else.
    sink.calls = 0;
    sink.len = 0;
    try testing.expectEqual(
        InputResult.sent,
        surface.scrollAt(0, 20, .{ .precision = true, .momentum = .began }, 15, 45, .{}),
    );
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[<64;2;3M", sink.data[0..sink.len]);

    // The cell stays the pointer's for a plain scroll that follows.
    sink.calls = 0;
    sink.len = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(0, -20, .{ .precision = true }));
    try testing.expectEqualStrings("\x1b[<65;2;3M", sink.data[0..sink.len]);

    try testing.expectEqual(
        InputResult.invalid_input,
        surface.scrollAt(0, 20, .{ .precision = true }, std.math.nan(f64), 5, .{}),
    );
}

test "terminal surface oversized scroll is invalid also without a writer" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .any;
    shared.terminal.flags.mouse_format = .sgr;
    shared.mutex.unlock(global.io());

    try testing.expectEqual(InputResult.unavailable, surface.pointerPosition(5, 5, .{}));
    try testing.expectEqual(
        InputResult.invalid_input,
        surface.scrollAt(0, 1e20, .{ .precision = true }, 15, 45, .{}),
    );
    surface.shared.mutex.lockUncancelable(global.io());
    defer surface.shared.mutex.unlock(global.io());
    try testing.expectEqual(@as(f64, 5), surface.interaction.pointer.?.x);
}

test "terminal surface scroll at a pointer takes its modifiers and leaves motion reporting alone" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .any;
    shared.terminal.flags.mouse_format = .sgr;
    shared.mutex.unlock(global.io());

    // A Ctrl-held move leaves Ctrl on the pointer; the scroll's own modifiers replace it.
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{ .ctrl = true }));
    sink.len = 0;
    try testing.expectEqual(
        InputResult.sent,
        surface.scrollAt(0, 20, .{ .precision = true, .momentum = .began }, 15, 45, .{}),
    );
    try testing.expectEqualStrings("\x1b[<64;2;3M", sink.data[0..sink.len]);

    // A move back to the last motion's cell after a positioned scroll there
    // elsewhere still reports.
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{}));
    sink.len = 0;
    try testing.expectEqual(
        InputResult.sent,
        surface.scrollAt(0, 20, .{ .precision = true, .momentum = .began }, 15, 45, .{}),
    );
    sink.calls = 0;
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[<35;1;1M", sink.data[0..sink.len]);
    sink.len = 0;
    try testing.expectEqual(
        InputResult.sent,
        surface.scrollAt(0, 20, .{ .precision = true, .momentum = .began }, 15, 45, .{}),
    );

    // Wheel reports moved no pointer, so a real move to their cell still reports,
    // also after a plain scroll there.
    try testing.expectEqual(InputResult.sent, surface.scroll(0, 20, .{ .precision = true }));
    sink.calls = 0;
    sink.len = 0;
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(15, 45, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[<35;2;3M", sink.data[0..sink.len]);

    // Also when a plain scroll completes the step a positioned one began there.
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{}));
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.scrollAt(0, 10, .{ .precision = true, .momentum = .began }, 15, 45, .{}),
    );
    sink.len = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(0, 10, .{ .precision = true }));
    try testing.expectEqualStrings("\x1b[<64;2;3M", sink.data[0..sink.len]);
    sink.calls = 0;
    sink.len = 0;
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(5, 5, .{}));
    try testing.expectEqual(@as(usize, 1), sink.calls);
    try testing.expectEqualStrings("\x1b[<35;1;1M", sink.data[0..sink.len]);
    try testing.expectEqual(InputResult.sent, surface.pointerPosition(15, 45, .{}));

    // A scroll that is invalid leaves the pointer where it was, whether its
    // delta can't be normalized or its reports wouldn't fit one payload.
    sink.len = 0;
    try testing.expectEqual(
        InputResult.invalid_input,
        surface.scrollAt(0, 1e300, .{ .precision = true }, 5, 5, .{}),
    );
    try testing.expectEqual(
        InputResult.invalid_input,
        surface.scrollAt(0, 1e20, .{ .precision = true }, 5, 5, .{}),
    );
    try testing.expectEqual(InputResult.sent, surface.scroll(0, 20, .{ .precision = true, .momentum = .began }));
    try testing.expectEqualStrings("\x1b[<64;2;3M", sink.data[0..sink.len]);
}

test "terminal surface scroll gesture start drops the old remainder and a coast keeps it" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 100,
    });
    defer shared.release();
    var sink: TestSink = .{ .shared = shared };
    var surface = testSurface(testing.allocator, shared, sink.writeSink());

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.flags.mouse_event = .normal;
    shared.terminal.flags.mouse_format = .sgr;
    shared.mutex.unlock(global.io());
    try testing.expectEqual(InputResult.consumed_no_output, surface.pointerPosition(5, 5, .{}));

    // A drag of three quarters of a cell, then the coast's first quarter: one step.
    try testing.expectEqual(InputResult.consumed_no_output, surface.scroll(0, 15, .{ .precision = true }));
    try testing.expectEqual(
        InputResult.sent,
        surface.scroll(0, 5, .{ .precision = true, .momentum = .began }),
    );
    try testing.expectEqualStrings("\x1b[<64;1;1M", sink.data[0..sink.len]);

    // A new gesture back the other way starts from whole cells.
    try testing.expectEqual(InputResult.consumed_no_output, surface.scroll(0, 15, .{ .precision = true }));
    surface.beginScrollGesture();
    sink.len = 0;
    try testing.expectEqual(InputResult.sent, surface.scroll(0, -20, .{ .precision = true }));
    try testing.expectEqualStrings("\x1b[<65;1;1M", sink.data[0..sink.len]);
}

test "terminal surface viewport rows start at the row's first column after a reflow" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 4,
        .rows = 1,
        .max_scrollback_bytes = 1000,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    testFeed(shared, "abcdefgh\r\nxy");
    shared.mutex.lockUncancelable(global.io());
    shared.terminal.scrollViewport(.{ .delta = -1 });
    shared.mutex.unlock(global.io());
    const before = try surface.viewportRows();
    defer surface.freeSelectedText(before);
    try testing.expectEqualStrings("efgh", before);

    shared.mutex.lockUncancelable(global.io());
    try shared.terminal.resize(testing.allocator, .{ .cols = 8, .rows = 1 });
    shared.mutex.unlock(global.io());
    const after = try surface.viewportRows();
    defer surface.freeSelectedText(after);
    try testing.expectEqualStrings("abcdefgh", after);
}

fn testPlaceImage(
    shared: *Shared,
    id: u32,
    format: @FieldType(terminal.kitty.graphics.Image, "format"),
    width: u32,
    height: u32,
    pixels: []const u8,
    col: u16,
    row: u32,
    cols: u32,
    rows: u32,
    z: i32,
) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    const t = &shared.terminal;
    const screen = t.screens.active;
    const storage = &screen.kitty_images;
    const data = try alloc.dupe(u8, pixels);
    storage.addImage(io, alloc, screen, .{
        .id = id,
        .width = width,
        .height = height,
        .format = format,
        .data = .{ .complete = data },
    }) catch |err| {
        alloc.free(data);
        return err;
    };
    const pin = try screen.pages.trackPin(screen.pages.pin(.{
        .active = .{ .x = col, .y = row },
    }).?);
    try storage.addPlacement(io, alloc, screen, id, 1, .{
        .location = .{ .pin = pin },
        .columns = cols,
        .rows = rows,
        .z = z,
    });
}

fn testImageSurfaceShared() !*Shared {
    const shared = try Shared.init(std.testing.io, std.testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 10_000,
    });
    shared.terminal.width_px = 100;
    shared.terminal.height_px = 60;
    return shared;
}

/// Add a 2x2 RGBA image with a 2x1 virtual placement, the target of
/// unicode placeholder cells.
fn testAddVirtualImage(shared: *Shared, id: u32, pixels: []const u8) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    const screen = shared.terminal.screens.active;
    const storage = &screen.kitty_images;
    const data = try alloc.dupe(u8, pixels);
    storage.addImage(io, alloc, screen, .{
        .id = id,
        .width = 2,
        .height = 2,
        .format = .rgba,
        .data = .{ .complete = data },
    }) catch |err| {
        alloc.free(data);
        return err;
    };
    try storage.addPlacement(io, alloc, screen, id, 1, .{
        .location = .{ .virtual = {} },
        .columns = 2,
        .rows = 1,
    });
}

test "image_at returns the image under a point" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    const red = arrayRepeat([_]u8{ 255, 0, 0, 255 }, 4);
    // Columns 2..3, rows 1..2.
    try testPlaceImage(shared, 7, .rgba, 2, 2, &red, 2, 1, 2, 2, 0);

    const image = (try surface.imageAt(testing.allocator, 35, 45)).?;
    defer testing.allocator.free(image.rgba);
    try testing.expectEqual(@as(u32, 2), image.width);
    try testing.expectEqual(@as(u32, 2), image.height);
    try testing.expectEqualSlices(u8, &red, image.rgba);
}

test "image_at returns the image under a unicode placeholder" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    const red = arrayRepeat([_]u8{ 255, 0, 0, 255 }, 4);
    try testAddVirtualImage(shared, 9, &red);
    // Two placeholder cells at columns 2..3 of row 0, image id 9 in the
    // foreground colour, as chafa writes them inside tmux.
    testFeed(shared, "\x1b[1;3H\x1b[38;5;9m\u{10EEEE}\u{10EEEE}\x1b[39m");

    const image = (try surface.imageAt(testing.allocator, 35, 5)).?;
    defer testing.allocator.free(image.rgba);
    try testing.expectEqual(@as(u32, 2), image.width);
    try testing.expectEqualSlices(u8, &red, image.rgba);

    // The plain cell right after the placeholders is not part of it.
    try testing.expect(try surface.imageAt(testing.allocator, 45, 5) == null);
}

test "image_at returns the image under placeholders with explicit diacritics" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    const red = arrayRepeat([_]u8{ 255, 0, 0, 255 }, 4);
    try testAddVirtualImage(shared, 9, &red);
    // Row 0 / column 0 and row 0 / column 1 of image 9, given by the
    // row and column diacritics (U+0305 is 0, U+030D is 1).
    testFeed(
        shared,
        "\x1b[1;3H\x1b[38;5;9m" ++
            "\u{10EEEE}\u{0305}\u{0305}\u{10EEEE}\u{0305}\u{030D}\x1b[39m",
    );

    const image = (try surface.imageAt(testing.allocator, 35, 5)).?;
    defer testing.allocator.free(image.rgba);
    try testing.expectEqual(@as(u32, 2), image.width);
    try testing.expectEqualSlices(u8, &red, image.rgba);

    // The plain cell right after the placeholders is not part of it.
    try testing.expect(try surface.imageAt(testing.allocator, 45, 5) == null);
}

test "missing_images finds placeholders whose image never arrived" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    // Image 9 is stored, image 12 isn't: its upload was lost. Image 12's
    // placeholders take columns 4..6 of rows 1 and 2.
    const red = arrayRepeat([_]u8{ 255, 0, 0, 255 }, 4);
    try testAddVirtualImage(shared, 9, &red);
    testFeed(shared, "\x1b[1;1H\x1b[38;5;9m\u{10EEEE}\u{10EEEE}\x1b[39m");
    testFeed(shared, "\x1b[2;5H\x1b[38;5;12m\u{10EEEE}\u{10EEEE}\u{10EEEE}\x1b[39m");
    testFeed(shared, "\x1b[3;5H\x1b[38;5;12m\u{10EEEE}\u{10EEEE}\u{10EEEE}\x1b[39m");

    var out: [4]MissingImage = undefined;
    try testing.expectEqual(@as(usize, 1), surface.missingImages(&out));
    try testing.expectEqual(MissingImage{
        .image_id = 12,
        .col = 4,
        .row = 1,
        .cols = 3,
        .rows = 2,
    }, out[0]);

    // With no room nothing merges, so it counts runs, still above zero.
    try testing.expect(surface.missingImages(out[0..0]) > 0);
}

test "missing_images is empty when every placeholder's image is stored" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    const red = arrayRepeat([_]u8{ 255, 0, 0, 255 }, 4);
    try testAddVirtualImage(shared, 9, &red);
    testFeed(shared, "\x1b[1;3H\x1b[38;5;9m\u{10EEEE}\u{10EEEE}\x1b[39mplain");

    var out: [4]MissingImage = undefined;
    try testing.expectEqual(@as(usize, 0), surface.missingImages(&out));
}

test "image_at misses outside the placement" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    try testing.expect(try surface.imageAt(testing.allocator, 5, 5) == null);
    const px = [_]u8{ 1, 2, 3, 4 };
    try testPlaceImage(shared, 7, .rgba, 1, 1, &px, 2, 1, 2, 2, 0);
    try testing.expect(try surface.imageAt(testing.allocator, 15, 25) == null);
    try testing.expect(try surface.imageAt(testing.allocator, 45, 25) == null);
    try testing.expect(try surface.imageAt(testing.allocator, 25, 5) == null);
    try testing.expectError(
        error.InvalidInput,
        surface.imageAt(testing.allocator, -1, 5),
    );
}

test "image_at picks the topmost of overlapping placements" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    const a = [_]u8{ 1, 1, 1, 255 };
    const b = [_]u8{ 2, 2, 2, 255 };
    const c = [_]u8{ 3, 3, 3, 255 };
    try testPlaceImage(shared, 1, .rgba, 1, 1, &a, 0, 0, 3, 3, 5);
    try testPlaceImage(shared, 2, .rgba, 1, 1, &b, 0, 0, 3, 3, -1);
    var image = (try surface.imageAt(testing.allocator, 5, 5)).?;
    try testing.expectEqualSlices(u8, &a, image.rgba);
    testing.allocator.free(image.rgba);

    // Equal z: the later transmitted image wins.
    try testPlaceImage(shared, 3, .rgba, 1, 1, &c, 0, 0, 3, 3, 5);
    image = (try surface.imageAt(testing.allocator, 5, 5)).?;
    try testing.expectEqualSlices(u8, &c, image.rgba);
    testing.allocator.free(image.rgba);
}

test "image_at follows viewport scroll" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    testFeed(shared, "a\r\nb\r\nc\r\nd\r\ne");
    const px = [_]u8{ 9, 9, 9, 255 };
    // Active row 0, one row tall.
    try testPlaceImage(shared, 4, .rgba, 1, 1, &px, 0, 0, 1, 1, 0);
    var image = (try surface.imageAt(testing.allocator, 5, 5)).?;
    testing.allocator.free(image.rgba);
    try testing.expect(try surface.imageAt(testing.allocator, 5, 25) == null);

    shared.mutex.lockUncancelable(global.io());
    shared.terminal.scrollViewport(.{ .delta = -1 });
    shared.mutex.unlock(global.io());

    try testing.expect(try surface.imageAt(testing.allocator, 5, 5) == null);
    image = (try surface.imageAt(testing.allocator, 5, 25)).?;
    try testing.expectEqualSlices(u8, &px, image.rgba);
    testing.allocator.free(image.rgba);
}

test "image_at converts rgb to rgba" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);

    const rgb = [_]u8{ 10, 20, 30, 40, 50, 60 };
    try testPlaceImage(shared, 5, .rgb, 2, 1, &rgb, 0, 0, 2, 1, 0);
    const image = (try surface.imageAt(testing.allocator, 15, 5)).?;
    defer testing.allocator.free(image.rgba);
    try testing.expectEqualSlices(
        u8,
        &.{ 10, 20, 30, 255, 40, 50, 60, 255 },
        image.rgba,
    );
}

test "terminal surface top overscan rows move grid row 0 down" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 10_000,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    // Two top rows, three canonical rows: five rows of 20 pixels.
    surface.size = .{
        .screen = .{ .width = 100, .height = 100 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{},
    };
    surface.top_overscan_rows = 2;

    // The cursor on grid row 0 is drawn at top rows * cell height.
    var geometry = surface.cursorGeometry();
    try testing.expect(geometry.visible);
    try testing.expectEqual(@as(f64, 40), geometry.y_px);
    testFeed(shared, "\x1b[3;4H");
    geometry = surface.cursorGeometry();
    try testing.expectEqual(@as(f64, 30), geometry.x_px);
    try testing.expectEqual(@as(f64, 80), geometry.y_px);

    shared.mutex.lockUncancelable(global.io());
    defer shared.mutex.unlock(global.io());
    const pages = &shared.terminal.screens.active.pages;
    // A point on grid row 0 is the viewport's first row.
    const row0 = surface.pointerPinLocked(5, 45).?;
    try testing.expectEqual(@as(u32, 0), pages.pointFromPin(.viewport, row0).?.viewport.y);
    // Without history, a point in the top rows is on nothing, not row 0.
    try testing.expect(surface.pointerPinLocked(5, 25) == null);
    try testing.expect((try surface.selectionPinLocked(5, 5)) == null);
}

test "terminal surface top overscan rows hit the history above the viewport" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 10_000,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size = .{
        .screen = .{ .width = 100, .height = 100 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{},
    };
    surface.top_overscan_rows = 2;
    // a and b scroll into history; c, d, e are the grid.
    testFeed(shared, "a\r\nb\r\nc\r\nd\r\ne");

    {
        shared.mutex.lockUncancelable(global.io());
        defer shared.mutex.unlock(global.io());
        const pages = &shared.terminal.screens.active.pages;
        const just_above = surface.pointerPinLocked(5, 25).?;
        try testing.expectEqual(@as(u32, 1), pages.pointFromPin(.screen, just_above).?.screen.y);
        const two_above = (try surface.selectionPinLocked(5, 5)).?;
        try testing.expectEqual(@as(u32, 0), pages.pointFromPin(.screen, two_above).?.screen.y);
        const grid_row0 = surface.pointerPinLocked(5, 45).?;
        try testing.expectEqual(@as(u32, 2), pages.pointFromPin(.screen, grid_row0).?.screen.y);
    }

    // A drag from the top rows onto grid row 0 selects history text.
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.pointerPosition(1, 25, .{}),
    );
    try testing.expectEqual(
        InputResult.consumed_no_output,
        surface.mouseButton(.press, .left, .{}),
    );
    _ = surface.pointerPosition(9, 45, .{});
    _ = surface.mouseButton(.release, .left, .{});
    // The selection's start is drawn in the top rows, its end on grid row 0.
    const snapshot = surface.selectionSnapshot();
    try testing.expect(snapshot.active);
    try testing.expect(snapshot.start.visible);
    try testing.expectEqual(@as(f64, 20), snapshot.start.y_px);
    try testing.expectEqual(@as(f64, 40), snapshot.end.y_px);
    const text = try surface.selectedText();
    defer surface.freeSelectedText(text);
    try testing.expectEqualStrings("b\nc", text);
}

test "remux: image_at in the top overscan rows hits history, not grid row 0" {
    const testing = std.testing;
    const shared = try testImageSurfaceShared();
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    surface.size.screen.height = 100;
    surface.top_overscan_rows = 2;

    const px = [_]u8{ 9, 9, 9, 255 };
    // Active row 0, one row tall: grid row 0, drawn below the top rows.
    try testPlaceImage(shared, 4, .rgba, 1, 1, &px, 0, 0, 1, 1, 0);
    try testing.expect(try surface.imageAt(testing.allocator, 5, 5) == null);
    try testing.expect(try surface.imageAt(testing.allocator, 5, 25) == null);
    var image = (try surface.imageAt(testing.allocator, 5, 45)).?;
    testing.allocator.free(image.rgba);

    // Scrolled into history, the image is under the top row just above.
    testFeed(shared, "\r\n\r\n\r\n");
    try testing.expect(try surface.imageAt(testing.allocator, 5, 45) == null);
    image = (try surface.imageAt(testing.allocator, 5, 25)).?;
    try testing.expectEqualSlices(u8, &px, image.rgba);
    testing.allocator.free(image.rgba);
}

test "terminal surface follow limit stops the viewport for a read, and a scroll to a position clears it" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = null,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    defer surface.deinitInteraction();

    testFeed(shared, "0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6");
    const bottom = surface.interactionState().scrollbar.offset;
    try testing.expect(try surface.setFollowLimit(bottom + 1));
    testFeed(shared, "\r\n7\r\n8\r\n9");
    var state = surface.interactionState();
    try testing.expectEqual(bottom + 1, state.scrollbar.offset);
    try testing.expectEqual(bottom + 3, state.scrollbar.total - state.scrollbar.len);

    // Moved by the embedder, the viewport follows the bottom again with no limit left.
    try testing.expect(try surface.setFollowLimit(bottom + 1));
    try surface.scrollToPosition(bottom + 3, 0, &state);
    testFeed(shared, "\r\na\r\nb");
    state = surface.interactionState();
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);
}

test "terminal surface keep place: the scroll state stays put across an erase, and a scroll while pending moves the place" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = null,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    defer surface.deinitInteraction();
    const rows = "r0\r\nr1\r\nr2\r\nr3\r\nr4\r\nr5\r\nr6\r\nr7\r\nr8\r\nr9\r\nr10\r\nr11";

    testFeed(shared, rows);
    var state: InteractionState = undefined;
    try surface.scrollToPosition(6, 0.5, &state);
    try testing.expectEqual(@as(usize, 6), state.scrollbar.offset);
    try testing.expect(!state.place_pending);

    // Erased inside a synchronized update: the state read is the one before the erase.
    testFeed(shared, "\x1b[?2026h\x1b[H\x1b[2J\x1b[3J");
    state = surface.interactionState();
    try testing.expect(state.place_pending);
    try testing.expectEqual(@as(usize, 6), state.scrollbar.offset);
    try testing.expectEqual(@as(usize, 12), state.scrollbar.total);
    try testing.expectEqual(@as(f64, 0.5), state.scrollbar.cell_offset);
    try testing.expectEqual(@as(u32, 0), state.place_restores);

    // A finger moves two rows up meanwhile: the place moves, and stays pending.
    try surface.scrollToPosition(4, 0.25, &state);
    try testing.expect(state.place_pending);
    try testing.expectEqual(@as(usize, 4), state.scrollbar.offset);
    try testing.expectEqual(@as(f64, 0.25), state.scrollbar.cell_offset);

    // Printed again with a row more at the top: the place is the same rows, one further down.
    testFeed(shared, "new\r\n" ++ rows ++ "\x1b[?2026l");
    state = surface.interactionState();
    try testing.expect(!state.place_pending);
    try testing.expectEqual(@as(u32, 1), state.place_restores);
    try testing.expectEqual(@as(usize, 5), state.scrollbar.offset);
    try testing.expectEqual(@as(usize, 13), state.scrollbar.total);
    try testing.expectEqual(@as(f64, 0.25), state.scrollbar.cell_offset);

    // A scroll to the bottom while pending drops the place.
    testFeed(shared, "\x1b[?2026h\x1b[H\x1b[2J\x1b[3J");
    try surface.scrollToPosition(10, 0, &state);
    try testing.expect(!state.place_pending);
    testFeed(shared, rows ++ "\x1b[?2026l");
    state = surface.interactionState();
    try testing.expect(!state.place_pending);
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);
    try testing.expectEqual(@as(u32, 1), state.place_restores);
}

const keep_place_test_rows = "r0\r\nr1\r\nr2\r\nr3\r\nr4\r\nr5\r\nr6\r\nr7\r\nr8\r\nr9\r\nr10\r\nr11";
const keep_place_test_erase = "\x1b[?2026h\x1b[H\x1b[2J\x1b[3J";

test "terminal surface keep place: a scroll to the old bottom while pending goes to the bottom of what is printed" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = null,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    defer surface.deinitInteraction();

    testFeed(shared, keep_place_test_rows);
    var state: InteractionState = undefined;
    try surface.scrollToPosition(6, 0, &state);

    // Erased, and more printed again already than there was: the old bottom row, 9, is now up in the history.
    testFeed(shared, keep_place_test_erase ++ keep_place_test_rows ++ "\r\n" ++ keep_place_test_rows);
    try testing.expect(surface.interactionState().place_pending);
    try surface.scrollToPosition(9, 0, &state);
    try testing.expect(!state.place_pending);
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);

    // And the viewport follows the bottom on.
    testFeed(shared, "\r\nmore\r\nrows\x1b[?2026l");
    state = surface.interactionState();
    try testing.expectEqual(@as(usize, 26), state.scrollbar.total);
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);
    try testing.expectEqual(@as(u32, 0), state.place_restores);
}

test "terminal surface keep place: a wheel scroll while pending moves the place, and drops it at the bottom" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = null,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    defer surface.deinitInteraction();

    testFeed(shared, keep_place_test_rows);
    var state: InteractionState = undefined;
    try surface.scrollToPosition(6, 0, &state);

    // A notch up while pending: up from the place, not from the bottom the erase left the viewport at.
    testFeed(shared, keep_place_test_erase);
    _ = surface.scroll(0, 1, .{});
    state = surface.interactionState();
    try testing.expect(state.place_pending);
    try testing.expect(state.scrollbar.offset < 6);
    try testing.expect(state.scrollbar.offset >= 3);
    const wanted = state.scrollbar.offset;
    testFeed(shared, keep_place_test_rows ++ "\x1b[?2026l");
    state = surface.interactionState();
    try testing.expect(!state.place_pending);
    try testing.expectEqual(wanted, state.scrollbar.offset);
    try testing.expectEqual(@as(u32, 1), state.place_restores);

    // Down past the old bottom while pending: the place goes and the viewport follows the bottom.
    testFeed(shared, keep_place_test_erase);
    _ = surface.scroll(0, -1, .{});
    try testing.expect(surface.interactionState().place_pending);
    _ = surface.scroll(0, -10, .{});
    try testing.expect(!surface.interactionState().place_pending);
    testFeed(shared, keep_place_test_rows ++ "\x1b[?2026l");
    state = surface.interactionState();
    try testing.expectEqual(state.scrollbar.total - state.scrollbar.len, state.scrollbar.offset);
    try testing.expectEqual(@as(u32, 1), state.place_restores);
}

test "terminal surface keep place: presses, selection and hover are ignored while pending" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 3,
        .max_scrollback_bytes = null,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    defer surface.deinitInteraction();
    surface.size.screen.width = 200;

    testFeed(shared, keep_place_test_rows);
    var state: InteractionState = undefined;
    try surface.scrollToPosition(6, 0, &state);

    // The rows under the pointer are the bottom's, which no frame shows while the place is pending.
    testFeed(shared, keep_place_test_erase ++ "hello world");
    var snapshot: SelectionSnapshot = undefined;
    try surface.selectWord(75, 5, &snapshot);
    try testing.expect(!snapshot.active);
    try testing.expectEqual(InputResult.not_accepted, surface.pointerPosition(75, 5, .{}));
    try testing.expectEqual(InputResult.not_accepted, surface.mouseButton(.press, .left, .{}));
    try testing.expectEqual(InputResult.not_accepted, surface.mousePressure(.deep, 1));
    try testing.expect(!surface.selectionSnapshot().active);
    try testing.expect(surface.interactionState().place_pending);

    // Dropped, the same word selects.
    try surface.scrollToPosition(9, 0, &state);
    try testing.expect(!state.place_pending);
    try surface.selectWord(75, 5, &snapshot);
    try testing.expect(snapshot.active);
}

test "terminal surface keep place: with the reprint in and no frame taken, the pointer is taken again" {
    const testing = std.testing;
    const shared = try Shared.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 3,
        .max_scrollback_bytes = null,
    });
    defer shared.release();
    var surface = testSurface(testing.allocator, shared, null);
    defer surface.deinitInteraction();
    surface.size.screen.width = 200;

    testFeed(shared, keep_place_test_rows);
    var state: InteractionState = undefined;
    try surface.scrollToPosition(6, 0, &state);

    // Erased and printed again, the update ended, and nothing has taken a frame or read the scroll state since:
    // the place is put back for the pointer's own read, on the rows the next frame shows.
    testFeed(shared, keep_place_test_erase ++ keep_place_test_rows ++ "\x1b[?2026l");
    var snapshot: SelectionSnapshot = undefined;
    try surface.selectWord(5, 5, &snapshot);
    try testing.expect(snapshot.active);
    const text = try surface.selectedText();
    defer surface.freeSelectedText(text);
    try testing.expectEqualStrings("r6", text);
    state = surface.interactionState();
    try testing.expect(!state.place_pending);
    try testing.expectEqual(@as(usize, 6), state.scrollbar.offset);
    try testing.expectEqual(@as(u32, 1), state.place_restores);
}
