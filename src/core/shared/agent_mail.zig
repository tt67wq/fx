//! Presentation of framed agent mail an earlier fx saved: a subagent's
//! report or message to its parent. fx no longer starts subagents, but a
//! resumed session still shows their saved turns as cards, and the trace
//! still records when a saved frame is taken into a turn. Nothing new
//! writes these frames.

const std = @import("std");
const agent_frame = @import("agent_frame.zig");
const debug_trace = @import("debug_trace.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

const header = agent_frame.report_header;
const message_header = agent_frame.message_header;

/// The one line a screen shows for a report or message it received, such
/// as "Report from reviewer: completed". Null when `text` is
/// neither. Caller owns the result.
pub fn cardTitle(alloc: Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
    const is_report = std.mem.startsWith(u8, text, header);
    if (!is_report and !std.mem.startsWith(u8, text, message_header)) return null;
    const header_len: usize = if (is_report) header.len else message_header.len;
    const json_line = std.mem.trimEnd(u8, text[header_len..], "\n");
    const Fields = struct { agent: []const u8 = "", outcome: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Fields, alloc, json_line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const agent = if (parsed.value.agent.len > 0) parsed.value.agent else "a subagent";
    if (is_report) return try alloc.print("Report from {s}: {s}", .{ agent, parsed.value.outcome });
    return try alloc.print("Message from {s}", .{agent});
}

/// Traces a report when the agent it was sent to takes it into its history:
/// a turn starts with it, or a step boundary takes it. That is when it is
/// delivered; reaching the agent's queue is not.
pub fn traceTaken(alloc: Allocator, ctx: debug_trace.TraceContext, text: []const u8) void {
    if (!debug_trace.isEnabled()) return;
    const parsed = (agent_frame.reportSender(alloc, text) catch return) orelse return;
    defer parsed.deinit();
    debug_trace.eventf("mailbox", "deliver", ctx, "from={s} kind=report work={s}", .{ parsed.value.child_id, parsed.value.work_id });
}

/// What a screen shows for a turn a report or message started, live or
/// resumed: one short line, and the whole text in the full
/// transcript. Free with `deinit`.
pub const Card = struct {
    line: []u8,
    text: []const u8,

    pub fn notices(self: Card) [2]types.SemanticNotice {
        return .{
            .{ .topic = "subagent", .tone = .information, .body = self.line },
            .{ .topic = "subagent", .tone = .neutral, .body = self.text, .visibility = .full_only },
        };
    }

    pub fn deinit(self: Card, alloc: Allocator) void {
        alloc.free(self.line);
    }
};

/// The card for a turn whose prompt is `user`, or null when the user wrote
/// it or it is not a report or message. `user.text` is borrowed.
pub fn card(alloc: Allocator, user: types.UserTurn) error{OutOfMemory}!?Card {
    if (user.author != .child) return null;
    const title = (try cardTitle(alloc, user.text)) orelse return null;
    defer alloc.free(title);
    return .{ .line = try alloc.print("{s} (ctrl+o to view)", .{title}), .text = user.text };
}

test "a saved report or message turn shows as its card, and typed text does not" {
    const alloc = std.testing.allocator;
    const report = try alloc.dupe(u8, header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w1\",\"outcome\":\"completed\"}\n");
    defer alloc.free(report);
    const shown = (try card(alloc, .{ .text = report, .author = .child })).?;
    defer shown.deinit(alloc);
    try std.testing.expectEqualStrings("Report from reviewer: completed (ctrl+o to view)", shown.line);
    try std.testing.expectEqualStrings(report, shown.text);
    const notices = shown.notices();
    try std.testing.expectEqualStrings("subagent", notices[0].topic);

    const message = try alloc.dupe(u8, message_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\"}\n");
    defer alloc.free(message);
    const note = (try card(alloc, .{ .text = message, .author = .child })).?;
    defer note.deinit(alloc);
    try std.testing.expectEqualStrings("Message from reviewer (ctrl+o to view)", note.line);

    // The user's own words never draw as a card, a frame header included.
    try std.testing.expect((try card(alloc, .{ .text = report, .author = .user })) == null);
    const typed = try alloc.dupe(u8, "typed by the user");
    defer alloc.free(typed);
    try std.testing.expect((try card(alloc, .{ .text = typed, .author = .child })) == null);
}
