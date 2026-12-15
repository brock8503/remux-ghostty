//! Kitty unicode placeholder runs between two pins. Upstream's
//! `graphics_unicode.placementIterator` went away when its renderer moved to
//! the render state's placements (17bc3e94a); the remux surface still asks
//! about rows that aren't rendered, so it keeps this iterator over the same
//! run decoder, `IncompletePlacement`.

const std = @import("std");
const assert = std.debug.assert;
const terminal = @import("../terminal/main.zig");
const unicode = terminal.kitty.graphics.unicode;

pub const Placement = unicode.Placement;

pub fn placementIterator(pin: terminal.Pin, limit: ?terminal.Pin) PlacementIterator {
    var row_it = pin.rowIterator(.right_down, limit);
    const row = row_it.next();
    return .{ .row_it = row_it, .row = row };
}

pub const PlacementIterator = struct {
    row_it: terminal.PageList.RowIterator,
    row: ?terminal.Pin,

    pub fn next(self: *PlacementIterator) ?Placement {
        while (self.row) |*row| {
            if (!row.rowAndCell().row.kitty_virtual_placeholder) {
                self.row = self.row_it.next();
                continue;
            }

            // A run is always on one row. `row.x` tracks the scan, so a run
            // that ends at a cell resumes from that cell on the next call.
            var run: ?unicode.IncompletePlacement = null;
            var run_pin: terminal.Pin = row.*;
            const cells = row.cells(.right);
            for (cells, row.x..) |*cell, x| {
                assert(@intFromPtr(row) == @intFromPtr(&self.row));
                row.x = @intCast(x);

                if (cell.codepoint() != unicode.placeholder) {
                    if (run) |prev| return complete(run_pin, prev);
                    continue;
                }

                const style = row.style(cell);
                const curr: unicode.IncompletePlacement = .init(&style, row.grapheme(cell) orelse &.{});
                if (run) |*prev| {
                    if (!prev.append(&curr)) return complete(run_pin, prev.*);
                } else {
                    run = curr.start();
                    run_pin = row.*;
                }
            }

            self.row = self.row_it.next();
            if (run) |prev| return complete(run_pin, prev);
        }
        return null;
    }

    fn complete(pin: terminal.Pin, run: unicode.IncompletePlacement) Placement {
        return .{
            .pin = pin,
            .image_id = run.imageId(),
            .placement_id = run.placement_id orelse 0,
            .col = run.col orelse 0,
            .row = run.row orelse 0,
            .width = run.width,
            .height = 1,
        };
    }
};
