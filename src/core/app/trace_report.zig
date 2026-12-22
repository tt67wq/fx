//! The crash-record constants and the `last_crash` reader for `/trace`.
//! `crash_panic.zig` writes two JSON lines, the `fx_trace` header and a
//! `fatal_error` record, to `~/.fx/diagnostics/last-crash.jsonl` when fx
//! panics or takes a segfault. This file reads that report back and writes
//! the `Last Crash` section of the `/trace` report, and saves the error-path
//! crash record. The panic save side belongs to `crash_panic.zig`, which runs where allocation and locks
//! are forbidden. This side runs in the normal `/trace` job and may allocate.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const local_time = @import("../shared/local_time.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const crash_panic = @import("crash_panic.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// Saves the two-line crash record for an unexpected error to
/// `~/.fx/diagnostics/last-crash.jsonl`, the file the panic handler also
/// writes and `/trace` reads. Returns the path, which the caller owns and
/// frees with `alloc`; null means the report was not saved. Runs in normal
/// error cleanup, so it may allocate (upstream 7a270fb175, error leg only).
pub fn writeCrashReport(alloc: std.mem.Allocator, err: anyerror) ?[]u8 {
    return writeCrashReportInner(alloc, err) catch |write_err| {
        debug_trace.logf("core", "crash report write failed err={s}", .{@errorName(write_err)});
        return null;
    };
}

fn writeCrashReportInner(alloc: std.mem.Allocator, err: anyerror) ![]u8 {
    const home = io_mod.homeDir() orelse return error.NoHomeDir;
    const path = try profile_paths.lastCrashReportPath(alloc, home);
    errdefer alloc.free(path);

    const build_options = @import("build_options");
    var record_buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecord(
        &record_buf,
        build_options.app_version,
        build_options.git_commit,
        io_mod.milliTimestamp(),
        @errorName(err),
        @errorName(err),
    );
    if (record.len == 0) return error.RecordDidNotFormat;

    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer fx_dir.close();
    var diagnostics_dir = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, profile_paths.diagnostics_dir_name);
    defer diagnostics_dir.close();
    try io_mod.durableReplaceVerified(alloc, &diagnostics_dir, profile_paths.last_crash_report_file_name, record);
    crash_panic.noteReportSaved();
    return path;
}

/// The version of the trace format the header line carries. A reader that
/// sees a different version treats the report as unreadable.
pub const format_version: u32 = 1;

/// The privacy notice the trace header carries.
pub const notice_text = "Private diagnostic report. It may include prompts, file paths, command output, and file snippets.";

/// The most bytes of the saved crash report that the reader reads. A longer
/// file reads as `too_large`.
const last_crash_max_bytes = 16 * 1024 * 1024;

/// How old a crash can be and still be shown in `/trace`: 24 hours.
const crash_report_max_age_ms: i64 = 24 * 60 * 60 * 1000;
/// How far a crash time may be ahead of the clock, for clock skew: 5 minutes.
const crash_report_max_skew_ms: i64 = 5 * 60 * 1000;

/// Whether `/trace` shows a saved crash report, and if not, the `status` that
/// it shows in its place.
pub const CrashReportCheck = enum {
    /// Shown: the crash is at most `crash_report_max_age_ms` old, and at most
    /// `crash_report_max_skew_ms` ahead of the clock.
    current,
    /// The crash was more than `crash_report_max_age_ms` before now.
    stale,
    /// The crash time is more than `crash_report_max_skew_ms` after now.
    future,
    /// The report has no usable time.
    undated,
};

/// The one place that decides which saved crash reports `/trace` shows. Times
/// outside the years 1970 to 9999 count as no time.
pub fn checkCrashReport(crash_at_ms: ?i64, now_ms: i64) CrashReportCheck {
    const at_ms = knownTime(crash_at_ms) orelse return .undated;
    if (at_ms > now_ms + crash_report_max_skew_ms) return .future;
    if (at_ms < now_ms - crash_report_max_age_ms) return .stale;
    return .current;
}

/// The time of a saved crash: the `fatal_error` line's `at_ms`. Null when the
/// key is missing or its value is not a whole number.
fn crashTimeMs(crash: std.json.ObjectMap) ?i64 {
    const value = crash.get("at_ms") orelse return null;
    return if (value == .integer) value.integer else null;
}

/// `ms` when `formatUtc` can write it, or null when it is unknown or outside
/// the years 1970 to 9999.
fn knownTime(ms: ?i64) ?i64 {
    const value = ms orelse return null;
    if (value <= 0 or value > local_time.max_timestamp_ms) return null;
    return value;
}

/// What the reader found at the crash report's path.
const LastCrashRead = union(enum) {
    bytes: []u8,
    missing,
    too_large,
    unreadable,
};

/// Reads the saved crash report under `home`. The bytes belong to `alloc`.
/// A home folder that is not known reads as missing.
fn readLastCrashReportIn(alloc: std.mem.Allocator, home: ?[]const u8) LastCrashRead {
    const home_dir = home orelse return .missing;
    const path = profile_paths.lastCrashReportPath(alloc, home_dir) catch return .unreadable;
    defer alloc.free(path);
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .unreadable,
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, last_crash_max_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => return .too_large,
        else => return .unreadable,
    };
    return .{ .bytes = bytes };
}

/// Writes the `Last Crash` section of the `/trace` report from the crash
/// report saved under the profile home, read at `now_ms`.
pub fn writeLastCrashSection(writer: *std.Io.Writer, alloc: std.mem.Allocator, now_ms: i64) !void {
    const read = readLastCrashReportIn(alloc, io_mod.homeDir());
    defer if (read == .bytes) alloc.free(read.bytes);
    try writeLastCrashSectionFrom(writer, alloc, read, now_ms);
}

/// Writes the `Last Crash` section for a read of the saved report. A report
/// that cannot be read as a regular file is `unreadable`; one over the cap is
/// `too_large`; a missing one is `none`. A report whose first two lines are
/// not the `fx_trace` header and the `fatal_error` record is `unreadable`.
/// A crash too old or too far ahead of the clock keeps its status and time
/// only. The message is masked for secrets before it is written.
fn writeLastCrashSectionFrom(writer: *std.Io.Writer, alloc: std.mem.Allocator, read: LastCrashRead, now_ms: i64) !void {
    try writer.writeAll("\n## Last Crash\n");
    const contents = switch (read) {
        .bytes => |bytes| bytes,
        .missing => return writer.writeAll("status=none\n"),
        .too_large => return writer.writeAll("status=too_large\n"),
        .unreadable => return writer.writeAll("status=unreadable\n"),
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var objects: std.ArrayList(std.json.Value) = .empty;
    var skipped: usize = 0;
    var position: usize = 0;
    var header: ?std.json.Value = null;
    var fatal: ?std.json.Value = null;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        position += 1;
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch {
            skipped += 1;
            continue;
        };
        if (value != .object) {
            skipped += 1;
            continue;
        }
        if (position == 1) header = value;
        if (position == 2) fatal = value;
        try objects.append(a, value);
    }
    const head = recordOfType(header, "fx_trace") orelse return writer.writeAll("status=unreadable\n");
    const crash = recordOfType(fatal, "fatal_error") orelse return writer.writeAll("status=unreadable\n");
    const crash_at_ms = crashTimeMs(crash);
    const known_at_ms = knownTime(crash_at_ms);
    const check = checkCrashReport(crash_at_ms, now_ms);
    if (check != .current) {
        // The report stays on disk, but `/trace` shows only its status and time.
        try writer.print("status={s}", .{@tagName(check)});
        if (known_at_ms) |ms| try writeAt(writer, ms);
        return writer.writeByte('\n');
    }
    try writer.writeAll("status=recorded");
    if (crash.get("error")) |value| {
        if (value == .string) try writer.print(" error={s}", .{value.string});
    }
    if (known_at_ms) |ms| try writeAt(writer, ms);
    if (head.get("fx_version")) |value| {
        if (value == .string) try writer.print(" fx_version={s}", .{value.string});
    }
    if (head.get("git_commit")) |value| {
        if (value == .string) try writer.print(" git_commit={s}", .{value.string});
    }
    try writer.print(" records={d} skipped={d}\n", .{ objects.items.len, skipped });
    if (crash.get("pc_offset")) |value| {
        if (value == .string) try writer.print("pc_offset={s}\n", .{value.string});
    }
    if (crash.get("message")) |value| {
        if (value == .string) {
            const masked = try text_utils.maskSecrets(alloc, value.string);
            defer if (masked.ptr != value.string.ptr) alloc.free(masked);
            try writer.print("message: {s}\n", .{masked});
        }
    }
}

/// Writes ` at=<utc>` for a time `formatUtc` can write.
fn writeAt(writer: *std.Io.Writer, ms: i64) !void {
    var buf: [local_time.utc_text_max_bytes]u8 = undefined;
    const text = local_time.formatUtc(&buf, ms) catch return;
    try writer.print(" at={s}", .{text});
}

/// The object when `value` is an object whose `type` is `name`, or null.
fn recordOfType(value: ?std.json.Value, name: []const u8) ?std.json.ObjectMap {
    const v = value orelse return null;
    if (v != .object) return null;
    const type_value = v.object.get("type") orelse return null;
    if (type_value != .string or !std.mem.eql(u8, type_value.string, name)) return null;
    return v.object;
}

test "writeCrashReport saves the error record the reader takes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var map = std.process.Environ.Map.init(alloc);
    defer map.deinit();
    try map.put("HOME", home);
    io_mod.setEnvironMap(&map);
    defer io_mod.resetEnvironForTest();

    const path = writeCrashReport(alloc, error.TestRunFailed) orelse return error.TestExpectedCrashReport;
    defer alloc.free(path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "TestRunFailed") != null);

    // The saved record reads back through the same section /trace writes.
    const section = try sectionFor(alloc, bytes, io_mod.milliTimestamp());
    defer alloc.free(section);
    try std.testing.expect(std.mem.find(u8, section, "status=recorded") != null);
    try std.testing.expect(std.mem.find(u8, section, "error=TestRunFailed") != null);
}

test "checkCrashReport shows a current crash and names the rest" {
    const now: i64 = 1_700_000_000_000;
    try std.testing.expectEqual(CrashReportCheck.current, checkCrashReport(now, now));
    try std.testing.expectEqual(CrashReportCheck.current, checkCrashReport(now - crash_report_max_age_ms, now));
    try std.testing.expectEqual(CrashReportCheck.stale, checkCrashReport(now - crash_report_max_age_ms - 1, now));
    try std.testing.expectEqual(CrashReportCheck.current, checkCrashReport(now + crash_report_max_skew_ms, now));
    try std.testing.expectEqual(CrashReportCheck.future, checkCrashReport(now + crash_report_max_skew_ms + 1, now));
    try std.testing.expectEqual(CrashReportCheck.undated, checkCrashReport(null, now));
    try std.testing.expectEqual(CrashReportCheck.undated, checkCrashReport(0, now));
    try std.testing.expectEqual(CrashReportCheck.undated, checkCrashReport(-1, now));
    try std.testing.expectEqual(CrashReportCheck.undated, checkCrashReport(std.math.maxInt(i64), now));
}

/// Writes the section for `contents` as the saved report, or for a missing
/// one when null, into an allocating writer the caller owns.
fn sectionFor(alloc: std.mem.Allocator, contents: ?[]const u8, now_ms: i64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const read: LastCrashRead = if (contents) |bytes| .{ .bytes = @constCast(bytes) } else .missing;
    try writeLastCrashSectionFrom(&out.writer, alloc, read, now_ms);
    return out.toOwnedSlice();
}

test "last crash section shows a recorded crash with its message masked" {
    const alloc = std.testing.allocator;
    const now: i64 = 1_700_000_000_123;
    const record =
        "{\"type\":\"fx_trace\",\"format_version\":1,\"fx_version\":\"0.0.16\",\"git_commit\":\"abc1234\"}\n" ++
        "{\"type\":\"fatal_error\",\"error\":\"panic\",\"message\":\"boom token=sk-***\",\"at_ms\":1700000000000}\n";
    const section = try sectionFor(alloc, record, now);
    defer alloc.free(section);
    try std.testing.expect(std.mem.find(u8, section, "## Last Crash") != null);
    try std.testing.expect(std.mem.find(u8, section, "status=recorded") != null);
    try std.testing.expect(std.mem.find(u8, section, "error=panic") != null);
    try std.testing.expect(std.mem.find(u8, section, "fx_version=0.0.16") != null);
    try std.testing.expect(std.mem.find(u8, section, "git_commit=abc1234") != null);
    try std.testing.expect(std.mem.find(u8, section, "records=2 skipped=0") != null);
    try std.testing.expect(std.mem.find(u8, section, "sk-***") == null);
    try std.testing.expect(std.mem.find(u8, section, "[redacted]") != null);
}

test "last crash section names a missing, unreadable, stale, future, and undated report" {
    const alloc = std.testing.allocator;
    const now: i64 = 1_700_000_000_123;
    const missing = try sectionFor(alloc, null, now);
    defer alloc.free(missing);
    try std.testing.expect(std.mem.find(u8, missing, "status=none") != null);

    const unreadable = try sectionFor(alloc, "not json at all\n", now);
    defer alloc.free(unreadable);
    try std.testing.expect(std.mem.find(u8, unreadable, "status=unreadable") != null);

    const wrong_shape = try sectionFor(alloc, "{\"type\":\"other\"}\n{\"type\":\"fatal_error\",\"at_ms\":1700000000000}\n", now);
    defer alloc.free(wrong_shape);
    try std.testing.expect(std.mem.find(u8, wrong_shape, "status=unreadable") != null);

    const stale = try sectionFor(alloc, "{\"type\":\"fx_trace\"}\n{\"type\":\"fatal_error\",\"at_ms\":1}\n", now);
    defer alloc.free(stale);
    try std.testing.expect(std.mem.find(u8, stale, "status=stale") != null);
    try std.testing.expect(std.mem.find(u8, stale, "message") == null);

    const future = try sectionFor(alloc, "{\"type\":\"fx_trace\"}\n{\"type\":\"fatal_error\",\"at_ms\":1700000900000}\n", now);
    defer alloc.free(future);
    try std.testing.expect(std.mem.find(u8, future, "status=future") != null);

    const undated = try sectionFor(alloc, "{\"type\":\"fx_trace\"}\n{\"type\":\"fatal_error\"}\n", now);
    defer alloc.free(undated);
    try std.testing.expect(std.mem.find(u8, undated, "status=undated") != null);
}

test "last crash section reads the report the crash handler saves" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const record =
        "{\"type\":\"fx_trace\",\"format_version\":1,\"fx_version\":\"0.0.16\",\"git_commit\":\"abc1234\"}\n" ++
        "{\"type\":\"fatal_error\",\"error\":\"signal\",\"message\":\"Segmentation fault at address 0x0\",\"at_ms\":1700000000000}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/diagnostics/last-crash.jsonl", .data = record });

    const read = readLastCrashReportIn(alloc, home);
    defer if (read == .bytes) alloc.free(read.bytes);
    switch (read) {
        .bytes => |bytes| try std.testing.expectEqualStrings(record, bytes),
        else => return error.TestUnexpectedResult,
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeLastCrashSectionFrom(&out.writer, alloc, read, 1_700_000_000_123);
    const section = out.written();
    try std.testing.expect(std.mem.find(u8, section, "status=recorded") != null);
    try std.testing.expect(std.mem.find(u8, section, "error=signal") != null);
    try std.testing.expect(std.mem.find(u8, section, "Segmentation fault at address 0x0") != null);

    try std.testing.expectEqual(LastCrashRead.missing, readLastCrashReportIn(alloc, null));
}
