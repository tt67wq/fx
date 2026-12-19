//! ISSUE-70 crash record: the pure formatter that writes the two JSON lines
//! a crash saves to ~/.fx/diagnostics/last-crash.jsonl. The bodies are absent
//! until the crash_panic port lands, so the full suite fails to compile.

const std = @import("std");

test "crash panic record is two JSON lines the reader takes" {
    var buf: [8192]u8 = undefined;
    const record = formatRecord(&buf, "0.0.16", "abc1234", 1_700_000_000_123, "panic", "boom");
    try std.testing.expect(record.len > 0);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, record, "\n"), '\n');
    try std.testing.expect(std.mem.find(u8, lines.next().?, "\"type\":\"fx_trace\"") != null);
    const fatal = lines.next().?;
    try std.testing.expect(std.mem.find(u8, fatal, "\"type\":\"fatal_error\"") != null);
    try std.testing.expect(std.mem.find(u8, fatal, "\"error\":\"panic\"") != null);
    try std.testing.expect(std.mem.find(u8, fatal, "boom") != null);
    try std.testing.expect(lines.next() == null);
}

test "crash panic record masks a secret in the message" {
    var buf: [8192]u8 = undefined;
    const record = formatRecord(&buf, "0.0.16", "abc1234", 1_700_000_000_123, "panic", "token=sk-***");
    try std.testing.expect(std.mem.find(u8, record, "sk-***") == null);
}
