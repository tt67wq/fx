//! ISSUE-71 watch event packer: what one watched-session event says and when
//! it may go. Pure: the caller reads the clock and owns every effect.
//! Red test first (T-71): due/compose bodies absent until impl lands.

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const min_gap_ms: i64 = 10_000;
pub const max_events: u32 = 100;
pub const poll_gap_ms: i64 = 1_000;
pub const max_lines: usize = 20;
pub const max_bytes: usize = 2048;

test "a watched session throttles output events but an exit always goes" {
    const alloc = std.testing.allocator;
    // First event with no prior is due.
    try std.testing.expect(due(1_000, null, false, min_gap_ms));
    // Output sooner than the gap waits.
    try std.testing.expect(!due(5_000, 1_000, false, min_gap_ms));
    // Output at or past the gap goes.
    try std.testing.expect(due(11_000, 1_000, false, min_gap_ms));
    // An ended command goes even inside the gap.
    try std.testing.expect(due(2_000, 1_000, true, min_gap_ms));
    // A clock that moved back is due, never silencing the watch.
    try std.testing.expect(due(500, 1_000, false, min_gap_ms));
    _ = alloc;
}

test "compose caps lines and bytes and counts what it leaves out" {
    const alloc = std.testing.allocator;
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(alloc);
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        try many.appendSlice(alloc, "line\n");
    }
    const composed = try compose(alloc, many.items);
    defer composed.deinit(alloc);
    try std.testing.expect(composed.more_lines == 30 - max_lines);
    try std.testing.expect(std.mem.find(u8, composed.text, "+10 more lines") != null);
}
