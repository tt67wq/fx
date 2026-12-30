const std = @import("std");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_result_display = @import("../../core/tooling/tool_result_display.zig");

const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const NestedCallSnapshot = @import("../../core/shared/types.zig").NestedCallSnapshot;

/// The inline codemode card: a bordered block with the script preview, the
/// nested calls, the output preview and a wall-clock footer. The layout
/// follows the reference card: an 80-column cap, four script preview lines,
/// four output preview lines, and `... (N more lines)` markers.
pub const max_width: usize = 80;
pub const min_width: usize = 24;
pub const script_preview_lines: usize = 4;
pub const output_preview_lines: usize = 4;

pub const Options = struct {
    cols: u16,
    title_style: []const u8 = "",
    text_style: []const u8 = "",
    reset_style: []const u8 = "",
    dim_style: []const u8 = "",
    success_style: []const u8 = "",
    error_style: []const u8 = "",
};

/// Renders the inline codemode card, or null when the detail carries no
/// script (the caller keeps its legacy rendering) or the columns are too
/// narrow for a legible card. The caller owns the returned bytes, which
/// carry no trailing newline.
pub fn render(
    alloc: std.mem.Allocator,
    detail: *const ToolDetailRecord,
    options: Options,
) !?[]u8 {
    const width: usize = @min(@as(usize, options.cols), max_width);
    if (width < min_width) return null;
    const arguments_json = detail.arguments_json orelse return null;
    const script = scriptFromArguments(alloc, arguments_json) orelse return null;
    defer alloc.free(script);

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;

    try writeTopRule(writer, width, options);
    try writer.writeByte('\n');
    try appendPreviewLines(writer, scratch, script, width, script_preview_lines, options);
    try appendNestedCalls(writer, scratch, detail, width, options);
    if (detail.result) |result| {
        const body = displayBody(tool_result_display.contentForDisplay(result));
        try appendPreviewLines(writer, scratch, body, width, output_preview_lines, options);
    }
    try writeBottomRule(writer, width, detail, options);
    return try out.toOwnedSlice();
}

/// Extracts the script string from a codemode arguments JSON. Malformed
/// arguments or a missing script return null.
pub fn scriptFromArguments(alloc: std.mem.Allocator, arguments_json: []const u8) ?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch return null;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const script = switch (object.get("script") orelse return null) {
        .string => |text| text,
        else => return null,
    };
    return alloc.dupe(u8, script) catch null;
}

/// The model-visible nested summary titles the codemode result leads with.
const nested_summary_titles = [_][]const u8{
    "Nested tool calls (not undone):",
    "Nested tool calls before failure (not undone):",
};

/// Drops the leading model-visible nested summary block from a codemode
/// result body; the card renders its own per-call lines from the snapshot.
pub fn displayBody(result: []const u8) []const u8 {
    var matched = false;
    for (nested_summary_titles) |title| {
        if (std.mem.startsWith(u8, result, title)) {
            matched = true;
            break;
        }
    }
    if (!matched) return result;
    var rest = result;
    while (rest.len > 0) {
        const line_end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..line_end];
        const consumes = std.mem.startsWith(u8, line, "- ") or
            for (nested_summary_titles) |title| {
                if (std.mem.eql(u8, line, title)) break true;
            } else false;
        if (!consumes) break;
        rest = if (line_end < rest.len) rest[line_end + 1 ..] else rest[line_end..];
    }
    return std.mem.trimStart(u8, rest, "\r\n");
}

fn writeTopRule(writer: *std.Io.Writer, width: usize, options: Options) !void {
    // "╭─ codemode " is twelve columns wide.
    try writer.writeAll(options.dim_style);
    try writer.writeAll("\u{256d}\u{2500} ");
    try writer.writeAll(options.reset_style);
    try writer.writeAll(options.title_style);
    try writer.writeAll("codemode");
    try writer.writeAll(options.reset_style);
    try writer.writeAll(options.dim_style);
    try writer.writeByte(' ');
    try writeDashes(writer, width - 12);
    try writer.writeAll(options.reset_style);
}

fn writeBottomRule(
    writer: *std.Io.Writer,
    width: usize,
    detail: *const ToolDetailRecord,
    options: Options,
) !void {
    var label_buf: [64]u8 = undefined;
    const label = bottomLabel(detail, &label_buf);
    try writer.writeAll(options.dim_style);
    try writer.writeAll("\u{2570}");
    if (label) |text| {
        const label_width = display_width.visibleWidthIgnoringAnsi(text);
        const dashes = width -| (label_width + 4);
        try writeDashes(writer, dashes);
        try writer.writeByte(' ');
        try writer.writeAll(text);
        try writer.writeByte(' ');
        try writer.writeAll("\u{2500}");
    } else {
        try writeDashes(writer, width - 1);
    }
    try writer.writeAll(options.reset_style);
}

fn bottomLabel(detail: *const ToolDetailRecord, buf: *[64]u8) ?[]const u8 {
    var stream: std.Io.Writer = .fixed(buf);
    const writer = &stream;
    var has_label = false;
    if (detail.origin == .live and detail.created_at_ms > 0 and
        detail.ended_at_ms >= detail.created_at_ms)
    {
        const elapsed: u64 = @intCast(detail.ended_at_ms - detail.created_at_ms);
        writer.print("Took {d}ms", .{elapsed}) catch return null;
        has_label = true;
    } else if (detail.outcome == null and detail.fallback_disposition == null) {
        writer.writeAll("Running\u{2026}") catch return null;
        has_label = true;
    }
    if (detail.outcome) |outcome| {
        const suffix: ?[]const u8 = switch (outcome) {
            .completed => null,
            .failed => "failed",
            .cancelled => "cancelled",
            .denied => "denied",
            .deferred => "deferred",
        };
        if (suffix) |word| {
            if (has_label) writer.writeAll(" \u{00b7} ") catch return null;
            writer.writeAll(word) catch return null;
            has_label = true;
        }
    }
    if (!has_label) return null;
    return writer.buffered();
}

fn writeDashes(writer: *std.Io.Writer, count: usize) !void {
    var remaining = count;
    while (remaining > 0) : (remaining -= 1) {
        try writer.writeAll("\u{2500}");
    }
}

fn writeRow(
    writer: *std.Io.Writer,
    options: Options,
    content: []const u8,
    content_style: []const u8,
) !void {
    try writer.writeAll(options.dim_style);
    try writer.writeAll("\u{2502}");
    try writer.writeAll(options.reset_style);
    try writer.writeByte(' ');
    if (content.len > 0) {
        try writer.writeAll(content_style);
        try writer.writeAll(content);
        try writer.writeAll(options.reset_style);
    }
    try writer.writeByte('\n');
}

fn appendPreviewLines(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    body: []const u8,
    width: usize,
    line_limit: usize,
    options: Options,
) !void {
    const trimmed = std.mem.trimEnd(u8, body, "\r\n");
    if (trimmed.len == 0) return;
    const total = std.mem.count(u8, trimmed, "\n") + 1;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    var shown: usize = 0;
    while (shown < line_limit) : (shown += 1) {
        const raw = lines.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const encoded = try encodeLine(alloc, line);
        const clipped = try clipWidth(alloc, encoded, width - 2);
        try writeRow(writer, options, clipped, options.text_style);
    }
    if (total > shown) {
        const more = try alloc.print("... ({d} more lines)", .{total - shown});
        try writeRow(writer, options, more, options.dim_style);
    }
}

fn appendNestedCalls(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    detail: *const ToolDetailRecord,
    width: usize,
    options: Options,
) !void {
    for (detail.nested_calls) |call| {
        try appendNestedCallLine(writer, alloc, call, width, options);
    }
    if (detail.nested_call_overflow) {
        const more = try clipWidth(alloc, "... additional calls not recorded", width - 2);
        try writeRow(writer, options, more, options.dim_style);
    }
}

fn appendNestedCallLine(
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    call: NestedCallSnapshot,
    width: usize,
    options: Options,
) !void {
    const ok = call.outcome == .ok;
    const symbol = if (ok) "\u{2713}" else "\u{2717}";
    const symbol_style = if (ok) options.success_style else options.error_style;
    const name = try encodeLine(alloc, call.name);
    const preview = try encodeLine(alloc, call.arguments_preview);
    var duration_buf: [32]u8 = undefined;
    const duration = std.fmt.bufPrint(&duration_buf, "{d}ms", .{call.duration_ms}) catch "0ms";

    const content_width = width - 2;
    const head_width = 1 + 1 + display_width.visibleWidthIgnoringAnsi(name);
    const tail_width = 1 + display_width.visibleWidthIgnoringAnsi(duration);

    // The symbol, name and duration always survive; the arguments preview
    // is clipped to whatever the row has left.
    const preview_budget: usize = if (head_width + tail_width + 1 < content_width)
        content_width - head_width - tail_width - 1
    else
        0;
    const preview_clipped: ?[]u8 = if (preview.len > 0 and preview_budget >= 4)
        try clipWidth(alloc, preview, preview_budget)
    else
        null;
    if (preview.len == 0 and head_width + tail_width > content_width) {
        const plain = try alloc.print("{s} {s} {s}", .{ symbol, name, duration });
        defer alloc.free(plain);
        const clipped = try clipWidth(alloc, plain, content_width);
        try writeRow(writer, options, clipped, options.text_style);
        return;
    }

    try writer.writeAll(options.dim_style);
    try writer.writeAll("\u{2502}");
    try writer.writeAll(options.reset_style);
    try writer.writeByte(' ');
    try writer.writeAll(symbol_style);
    try writer.writeAll(symbol);
    try writer.writeAll(options.reset_style);
    try writer.writeByte(' ');
    try writer.writeAll(options.text_style);
    try writer.writeAll(name);
    try writer.writeAll(options.reset_style);
    if (preview_clipped) |clipped| {
        try writer.writeByte(' ');
        try writer.writeAll(options.text_style);
        try writer.writeAll(clipped);
        try writer.writeAll(options.reset_style);
    }
    try writer.writeByte(' ');
    try writer.writeAll(options.dim_style);
    try writer.writeAll(duration);
    try writer.writeAll(options.reset_style);
    try writer.writeByte('\n');
}

/// Folds tabs to four spaces and escapes control bytes so a script or an
/// output row can never move the cursor or repaint the terminal.
fn encodeLine(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var encoder = text_utils.IncrementalTerminalSafeEncoder{};
    var start: usize = 0;
    while (start < raw.len) {
        const stop = std.mem.indexOfScalarPos(u8, raw, start, '\t') orelse raw.len;
        try encoder.append(&out.writer, raw[start..stop]);
        if (stop == raw.len) break;
        try out.writer.writeAll("    ");
        start = stop + 1;
    }
    try encoder.finish(&out.writer);
    return out.toOwnedSlice();
}

/// Clips to `width` display columns, appending `...` when anything is cut.
fn clipWidth(alloc: std.mem.Allocator, text: []const u8, width: usize) ![]u8 {
    if (display_width.visibleWidthIgnoringAnsi(text) <= width) return alloc.dupe(u8, text);
    if (width <= 3) return alloc.dupe(u8, "");
    const prefix = display_width.prefixByWidthIgnoringAnsi(text, width - 3);
    return alloc.print("{s}...", .{prefix});
}

const testing = std.testing;

fn testOptions(cols: u16) Options {
    return .{
        .cols = cols,
        .title_style = "<title>",
        .text_style = "<text>",
        .reset_style = "<r>",
        .dim_style = "<dim>",
        .success_style = "<ok>",
        .error_style = "<err>",
    };
}

fn argumentsFor(alloc: std.mem.Allocator, script: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"script\":");
    try std.json.Stringify.value(script, .{}, &out.writer);
    try out.writer.writeAll("}");
    return out.toOwnedSlice();
}

fn appendDashes(writer: *std.Io.Writer, count: usize) !void {
    for (0..count) |_| try writer.writeAll("\u{2500}");
}

test "codemode card renders script preview, nested calls, output and footer" {
    const alloc = testing.allocator;
    const arguments = try argumentsFor(alloc, "local a = tools.call(\"read_file\", {path = \"probe.txt\"})\ntext(\"BODY\")\nreturn 1");
    defer alloc.free(arguments);
    const nested = [_]NestedCallSnapshot{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 9, .arguments_preview = "{\"path\":\"probe.txt\"}" },
        .{ .name = "run_command", .outcome = .failure, .duration_ms = 31, .arguments_preview = "{\"command\":\"exit 3\"}" },
    };
    const detail: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .result = @constCast("Nested tool calls (not undone):\n- read_file: ok (9ms)\n- run_command: failure (31ms)\n\nBODY\n"),
        .outcome = .completed,
        .created_at_ms = 1_000,
        .ended_at_ms = 1_041,
        .nested_calls = &nested,
    };

    const rendered = (try render(alloc, &detail, testOptions(100))).?;
    defer alloc.free(rendered);

    var expected_buf: [4096]u8 = undefined;
    var expected_stream: std.Io.Writer = .fixed(&expected_buf);
    const e = &expected_stream;
    try e.writeAll("<dim>\u{256d}\u{2500} <r><title>codemode<r><dim> ");
    try appendDashes(e, 68);
    try e.writeAll("<r>\n");
    try e.writeAll("<dim>\u{2502}<r> <text>local a = tools.call(\"read_file\", {path = \"probe.txt\"})<r>\n");
    try e.writeAll("<dim>\u{2502}<r> <text>text(\"BODY\")<r>\n");
    try e.writeAll("<dim>\u{2502}<r> <text>return 1<r>\n");
    try e.writeAll("<dim>\u{2502}<r> <ok>\u{2713}<r> <text>read_file<r> <text>{\"path\":\"probe.txt\"}<r> <dim>9ms<r>\n");
    try e.writeAll("<dim>\u{2502}<r> <err>\u{2717}<r> <text>run_command<r> <text>{\"command\":\"exit 3\"}<r> <dim>31ms<r>\n");
    try e.writeAll("<dim>\u{2502}<r> <text>BODY<r>\n");
    try e.writeAll("<dim>\u{2570}");
    try appendDashes(e, 67);
    try e.writeAll(" Took 41ms \u{2500}<r>");
    try testing.expectEqualStrings(e.buffered(), rendered);
}

test "codemode card caps the width at eighty columns and clips long lines" {
    const alloc = testing.allocator;
    const long_tail: [80]u8 = @splat('a');
    const script = try alloc.print("local a = tools.call(\"run_command\", {{command = \"echo {s}\"}})", .{long_tail});
    defer alloc.free(script);
    const arguments = try argumentsFor(alloc, script);
    defer alloc.free(arguments);
    const detail: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .outcome = .completed,
    };
    const rendered = (try render(alloc, &detail, .{ .cols = 200 })).?;
    defer alloc.free(rendered);
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    const first = rows.next().?;
    try testing.expectEqual(@as(usize, 80), display_width.visibleWidthIgnoringAnsi(first));
    const second = rows.next().?;
    try testing.expectEqual(@as(usize, 80), display_width.visibleWidthIgnoringAnsi(second));
    try testing.expect(std.mem.endsWith(u8, second, "..."));
    try testing.expect(!std.mem.endsWith(u8, rendered, "\n"));
}

test "codemode card marks the remaining script and output lines" {
    const alloc = testing.allocator;
    const arguments = try argumentsFor(alloc, "a()\nb()\nc()\nd()\ne()\nf()");
    defer alloc.free(arguments);
    const detail: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .result = @constCast("out1\nout2\nout3\nout4\nout5\nout6\n"),
        .outcome = .completed,
    };
    const rendered = (try render(alloc, &detail, .{ .cols = 80 })).?;
    defer alloc.free(rendered);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, "... (2 more lines)"));
    try testing.expect(std.mem.find(u8, rendered, "f()") == null);
    try testing.expect(std.mem.find(u8, rendered, "out5") == null);
}

test "codemode card reports the wall clock and the outcome" {
    const alloc = testing.allocator;
    const arguments = try argumentsFor(alloc, "return 1");
    defer alloc.free(arguments);
    const failed: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .outcome = .failed,
        .created_at_ms = 5,
        .ended_at_ms = 12,
    };
    const failed_card = (try render(alloc, &failed, .{ .cols = 80 })).?;
    defer alloc.free(failed_card);
    try testing.expect(std.mem.find(u8, failed_card, "Took 7ms \u{00b7} failed") != null);

    const running: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
    };
    const running_card = (try render(alloc, &running, .{ .cols = 80 })).?;
    defer alloc.free(running_card);
    try testing.expect(std.mem.find(u8, running_card, "Running\u{2026}") != null);

    // A recorded session has no wall clock, so the footer carries no label.
    const recorded: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .outcome = .completed,
        .origin = .recorded,
    };
    const recorded_card = (try render(alloc, &recorded, .{ .cols = 80 })).?;
    defer alloc.free(recorded_card);
    try testing.expect(std.mem.find(u8, recorded_card, "Took") == null);
    try testing.expect(std.mem.find(u8, recorded_card, "Running") == null);
}

test "codemode card escapes control bytes and folds tabs" {
    const alloc = testing.allocator;
    const arguments = try argumentsFor(alloc, "print(\"\x1b[31mred\tindented\")\nprint(\"second\")");
    defer alloc.free(arguments);
    const detail: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .outcome = .completed,
    };
    const rendered = (try render(alloc, &detail, .{ .cols = 80 })).?;
    defer alloc.free(rendered);
    try testing.expect(std.mem.find(u8, rendered, "\\x1b[31m") != null);
    try testing.expect(std.mem.find(u8, rendered, "\t") == null);
    try testing.expect(std.mem.find(u8, rendered, "    indented") != null);
}

test "codemode card falls back when the columns are too narrow or the script is missing" {
    const alloc = testing.allocator;
    const arguments = try argumentsFor(alloc, "return 1");
    defer alloc.free(arguments);
    const detail: ToolDetailRecord = .{
        .entry_id = 1,
        .tool_name = @constCast("codemode"),
        .arguments_json = arguments,
        .outcome = .completed,
    };
    try testing.expect((try render(alloc, &detail, .{ .cols = 10 })) == null);
    const wide = (try render(alloc, &detail, .{ .cols = 80 })).?;
    alloc.free(wide);

    const no_script: ToolDetailRecord = .{ .entry_id = 1, .tool_name = @constCast("codemode"), .arguments_json = @constCast("{}") };
    try testing.expect((try render(alloc, &no_script, .{ .cols = 80 })) == null);
    const no_arguments: ToolDetailRecord = .{ .entry_id = 1, .tool_name = @constCast("codemode") };
    try testing.expect((try render(alloc, &no_arguments, .{ .cols = 80 })) == null);
}
