//! The project rules a conversation sent: the project-rules text of its
//! instructions, which later requests send unchanged, and the copy of each
//! rule file the model holds, which each turn checks for changes
//! (`src/core/rule_updates/rule_updates.zig`). The turn that gathers them
//! saves them, so a new process that resumes the conversation sends the same
//! instructions (ISSUE-68).

const std = @import("std");
const context_contract = @import("../workspace/context_contract.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// The copy of one rule file. Owns `path` and `text`.
const Copy = struct {
    path: []u8,
    stamp: u64,
    /// Null when fx knows only the file's stamp or a root reference.
    text: ?[]u8,
    content_sha256: ?context_contract.ContentSha256 = null,
    root_ref: context_contract.RootReference = .none,
    /// The copy came from the gather that the instructions hold, and no turn
    /// has checked it yet.
    seeded: bool = false,

    fn deinit(self: Copy, alloc: Allocator) void {
        alloc.free(self.path);
        if (self.text) |text| alloc.free(text);
    }
};

pub const SentRules = struct {
    /// The project-rules text of the instructions, empty when they held none.
    /// Null before the conversation's first request in this process and after
    /// a compaction, which starts a new prefix.
    instructions: ?[]u8 = null,
    copies: std.ArrayList(Copy) = .empty,
    active_root: ?context_contract.OwnedActiveRootRule = null,
    /// `take` gathered these rules and no turn has saved them yet.
    unsaved: bool = false,
};

test "take starts copies from stamps, put replaces a copy, and remove drops it" {
    const alloc = std.testing.allocator;
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    var path = "/w/AGENTS.md".*;
    const digest: context_contract.ContentSha256 = @splat(0xaa);
    try rules.take(alloc, "<project-rules>", &.{.{ .path = &path, .stamp = 7 }}, .{ .path = &path, .content_sha256 = digest, .stamp = 7 });
    try std.testing.expectEqualStrings("<project-rules>", rules.instructions.?);
    try std.testing.expect(rules.holds("/w/AGENTS.md"));
    try std.testing.expectEqual(@as(?[]u8, null), rules.copies.items[0].text);
    try std.testing.expectEqual(digest, rules.activeRoot().?.content_sha256);

    try std.testing.expect(rules.isSeed("/w/AGENTS.md"));
    try rules.put(alloc, "/w/AGENTS.md", 9, "new text");
    try std.testing.expect(!rules.isSeed("/w/AGENTS.md"));
    try std.testing.expectEqual(@as(usize, 1), rules.copies.items.len);
    try std.testing.expectEqual(@as(u64, 9), rules.copies.items[0].stamp);
    try std.testing.expectEqualStrings("new text", rules.copies.items[0].text.?);

    rules.remove(alloc, "/w/AGENTS.md");
    try std.testing.expect(!rules.holds("/w/AGENTS.md"));
    try std.testing.expect(rules.activeRoot() == null);
}

test "saved rules restore the same instructions and copies, and a restore is not saved again" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    var path = "/w/AGENTS.md".*;
    try rules.take(alloc, "<project-rules>", &.{.{ .path = &path, .stamp = 7 }}, null);
    try std.testing.expect(rules.unsaved);
    try rules.put(alloc, "/w/sub/AGENTS.md", 9, "sub rules");
    const kept = try rules.saved(arena, "/w", 2);
    try std.testing.expectEqual(@as(usize, 2), kept.compaction_count);
    try std.testing.expectEqualStrings("/w", kept.workspace_root);
    try std.testing.expectEqual(@as(usize, 2), kept.copies.len);

    var restored: SentRules = .{};
    defer restored.clear(alloc);
    try restored.restore(alloc, kept);
    try std.testing.expectEqualStrings("<project-rules>", restored.instructions.?);
    try std.testing.expect(restored.isSeed("/w/AGENTS.md"));
    try std.testing.expect(!restored.isSeed("/w/sub/AGENTS.md"));
    try std.testing.expectEqualStrings("sub rules", restored.copies.items[1].text.?);
    try std.testing.expectEqual(@as(u64, 9), restored.copies.items[1].stamp);
    try std.testing.expect(!restored.unsaved);
}

test "take frees what it held on every allocation failure" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var path = "/w/AGENTS.md".*;
    const digest: context_contract.ContentSha256 = @splat(0xbb);
    const stamps = [_]context_contract.RuleStamp{.{ .path = &path, .stamp = 3 }};
    const root = context_contract.ActiveRootRule{ .path = &path, .content_sha256 = digest, .stamp = 3 };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: Allocator, entries: []const context_contract.RuleStamp, active_root: context_contract.ActiveRootRule) !void {
            var rules: SentRules = .{};
            defer rules.clear(alloc);
            try rules.put(alloc, "/w/sub/AGENTS.md", 1, "sub");
            try rules.take(alloc, "rules", entries, active_root);
        }
    }.run, .{ &stamps, root });
}
