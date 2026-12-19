const std = @import("std");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const types = @import("../../shared/types.zig");
const session_codec = @import("../../session/session_codec.zig");
const runtime_prompt_context = @import("prompt_context.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const text_utils = @import("../../shared/text_utils.zig");
const sent_rules = @import("../../rule_updates/sent_rules.zig");
const compactor = @import("../../compactor/compactor.zig");

const Allocator = std.mem.Allocator;

/// The compaction count of the newest summary in `history` that stands for
/// the turns before it, or 0 when there is none. Saved rules record it, so a
/// resume knows a later summary replaced them (ISSUE-68).
pub fn compactionCount(history: []const types.HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| switch (turn) {
        .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
            count = entry.compaction_count;
        },
        .assistant, .interrupted => {},
    };
    return count;
}

/// The provider-neutral state for one conversation. Product session metadata,
/// persistence, permissions, credentials, and host effects live outside it.
pub const Agent = struct {
    history: std.ArrayList(types.HistoryTurn) = .empty,
    turn_usage: types.Usage = .{},
    fresh: bool = true,
    /// Last exact provider input-token usage paired with the measured request
    /// it came from. Carried across turns so the first request of a new turn
    /// calibrates from real usage instead of the raw serialization estimate.
    /// Plain value state: no allocation, no deinit work.
    request_token_calibration: ?RequestTokenCalibrationState = null,
    /// Estimated tokens of the last request's instructions and tool
    /// definitions, which compaction cannot shrink. Manual compaction sizes
    /// its result with it.
    request_fixed_tokens: ?usize = null,
    /// A request size limit learned from a provider rejection, kept for later
    /// requests to the same model in this conversation. Plain value state.
    request_byte_limit: ?RequestByteLimitState = null,
    /// Whether the pre-compaction context nudge already fired this arm cycle.
    /// Set when the nudge is shown; reset after a successful compaction so the
    /// next climb toward the threshold nudges again. Plain value state.
    context_nudge_sent: bool = false,
    /// The project rules this conversation sent in this process, which later
    /// requests keep and each turn checks for changes (ISSUE-68). Owned by
    /// the agent and freed with its allocator in `clearHistory` and `deinit`.
    sent_rules: sent_rules.SentRules = .{},

    pub fn deinit(self: *Agent, alloc: Allocator) void {
        self.clearHistory(alloc);
        self.history.deinit(alloc);
        self.* = undefined;
    }

    pub fn startTurn(self: *Agent) void {
        self.fresh = false;
        self.turn_usage = .{};
    }

    pub fn observeUsage(self: *Agent, usage: types.Usage) void {
        self.turn_usage.add(usage);
    }

    pub fn appendHistoryEntry(
        self: *Agent,
        alloc: Allocator,
        turn: types.HistoryTurn,
    ) Allocator.Error!void {
        const copy = try types.dupeHistoryTurn(alloc, turn);
        errdefer types.freeHistoryTurn(alloc, copy);
        try self.history.append(alloc, copy);
        self.fresh = false;
    }

    pub fn clearHistory(self: *Agent, alloc: Allocator) void {
        for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
        self.history.clearRetainingCapacity();
        // Cleared history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        // The notes that carried rule changes may have gone with the turns,
        // so the next turn takes the rules as they are now, not as a kept
        // turn saved them (ISSUE-68).
        self.sent_rules.clear(alloc);
    }

    /// Restores the rules `history` saved when this conversation holds none,
    /// as after a resume: from the newest turn that saved them since the
    /// newest compaction, its instructions and copies, then each later saved
    /// note's files at the note's stamp, as the model holds them (ISSUE-68).
    /// Rules saved before that compaction, or for another workspace, are not
    /// restored, and the request gathers them again, as after a compaction in
    /// this process. `attempt` is this turn's own earlier attempt, when it is
    /// being recovered.
    pub fn restoreSentRules(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
        attempt: ?types.ExecutionMemory,
        workspace_root: []const u8,
    ) Allocator.Error!void {
        if (self.sent_rules.instructions != null) return;
        const compactions = compactionCount(history);
        var newest: ?types.SavedSentRules = null;
        var newest_at: usize = 0;
        for (history, 0..) |turn, at| {
            const execution = switch (turn) {
                .compacted_summary => continue,
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
            };
            const saved = execution.sent_rules orelse continue;
            if (saved.compaction_count != compactions) continue;
            newest = saved;
            newest_at = at;
        }
        if (attempt) |execution| if (execution.sent_rules) |saved| if (saved.compaction_count == compactions) {
            newest = saved;
            newest_at = history.len;
        };
        const saved = newest orelse return;
        if (!std.mem.eql(u8, saved.workspace_root, workspace_root)) {
            debug_trace.logf("context", "saved rules not restored: they were saved for another workspace", .{});
            return;
        }
        try self.sent_rules.restore(alloc, saved);
        for (history[newest_at..]) |turn| switch (turn) {
            .compacted_summary => {},
            .assistant => |entry| try self.sent_rules.notedAll(alloc, entry.execution.context_notes),
            .interrupted => |entry| try self.sent_rules.notedAll(alloc, entry.execution.context_notes),
        };
        if (attempt) |execution| try self.sent_rules.notedAll(alloc, execution.context_notes);
        debug_trace.logf("context", "saved rules restored bytes={d} files={d}", .{ saved.instructions.len, self.sent_rules.copies.items.len });
    }

    /// Returns the learned request size limit for `model`, if any.
    pub fn requestByteLimit(self: *const Agent, model: []const u8) ?usize {
        const state = self.request_byte_limit orelse return null;
        if (!std.mem.eql(u8, state.modelSlice(), model)) return null;
        return state.bytes;
    }

    /// Lowers the learned limit for `model` to `bytes`. A limit learned for
    /// another model is replaced, and an unmatchable model id is ignored.
    pub fn lowerRequestByteLimit(self: *Agent, model: []const u8, bytes: usize) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            debug_trace.logf("agent", "request size limit not learned: unmatchable model id len={d}", .{model.len});
            return;
        }
        const limit = if (self.requestByteLimit(model)) |current| @min(current, bytes) else bytes;
        var state = RequestByteLimitState{ .model_len = model.len, .bytes = limit };
        @memcpy(state.model[0..model.len], model);
        self.request_byte_limit = state;
    }

    /// Records the calibration for later turns. An empty or oversized model
    /// id clears instead of storing a value that could never be matched.
    pub fn storeRequestTokenCalibration(
        self: *Agent,
        model: []const u8,
        cost: runtime_prompt_context.RequestTokenCalibration,
    ) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            if (self.request_token_calibration != null)
                debug_trace.logf("agent", "dropping request token calibration: unmatchable model id len={d}", .{model.len});
            self.request_token_calibration = null;
            return;
        }
        var state = RequestTokenCalibrationState{ .model_len = model.len, .cost = cost };
        @memcpy(state.model[0..model.len], model);
        self.request_token_calibration = state;
    }

    pub fn snapshotHistory(
        self: *const Agent,
        alloc: Allocator,
    ) Allocator.Error![]types.HistoryTurn {
        const copy = try alloc.alloc(types.HistoryTurn, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |turn| types.freeHistoryTurn(alloc, turn);
            alloc.free(copy);
        }
        for (self.history.items, 0..) |turn, index| {
            copy[index] = try types.dupeHistoryTurn(alloc, turn);
            copied += 1;
        }
        return copy;
    }

    pub fn restoreHistory(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
    ) Allocator.Error!void {
        var replacement: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
            replacement.deinit(alloc);
        }
        try replacement.ensureTotalCapacity(alloc, history.len);
        for (history) |turn| {
            replacement.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
        }

        var previous = self.history;
        self.history = replacement;
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        // Replaced history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        self.fresh = false;
    }
};

pub const RequestByteLimitState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    bytes: usize = 0,

    pub fn modelSlice(self: *const RequestByteLimitState) []const u8 {
        return self.model[0..self.model_len];
    }
};

const max_request_calibration_model_bytes: usize = 128;

pub const RequestTokenCalibrationState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    cost: runtime_prompt_context.RequestTokenCalibration = .{
        .request = .{ .serialized_bytes = 0, .text_tokens = 0, .estimated_input_tokens = 0 },
        .exact_input_tokens = 0,
    },

    pub fn modelSlice(self: *const RequestTokenCalibrationState) []const u8 {
        return self.model[0..self.model_len];
    }
};

test "Agent request token calibration survives startTurn and dies with cleared history" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    const cost = runtime_prompt_context.RequestTokenCalibration{
        .request = .{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 },
        .exact_input_tokens = 90,
    };
    agent.storeRequestTokenCalibration("fixture/model", cost);
    try std.testing.expect(agent.request_token_calibration != null);
    try std.testing.expectEqualStrings("fixture/model", agent.request_token_calibration.?.modelSlice());
    try std.testing.expectEqual(@as(usize, 90), agent.request_token_calibration.?.cost.exact_input_tokens);

    // startTurn must not reset the calibration: the next turn's first request
    // is exactly what it exists for.
    agent.startTurn();
    try std.testing.expect(agent.request_token_calibration != null);

    // An unmatchable model id clears rather than stores.
    agent.storeRequestTokenCalibration(text_utils.repeat("x", max_request_calibration_model_bytes + 1), cost);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);

    agent.storeRequestTokenCalibration("fixture/model", cost);
    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);

    // A replaced history invalidates the calibration too.
    agent.storeRequestTokenCalibration("fixture/model", cost);
    try agent.restoreHistory(alloc, &.{});
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);
}

test "Agent request size limit only lowers, follows the model, and dies with cleared history" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("fixture/model"));
    agent.lowerRequestByteLimit("fixture/model", 4000);
    agent.lowerRequestByteLimit("fixture/model", 9000);
    try std.testing.expectEqual(@as(?usize, 4000), agent.requestByteLimit("fixture/model"));
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("other/model"));
    agent.startTurn();
    try std.testing.expectEqual(@as(?usize, 4000), agent.requestByteLimit("fixture/model"));

    agent.lowerRequestByteLimit("other/model", 7000);
    try std.testing.expectEqual(@as(?usize, 7000), agent.requestByteLimit("other/model"));
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("fixture/model"));

    agent.lowerRequestByteLimit(text_utils.repeat("x", max_request_calibration_model_bytes + 1), 10);
    try std.testing.expectEqual(@as(?usize, 7000), agent.requestByteLimit("other/model"));

    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("other/model"));
    agent.lowerRequestByteLimit("other/model", 7000);
    try agent.restoreHistory(alloc, &.{});
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("other/model"));
}

test "Agent startTurn consumes freshness and resets usage" {
    var agent: Agent = .{};
    agent.turn_usage = .{ .input_tokens = 4 };
    agent.startTurn();
    try std.testing.expect(!agent.fresh);
    try std.testing.expectEqual(@as(?u64, null), agent.turn_usage.input_tokens);
}

test "Agent accumulates per-turn usage with saturation" {
    var agent: Agent = .{};
    agent.startTurn();
    agent.observeUsage(.{ .input_tokens = 4, .output_tokens = 2 });
    agent.observeUsage(.{ .input_tokens = 3, .reasoning_tokens = 1 });
    try std.testing.expectEqual(@as(?u64, 7), agent.turn_usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), agent.turn_usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 1), agent.turn_usage.reasoning_tokens);

    agent.observeUsage(.{ .input_tokens = std.math.maxInt(u64) });
    try std.testing.expectEqual(
        @as(?u64, std.math.maxInt(u64)),
        agent.turn_usage.input_tokens,
    );
}

test "Agent history restore is transactional" {
    const alloc = testing_allocator.no_resize;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    try agent.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("old") },
        .assistant = @constCast("answer"),
    } });
    const replacement = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("new") },
        .assistant = @constCast("response"),
    } }};
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        agent.restoreHistory(failing.allocator(), &replacement),
    );
    try std.testing.expectEqual(@as(usize, 1), agent.history.items.len);
    try std.testing.expectEqualStrings("old", agent.history.items[0].assistant.user.text);

    try agent.restoreHistory(alloc, &replacement);
    try std.testing.expectEqualStrings("new", agent.history.items[0].assistant.user.text);
}

fn rulesTestTurn(execution: types.ExecutionMemory) types.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = execution,
    } };
}

fn rulesTestCheckpoint(compaction_count: usize) types.HistoryTurn {
    return .{ .compacted_summary = .{
        .summary = @constCast("<context_handoff>summary</context_handoff>"),
        .removed_turn_count = 1,
        .compaction_count = compaction_count,
    } };
}

test "a resumed Agent sends the rules its newest turn saved since the newest compaction, with later notes' files at their stamps" {
    const alloc = std.testing.allocator;
    var seed = [_]types.SavedRuleCopy{.{ .path = @constCast("/w/AGENTS.md"), .stamp = 7, .seeded = true }};
    const first: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules of turn 1"), .copies = &seed, .compaction_count = 0 };
    var sources = [_]types.ContextNoteSource{.{ .path = "/w/AGENTS.md", .stamp = 9 }};
    var notes = [_]types.PersistedContextNote{.{ .text = @constCast("edit"), .after_tool_step_count = 0, .sources = &sources }};
    const history = [_]types.HistoryTurn{ rulesTestTurn(.{ .sent_rules = first }), rulesTestTurn(.{ .context_notes = &notes }) };

    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreSentRules(alloc, &history, null, "/w");
    try std.testing.expectEqualStrings("rules of turn 1", agent.sent_rules.instructions.?);
    try std.testing.expect(!agent.sent_rules.unsaved);
    // The note's stamp stands for the file, and the seed is checked.
    try std.testing.expectEqual(@as(usize, 1), agent.sent_rules.copies.items.len);
    try std.testing.expectEqual(@as(u64, 9), agent.sent_rules.copies.items[0].stamp);
    try std.testing.expect(!agent.sent_rules.isSeed("/w/AGENTS.md"));

    // Rules the conversation already holds stay.
    const later: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules of the attempt"), .copies = &.{}, .compaction_count = 0 };
    try agent.restoreSentRules(alloc, &history, .{ .sent_rules = later }, "/w");
    try std.testing.expectEqualStrings("rules of turn 1", agent.sent_rules.instructions.?);

    // A recovered attempt's own rules are newer than its history's.
    agent.sent_rules.clear(alloc);
    try agent.restoreSentRules(alloc, &history, .{ .sent_rules = later }, "/w");
    try std.testing.expectEqualStrings("rules of the attempt", agent.sent_rules.instructions.?);
    try std.testing.expectEqual(@as(usize, 0), agent.sent_rules.copies.items.len);
}

test "a resumed Agent gathers the rules again after a compaction or in another workspace" {
    const alloc = std.testing.allocator;
    const saved: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules before"), .copies = &.{}, .compaction_count = 0 };
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    // A checkpoint after the saving turn replaced the prefix those rules began.
    const compacted = [_]types.HistoryTurn{ rulesTestTurn(.{ .sent_rules = saved }), rulesTestCheckpoint(1), rulesTestTurn(.{}) };
    try agent.restoreSentRules(alloc, &compacted, null, "/w");
    try std.testing.expectEqual(@as(?[]u8, null), agent.sent_rules.instructions);

    // A session opened in another folder takes that folder's rules.
    const moved = [_]types.HistoryTurn{rulesTestTurn(.{ .sent_rules = saved })};
    try agent.restoreSentRules(alloc, &moved, null, "/elsewhere");
    try std.testing.expectEqual(@as(?[]u8, null), agent.sent_rules.instructions);

    // Rules a turn saved after the checkpoint come back.
    var after = saved;
    after.instructions = @constCast("rules after");
    after.compaction_count = 1;
    const resumed = [_]types.HistoryTurn{ rulesTestTurn(.{ .sent_rules = saved }), rulesTestCheckpoint(1), rulesTestTurn(.{ .sent_rules = after }) };
    try agent.restoreSentRules(alloc, &resumed, null, "/w");
    try std.testing.expectEqualStrings("rules after", agent.sent_rules.instructions.?);
}
