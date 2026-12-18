//! Decides what a turn tells the model about one rule file whose copy the
//! conversation holds: nothing, the changed lines, the whole file, or that the
//! file is gone. It performs no I/O; the caller stamps and reads the file.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// The copy of a rule file that the conversation holds.
pub const Held = struct {
    /// The file's stamp when fx read the copy (`InstructionFiles.sourceStamp`),
    /// or 0 when the file did not exist or fx has its text but no stamp.
    stamp: u64,
    /// The text fx sent, or null when fx knows the stamp but not the text.
    text: ?[]const u8,
};

/// What to do once the file's current stamp is known.
pub const Check = enum {
    /// The held copy is current.
    keep,
    /// Read the file, then call `planAfterRead`.
    read,
    /// Tell the model the file is gone.
    deleted,
};

pub const Note = union(enum) {
    /// The model holds this text already; record it and send nothing.
    none,
    /// Send these changed lines (`lineDiff`).
    diff: []const u8,
    /// Send the whole file.
    whole,
};

test "check keeps a current copy and reads a changed or textless one" {
    const text: ?[]const u8 = "rules";
    try std.testing.expectEqual(Check.keep, check(.{ .stamp = 7, .text = text }, 7));
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 7, .text = text }, 9));
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 7, .text = null }, 7));
    try std.testing.expectEqual(Check.deleted, check(.{ .stamp = 7, .text = text }, 0));
    try std.testing.expectEqual(Check.keep, check(.{ .stamp = 0, .text = null }, 0));
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 0, .text = null }, 5));
    // A copy fx has the text of but no stamp, as a host file's.
    try std.testing.expectEqual(Check.read, check(.{ .stamp = 0, .text = text }, 5));
    try std.testing.expectEqual(Check.deleted, check(.{ .stamp = 0, .text = text }, 0));
}

test "planAfterRead sends nothing for the same text and a diff for a small change" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rest = "Keep functions small.\nName things for what they are.\nReturn early on errors.\nWrite the test before the fix.\n";
    const old = "# Rules\nUse tabs.\nTest first.\n" ++ rest;
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, .{ .stamp = 1, .text = old }, 2, old));

    const new = "# Rules\nUse tabs.\nTest first with Vitest.\n" ++ rest;
    const note = try planAfterRead(arena, .{ .stamp = 1, .text = old }, 2, new);
    try std.testing.expectEqualStrings("@@ line 3 @@\n-Test first.\n+Test first with Vitest.\n", note.diff);
}

test "planAfterRead sends the whole file when the diff is not smaller than half of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, .{ .stamp = 1, .text = "a\nb\n" }, 2, "x\ny\n"));
}

test "planAfterRead without held text records an unchanged file and sends a changed one whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, .{ .stamp = 4, .text = null }, 4, "rules"));
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, .{ .stamp = 4, .text = null }, 5, "rules"));
    try std.testing.expectEqual(Note.whole, try planAfterRead(arena, .{ .stamp = 0, .text = null }, 5, "new file"));
    try std.testing.expectEqual(Note.none, try planAfterRead(arena, .{ .stamp = 0, .text = "rules" }, 5, "rules"));
}

test "applying lineDiff to the old text gives the new text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x3877);
    const random = prng.random();
    const words = [_][]const u8{ "a", "b", "c", "", "rule" };
    for (0..500) |_| {
        var pair: [2][]const u8 = undefined;
        for (&pair) |*text| {
            var lines: std.ArrayList([]const u8) = .empty;
            for (0..random.uintLessThan(usize, 8)) |_| try lines.append(arena, words[random.uintLessThan(usize, words.len)]);
            text.* = try std.mem.join(arena, "\n", lines.items);
        }
        const hunk = try lineDiff(arena, pair[0], pair[1]);
        try std.testing.expectEqualStrings(pair[1], try applyHunk(arena, pair[0], hunk));
    }
}
