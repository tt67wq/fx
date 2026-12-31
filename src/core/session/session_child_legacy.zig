//! Legacy subagent child records: parsing tolerance for sessions an earlier
//! fx saved with subagents. fx no longer starts subagents, but an old v1
//! `subagent/children.json` still converts (D61), a managed child session is
//! still recognized so it stays out of discovery, and the v2 child lines a
//! converted root carries are still written here. Nothing new writes these
//! records; only reads and the v1-to-v2 conversion use this file.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const session_adapter = @import("session_adapter.zig");
const session_child_store = @import("session_child_store.zig");
const session_layout = @import("session_layout.zig");
const session_store = @import("session_store.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const schema_version: u64 = 2;
const owner_marker_file = "owner.json";
const legacy_control_file = "control.json";
pub const max_state_bytes: usize = 512 * 1024;
pub const max_children: usize = 256;
const max_agent_name_bytes: usize = 64;
const max_instructions_bytes: usize = 64 * 1024;
const max_admission_items: usize = 256;

fn validateId(id: []const u8) error{InvalidId}!void {
    session_layout.validateSessionId(id) catch return error.InvalidId;
}

fn validAgentName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_agent_name_bytes) return false;
    if (!std.ascii.isLower(name[0]) and !std.ascii.isDigit(name[0])) return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and
            byte != '_' and byte != '-')
        {
            return false;
        }
    }
    return true;
}

fn validInstructions(instructions: []const u8) bool {
    if (instructions.len > max_instructions_bytes or
        !std.unicode.utf8ValidateSlice(instructions)) return false;
    return std.mem.findScalar(u8, instructions, 0) == null;
}

const PersistentIdentity = struct {
    agent: []u8,
    instructions: []u8,

    fn deinit(self: *PersistentIdentity, alloc: Allocator) void {
        alloc.free(self.agent);
        if (self.instructions.len > 0) alloc.free(self.instructions);
        self.* = undefined;
    }
};

pub const Kind = union(enum) {
    one_off,
    persistent: PersistentIdentity,
};
pub const Phase = enum { idle, running, awaiting_approval, interrupted, finished };
/// `lost`: the work never reached the child's log before a crash; only a
/// v2 parent's reopen repair records it (D33).
pub const Outcome = enum { completed, failed, cancelled, interrupted, lost };

pub const ActiveWork = struct {
    id: []u8,
    request_fingerprint: [32]u8 = @splat(0),
    message: []u8,
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,
    permission_mode: types.PermissionMode = .yolo,
    created_at_ms: i64,

    pub fn deinit(self: *ActiveWork, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.message);
        if (self.root_user_intent_context.len > 0) {
            alloc.free(self.root_user_intent_context);
        }
        freeStrings(alloc, self.root_user_messages);
        self.* = undefined;
    }
};

pub const Child = struct {
    id: []u8,
    kind: Kind,
    phase: Phase,
    work_generation: u64 = 0,
    active: ?ActiveWork = null,
    last_work_id: ?[]u8 = null,
    last_request_fingerprint: ?[32]u8 = null,
    last_outcome: ?Outcome = null,
    last_failure: ?types.ModelFailureDiagnostic = null,

    pub fn deinit(self: *Child, alloc: Allocator) void {
        alloc.free(self.id);
        switch (self.kind) {
            .one_off => {},
            .persistent => |*persistent| persistent.deinit(alloc),
        }
        if (self.active) |*active| active.deinit(alloc);
        if (self.last_work_id) |id| alloc.free(id);
        self.* = undefined;
    }

    pub fn agentName(self: Child) ?[]const u8 {
        return switch (self.kind) {
            .one_off => null,
            .persistent => |persistent| persistent.agent,
        };
    }

    pub fn instructions(self: Child) []const u8 {
        return switch (self.kind) {
            .one_off => "",
            .persistent => |persistent| persistent.instructions,
        };
    }
};

pub const Registry = struct {
    parent_id: []u8,
    generation: u64 = 0,
    children: []Child = &.{},

    pub fn init(alloc: Allocator, parent_id: []const u8) !Registry {
        validateId(parent_id) catch return error.InvalidParentId;
        return .{ .parent_id = try alloc.dupe(u8, parent_id) };
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        alloc.free(self.parent_id);
        for (self.children) |*child| child.deinit(alloc);
        if (self.children.len > 0) alloc.free(self.children);
        self.* = undefined;
    }
};

/// fx's data on a `child_spawned` line: who the child is and which request
/// started the work.
const SpawnData = struct {
    /// A named child's name; null for a one-off.
    agent: ?[]const u8 = null,
    fingerprint: []const u8,
    /// The agent profile the child started in; null for fx's `agent`.
    profile: ?[]const u8 = null,
    /// Its report rule, kept for parsing tolerance; nothing reads it now.
    report: ?[]const u8 = null,
};

/// The spawn line's data a conversion writes, as a v1 registry's child
/// names it. Converted works owe no report, so none is named.
fn spawnData(arena: Allocator, agent: ?[]const u8, fingerprint: []const u8) ![]const u8 {
    return stringifyAlloc(arena, SpawnData{
        .agent = agent,
        .fingerprint = fingerprint,
        .profile = null,
        .report = null,
    });
}

/// fx's data on a `child_finished` line, kept for parsing tolerance.
const FinishData = struct {
    failure: ?[]const u8 = null,
    report: ?bool = null,
    by: ?[]const u8 = null,
    cause: ?[]const u8 = null,
};

/// The data for a finish with `failure`, or null when it has none, so a
/// finish is written as before report rules existed.
fn finishData(arena: Allocator, failure: ?[]const u8) !?[]const u8 {
    if (failure == null) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(
        FinishData{ .failure = failure },
        .{ .emit_null_optional_fields = false },
        &out.writer,
    );
    return out.written();
}

/// The child lines that give a converted parent's v2 log the children
/// of its v1 `registry` (D22, D56). `has_log[i]` says whether child `i` was
/// converted too: one that was not is recorded lost (D33, D61), and work
/// still open at v1's crash is interrupted, as v1 drops it on restart. A
/// child that never had work has no line to write, which is traced.
pub fn v1ImportLines(arena: Allocator, registry: Registry, has_log: []const bool) ![]session_adapter.ChildLine {
    std.debug.assert(has_log.len == registry.children.len);
    var lines: std.ArrayList(session_adapter.ChildLine) = .empty;
    for (registry.children, has_log) |child, logged| {
        const work_id = if (child.active) |active| active.id else child.last_work_id orelse {
            debug_trace.logf("convert", "action=ChildWithoutWork session={s} child={s}", .{ registry.parent_id, child.id });
            continue;
        };
        const fingerprint_bytes = if (child.active) |active| active.request_fingerprint else child.last_request_fingerprint orelse @as([32]u8, @splat(0));
        const fingerprint = try arena.dupe(u8, &std.fmt.bytesToHex(fingerprint_bytes, .lower));
        const outcome: session_adapter.ChildOutcome = if (!logged) .lost else if (child.active != null) .interrupted else switch (child.last_outcome orelse .interrupted) {
            .completed => .ok,
            .failed => .failed,
            .cancelled => .cancelled,
            .interrupted, .lost => .interrupted,
        };
        const failure = if (outcome == .failed) if (child.last_failure) |value| value.view() else null else null;
        try lines.append(arena, .{ .spawned = .{
            .child = child.id,
            .work_id = work_id,
            .data = try spawnData(arena, child.agentName(), fingerprint),
        } });
        try lines.append(arena, .{ .finished = .{
            .child = child.id,
            .work_id = work_id,
            .outcome = outcome,
            .data = try finishData(arena, failure),
        } });
    }
    return lines.toOwnedSlice(arena);
}

fn stringifyAlloc(arena: Allocator, value: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(value, .{}, &out.writer);
    return out.written();
}

/// Listing check: reuses discovery's validated identity and every child
/// marker. A legacy session without a metadata-level bit falls back to its
/// first event, read only within a fixed 16 KiB bound; the session index
/// caches the answer under the session's fingerprint, so it is paid once per
/// change. A first event past the bound is unverifiable: listed, not cached.
pub fn isDiscoveredManagedChildSession(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
    subagent_child: ?bool,
) !bool {
    if (subagent_child == true) return true;
    var capability = sessions.openListedSubagentControlReadOnly(alloc, session_id) catch |err| switch (err) {
        error.SessionNotFound => return false,
        else => return err,
    };
    defer if (capability) |*value| value.deinit();
    if (capability) |*value| {
        if (try capabilityHasManagedChildMarker(alloc, value)) return true;
    }
    if (subagent_child) |identity| return identity;
    return sessions.loadListedLegacyChildIdentity(alloc, session_id) catch |err| switch (err) {
        // A session without an event log has no first event to record it.
        error.SessionNotFound, error.FileNotFound => false,
        else => return err,
    };
}

pub fn capabilityHasManagedChildMarker(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
) !bool {
    var owner = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        owner_marker_file,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (owner) |*file| {
        file.deinit();
        return true;
    }

    var legacy = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        legacy_control_file,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (legacy) |*file| {
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, max_state_bytes);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidState;
        if (parsed.value.object.get("parent_id")) |parent| {
            if (parent == .string) return true;
        }
    }
    return false;
}

/// A v1 registry from `children.json` bytes; read by the v1 converter.
/// Caller owns it.
pub fn parseRegistry(alloc: Allocator, bytes: []const u8, parent_id: []const u8) !Registry {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = try object(parsed.value);
    try exactFields(root, &.{ "schema_version", "parent_id", "generation", "children" });
    const version = try unsigned(root, "schema_version");
    if (version != 1 and version != schema_version) return error.UnsupportedSchema;
    const stored_parent = try string(root, "parent_id");
    if (!std.mem.eql(u8, stored_parent, parent_id)) return error.InvalidParentId;
    const values = root.get("children") orelse return error.InvalidState;
    if (values != .array or values.array.items.len > max_children) return error.InvalidState;
    var registry = try Registry.init(alloc, parent_id);
    errdefer registry.deinit(alloc);
    registry.generation = try unsigned(root, "generation");
    const children = try alloc.alloc(Child, values.array.items.len);
    var built: usize = 0;
    var children_owned = true;
    errdefer if (children_owned) {
        for (children[0..built]) |*child| child.deinit(alloc);
        alloc.free(children);
    };
    for (values.array.items) |value| {
        children[built] = try parseChild(alloc, value, version);
        built += 1;
    }
    registry.children = children;
    children_owned = false;
    try validateRegistry(registry);
    return registry;
}

fn parseChild(alloc: Allocator, value: std.json.Value, version: u64) !Child {
    const source = try object(value);
    const fields = [_][]const u8{ "id", "kind", "persistent", "phase", "work_generation", "active", "last_work_id", "last_request_fingerprint", "last_outcome", "last_failure" };
    try exactFields(source, fields[0..if (version == 1) fields.len - 1 else fields.len]);
    const failure: ?types.ModelFailureDiagnostic = if (version == schema_version) blk: {
        const raw = (try optionalString(source, "last_failure")) orelse break :blk null;
        if (raw.len == 0 or raw.len > types.ModelFailureDiagnostic.max_bytes or
            !text_utils.isTerminalSafe(raw)) return error.InvalidState;
        break :blk types.ModelFailureDiagnostic.init(raw);
    } else null;
    const id_value = try string(source, "id");
    validateId(id_value) catch return error.InvalidState;
    const kind_name = try string(source, "kind");
    const phase = std.meta.stringToEnum(Phase, try string(source, "phase")) orelse return error.InvalidState;
    const persistent_value = source.get("persistent") orelse return error.InvalidState;
    var kind = if (std.mem.eql(u8, kind_name, "one_off")) blk: {
        if (persistent_value != .null) return error.InvalidState;
        break :blk Kind.one_off;
    } else if (std.mem.eql(u8, kind_name, "persistent"))
        Kind{ .persistent = try parsePersistent(alloc, persistent_value) }
    else
        return error.InvalidState;
    errdefer switch (kind) {
        .one_off => {},
        .persistent => |*persistent| persistent.deinit(alloc),
    };
    var active = if (source.get("active")) |active_value|
        if (active_value == .null) null else try parseActive(alloc, active_value)
    else
        return error.InvalidState;
    errdefer if (active) |*item| item.deinit(alloc);
    return .{
        .id = try alloc.dupe(u8, id_value),
        .kind = kind,
        .phase = phase,
        .work_generation = try unsigned(source, "work_generation"),
        .active = active,
        .last_work_id = try optionalStringAlloc(alloc, source, "last_work_id"),
        .last_request_fingerprint = if (try optionalString(source, "last_request_fingerprint")) |raw|
            try parseFingerprint(raw)
        else
            null,
        .last_outcome = if (try optionalString(source, "last_outcome")) |raw|
            std.meta.stringToEnum(Outcome, raw) orelse return error.InvalidState
        else
            null,
        .last_failure = failure,
    };
}

fn parsePersistent(alloc: Allocator, value: std.json.Value) !PersistentIdentity {
    const source = try object(value);
    try exactFields(source, &.{ "agent", "instructions" });
    const agent = try string(source, "agent");
    if (!validAgentName(agent)) return error.InvalidState;
    const instructions = try string(source, "instructions");
    if (!validInstructions(instructions)) return error.InvalidState;
    const owned_agent = try alloc.dupe(u8, agent);
    errdefer alloc.free(owned_agent);
    const owned_instructions: []u8 = if (instructions.len == 0)
        &.{}
    else
        try alloc.dupe(u8, instructions);
    return .{
        .agent = owned_agent,
        .instructions = owned_instructions,
    };
}

fn parseActive(alloc: Allocator, value: std.json.Value) !ActiveWork {
    const source = try object(value);
    try exactFields(source, &.{ "id", "request_fingerprint", "message", "root_user_intent_context", "root_user_messages", "root_user_evidence_complete", "permission_mode", "created_at_ms" });
    const messages_value = source.get("root_user_messages") orelse return error.InvalidState;
    if (messages_value != .array or messages_value.array.items.len > max_admission_items) return error.InvalidState;
    const messages = try alloc.alloc([]u8, messages_value.array.items.len);
    var built: usize = 0;
    errdefer {
        for (messages[0..built]) |message| alloc.free(message);
        alloc.free(messages);
    }
    for (messages_value.array.items) |message| {
        if (message != .string) return error.InvalidState;
        messages[built] = try alloc.dupe(u8, message.string);
        built += 1;
    }
    const evidence = source.get("root_user_evidence_complete") orelse return error.InvalidState;
    if (evidence != .bool) return error.InvalidState;
    const created = source.get("created_at_ms") orelse return error.InvalidState;
    if (created != .integer) return error.InvalidState;
    return .{
        .id = try alloc.dupe(u8, try string(source, "id")),
        .request_fingerprint = try parseFingerprint(try string(source, "request_fingerprint")),
        .message = try alloc.dupe(u8, try string(source, "message")),
        .root_user_intent_context = try alloc.dupe(u8, try string(source, "root_user_intent_context")),
        .root_user_messages = messages,
        .root_user_evidence_complete = evidence.bool,
        .permission_mode = std.meta.stringToEnum(
            types.PermissionMode,
            try string(source, "permission_mode"),
        ) orelse return error.InvalidState,
        .created_at_ms = created.integer,
    };
}

fn validateRegistry(registry: Registry) !void {
    for (registry.children, 0..) |child, index| {
        switch (child.kind) {
            .one_off => {},
            .persistent => |persistent| {
                if (!validAgentName(persistent.agent) or
                    !validInstructions(persistent.instructions))
                {
                    return error.InvalidState;
                }
            },
        }
        if ((child.phase == .running or child.phase == .awaiting_approval) != (child.active != null)) return error.InvalidState;
        if (child.last_failure) |*failure| {
            if (child.last_outcome != .failed or child.last_work_id == null or
                failure.view().len == 0 or !text_utils.isTerminalSafe(failure.view())) return error.InvalidState;
        }
        for (registry.children[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, child.id)) return error.InvalidState;
            if (child.agentName()) |agent| {
                if (prior.agentName()) |prior_agent| {
                    if (std.mem.eql(u8, prior_agent, agent)) return error.InvalidState;
                }
            }
        }
    }
}

fn object(value: std.json.Value) !std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidState;
}

fn exactFields(source: std.json.ObjectMap, allowed: []const []const u8) !void {
    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        for (allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) break;
        } else return error.InvalidState;
    }
    if (source.count() != allowed.len) return error.InvalidState;
}

fn string(source: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return if (value == .string) value.string else error.InvalidState;
}

fn optionalString(source: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return switch (value) {
        .null => null,
        .string => value.string,
        else => error.InvalidState,
    };
}

fn optionalStringAlloc(alloc: Allocator, source: std.json.ObjectMap, name: []const u8) !?[]u8 {
    return if (try optionalString(source, name)) |value| try alloc.dupe(u8, value) else null;
}

fn unsigned(source: std.json.ObjectMap, name: []const u8) !u64 {
    const value = source.get(name) orelse return error.InvalidState;
    if (value != .integer or value.integer < 0) return error.InvalidState;
    return @intCast(value.integer);
}

fn parseFingerprint(raw: []const u8) ![32]u8 {
    if (raw.len != 64) return error.InvalidState;
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, raw) catch return error.InvalidState;
    return result;
}

fn freeStrings(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    if (values.len > 0) alloc.free(values);
}

test "subagent failure codec reads historical absence and rejects invalid detail" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const legacy =
        \\{"schema_version":1,"parent_id":"01J00000000000000000000000","generation":1,"children":[{"id":"01J00000000000000000000001","kind":"one_off","persistent":null,"phase":"finished","work_generation":1,"active":null,"last_work_id":"work-1","last_request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","last_outcome":"failed"}]}
    ;
    var restored = try parseRegistry(alloc, legacy, parent_id);
    defer restored.deinit(alloc);
    try std.testing.expect(restored.children[0].last_failure == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed.deinit();
    const record = &parsed.value.object.getPtr("children").?.array.items[0];
    const bad_values = [_]std.json.Value{
        .{ .string = text_utils.repeat("x", types.ModelFailureDiagnostic.max_bytes + 1) },
        .{ .string = "unsafe\x1b[31m" },
        .{ .integer = 7 },
    };
    for (bad_values) |bad| {
        try record.object.put(parsed.arena.allocator(), "last_failure", bad);
        const invalid = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
        defer alloc.free(invalid);
        try std.testing.expectError(error.InvalidState, parseRegistry(alloc, invalid, parent_id));
    }
    parsed.value.object.getPtr("schema_version").?.* = .{ .integer = 99 };
    const future = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
    defer alloc.free(future);
    try std.testing.expectError(error.UnsupportedSchema, parseRegistry(alloc, future, parent_id));
}

test "a registry v1 wrote decodes a child's active work and its last failure" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const saved =
        \\{"schema_version":2,"parent_id":"01J00000000000000000000000","generation":3,"children":[
        \\{"id":"01J00000000000000000000001","kind":"persistent","persistent":{"agent":"reviewer","instructions":"Review carefully."},"phase":"running","work_generation":2,"active":{"id":"work-2","request_fingerprint":"0707070707070707070707070707070707070707070707070707070707070707","message":"review this","root_user_intent_context":"ship it","root_user_messages":["fix the bug","then review"],"root_user_evidence_complete":false,"permission_mode":"auto","created_at_ms":1700000000000},"last_work_id":null,"last_request_fingerprint":null,"last_outcome":null,"last_failure":null},
        \\{"id":"01J00000000000000000000002","kind":"one_off","persistent":null,"phase":"finished","work_generation":1,"active":null,"last_work_id":"work-1","last_request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","last_outcome":"failed","last_failure":"agent_turn_failed: the provider closed the stream"}]}
    ;
    var registry = try parseRegistry(alloc, saved, parent_id);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), registry.generation);
    try std.testing.expectEqual(@as(usize, 2), registry.children.len);

    const running = registry.children[0];
    try std.testing.expectEqual(Phase.running, running.phase);
    try std.testing.expectEqualStrings("reviewer", running.kind.persistent.agent);
    try std.testing.expectEqualStrings("Review carefully.", running.kind.persistent.instructions);
    const active = running.active.?;
    try std.testing.expectEqualStrings("work-2", active.id);
    try std.testing.expectEqual(@as([32]u8, @splat(7)), active.request_fingerprint);
    try std.testing.expectEqualStrings("review this", active.message);
    try std.testing.expectEqualStrings("ship it", active.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), active.root_user_messages.len);
    try std.testing.expectEqualStrings("then review", active.root_user_messages[1]);
    try std.testing.expect(!active.root_user_evidence_complete);
    try std.testing.expectEqual(types.PermissionMode.auto, active.permission_mode);
    try std.testing.expectEqual(@as(i64, 1700000000000), active.created_at_ms);
    try std.testing.expect(running.last_failure == null);

    const failed = registry.children[1];
    try std.testing.expect(failed.kind == .one_off);
    try std.testing.expect(failed.active == null);
    try std.testing.expectEqualStrings("work-1", failed.last_work_id.?);
    try std.testing.expectEqual(Outcome.failed, failed.last_outcome.?);
    try std.testing.expectEqualStrings("agent_turn_failed: the provider closed the stream", failed.last_failure.?.view());
}

test "invalid registry state returns an error without duplicate cleanup" {
    const alloc = std.testing.allocator;
    const invalid =
        \\{"schema_version":1,"parent_id":"01J00000000000000000000000","generation":1,"children":[{"id":"01J00000000000000000000001","kind":"persistent","persistent":{"agent":"reviewer","instructions":""},"phase":"interrupted","work_generation":1,"active":{"id":"work-1","request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","message":"review","root_user_intent_context":"","root_user_messages":[],"root_user_evidence_complete":true,"permission_mode":"auto","created_at_ms":1},"last_work_id":null,"last_request_fingerprint":null,"last_outcome":null}]}
    ;
    try std.testing.expectError(
        error.InvalidState,
        parseRegistry(alloc, invalid, "01J00000000000000000000000"),
    );
}
