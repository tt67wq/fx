//! ISSUE-71 watch event packer: what one watched-session event says and when
//! it may go. Pure: the caller reads the clock and owns every effect.

const std = @import("std");
const agent_frame = @import("../shared/agent_frame.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// The least time between two output events of one watch. Output that
/// arrives sooner waits and goes in the next event.
pub const min_gap_ms: i64 = 10_000;

/// The most events one watch emits before ending itself.
pub const max_events: u32 = 100;

/// How often the main loop looks at its watched sessions.
pub const poll_gap_ms: i64 = 1_000;

/// Most lines one event shows. The rest are counted.
pub const max_lines: usize = 20;

/// Most bytes of output one event shows.
pub const max_bytes: usize = 2048;

/// Whether a watch with output waiting may send an event now. A watch whose
/// command ended always may, so the end is never held back. A clock that
/// moved back counts as due, so a jump never silences a watch.
pub fn due(now_ms: i64, last_event_ms: ?i64, ended: bool, gap_ms: i64) bool {
    if (ended) return true;
    const last = last_event_ms orelse return true;
    if (now_ms < last) return true;
    return now_ms - last >= gap_ms;
}

/// Whether the main loop looks at its watched sessions now.
pub fn pollDue(now_ms: i64, last_poll_ms: i64, gap_ms: i64) bool {
    return now_ms < last_poll_ms or now_ms - last_poll_ms >= gap_ms;
}

pub const Composed = struct {
    /// The shown lines, terminal-safe, then `+k more lines` when some were
    /// left out. Owned.
    text: []u8,
    /// Lines of `output` that are not in `text`.
    more_lines: usize,

    pub fn deinit(self: Composed, alloc: Allocator) void {
        alloc.free(self.text);
    }
};

/// The event text for `output`: at most `max_lines` lines and `max_bytes`
/// bytes, cut at a line end, with the count of what was left out. A single
/// line longer than the byte cap is cut on a character boundary. Caller owns
/// the result.
pub fn compose(alloc: Allocator, output: []const u8) Allocator.Error!Composed {
    const trimmed = std.mem.trimEnd(u8, output, "\r\n");
    var shown_end: usize = 0;
    var shown: usize = 0;
    var total: usize = 0;
    var full = false;
    var start: usize = 0;
    while (true) {
        const newline = std.mem.findScalarPos(u8, trimmed, start, '\n');
        const line_end = newline orelse trimmed.len;
        total += 1;
        if (!full) {
            if (shown < max_lines and line_end <= max_bytes) {
                shown += 1;
                shown_end = line_end;
            } else {
                full = true;
                if (shown == 0) {
                    // The first line alone is over the cap.
                    shown = 1;
                    shown_end = characterBoundary(trimmed[0..line_end], max_bytes);
                }
            }
        }
        start = (newline orelse break) + 1;
    }
    const kept = std.mem.trimEnd(u8, trimmed[0..shown_end], "\r\n");
    var shown_text: std.ArrayList(u8) = .empty;
    defer shown_text.deinit(alloc);
    // Each line is encoded alone: the encoder shows a line break as an
    // escape, and the event keeps its lines.
    // An escape is longer than the byte it shows, so the cap counts the
    // encoded text, and a line that no longer fits is counted as left out.
    var kept_lines = std.mem.splitScalar(u8, kept, '\n');
    var emitted: usize = 0;
    while (kept_lines.next()) |line| {
        const separator: usize = if (emitted > 0) 1 else 0;
        if (shown_text.items.len + separator >= max_bytes) break;
        var encoded = try text_utils.encodeTerminalSafe(alloc, std.mem.trimEnd(u8, line, "\r"), max_bytes - shown_text.items.len - separator);
        defer encoded.deinit(alloc);
        if (separator == 1) try shown_text.append(alloc, '\n');
        try shown_text.appendSlice(alloc, encoded.bytes);
        emitted += 1;
        if (encoded.truncated) break;
    }
    const more = total - emitted;
    const text = if (more == 0)
        try alloc.dupe(u8, shown_text.items)
    else if (shown_text.items.len == 0)
        try alloc.print("+{d} more {s}", .{ more, if (more == 1) "line" else "lines" })
    else
        try alloc.print("{s}\n+{d} more {s}", .{ shown_text.items, more, if (more == 1) "line" else "lines" });
    return .{ .text = text, .more_lines = more };
}

fn characterBoundary(line: []const u8, limit: usize) usize {
    var end = @min(line.len, limit);
    while (end > 0 and end < line.len and (line[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// How a watch ended. The command's own end carries its status; the event
/// limit ends the watch while the command may still run.
pub const Ended = union(enum) {
    event_limit,
    exit_code: i64,
    signal: u32,
    unknown,
};

/// The text of the last event: how the watch ended. Caller owns the result.
pub fn endedText(alloc: Allocator, how: Ended) Allocator.Error![]u8 {
    return switch (how) {
        .event_limit => alloc.print("watch ended: reached {d} events; the session may still run, use shell interact or stop", .{max_events}),
        .exit_code => |code| alloc.print("watch ended: the command exited with code {d}", .{code}),
        .signal => |number| alloc.print("watch ended: the command was killed by signal {d}", .{number}),
        .unknown => alloc.dupe(u8, "watch ended: the command is no longer running"),
    };
}

/// The message the agent receives: a frame of its own (`agent_frame`), with
/// `"source":"watch"` naming what it is and `output_file` naming the replay
/// handle that holds everything the command printed. The command's output
/// sits in one JSON string, so it can never pass as the frame or as the
/// user's words. Caller owns the result.
pub fn frame(alloc: Allocator, session_id: []const u8, body: []const u8, output_file: ?[]const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll(agent_frame.watch_header) catch return error.OutOfMemory;
    std.json.Stringify.value(.{
        .session_id = session_id,
        .source = "watch",
        .output_file = output_file,
        .message = body,
    }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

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

test "the loop polls once a second and a clock that moved back polls at once" {
    try std.testing.expect(!pollDue(1_999, 1_000, poll_gap_ms));
    try std.testing.expect(pollDue(2_000, 1_000, poll_gap_ms));
    try std.testing.expect(pollDue(10, 1_000, poll_gap_ms));
    try std.testing.expect(pollDue(1_150, 1_000, 100));
}

test "a short output goes whole" {
    const composed = try compose(std.testing.allocator, "build ok\nlint ok\n");
    defer composed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("build ok\nlint ok", composed.text);
    try std.testing.expectEqual(@as(usize, 0), composed.more_lines);
}

test "output over the line cap shows the first lines and counts the rest" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    for (0..25) |index| try big.print(std.testing.allocator, "line {d}\n", .{index});
    const composed = try compose(std.testing.allocator, big.items);
    defer composed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 5), composed.more_lines);
    try std.testing.expect(std.mem.startsWith(u8, composed.text, "line 0\nline 1\n"));
    try std.testing.expect(std.mem.endsWith(u8, composed.text, "line 19\n+5 more lines"));
}

test "output over the byte cap stops at a line end" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    for (0..15) |_| {
        try big.appendNTimes(std.testing.allocator, 'x', 199);
        try big.append(std.testing.allocator, '\n');
    }
    const composed = try compose(std.testing.allocator, big.items);
    defer composed.deinit(std.testing.allocator);
    // 10 lines of 200 bytes fit in 2048.
    try std.testing.expectEqual(@as(usize, 5), composed.more_lines);
    try std.testing.expect(composed.text.len <= max_bytes + "\n+5 more lines".len);
}

test "one long line is cut on a character boundary" {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(std.testing.allocator);
    for (0..2000) |_| try line.appendSlice(std.testing.allocator, "é");
    const composed = try compose(std.testing.allocator, line.items);
    defer composed.deinit(std.testing.allocator);
    try std.testing.expect(composed.text.len <= max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(composed.text));
    try std.testing.expectEqual(@as(usize, 0), composed.more_lines);
}

test "a single extra line says line, not lines" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    for (0..21) |index| try big.print(std.testing.allocator, "{d}\n", .{index});
    const composed = try compose(std.testing.allocator, big.items);
    defer composed.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.endsWith(u8, composed.text, "+1 more line"));
}

test "escapes count toward the byte cap" {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(std.testing.allocator);
    for (0..10) |_| {
        for (0..100) |_| try raw.append(std.testing.allocator, 0x01);
        try raw.append(std.testing.allocator, '\n');
    }
    const composed = try compose(std.testing.allocator, raw.items);
    defer composed.deinit(std.testing.allocator);
    // Each byte shows as four, so the event stops well before ten lines.
    try std.testing.expect(composed.text.len <= max_bytes + "\n+10 more lines".len);
    try std.testing.expect(composed.more_lines > 0);
}

test "escape bytes in output never reach the event" {
    const composed = try compose(std.testing.allocator, "ok \x1b[31mred\x1b[0m\n");
    defer composed.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.findScalar(u8, composed.text, 0x1b) == null);
}

test "endedText names the event limit and the command end reasons" {
    const alloc = std.testing.allocator;
    const lim = try endedText(alloc, .event_limit);
    defer alloc.free(lim);
    try std.testing.expect(std.mem.startsWith(u8, lim, "watch ended: reached 100 events"));

    const code = try endedText(alloc, .{ .exit_code = 2 });
    defer alloc.free(code);
    try std.testing.expectEqualStrings("watch ended: the command exited with code 2", code);

    const sig = try endedText(alloc, .{ .signal = 9 });
    defer alloc.free(sig);
    try std.testing.expectEqualStrings("watch ended: the command was killed by signal 9", sig);

    const unknown = try endedText(alloc, .unknown);
    defer alloc.free(unknown);
    try std.testing.expectEqualStrings("watch ended: the command is no longer running", unknown);
}

/// What the first turn after a resume says when the resumed conversation had
/// watches: they lived only in the earlier process, deliberately, so no
/// command restarts without a fresh approval (ISSUE-71).
pub const watch_loss_note =
    "Runtime context: watches from the earlier fx process were not restored. A watch lives only in the process that started it. If you still need one, start the command again with shell watch=true and yield_time_ms=0; the command goes through permission approval again.";

/// Whether a tool result or replay text carries the marker a watched run's
/// result carries (`"watch":true`), raw or JSON-escaped.
pub fn textHasWatchMarker(text: []const u8) bool {
    return std.mem.find(u8, text, "\"watch\":true") != null or
        std.mem.find(u8, text, "\\\"watch\\\":true") != null;
}

test "the watch marker is found raw and JSON-escaped, and nowhere else" {
    try std.testing.expect(textHasWatchMarker("{\"state\":\"running\",\"watch\":true}"));
    try std.testing.expect(textHasWatchMarker("{\\\"watch\\\":true}"));
    try std.testing.expect(!textHasWatchMarker("{\"state\":\"running\"}"));
    try std.testing.expect(!textHasWatchMarker("watch=true"));
}

test "the frame is a watch event that names its source and its output file" {
    const text = try frame(std.testing.allocator, "shell-3", "check failed\nline \"two\"", "/Users/example/.fx/replay/shell-3");
    defer std.testing.allocator.free(text);
    try std.testing.expect(agent_frame.isFrame(text));
    try std.testing.expect(std.mem.startsWith(u8, text, agent_frame.watch_header));
    try std.testing.expect(std.mem.find(u8, text, "\"session_id\":\"shell-3\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"source\":\"watch\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"output_file\":\"/Users/example/.fx/replay/shell-3\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\"}\n"));
    // The output stays inside one JSON line.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
}

test "a frame with no output file leaves the field out" {
    const text = try frame(std.testing.allocator, "shell-3", "ok", null);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "output_file") == null);
}
