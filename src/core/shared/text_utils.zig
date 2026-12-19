const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const display_width = @import("display_width.zig");
const ascii_case = @import("ascii_case.zig");

pub const containsIgnoreCase = ascii_case.containsIgnoreCase;

/// Returns `text` repeated `count` times as a comptime string literal.
pub inline fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime blk: {
        const units: [count][text.len]u8 = @splat(text[0..text.len].*);
        var bytes: [text.len * count:0]u8 = @splat(0);
        @memcpy(bytes[0 .. text.len * count], @as(*const [text.len * count]u8, @ptrCast(&units)));
        const final = bytes;
        break :blk &final;
    };
}

pub fn isModelSafeText(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, 0) != null) return false;
    return std.unicode.utf8ValidateSlice(text);
}

pub fn utf8BackwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len > 0 and len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len -= 1;
    }
    return len;
}

pub fn utf8ForwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len += 1;
    }
    return len;
}

pub const HeadRounding = enum { down, up };

/// Writes text truncated to max_content_bytes as head + marker + tail with
/// rune-safe cut points. The caller chooses how the retained budget splits
/// between head and tail when it is odd.
pub fn writeHeadTailBounded(
    writer: *std.Io.Writer,
    text: []const u8,
    max_content_bytes: usize,
    marker: []const u8,
    head_rounding: HeadRounding,
) !void {
    if (text.len <= max_content_bytes) return writer.writeAll(text);
    if (max_content_bytes <= marker.len) {
        return writer.writeAll(marker[0..max_content_bytes]);
    }
    const retained_bytes = max_content_bytes - marker.len;
    const head_bytes = switch (head_rounding) {
        .down => retained_bytes / 2,
        .up => (retained_bytes + 1) / 2,
    };
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = utf8BackwardBoundary(text, head_bytes);
    const tail_start = utf8ForwardBoundary(text, text.len - tail_bytes);
    try writer.writeAll(text[0..head_end]);
    try writer.writeAll(marker);
    try writer.writeAll(text[tail_start..]);
}

/// The shared omission marker for head-tail truncation: one line naming
/// the dropped byte count. The codemode shell bridge, the codemode tool
/// paths, and the shared result preview all print this exact wording, so
/// the model sees one truncation shape everywhere.
pub const omitted_bytes_marker_template = "\n...[{d} bytes omitted]...\n";

/// Widest rendered marker: fixed wording plus the 20 digits of the
/// widest usize. Callers size their stack buffers from this constant.
pub const omitted_bytes_marker_max_len: usize = 44;

comptime {
    var widest_buf: [48]u8 = undefined;
    const widest = std.mem.print(&widest_buf, omitted_bytes_marker_template, .{std.math.maxInt(usize)}) catch unreachable;
    std.debug.assert(widest.len == omitted_bytes_marker_max_len);
}

/// Formats the shared omission marker into 'buf' and returns the marker
/// slice. 'buf' must hold at least omitted_bytes_marker_max_len bytes;
/// callers pass a stack buffer sized from that constant.
pub fn formatOmittedBytesMarker(buf: []u8, omitted: usize) []const u8 {
    // Pinned by the comptime assertion below the template: the widest
    // rendering is 44 bytes and every caller passes a 48-byte stack
    // buffer, so the print below cannot fail on a valid call.
    return std.mem.print(buf, omitted_bytes_marker_template, .{omitted}) catch unreachable;
}

/// Writes text truncated to max_bytes as head + shared omission marker +
/// tail with rune-safe cut points, computing the marker's dropped count
/// from the bytes this call actually leaves out, so the number is exact.
/// The output never exceeds max_bytes. The caller chooses how the
/// retained budget splits between head and tail when it is odd.
pub fn writeHeadTailOmittedBounded(
    writer: *std.Io.Writer,
    text: []const u8,
    max_bytes: usize,
    head_rounding: HeadRounding,
) !void {
    if (text.len <= max_bytes) return writer.writeAll(text);
    // The marker length depends on the dropped digit count, which depends
    // on the retained split. Split with the widest marker, whose count is
    // the whole text, so the final output stays within budget however many
    // digits the exact count loses.
    var widest_buf: [48]u8 = undefined;
    const widest = formatOmittedBytesMarker(&widest_buf, text.len);
    if (max_bytes <= widest.len) return writer.writeAll(widest[0..max_bytes]);
    const retained_bytes = max_bytes - widest.len;
    const head_bytes = switch (head_rounding) {
        .down => retained_bytes / 2,
        .up => (retained_bytes + 1) / 2,
    };
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = utf8BackwardBoundary(text, head_bytes);
    const tail_start = utf8ForwardBoundary(text, text.len - tail_bytes);
    var marker_buf: [48]u8 = undefined;
    const marker = formatOmittedBytesMarker(&marker_buf, tail_start - head_end);
    try writer.writeAll(text[0..head_end]);
    try writer.writeAll(marker);
    try writer.writeAll(text[tail_start..]);
}

pub fn utf8PrefixByBytes(text: []const u8, max_bytes: usize) []const u8 {
    return text[0..utf8BackwardBoundary(text, max_bytes)];
}

pub fn normalizeLineEndingsInPlace(bytes: []u8) []u8 {
    var read: usize = 0;
    var write: usize = 0;
    while (read < bytes.len) {
        if (bytes[read] == '\r') {
            bytes[write] = '\n';
            write += 1;
            read += 1;
            if (read < bytes.len and bytes[read] == '\n') read += 1;
            continue;
        }
        bytes[write] = bytes[read];
        write += 1;
        read += 1;
    }
    return bytes[0..write];
}

pub const EncodedText = struct {
    bytes: []u8,
    truncated: bool,

    pub fn deinit(self: *EncodedText, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

/// Incrementally applies the same terminal-safe token policy as
/// `encodeTerminalSafe`. It retains at most one unfinished UTF-8 token so a
/// caller can process bounded file pages without exposing raw bytes.
pub const IncrementalTerminalSafeEncoder = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(
        self: *IncrementalTerminalSafeEncoder,
        writer: *std.Io.Writer,
        raw: []const u8,
    ) !void {
        var index: usize = 0;
        while (self.pending_len > 0) {
            if (try self.writePendingToken(writer)) continue;
            if (index == raw.len) return;
            self.pending[self.pending_len] = raw[index];
            self.pending_len += 1;
            index += 1;
        }

        while (index < raw.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
            if (raw.len - index < sequence_len) {
                const remaining = raw[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            try writeTerminalSafeToken(writer, raw, index);
            var token_buf: [12]u8 = undefined;
            index += terminalSafeToken(raw, index, &token_buf).source_len;
        }
    }

    pub fn finish(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        while (self.pending_len > 0) {
            try self.emitPendingToken(writer);
        }
    }

    fn writePendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !bool {
        const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch 1;
        if (self.pending_len < sequence_len) return false;

        try self.emitPendingToken(writer);
        return true;
    }

    fn emitPendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(self.pending[0..self.pending_len], 0, &token_buf);
        try writer.writeAll(token.bytes);
        const remaining = self.pending_len - token.source_len;
        if (remaining > 0) {
            @memmove(
                self.pending[0..remaining],
                self.pending[token.source_len..self.pending_len],
            );
        }
        self.pending_len = remaining;
    }
};

/// Validates UTF-8 across arbitrary chunks and rejects an incomplete final sequence.
pub const IncrementalUtf8Validator = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(self: *IncrementalUtf8Validator, bytes: []const u8) error{InvalidUtf8}!void {
        var index: usize = 0;
        if (self.pending_len > 0) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch return error.InvalidUtf8;
            const copied = @min(sequence_len - self.pending_len, bytes.len);
            @memcpy(self.pending[self.pending_len .. self.pending_len + copied], bytes[0..copied]);
            self.pending_len += copied;
            index += copied;
            if (self.pending_len < sequence_len) return;
            _ = display_width.decodeUtf8Sequence(self.pending[0..sequence_len]) catch return error.InvalidUtf8;
            self.pending_len = 0;
        }

        while (index < bytes.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return error.InvalidUtf8;
            if (bytes.len - index < sequence_len) {
                const remaining = bytes[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            _ = display_width.decodeUtf8Sequence(bytes[index .. index + sequence_len]) catch return error.InvalidUtf8;
            index += sequence_len;
        }
    }

    pub fn finish(self: *IncrementalUtf8Validator) error{InvalidUtf8}!void {
        if (self.pending_len != 0) return error.InvalidUtf8;
    }
};

pub const EncodedPathTail = struct {
    bytes: []u8,
    basename_start: usize,
    source_truncated: bool,

    pub fn deinit(self: *EncodedPathTail, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

pub fn encodeTerminalSafePathTail(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{ OutOfMemory, PathBasenameTooLong }!EncodedPathTail {
    const basename = std.Io.Dir.path.basename(raw);
    if (basename.len == 0) return error.PathBasenameTooLong;
    const basename_source_start = raw.len - basename.len;

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(alloc);
    var boundaries: std.ArrayList(usize) = .empty;
    defer boundaries.deinit(alloc);
    try boundaries.append(alloc, 0);

    var encoded_basename_start: ?usize = null;
    var source_index: usize = 0;
    while (source_index < raw.len) {
        if (source_index == basename_source_start) {
            encoded_basename_start = encoded.items.len;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, source_index, &token_buf);
        try encoded.appendSlice(alloc, token.bytes);
        source_index += token.source_len;
        try boundaries.append(alloc, encoded.items.len);
    }
    const basename_start = encoded_basename_start orelse
        return error.PathBasenameTooLong;
    const basename_bytes = encoded.items.len - basename_start;
    if (basename_bytes > max_encoded_bytes) return error.PathBasenameTooLong;

    if (encoded.items.len <= max_encoded_bytes) {
        return .{
            .bytes = try encoded.toOwnedSlice(alloc),
            .basename_start = basename_start,
            .source_truncated = false,
        };
    }

    const marker = "…";
    if (marker.len + basename_bytes > max_encoded_bytes) {
        return error.PathBasenameTooLong;
    }
    const suffix_budget = max_encoded_bytes - marker.len;
    var suffix_start: ?usize = null;
    for (boundaries.items) |boundary| {
        if (encoded.items.len - boundary <= suffix_budget) {
            suffix_start = boundary;
            break;
        }
    }
    const start = suffix_start orelse return error.PathBasenameTooLong;
    if (start > basename_start) return error.PathBasenameTooLong;

    const output = try alloc.alloc(
        u8,
        marker.len + encoded.items.len - start,
    );
    @memcpy(output[0..marker.len], marker);
    @memcpy(output[marker.len..], encoded.items[start..]);
    return .{
        .bytes = output,
        .basename_start = marker.len + basename_start - start,
        .source_truncated = true,
    };
}

pub fn suffixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width = display_width.visibleWidth(encoded);
    if (width <= max_width) return encoded;

    var start: usize = 0;
    while (start < encoded.len and width > max_width) {
        const token_len = terminalSafeEncodedTokenLen(encoded[start..]);
        const token = encoded[start .. start + token_len];
        width -|= display_width.visibleWidth(token);
        start += token_len;
    }
    return encoded[start..];
}

pub fn prefixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width: usize = 0;
    var end: usize = 0;
    while (end < encoded.len) {
        const token_len = terminalSafeEncodedTokenLen(encoded[end..]);
        const token_end = @min(encoded.len, end + token_len);
        const token = encoded[end..token_end];
        const token_width = display_width.visibleWidth(token);
        if (width + token_width > max_width) break;
        width += token_width;
        end = token_end;
    }
    return encoded[0..end];
}

fn terminalSafeEncodedTokenLen(encoded: []const u8) usize {
    if (encoded.len >= 4 and
        encoded[0] == '\\' and
        encoded[1] == 'x' and
        std.ascii.isHex(encoded[2]) and
        std.ascii.isHex(encoded[3]))
    {
        return 4;
    }
    if (encoded.len >= 5 and
        encoded[0] == '\\' and
        encoded[1] == 'u' and
        encoded[2] == '{')
    {
        var index: usize = 3;
        var saw_hex = false;
        while (index < encoded.len and index < 12) : (index += 1) {
            if (encoded[index] == '}') {
                if (saw_hex) return index + 1;
                break;
            }
            if (!std.ascii.isHex(encoded[index])) break;
            saw_hex = true;
        }
    }
    return @min(
        encoded.len,
        std.unicode.utf8ByteSequenceLength(encoded[0]) catch 1,
    );
}

pub fn encodeTerminalSafe(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    const marker = "...";
    const marker_len = @min(marker.len, max_encoded_bytes);
    const content_limit = max_encoded_bytes - marker_len;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);

    var marker_boundary: usize = 0;
    var truncated = false;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        const next_len = std.math.add(usize, bytes.items.len, token.bytes.len) catch {
            truncated = true;
            break;
        };
        if (next_len > max_encoded_bytes) {
            truncated = true;
            break;
        }
        try bytes.appendSlice(alloc, token.bytes);
        index += token.source_len;
        if (next_len <= content_limit) marker_boundary = next_len;
    }
    if (truncated) {
        bytes.items.len = marker_boundary;
        try bytes.appendSlice(alloc, marker[0..marker_len]);
    }
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

/// Like `encodeTerminalSafe`, but first flattens every run of ASCII
/// whitespace (including line breaks and tabs) into a single space and trims
/// the ends, so multi-line human-readable text stays readable inside a
/// one-line summary. Non-whitespace control bytes and invalid UTF-8 still get
/// visible `\xNN` escapes.
pub fn encodeTerminalSafeInline(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    var flattened: std.ArrayList(u8) = .empty;
    defer flattened.deinit(alloc);
    var pending_space = false;
    for (raw) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = flattened.items.len > 0;
            continue;
        }
        if (pending_space) {
            try flattened.append(alloc, ' ');
            pending_space = false;
        }
        try flattened.append(alloc, byte);
    }
    return encodeTerminalSafe(alloc, flattened.items, max_encoded_bytes);
}

/// `raw` as a `{f}` format argument, written with the visible escapes
/// `encodeTerminalSafe` uses, without allocating or shortening it. Messages
/// use it to quote a word from the command line, the environment, or a file,
/// so the terminal shows the word instead of acting on its escape sequences.
pub fn terminalSafe(raw: []const u8) TerminalSafe {
    return .{ .raw = raw };
}

const TerminalSafe = struct {
    raw: []const u8,

    pub fn format(self: TerminalSafe, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var index: usize = 0;
        while (index < self.raw.len) {
            var token_buf: [12]u8 = undefined;
            const token = terminalSafeToken(self.raw, index, &token_buf);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

test "terminalSafe writes what encodeTerminalSafe returns" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "plain --model", "dark\x1b]0;owned\x07\x1b[2J", "tab\there\r\n", "caf\xc3\xa9 \xff\xfe", "\x7f\xc2\x9b" }) |raw| {
        var encoded = try encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
        defer encoded.deinit(alloc);
        const formatted = try alloc.print("{f}", .{terminalSafe(raw)});
        defer alloc.free(formatted);
        try std.testing.expectEqualStrings(encoded.bytes, formatted);
        try std.testing.expect(isTerminalSafe(formatted));
    }
}

/// Appends one line of file text ready to draw. Tabs stay, since they only
/// move along the row, and a trailing carriage return from a CRLF line ending
/// is dropped. Every other control byte, C1 control, and invalid UTF-8 byte
/// becomes the visible escape `encodeTerminalSafe` writes, so the terminal
/// never acts on the file's own sequences.
pub fn appendTerminalSafeLine(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] == '\t') {
            try out.append(alloc, '\t');
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(line, index, &token_buf);
        try out.appendSlice(alloc, token.bytes);
        index += token.source_len;
    }
}

/// A copy of `raw` that is valid UTF-8. Each byte outside a valid sequence
/// becomes the `\xNN` escape `encodeTerminalSafe` writes for it; everything
/// else, control bytes included, is kept for the renderer to handle. Caller
/// owns the result.
pub fn dupeValidUtf8(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return alloc.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len = validUtf8SequenceLength(raw, index) orelse {
            var buf: [12]u8 = undefined;
            try out.appendSlice(alloc, writeByteEscape(&buf, raw[index]));
            index += 1;
            continue;
        };
        try out.appendSlice(alloc, raw[index .. index + sequence_len]);
        index += sequence_len;
    }
    return out.toOwnedSlice(alloc);
}

/// The length of the valid UTF-8 sequence at `index`, or null when the byte
/// there does not start one, by the same rule `terminalSafeToken` applies.
fn validUtf8SequenceLength(raw: []const u8, index: usize) ?usize {
    if (raw[index] < 0x80) return 1;
    const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch return null;
    if (index + sequence_len > raw.len) return null;
    _ = display_width.decodeUtf8Sequence(raw[index .. index + sequence_len]) catch return null;
    return sequence_len;
}

/// Returns true when `raw` is valid printable terminal text and
/// `encodeTerminalSafe` would preserve it byte-for-byte.
pub fn isTerminalSafe(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

/// Returns true when `url` can be an OSC 8 link target as it is: printable
/// ASCII with no space, so nothing in it can end the sequence. Show any other
/// address as text instead.
pub fn isLinkTarget(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

test "a link target is printable ASCII with no space" {
    try std.testing.expect(isLinkTarget("https://mcp.example.com/authorize?state=a%20b&x=1#y"));
    for ([_][]const u8{ "", "https://h/a b", "https://h/a\x1b\\\x1b]8;;evil", "https://h/a\x07", "https://h/\xc3\xa9", "https://h/\x7f" }) |odd| {
        try std.testing.expect(!isLinkTarget(odd));
    }
}

pub fn terminalSafeVisibleWidth(raw: []const u8) usize {
    var width: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        width += display_width.visibleWidth(token.bytes);
        index += token.source_len;
    }
    return width;
}

pub fn clippedLabel(buf: []u8, text: []const u8, max_len: usize) []const u8 {
    if (buf.len == 0 or max_len == 0) return "";
    if (display_width.visibleWidth(text) <= max_len) return text;

    const keep_limit = if (max_len > 3) max_len - 3 else 0;
    const prefix = display_width.prefixByWidth(text, keep_limit);
    const keep = @min(prefix.len, buf.len);
    if (keep == 0) return display_width.prefixByWidth(text, max_len);

    @memcpy(buf[0..keep], prefix[0..keep]);
    if (keep + 3 <= buf.len) {
        @memcpy(buf[keep .. keep + 3], "...");
        return buf[0 .. keep + 3];
    }
    return buf[0..keep];
}

pub fn sanitizeModelText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (isModelSafeText(text)) return text;
    return arena.print("binary or non-utf8 tool output omitted ({d} bytes)", .{text.len});
}

pub fn maskSecrets(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var modified = false;
    var i: usize = 0;
    while (i < text.len) {
        if (findSecretSpan(text, i)) |span| {
            modified = true;
            try out.writer.writeAll(text[i..span.prefix_end]);
            try out.writer.writeAll("[redacted]");
            debug_trace.logf("core", "secret redacted kind={s} bytes={d}", .{ span.kind, span.value_len });
            i = span.prefix_end + span.value_len;
        } else {
            try out.writer.writeByte(text[i]);
            i += 1;
        }
    }
    if (!modified) return text;
    return try out.toOwnedSlice();
}

/// The fixed-buffer secret masking chain the crash handler uses. It allocates
/// nothing, takes no lock, and logs nothing, so a panic or signal handler may
/// call it in any thread and any state. It finds the same secrets as the
/// allocating `maskSecrets` above, through the same `findSecretSpan` rules.
/// The text that replaces each secret span in masked output.
pub const redaction_marker = "[redacted]";

/// `maskSecrets` for fixed buffers, as `maskSecretsCutShortInto` uses it. It
/// writes the masked `text` into `out` and returns the part that was written.
/// It allocates nothing, takes no lock, and logs nothing, so the crash handler
/// may call it.
///
/// The result is always a prefix of what `maskSecrets` returns. A marker is
/// written whole or not at all, so none is cut, and no secret byte is written.
/// Only the start of a new secret is limited: one that starts past the room left
/// in `out` could never be written, so it is not searched for. `findSecretSpan`
/// still reads all of `text`, so a secret that starts inside `out` and runs past
/// its end is matched whole.
fn maskSecretsInto(out: []u8, text: []const u8) []const u8 {
    return maskSecretsIntoScan(out, text).masked;
}

/// What `maskSecretsIntoScan` wrote, how far its span search read in `text`,
/// and whether what it wrote is all of what `maskSecrets` returns.
const IntoScan = struct { masked: []const u8, searched_to: usize, whole: bool = false };

/// `maskSecretsInto`, which also reports how far the span search read. A test
/// uses `searched_to` to pin the bound: the search never reads past the room
/// left in `out` for a new secret.
fn maskSecretsIntoScan(out: []u8, text: []const u8) IntoScan {
    var spans: SecretSpans = .{ .text = text };
    var used: usize = 0;
    var written: usize = 0;
    while (out.len > used) {
        const limit = written + (out.len - used);
        const span = spans.nextBefore(limit) orelse {
            const whole = copyPrefixInto(out, &used, text[written..]);
            return .{ .masked = out[0..used], .searched_to = spans.at, .whole = whole };
        };
        if (!copyPrefixInto(out, &used, text[written..span.prefix_end])) break;
        if (out.len - used < redaction_marker.len) break;
        @memcpy(out[used..][0..redaction_marker.len], redaction_marker);
        used += redaction_marker.len;
        written = span.prefix_end + span.value_len;
    }
    return .{ .masked = out[0..used], .searched_to = spans.at };
}

/// Copies as much of `bytes` as fits in `out` after `used`, and returns whether
/// all of it fit.
fn copyPrefixInto(out: []u8, used: *usize, bytes: []const u8) bool {
    const n = @min(bytes.len, out.len - used.*);
    @memcpy(out[used.*..][0..n], bytes[0..n]);
    used.* += n;
    return n == bytes.len;
}

/// Fails when `written` holds the first six bytes of `body`, a fragment that a
/// secret with that body would leave behind.
fn expectNoSecretBody(written: []const u8, body: []const u8) !void {
    var start: usize = 0;
    while (start + 6 <= body.len) : (start += 1) {
        if (std.mem.find(u8, written, body[start..][0..6]) != null) return error.SecretLeaked;
    }
}

/// Fake secret shapes for the `maskSecretsInto` tests. Each body is the part of
/// the token that a leak would show.
const FakeSecret = struct { token: []const u8, body: []const u8 };

const fake_secrets = [_]FakeSecret{
    .{ .token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    .{ .token = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    .{ .token = "AKIA0123456789ABCDEF", .body = "0123456789ABCDEF" },
    .{ .token = "Bearer ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
};

/// Whether `c` can be part of a run of secret bytes. Keys and tokens are
/// runs of letters, digits, `-`, `_`, and `.`, and an assignment's value
/// can also hold symbols such as `/`, `+`, and `=`. Whitespace, quotes, and
/// the brackets and separators of JSON and shell text end every such run,
/// and so do bytes that are not ASCII, which no key or token holds.
fn inSecretRun(c: u8) bool {
    return secret_run_bytes[c];
}

/// `inSecretRun` for each byte, looked up rather than tested, since masking
/// asks it for every byte of a long run.
const secret_run_bytes: [256]bool = blk: {
    var table: [256]bool = undefined;
    for (&table, 0..) |*entry, byte| {
        const c: u8 = @intCast(byte);
        entry.* = c < 0x80 and !std.ascii.isWhitespace(c) and switch (c) {
            '"', '\'', '`', '\\', ',', ';', '(', ')', '[', ']', '{', '}', '<', '>', '|' => false,
            else => true,
        };
    }
    break :blk table;
};

/// How far back from a cut marker `maskSecretsCutShortInto` looks for the start
/// of a secret: longer than any key or token `maskSecrets` needs whole.
const max_cut_short_secret_len = 512;

/// How many bytes each cut marker takes: `...`, and `…` in UTF-8.
const cut_marker_bytes = 3;

/// How far past the start of a secret that a cut marker cut short its marker
/// can end: `CutShortSpans` looks no further back than this from a marker.
const cut_short_reach_bytes = max_cut_short_secret_len + cut_marker_bytes;

/// The fixed-buffer cut-short mask for the crash handler: the start
/// of what it returns for `text`, at most `len` bytes, in `out`. It allocates
/// nothing, takes no lock, and logs nothing. A marker is written whole or not
/// at all, and no byte of a secret it masks is written, also when a cut marker
/// that ends one lies past the bytes it keeps: it masks `text` with
/// `cut_short_reach_bytes` bytes more, and of a start that it did not mask
/// whole it writes only the bytes that it read that far past.
pub fn maskSecretsCutShortInto(comptime len: usize, out: *[len]u8, text: []const u8) []const u8 {
    var masked_buf: [len + cut_short_reach_bytes]u8 = undefined;
    const scan = maskSecretsIntoScan(&masked_buf, text);
    const readable_end = if (scan.whole) scan.masked.len else scan.masked.len -| cut_short_reach_bytes;
    var spans: CutShortSpans = .{ .text = scan.masked };
    var used: usize = 0;
    var copied: usize = 0;
    while (spans.next()) |span| {
        if (span.start >= readable_end) break;
        if (!copyPrefixInto(out, &used, scan.masked[copied..span.start])) return out[0..used];
        if (out.len - used < redaction_marker.len) return out[0..used];
        @memcpy(out[used..][0..redaction_marker.len], redaction_marker);
        used += redaction_marker.len;
        copied = span.end;
    }
    if (copied < readable_end) _ = copyPrefixInto(out, &used, scan.masked[copied..readable_end]);
    return out[0..used];
}

/// The spans of masked text that the cut-marker pass replaces, in order:
/// each from the start of a secret that a cut marker cut short to the marker.
const CutShortSpans = struct {
    text: []const u8,
    at: usize = 0,
    last_marker_end: usize = 0,

    fn next(self: *CutShortSpans) ?struct { start: usize, end: usize } {
        const text = self.text;
        while (self.at < text.len) {
            const marker = self.at;
            if (!std.mem.startsWith(u8, text[marker..], "...") and !std.mem.startsWith(u8, text[marker..], "\u{2026}")) {
                self.at += 1;
                continue;
            }
            const floor = @max(self.last_marker_end, marker -| max_cut_short_secret_len);
            const found = cutShortSecretStart(text, floor, marker);
            self.at = marker + cut_marker_bytes;
            while (self.at < text.len and text[self.at] == '.') self.at += 1;
            self.last_marker_end = self.at;
            if (found) |start| return .{ .start = start, .end = marker };
        }
        return null;
    }
};

/// Where a secret that a cut marker at `end` cut short starts, or null. It
/// looks no further back than `floor`.
fn cutShortSecretStart(text: []const u8, floor: usize, end: usize) ?usize {
    var word_start = end;
    while (word_start > floor and !std.ascii.isWhitespace(text[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, text[word_start..end], "://")) |relative| {
        const credential_start = word_start + relative + 3;
        const authority = text[credential_start..end];
        if (std.mem.findAny(u8, authority, "/?#@") == null and std.mem.findScalar(u8, authority, ':') != null) return credential_start;
    }
    var run_start = end;
    while (run_start > floor and inSecretRun(text[run_start - 1])) run_start -= 1;
    if (run_start == end) return null;
    const bearer = "Bearer ";
    if (run_start >= floor + bearer.len and std.mem.eql(u8, text[run_start - bearer.len .. run_start], bearer)) return run_start;
    var earliest: ?usize = null;
    for (token_prefixes) |prefix| {
        var search = run_start;
        while (std.mem.find(u8, text[search..end], prefix)) |relative| {
            const at = search + relative;
            if (at == run_start or startsToken(text, at)) {
                if (earliest == null or at < earliest.?) earliest = at;
                break;
            }
            search = at + 1;
        }
    }
    return earliest;
}

/// Whether a key or token can start at `start`: it starts the text, or the
/// character before it is not a token byte, as a byte or spelled out
/// (`spelledCharEndingAt`), or a terminal escape sequence ends there, as
/// `\x1b[1m` does before a styled key, though its last byte is a letter.
fn startsToken(text: []const u8, start: usize) bool {
    if (start == 0 or !isTokenChar(text[start - 1])) return true;
    if (spelledCharEndingAt(text, start)) |spelled| {
        if (spelled.char > 0x7f or !isTokenChar(@intCast(spelled.char))) return true;
    }
    return escapeSequenceEndsAt(text, start);
}

/// Whether a terminal escape sequence ends right before `end`
/// (`escapeSequenceStart`).
inline fn escapeSequenceEndsAt(text: []const u8, end: usize) bool {
    return escapeSequenceStart(text, end) != null;
}

/// Where the terminal escape sequence that ends right before `end` starts,
/// or null when none ends there (ECMA-48): `ESC`, intermediate bytes (0x20
/// to 0x2f), and a final byte (0x30 to 0x7e), such as `ESC 7`, `ESC ( B`,
/// or `ESC ( 0`; or a control sequence, `ESC [` or C1 CSI, then parameter
/// and intermediate bytes (0x20 to 0x3f), then a final byte (0x40 to 0x7e).
/// `ESC` then a parameter byte is a whole sequence, so in `ESC 7 X` the `X`
/// is text. Each walk back covers only the bytes its kind allows before a
/// final byte, and a final byte is not one of them, so no two starts' walks
/// cover the same byte: the checks of a text's starts stay linear. `ESC`
/// and C1 CSI may also be spelled out (`controlStart`).
fn escapeSequenceStart(text: []const u8, end: usize) ?usize {
    if (end < 2) return null;
    const final = text[end - 1];
    if (final < 0x30 or final > 0x7e) return null;
    if (!before_escape_final[text[end - 2]]) return null;
    var at = end - 1;
    while (at > 0 and text[at - 1] >= 0x20 and text[at - 1] <= 0x2f) at -= 1;
    if (controlStart(text, at, esc)) |start| return start;
    if (final < 0x40) return null;
    at = end - 1;
    while (at > 0 and text[at - 1] >= 0x20 and text[at - 1] <= 0x3f) at -= 1;
    if (at == 0) return null;
    if (controlStart(text, at, c1_csi)) |start| return start;
    if (text[at - 1] == '[') return controlStart(text, at - 1, esc);
    return null;
}

/// The bytes that can stand right before an escape sequence's final byte:
/// an intermediate or parameter byte (0x20 to 0x3f), `ESC`, C1 CSI, the `[`
/// of `ESC [`, and the last byte of a spelled `ESC` or C1 CSI, a `b`, a `B`,
/// or a `}` (`spelledCharEndingAt`). Masking asks `escapeSequenceStart` at
/// most bytes inside a word, whose letters are almost none of these, so one
/// lookup ends most asks.
const before_escape_final: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for (0x20..0x40) |byte| table[byte] = true;
    for ([_]u8{ esc, c1_csi, '[', 'b', 'B', '}' }) |byte| table[byte] = true;
    break :blk table;
};

const esc: u8 = 0x1b;

/// C1 CSI. Its byte is also the last byte of its UTF-8 form.
const c1_csi: u8 = 0x9b;

/// Where the control character `control` that ends right before `end`
/// starts: its byte, or its spelling (`spelledCharEndingAt`). The byte of C1
/// CSI counts only at the start, after ASCII, or as the last byte of its
/// UTF-8 form `C2 9B`: after any other byte it ends a UTF-8 character, such
/// as `ś` (`C5 9B`), not a control (RFC 3629).
fn controlStart(text: []const u8, end: usize, control: u8) ?usize {
    if (end == 0) return null;
    if (text[end - 1] == control) {
        if (control != c1_csi or end == 1 or text[end - 2] < 0x80) return end - 1;
        return if (text[end - 2] == 0xc2) end - 2 else null;
    }
    // Each spelling of `ESC` (0x1b) or C1 CSI (0x9b) ends in the hex digit
    // `b` or in `}`, so one byte rules out most ends.
    if (std.ascii.toLower(text[end - 1]) != 'b' and text[end - 1] != '}') return null;
    const spelled = spelledCharEndingAt(text, end) orelse return null;
    return if (spelled.char == control) end - spelled.len else null;
}

/// A character spelled out in text: the character, and how many bytes spell it.
const SpelledChar = struct { char: u21, len: usize };

/// The character that a spelling which ends right before `end` stands for,
/// and the spelling's length, or null. A JSON string, such as a provider's error body that a
/// StopFailure hook gets, spells one as `\n`, `\t`, `\r`, `\f`, `\b`, or
/// `\uXXXX` (RFC 8259 section 7), and fx's terminal-safe text as `\xHH` or
/// `\u{H...}` (`encodeTerminalSafe`); `u` and `x` match in any case. An
/// escaped backslash before the spelling is not ruled out: the reading errs
/// toward masking, and terminal-safe text leaves a backslash unescaped, so
/// counting them could not tell the two apart. It reads at most
/// `max_braced_hex_digits` and 4 bytes back, so the checks of a text's
/// starts stay linear.
fn spelledCharEndingAt(text: []const u8, end: usize) ?SpelledChar {
    if (end >= 2 and text[end - 2] == '\\') {
        const char: ?u21 = switch (text[end - 1]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0c,
            'b' => 0x08,
            else => null,
        };
        if (char) |found| return .{ .char = found, .len = 2 };
    }
    if (end >= 4 and text[end - 4] == '\\' and std.ascii.toLower(text[end - 3]) == 'x') {
        if (parseHexChar(text[end - 2 .. end])) |char| return .{ .char = char, .len = 4 };
    }
    if (end >= 6 and text[end - 6] == '\\' and std.ascii.toLower(text[end - 5]) == 'u') {
        if (parseHexChar(text[end - 4 .. end])) |char| return .{ .char = char, .len = 6 };
    }
    if (end >= 5 and text[end - 1] == '}') {
        var digits_start = end - 1;
        while (digits_start > 0 and end - 1 - digits_start < max_braced_hex_digits and std.ascii.isHex(text[digits_start - 1])) digits_start -= 1;
        if (digits_start >= 3 and text[digits_start - 1] == '{' and std.ascii.toLower(text[digits_start - 2]) == 'u' and text[digits_start - 3] == '\\') {
            const char = parseHexChar(text[digits_start .. end - 1]) orelse return null;
            return .{ .char = char, .len = end - (digits_start - 3) };
        }
    }
    return null;
}

/// The most hex digits a braced spelling holds, as `terminalSafeEncodedTokenLen` reads one.
const max_braced_hex_digits = 8;

/// The character that `digits` stand for, or null when one is not a hex
/// digit or the number is no character.
fn parseHexChar(digits: []const u8) ?u21 {
    if (digits.len == 0) return null;
    for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
    return std.fmt.parseInt(u21, digits, 16) catch null;
}

/// The secret spans of a text in order, as `findSecretSpan` finds them, for
/// the fixed-buffer masking walk. It finds the same secrets as `maskSecrets`,
/// which walks `findSecretSpan` byte by byte. A caller writes or keeps the
/// bytes between spans itself. It allocates nothing, takes no lock, and logs
/// nothing, so the crash handler may use it.
const SecretSpans = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *SecretSpans) ?SecretSpan {
        return self.nextBefore(self.text.len);
    }

    /// The next span whose secret starts before `limit`. Only the starts are
    /// limited: the rules read the whole text, so a span that starts before
    /// `limit` and runs past it is returned whole.
    fn nextBefore(self: *SecretSpans, limit: usize) ?SecretSpan {
        const end = @min(limit, self.text.len);
        while (self.at < end) {
            if (findSecretSpan(self.text, self.at)) |span| {
                self.at = span.prefix_end + span.value_len;
                return span;
            }
            self.at += 1;
        }
        return null;
    }
};

/// The token starts `cutShortSecretStart` looks for: the prefixes
/// `matchesInlineKey`, `matchesGithubToken`, and `matchesAwsAccessKey` mask,
/// without `Bearer `, which holds a space and is checked on its own.
const inline_key_prefixes = [_][]const u8{ "sk-", "sk_live_", "pk_live_", "github_pat_", "xoxb-", "xoxp-" };
const github_token_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" };
const aws_key_prefixes = [_][]const u8{ "AKIA", "ASIA", "AIDA", "AGPA", "AROA", "ANPA" };
const token_prefixes = inline_key_prefixes ++ github_token_prefixes ++ aws_key_prefixes;

test "maskSecretsInto matches maskSecrets for every secret kind when the buffer is large enough" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const inputs = [_][]const u8{
        "run AI_GATEWAY_API_KEY=abcdefghijklmnop now",
        "key sk-abcdefghijklmnopqrstuvwxyz123456 end",
        "token ghp_" ++ repeat("A", 36) ++ " end",
        "token gho_" ++ repeat("a", 36) ++ " end",
        "pat github_pat_abcdefghijklmnopqrstuvwxyz1234 end",
        "bot xoxb-1234567890abcdefghij end",
        "aws AKIA0123456789ABCDEF done",
        "curl -H \"Authorization: Bearer " ++ repeat("t", 40) ++ "\" end",
        "clone https://fxuser:fakepass123@example.com/repo.git now",
        "API_KEY=abcdefghijklmnop and TOKEN=zyxwvutsrqponmlk",
        "plain words with no secret at all",
    };
    var buf: [1024]u8 = undefined;
    var masked_count: usize = 0;
    for (inputs) |input| {
        const want = try maskSecrets(arena_state.allocator(), input);
        const got = maskSecretsInto(&buf, input);
        try std.testing.expectEqualStrings(want, got);
        if (!std.mem.eql(u8, want, input)) masked_count += 1;
    }
    try std.testing.expectEqual(inputs.len - 1, masked_count);
}

test "maskSecretsInto writes no secret byte for a secret at any offset near the buffer end" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input: [640]u8 = undefined;
    var buf: [512]u8 = undefined;
    for (fake_secrets) |secret| {
        for (470..531) |offset| {
            @memset(&input, 'a');
            input[offset - 1] = ' ';
            @memcpy(input[offset..][0..secret.token.len], secret.token);
            input[offset + secret.token.len] = ' ';
            const got = maskSecretsInto(&buf, &input);
            const want = try maskSecrets(arena_state.allocator(), &input);
            try std.testing.expect(std.mem.find(u8, want, redaction_marker) != null);
            try std.testing.expect(std.mem.startsWith(u8, want, got));
            try expectNoSecretBody(got, secret.body);
        }
    }
}

test "maskSecretsInto stops its secret search at the buffer end, even on a huge text" {
    var text: [64 * 1024 + 4096]u8 = undefined;
    for (&text, 0..) |*byte, index| byte.* = if (index % 6 == 5) ' ' else 'w';
    const secret = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    @memcpy(text[60_000..][0..secret.len], secret);
    var buf: [512]u8 = undefined;
    const scan = maskSecretsIntoScan(&buf, &text);
    try std.testing.expectEqualSlices(u8, text[0..512], scan.masked);
    // The search stopped at the buffer end and never reached the secret at 60000.
    try std.testing.expectEqual(buf.len, scan.searched_to);
}

test "maskSecretsInto writes the marker whole or not at all at the buffer end" {
    const token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const input = "xxxxx " ++ token;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("xxxxx [redacted]", maskSecretsInto(buf[0..16], input));
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsInto(buf[0..15], input));
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsInto(buf[0..6], input));
    try std.testing.expectEqualStrings("xxxxx", maskSecretsInto(buf[0..5], input));
    try std.testing.expectEqualStrings("xxxx", maskSecretsInto(buf[0..4], input));
    try std.testing.expectEqualStrings("", maskSecretsInto(buf[0..0], input));
    try std.testing.expectEqualStrings("[redacted]", maskSecretsInto(buf[0..10], token));
    try std.testing.expectEqualStrings("", maskSecretsInto(buf[0..9], token));
}

test "maskSecretsInto output is a prefix of maskSecrets with no secret body at every buffer size" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input: [128]u8 = undefined;
    var buf: [128]u8 = undefined;
    for (fake_secrets) |secret| {
        for (0..42) |lead| {
            @memset(&input, 'a');
            input[lead] = ' ';
            const token_end = lead + 1 + secret.token.len;
            @memcpy(input[lead + 1 ..][0..secret.token.len], secret.token);
            const tail = " tail words";
            @memcpy(input[token_end..][0..tail.len], tail);
            const text = input[0 .. token_end + tail.len];
            const want = try maskSecrets(arena_state.allocator(), text);
            for (0..text.len + 1) |size| {
                const got = maskSecretsInto(buf[0..size], text);
                try std.testing.expect(got.len <= size);
                try std.testing.expect(std.mem.startsWith(u8, want, got));
                try expectNoSecretBody(got, secret.body);
                if (std.mem.find(u8, got, "[") != null) {
                    try std.testing.expect(std.mem.find(u8, got, redaction_marker) != null);
                }
            }
        }
    }
}

test "maskSecretsCutShortInto masks a key that a cut marker ends" {
    var buf: [513]u8 = undefined;
    const got = maskSecretsCutShortInto(buf.len, &buf, "label Running ghp_SplitValue123456... and \x1b(0sk-proj-abc\u{2026}");
    try std.testing.expect(std.mem.find(u8, got, "SplitValue") == null);
    try std.testing.expect(std.mem.find(u8, got, "sk-proj") == null);
    try std.testing.expect(std.mem.find(u8, got, "Running [redacted]...") != null);
}

test "maskSecretsCutShortInto keeps no secret byte when a secret crosses the cut" {
    var buf: [513]u8 = undefined;
    const Shape = struct { token: []const u8, body: []const u8 };
    const shapes = [_]Shape{
        .{ .token = "sk-" ++ repeat("C", 36), .body = repeat("C", 36) },
        .{ .token = "ghp_" ++ repeat("d", 36), .body = repeat("d", 36) },
    };
    for (shapes) |shape| {
        var msg: [640]u8 = undefined;
        for (490..513) |offset| {
            @memset(&msg, 'a');
            msg[offset - 1] = ' ';
            @memcpy(msg[offset..][0..shape.token.len], shape.token);
            const got = maskSecretsCutShortInto(buf.len, &buf, &msg);
            try expectNoSecretBody(got, shape.body);
        }
    }
}

test "maskSecretsCutShortInto keeps a short clean message whole" {
    var buf: [513]u8 = undefined;
    const got = maskSecretsCutShortInto(buf.len, &buf, "plain words, no secret");
    try std.testing.expectEqualStrings("plain words, no secret", got);
}

pub fn redactUrlForDisplay(alloc: std.mem.Allocator, raw_url: []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    const scheme_end = std.mem.find(u8, raw_url, "://");
    var query_search_start: usize = 0;
    if (scheme_end) |end| {
        const authority_start = end + "://".len;
        const authority_end = firstDelimiter(raw_url, authority_start, "/?#");
        if (std.mem.findScalar(u8, raw_url[authority_start..authority_end], '@')) |at| {
            out.writer.writeAll(raw_url[0..authority_start]) catch return error.OutOfMemory;
            out.writer.writeAll("[redacted]@") catch return error.OutOfMemory;
            out.writer.writeAll(raw_url[authority_start + at + 1 .. authority_end]) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll(raw_url[0..authority_end]) catch return error.OutOfMemory;
        }
        query_search_start = authority_end;
    }

    if (scheme_end == null) query_search_start = 0;
    const query_marker = std.mem.findScalarPos(u8, raw_url, query_search_start, '?') orelse {
        if (scheme_end == null) {
            out.writer.writeAll(raw_url) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll(raw_url[query_search_start..]) catch return error.OutOfMemory;
        }
        return out.toOwnedSlice() catch return error.OutOfMemory;
    };
    if (scheme_end == null) {
        out.writer.writeAll(raw_url[0 .. query_marker + 1]) catch return error.OutOfMemory;
    } else {
        out.writer.writeAll(raw_url[query_search_start .. query_marker + 1]) catch return error.OutOfMemory;
    }

    const query_end = std.mem.findScalarPos(u8, raw_url, query_marker + 1, '#') orelse raw_url.len;
    var segment_start = query_marker + 1;
    while (segment_start < query_end) {
        const segment_end = std.mem.findScalarPos(u8, raw_url, segment_start, '&') orelse query_end;
        const equals = std.mem.findScalarPos(u8, raw_url, segment_start, '=') orelse segment_end;
        out.writer.writeAll(raw_url[segment_start..equals]) catch return error.OutOfMemory;
        if (equals < segment_end) {
            out.writer.writeByte('=') catch return error.OutOfMemory;
            if (sensitiveUrlQueryKey(raw_url[segment_start..equals])) {
                out.writer.writeAll("[redacted]") catch return error.OutOfMemory;
            } else {
                out.writer.writeAll(raw_url[equals + 1 .. segment_end]) catch return error.OutOfMemory;
            }
        }
        if (segment_end < query_end) out.writer.writeByte('&') catch return error.OutOfMemory;
        segment_start = segment_end + 1;
    }
    out.writer.writeAll(raw_url[query_end..]) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub fn sanitizeAssistantText(text: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return trimmed;

    const first_break = std.mem.findScalar(u8, trimmed, '\n') orelse return trimmed;
    const first_line = std.mem.trim(u8, trimmed[0..first_break], " \r\n\t");

    const is_intro = containsIgnoreCase(first_line, "i'm fx") or
        containsIgnoreCase(first_line, "i am fx") or
        containsIgnoreCase(first_line, "local coding assistant");
    if (!is_intro) return trimmed;

    trimmed = std.mem.trimStart(u8, trimmed[first_break + 1 ..], " \r\n\t");
    return trimmed;
}

const SecretSpan = struct {
    prefix_end: usize,
    value_len: usize,
    kind: []const u8,
};

const TerminalSafeToken = struct {
    source_len: usize,
    bytes: []const u8,
};

fn terminalSafeToken(raw: []const u8, index: usize, buf: *[12]u8) TerminalSafeToken {
    const byte = raw[index];
    if (byte < 0x20 or byte == 0x7f) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }
    if (byte < 0x80) {
        return .{ .source_len = 1, .bytes = raw[index .. index + 1] };
    }

    const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    if (index + sequence_len > raw.len) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }

    const sequence = raw[index .. index + sequence_len];
    const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    if (isNonPrintingCodepoint(codepoint)) {
        return .{ .source_len = sequence_len, .bytes = writeCodepointEscape(buf, codepoint) };
    }
    return .{ .source_len = sequence_len, .bytes = sequence };
}

fn writeTerminalSafeToken(writer: *std.Io.Writer, raw: []const u8, index: usize) !void {
    var token_buf: [12]u8 = undefined;
    const token = terminalSafeToken(raw, index, &token_buf);
    try writer.writeAll(token.bytes);
}

fn writeByteEscape(buf: *[12]u8, byte: u8) []const u8 {
    buf[0] = '\\';
    buf[1] = 'x';
    const end = 2 + std.fmt.printInt(
        buf[2..],
        byte,
        16,
        .lower,
        .{ .width = 2, .fill = '0' },
    );
    return buf[0..end];
}

fn writeCodepointEscape(buf: *[12]u8, codepoint: u21) []const u8 {
    buf[0] = '\\';
    buf[1] = 'u';
    buf[2] = '{';
    const digit_end = 3 + std.fmt.printInt(
        buf[3 .. buf.len - 1],
        codepoint,
        16,
        .lower,
        .{ .width = 4, .fill = '0' },
    );
    buf[digit_end] = '}';
    return buf[0 .. digit_end + 1];
}

fn isNonPrintingCodepoint(codepoint: u21) bool {
    return (codepoint >= 0x80 and codepoint <= 0x9f) or
        (codepoint >= 0x200b and codepoint <= 0x200f) or
        (codepoint >= 0x2028 and codepoint <= 0x202e) or
        (codepoint >= 0x2060 and codepoint <= 0x206f) or
        codepoint == 0xfeff;
}

const secret_prefixes = [_][]const u8{
    "OPENAI_API_KEY=",
    "ANTHROPIC_API_KEY=",
    "AI_GATEWAY_API_KEY=",
    "VERCEL_OIDC_TOKEN=",
    "GITHUB_TOKEN=",
    "AWS_SECRET_ACCESS_KEY=",
    "DATABASE_URL=",
    "SECRET_KEY=",
    "API_KEY=",
    "TOKEN=",
    "PASSWORD=",
    "PRIVATE_KEY=",
};

fn findSecretSpan(text: []const u8, start: usize) ?SecretSpan {
    if (matchesBasicAuthUrl(text, start)) |span| return span;
    if (matchesAwsAccessKey(text, start)) |span| return span;
    if (matchesSensitiveAssignment(text, start)) |span| return span;
    for (secret_prefixes) |prefix| {
        if ((start == 0 or !isAssignmentKeyChar(text[start - 1])) and
            start + prefix.len < text.len and
            eqlIgnoreCase(text[start .. start + prefix.len], prefix))
        {
            const value_start = start + prefix.len;
            if (secretAssignmentValueSpan(text, start, value_start)) |value| {
                return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment" };
            }
        }
    }
    if (start + 3 < text.len) {
        if (matchesInlineKey(text, start)) |span| return span;
    }
    return null;
}

fn matchesInlineKey(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isTokenChar(text[start - 1])) return null;
    const prefixes = [_][]const u8{ "sk-", "sk_live_", "pk_live_", "github_pat_", "xoxb-", "xoxp-", "Bearer " };
    for (prefixes) |prefix| {
        if (start + prefix.len < text.len and std.mem.startsWith(u8, text[start..], prefix)) {
            var end = start + prefix.len;
            while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
            const total = end - start;
            if (total >= 16) return .{ .prefix_end = start, .value_len = total, .kind = "token" };
        }
    }
    if (matchesGithubToken(text, start)) |span| return span;
    return null;
}

fn matchesGithubToken(text: []const u8, start: usize) ?SecretSpan {
    if (start + 40 > text.len) return null;
    if (!(std.mem.startsWith(u8, text[start..], "ghp_") or
        std.mem.startsWith(u8, text[start..], "gho_") or
        std.mem.startsWith(u8, text[start..], "ghu_") or
        std.mem.startsWith(u8, text[start..], "ghs_") or
        std.mem.startsWith(u8, text[start..], "ghr_"))) return null;
    var end = start + 4;
    while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
    if (end - (start + 4) < 36) return null;
    return .{ .prefix_end = start, .value_len = end - start, .kind = "github_token" };
}

fn matchesAwsAccessKey(text: []const u8, start: usize) ?SecretSpan {
    const prefixes = [_][]const u8{ "AKIA", "ASIA", "AIDA", "AGPA", "AROA", "ANPA" };
    for (prefixes) |prefix| {
        if (start + 20 > text.len or !std.mem.startsWith(u8, text[start..], prefix)) continue;
        const candidate = text[start .. start + 20];
        for (candidate) |c| {
            if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return null;
        }
        if (start > 0 and isTokenChar(text[start - 1])) return null;
        if (start + 20 < text.len and isTokenChar(text[start + 20])) return null;
        return .{ .prefix_end = start, .value_len = 20, .kind = "aws_access_key" };
    }
    return null;
}

fn matchesBasicAuthUrl(text: []const u8, start: usize) ?SecretSpan {
    const prefix = "https://";
    if (!std.mem.startsWith(u8, text[start..], prefix)) return null;
    const credential_start = start + prefix.len;
    var i = credential_start;
    var colon: ?usize = null;
    while (i < text.len and text[i] != '\n' and text[i] != '\r' and !std.ascii.isWhitespace(text[i])) : (i += 1) {
        if (text[i] == '/' or text[i] == '?' or text[i] == '#') return null;
        if (text[i] == ':' and colon == null) colon = i;
        if (text[i] == '@') {
            if (colon != null and i > credential_start) {
                return .{ .prefix_end = credential_start, .value_len = i - credential_start, .kind = "url_credentials" };
            }
            return null;
        }
    }
    return null;
}

fn matchesSensitiveAssignment(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isAssignmentKeyChar(text[start - 1])) return null;
    if (!isAssignmentKeyChar(text[start])) return null;

    var eq = start;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) : (eq += 1) {}
    if (eq == start or eq >= text.len or text[eq] != '=') return null;
    const key = text[start..eq];
    if (!sensitiveAssignmentKey(key)) return null;

    const value_start = eq + 1;
    if (secretAssignmentValueSpan(text, start, value_start)) |value| {
        return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment" };
    }
    return null;
}

const AssignmentValueSpan = struct {
    prefix_end: usize,
    value_len: usize,
};

fn secretAssignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    const value = assignmentValueSpan(text, assignment_start, value_start) orelse return null;
    if (isPureSymbolicAssignment(text, assignment_start, value_start, value)) return null;
    return value;
}

fn isPureSymbolicAssignment(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
    value: AssignmentValueSpan,
) bool {
    if (text[value_start] == '\'') return false;
    if (!isPureShellVariableReference(
        text[value.prefix_end .. value.prefix_end + value.value_len],
    )) return false;
    const value_end = value.prefix_end + value.value_len;
    const outer_double_quoted = assignment_start > 0 and
        text[assignment_start - 1] == '"';
    if (text[value_start] != '"' and !outer_double_quoted) {
        return value_end == text.len or isShellWordBoundary(text, value_end);
    }

    const closing_quote = value_end;
    if (closing_quote >= text.len or text[closing_quote] != '"') return false;
    const next = closing_quote + 1;
    return next == text.len or isShellWordBoundary(text, next);
}

fn isShellWordBoundary(text: []const u8, index: usize) bool {
    return switch (text[index]) {
        ' ', '\t', '\n', ';', '&', '|', ')' => true,
        '<', '>' => index + 1 == text.len or text[index + 1] != '(',
        else => false,
    };
}

fn isPureShellVariableReference(value: []const u8) bool {
    if (value.len < 2 or value[0] != '$') return false;
    if (value[1] == '{') {
        if (value.len < 4 or value[value.len - 1] != '}') return false;
        return isShellVariableName(value[2 .. value.len - 1]);
    }
    return isShellVariableName(value[1..]);
}

fn isShellVariableName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) {
        return false;
    }
    for (value[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    }
    return true;
}

fn assignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    if (value_start >= text.len) return null;

    if (text[value_start] == '"' or text[value_start] == '\'') {
        const quote = text[value_start];
        const content_start = value_start + 1;
        var end = content_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and text[end] != quote) : (end += 1) {}
        const value_len = end - content_start;
        if (value_len >= 1) return .{ .prefix_end = content_start, .value_len = value_len };
        return null;
    }

    if (assignment_start > 0 and text[assignment_start - 1] == '"') {
        var end = value_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and
            text[end] != '"') : (end += 1)
        {}
        const value_len = end - value_start;
        if (value_len >= 1) return .{ .prefix_end = value_start, .value_len = value_len };
        return null;
    }

    var end = value_start;
    while (end < text.len and text[end] != '\n' and text[end] != '\r' and !std.ascii.isWhitespace(text[end]) and text[end] != '"' and text[end] != '\'') : (end += 1) {}
    if (end == value_start) return null;
    return .{ .prefix_end = value_start, .value_len = end - value_start };
}

fn sensitiveAssignmentKey(key: []const u8) bool {
    const exact = [_][]const u8{
        "password",
        "passwd",
        "api_key",
        "apikey",
        "secret",
        "token",
        "private_key",
        "access_key",
    };
    for (exact) |needle| {
        if (eqlIgnoreCase(key, needle)) return true;
    }
    return containsIgnoreCase(key, "password") or
        containsIgnoreCase(key, "api_key") or
        containsIgnoreCase(key, "apikey") or
        containsIgnoreCase(key, "secret") or
        containsIgnoreCase(key, "token") or
        containsIgnoreCase(key, "private_key") or
        containsIgnoreCase(key, "access_key");
}

fn sensitiveUrlQueryKey(key: []const u8) bool {
    if (percentDecodedEqlIgnoreCase(key, "sig")) return true;
    const needles = [_][]const u8{
        "password",
        "passwd",
        "token",
        "api_key",
        "apikey",
        "secret",
        "authorization",
        "cookie",
        "signature",
        "credential",
        "access_key",
        "private_key",
    };
    for (needles) |needle| {
        if (percentDecodedContainsIgnoreCase(key, needle)) return true;
    }
    return false;
}

fn percentDecodedEqlIgnoreCase(text: []const u8, expected: []const u8) bool {
    var text_index: usize = 0;
    for (expected) |expected_byte| {
        const byte = nextPercentDecodedByte(text, &text_index) orelse return false;
        if (std.ascii.toLower(byte) != std.ascii.toLower(expected_byte)) return false;
    }
    return text_index == text.len;
}

fn percentDecodedContainsIgnoreCase(text: []const u8, needle: []const u8) bool {
    var start: usize = 0;
    while (start < text.len) : (start += 1) {
        var text_index = start;
        var needle_index: usize = 0;
        while (needle_index < needle.len) : (needle_index += 1) {
            const char = nextPercentDecodedByte(text, &text_index) orelse break;
            if (std.ascii.toLower(char) != std.ascii.toLower(needle[needle_index])) break;
        } else return true;
    }
    return false;
}

fn nextPercentDecodedByte(text: []const u8, index: *usize) ?u8 {
    if (index.* >= text.len) return null;
    if (text[index.*] == '%' and index.* + 2 < text.len) {
        const high = std.fmt.charToDigit(text[index.* + 1], 16) catch null;
        const low = std.fmt.charToDigit(text[index.* + 2], 16) catch null;
        if (high != null and low != null) {
            index.* += 3;
            return @intCast(high.? * 16 + low.?);
        }
    }
    defer index.* += 1;
    return text[index.*];
}

fn firstDelimiter(text: []const u8, start: usize, delimiters: []const u8) usize {
    var index = start;
    while (index < text.len) : (index += 1) {
        if (std.mem.findScalar(u8, delimiters, text[index]) != null) return index;
    }
    return text.len;
}

fn isAssignmentKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "containsIgnoreCase handles empty needles and oversized needles" {
    try std.testing.expect(containsIgnoreCase("Haystack", ""));
    try std.testing.expect(!containsIgnoreCase("short", "longer needle"));
    try std.testing.expect(containsIgnoreCase("Local Coding Assistant", "coding"));
}

test "isModelSafeText rejects nul bytes and invalid utf-8" {
    try std.testing.expect(isModelSafeText("hello"));
    try std.testing.expect(!isModelSafeText("hello\x00world"));
    try std.testing.expect(!isModelSafeText("\xff"));
}

test "sanitizeModelText returns replacement text for unsafe input" {
    const alloc = std.testing.allocator;

    const safe = try sanitizeModelText(alloc, "plain text");
    try std.testing.expectEqualStrings("plain text", safe);

    const unsafe = try sanitizeModelText(alloc, "bad\xff");
    defer alloc.free(unsafe);
    try std.testing.expectEqualStrings("binary or non-utf8 tool output omitted (4 bytes)", unsafe);
}

test "maskSecrets masks env-style secrets" {
    const alloc = std.testing.allocator;
    const input = "AI_GATEWAY_API_KEY=abcdefghijklmnop end";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings("AI_GATEWAY_API_KEY=[redacted] end", masked);
}

test "maskSecrets masks quoted sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "API_KEY=\"double-secret\"\n" ++
        "PASSWORD='single-secret'\n" ++
        "ACCESS_TOKEN=\"access-secret\"";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "API_KEY=\"[redacted]\"\n" ++
            "PASSWORD='[redacted]'\n" ++
            "ACCESS_TOKEN=\"[redacted]\"",
        masked,
    );
    try std.testing.expect(std.mem.find(u8, masked, "double-secret") == null);
    try std.testing.expect(std.mem.find(u8, masked, "single-secret") == null);
    try std.testing.expect(std.mem.find(u8, masked, "access-secret") == null);
}

test "maskSecrets preserves pure symbolic sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "AI_GATEWAY_API_KEY=\"$key\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=$key\" \"$@\"\n" ++
        "GITHUB_TOKEN=$token\n" ++
        "DATABASE_URL=\"${database_url}\"\n" ++
        "TOKEN=\"$token\"; run-next\n" ++
        "PASSWORD=\"$password\"\tcheck-next\n" ++
        "ACCESS_TOKEN=\"$token\">token.out\n" ++
        "SECRET_KEY=\"$key\")";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks compound or literal sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "AI_GATEWAY_API_KEY=\"literal-value\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=literal-value\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=$key literal-suffix\"\n" ++
        "sandbox -e \"GITHUB_TOKEN=$token;literal-suffix\"\n" ++
        "sandbox -e \"ACCESS_TOKEN=$token>token.out\"\n" ++
        "sandbox -e \"SECRET_KEY=$key$tail\"\n" ++
        "sandbox -e \"GITHUB_TOKEN=$token-suffix\"\n" ++
        "sandbox -e \"API_KEY=$(load-key)\"\n" ++
        "GITHUB_TOKEN=\"$token-suffix\"\n" ++
        "DATABASE_URL=\"${database_url:-fallback}\"\n" ++
        "API_KEY=\"$(load-key)\"\n" ++
        "VERCEL_OIDC_TOKEN=\"$token\"literal-suffix\n" ++
        "OPENAI_API_KEY=$key\"literal-suffix\"\n" ++
        "PASSWORD=\"$password\"\x0bliteral-suffix\n" ++
        "ACCESS_TOKEN=\"$token\"\x0cliteral-suffix\n" ++
        "SECRET=\"$secret\"\rliteral-suffix\n" ++
        "AI_GATEWAY_API_KEY=\"$key\"(literal-suffix)\n" ++
        "GITHUB_TOKEN=\"$token\"<(literal-suffix)\n" ++
        "ACCESS_TOKEN=\"$token\">(literal-suffix)\n" ++
        "SECRET_KEY=\"$key";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "AI_GATEWAY_API_KEY=\"[redacted]\"\n" ++
            "sandbox -e \"AI_GATEWAY_API_KEY=[redacted]\"\n" ++
            "sandbox -e \"AI_GATEWAY_API_KEY=[redacted]\"\n" ++
            "sandbox -e \"GITHUB_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"ACCESS_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"SECRET_KEY=[redacted]\"\n" ++
            "sandbox -e \"GITHUB_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"API_KEY=[redacted]\"\n" ++
            "GITHUB_TOKEN=\"[redacted]\"\n" ++
            "DATABASE_URL=\"[redacted]\"\n" ++
            "API_KEY=\"[redacted]\"\n" ++
            "VERCEL_OIDC_TOKEN=\"[redacted]\"literal-suffix\n" ++
            "OPENAI_API_KEY=[redacted]\"literal-suffix\"\n" ++
            "PASSWORD=\"[redacted]\"\x0bliteral-suffix\n" ++
            "ACCESS_TOKEN=\"[redacted]\"\x0cliteral-suffix\n" ++
            "SECRET=\"[redacted]\"\rliteral-suffix\n" ++
            "AI_GATEWAY_API_KEY=\"[redacted]\"(literal-suffix)\n" ++
            "GITHUB_TOKEN=\"[redacted]\"<(literal-suffix)\n" ++
            "ACCESS_TOKEN=\"[redacted]\">(literal-suffix)\n" ++
            "SECRET_KEY=\"[redacted]",
        masked,
    );
}

test "maskSecrets preserves non-sensitive quoted assignments" {
    const alloc = std.testing.allocator;
    const input = "PROJECT_NAME=\"secret-service\"\nGREETING='hello world'";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks inline tokens" {
    const alloc = std.testing.allocator;
    const input = "token sk-abcdefghijklmnop now";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings("token [redacted] now", masked);
}

test "maskSecrets preserves inline-key substrings inside ordinary tokens" {
    const alloc = std.testing.allocator;
    const input = "printf output > ask-turn-default-auto.txt";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks expanded model-facing secret patterns" {
    const alloc = std.testing.allocator;
    const input =
        "aws=AKIA0123456789ABCDEF\n" ++
        "github=ghs_abcdefghijklmnopqrstuvwxyz0123456789AB\n" ++
        "url=https://user:token@example.com/path\n" ++
        "password=hunter2\n" ++
        "CUSTOM_API_KEY=abc123";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "aws=[redacted]\n" ++
            "github=[redacted]\n" ++
            "url=https://[redacted]@example.com/path\n" ++
            "password=[redacted]\n" ++
            "CUSTOM_API_KEY=[redacted]",
        masked,
    );
    try std.testing.expect(std.mem.find(u8, masked, "AKIA0123456789ABCDEF") == null);
}

test "redactUrlForDisplay masks credential-like query values" {
    const alloc = std.testing.allocator;
    const redacted = try redactUrlForDisplay(
        alloc,
        "https://user:pass@example.com/docs?safe=ok&token=abc123&X-Amz-%43redential=credential-value&X-Amz-Signature=signature-value",
    );
    defer alloc.free(redacted);

    try std.testing.expectEqualStrings(
        "https://[redacted]@example.com/docs?safe=ok&token=[redacted]&X-Amz-%43redential=[redacted]&X-Amz-Signature=[redacted]",
        redacted,
    );
}

test "redactUrlForDisplay preserves benign keys containing sig" {
    const alloc = std.testing.allocator;
    const redacted = try redactUrlForDisplay(alloc, "https://example.com/docs?design=blue&sig=secret");
    defer alloc.free(redacted);

    try std.testing.expectEqualStrings("https://example.com/docs?design=blue&sig=[redacted]", redacted);
}

test "sanitizeAssistantText strips first-line assistant intro" {
    const cleaned = sanitizeAssistantText(" \tI'm Fx, your local coding assistant.\n\n  Here is the answer.\n");
    try std.testing.expectEqualStrings("Here is the answer.", cleaned);

    const unchanged = sanitizeAssistantText("I'm Fx, your local coding assistant.");
    try std.testing.expectEqualStrings("I'm Fx, your local coding assistant.", unchanged);
}

test "clippedLabel clips by display width with an ellipsis" {
    var buf: [16]u8 = undefined;

    const label = clippedLabel(&buf, "ab\xf0\x9f\x98\x80cd", 5);
    try std.testing.expectEqualStrings("ab...", label);

    const fits = clippedLabel(&buf, "short", 5);
    try std.testing.expectEqualStrings("short", fits);
}

test "encodeTerminalSafe visibly escapes controls line breaks and invalid UTF-8" {
    const raw = "A\x1b[31m\n\r\x07\x7fB\xff";
    var encoded = try encodeTerminalSafe(std.testing.allocator, raw, 128);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "A\\x1b[31m\\x0a\\x0d\\x07\\x7fB\\xff",
        encoded.bytes,
    );
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline flattens whitespace runs and trims the ends" {
    const raw = "  {\n  \"success\": false,\r\n\t\"info\": \"nope\"}\n";
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, raw, 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "{ \"success\": false, \"info\": \"nope\"}",
        encoded.bytes,
    );
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline still escapes dangerous controls and invalid UTF-8" {
    const raw = "a\x1b[31m\nb\x07\xff";
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, raw, 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("a\\x1b[31m b\\x07\\xff", encoded.bytes);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
}

test "encodeTerminalSafeInline collapses whitespace-only input to empty" {
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, " \n\t\r\n ", 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("", encoded.bytes);
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline applies the byte budget after flattening" {
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, "one  two\nthree", 8);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("one t...", encoded.bytes);
    try std.testing.expect(encoded.truncated);
}

test "writeHeadTailOmittedBounded keeps head and tail with the exact count" {
    var text_buf: [104]u8 = undefined;
    @memset(&text_buf, 'x');
    @memcpy(text_buf[0..4], "HEAD");
    @memcpy(text_buf[100..104], "TAIL");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHeadTailOmittedBounded(&out.writer, text_buf[0..], 32, .down);
    const written = try out.toOwnedSlice();
    defer std.testing.allocator.free(written);
    // The widest marker (count = the whole text) bounds the split, so the
    // output stays within budget; the printed count is the exact number.
    try std.testing.expectEqualStrings("HE\n...[99 bytes omitted]...\nAIL", written);
}

test "writeHeadTailOmittedBounded keeps whole codepoints at both cuts" {
    var text_buf: [220]u8 = undefined;
    @memset(&text_buf, 'a');
    @memcpy(text_buf[0..2], "ab");
    var i: usize = 2;
    while (i < text_buf.len) : (i += 2) {
        @memcpy(text_buf[i..][0..2], "\xc3\xa9");
    }
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHeadTailOmittedBounded(&out.writer, text_buf[0..], 40, .down);
    const written = try out.toOwnedSlice();
    defer std.testing.allocator.free(written);
    try std.testing.expect(written.len <= 40);
    try std.testing.expect(std.unicode.utf8ValidateSlice(written));
    try std.testing.expect(std.mem.endsWith(u8, written, "\xc3\xa9"));
    const marker_open = std.mem.find(u8, written, "\n...[").?;
    const marker_close = std.mem.find(u8, written, " bytes omitted]...\n").?;
    const omitted = try std.fmt.parseInt(usize, written[marker_open + "\n...[".len .. marker_close], 10);
    const kept = written[0..marker_open].len + written[marker_close + " bytes omitted]...\n".len ..].len;
    try std.testing.expectEqual(text_buf.len - kept, omitted);
}

test "formatOmittedBytesMarker matches the shared template" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("\n...[7 bytes omitted]...\n", formatOmittedBytesMarker(&buf, 7));
}

test "isTerminalSafe matches byte-preserving terminal encoding" {
    const cases = [_][]const u8{
        "src/main.zig",
        "Ärger-file.txt",
        "emoji-😀.txt",
        "escape-\x1b[2J.txt",
        "line\nbreak",
        "c1-\u{0080}",
        "invalid-\xff",
    };

    for (cases) |raw| {
        var encoded = try encodeTerminalSafe(std.testing.allocator, raw, std.math.maxInt(usize));
        defer encoded.deinit(std.testing.allocator);
        try std.testing.expectEqual(
            std.mem.eql(u8, raw, encoded.bytes),
            isTerminalSafe(raw),
        );
    }
}

test "incremental terminal-safe encoding matches the whole-slice policy at every split" {
    const raw = "head\xf0\x9f\x98\x80\x1b[31m\n\xc2\x80\xfftail";
    var expected = try encodeTerminalSafe(std.testing.allocator, raw, std.math.maxInt(usize));
    defer expected.deinit(std.testing.allocator);

    for (0..raw.len + 1) |split| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var encoder = IncrementalTerminalSafeEncoder{};
        try encoder.append(&out.writer, raw[0..split]);
        try encoder.append(&out.writer, raw[split..]);
        try encoder.finish(&out.writer);
        try std.testing.expectEqualStrings(expected.bytes, out.written());
        try std.testing.expect(std.mem.findScalar(u8, out.written(), 0x1b) == null);
    }
}

test "incremental UTF-8 validation handles split sequences and rejects invalid input" {
    var valid: IncrementalUtf8Validator = .{};
    try valid.append(&.{ 'a', 0xe2 });
    try valid.append(&.{0x82});
    try valid.append(&.{ 0xac, '\n' });
    try valid.finish();

    var invalid: IncrementalUtf8Validator = .{};
    try std.testing.expectError(error.InvalidUtf8, invalid.append(&.{0x80}));

    var incomplete: IncrementalUtf8Validator = .{};
    try incomplete.append(&.{ 0xe2, 0x82 });
    try std.testing.expectError(error.InvalidUtf8, incomplete.finish());
}

test "encodeTerminalSafe makes every byte value terminal-safe UTF-8" {
    var raw: [256]u8 = undefined;
    for (&raw, 0..) |*byte, value| byte.* = @intCast(value);

    var encoded = try encodeTerminalSafe(std.testing.allocator, &raw, 2048);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    for (encoded.bytes) |byte| {
        try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    }
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafe escapes UTF-8 C1 controls" {
    var encoded = try encodeTerminalSafe(std.testing.allocator, "\u{0080}", 64);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("\\u{0080}", encoded.bytes);
    try std.testing.expectEqual(@as(usize, 8), display_width.visibleWidth(encoded.bytes));
}

test "encodeTerminalSafe reserves a marker when source encoding is truncated" {
    var encoded = try encodeTerminalSafe(std.testing.allocator, "abcdef", 5);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("ab...", encoded.bytes);
    try std.testing.expectEqual(@as(usize, 5), display_width.visibleWidth(encoded.bytes));
    try std.testing.expect(encoded.truncated);
}

test "encodeTerminalSafePathTail preserves a complete basename from a long source" {
    const prefix = try std.testing.allocator.alloc(u8, 5 * 1024);
    defer std.testing.allocator.free(prefix);
    @memset(prefix, 'a');
    const raw = try std.testing.allocator.print(
        "/{s}/note.txt",
        .{prefix},
    );
    defer std.testing.allocator.free(raw);

    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        raw,
        64,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(encoded.source_truncated);
    try std.testing.expect(std.mem.startsWith(u8, encoded.bytes, "…"));
    try std.testing.expectEqualStrings(
        "note.txt",
        encoded.bytes[encoded.basename_start..],
    );
    try std.testing.expect(encoded.bytes.len <= 64);
}

test "encodeTerminalSafePathTail fills the exact retained capacity on token boundaries" {
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        "/abcdef/note.txt",
        "…".len + "def/note.txt".len,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        "…".len + "def/note.txt".len,
        encoded.bytes.len,
    );
    try std.testing.expectEqualStrings("…def/note.txt", encoded.bytes);
    try std.testing.expectEqualStrings(
        "note.txt",
        encoded.bytes[encoded.basename_start..],
    );
}

test "encodeTerminalSafePathTail rejects an unrepresentable basename" {
    try std.testing.expectError(
        error.PathBasenameTooLong,
        encodeTerminalSafePathTail(
            std.testing.allocator,
            "/dir/very-long-name.txt",
            8,
        ),
    );
}

test "encodeTerminalSafePathTail accepts exact retained maximum and rejects one over" {
    const exact = try std.testing.allocator.alloc(
        u8,
        4 * 1024,
    );
    defer std.testing.allocator.free(exact);
    @memset(exact, 'x');
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        exact,
        4 * 1024,
    );
    defer encoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4 * 1024), encoded.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), encoded.basename_start);
    try std.testing.expect(!encoded.source_truncated);

    const over = try std.testing.allocator.alloc(
        u8,
        4 * 1024 + 1,
    );
    defer std.testing.allocator.free(over);
    @memset(over, 'y');
    try std.testing.expectError(
        error.PathBasenameTooLong,
        encodeTerminalSafePathTail(
            std.testing.allocator,
            over,
            4 * 1024,
        ),
    );
}

test "encodeTerminalSafePathTail keeps hostile UTF-8 and escape tokens whole" {
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        "/prefix/\x1b\xf0\x28\x8c\x28.txt",
        24,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(
        std.mem.find(u8, encoded.bytes, "\\x1b") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, encoded.bytes, "\\xf0") != null,
    );
    try std.testing.expectEqualStrings(
        "\\x1b\\xf0(\\x8c(.txt",
        encoded.bytes[encoded.basename_start..],
    );
}

test "suffixTerminalSafeByWidth preserves escape and UTF-8 token boundaries" {
    try std.testing.expectEqualStrings(
        "/name.txt",
        suffixTerminalSafeByWidth(
            "prefix/\\x1b/name.txt",
            "/name.txt".len,
        ),
    );
    try std.testing.expectEqualStrings(
        "\\u{0080}/name",
        suffixTerminalSafeByWidth(
            "prefix/\\u{0080}/name",
            "\\u{0080}/name".len,
        ),
    );
    try std.testing.expectEqualStrings(
        "😀/x",
        suffixTerminalSafeByWidth(
            "prefix/😀/x",
            4,
        ),
    );
}

test "prefixTerminalSafeByWidth preserves escape and UTF-8 token boundaries" {
    try std.testing.expectEqualStrings(
        "prefix/\\x1b",
        prefixTerminalSafeByWidth("prefix/\\x1b/name.txt", 11),
    );
    try std.testing.expectEqualStrings(
        "\\u{0080}",
        prefixTerminalSafeByWidth("\\u{0080}/name", 8),
    );
    try std.testing.expectEqualStrings(
        "😀/x",
        prefixTerminalSafeByWidth("😀/xyz", 4),
    );
}

test "utf8PrefixByBytes keeps complete codepoints" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqualStrings("", utf8PrefixByBytes(text, 0));
    try std.testing.expectEqualStrings("ab", utf8PrefixByBytes(text, 3));
    try std.testing.expectEqualStrings("ab\xc3\xa9", utf8PrefixByBytes(text, 4));
    try std.testing.expectEqualStrings(text, utf8PrefixByBytes(text, text.len));
}

test "normalizeLineEndingsInPlace compacts crlf and normalizes lone cr" {
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "", .expected = "" },
        .{ .input = "alpha\nbeta", .expected = "alpha\nbeta" },
        .{ .input = "alpha\r\nbeta", .expected = "alpha\nbeta" },
        .{ .input = "alpha\rbeta", .expected = "alpha\nbeta" },
        .{ .input = "\r\n\r\n", .expected = "\n\n" },
        .{ .input = "\r\r\n\n", .expected = "\n\n\n" },
        .{ .input = "é\r\n🙂\r尾", .expected = "é\n🙂\n尾" },
    };

    for (cases) |case| {
        var storage: [64]u8 = undefined;
        @memcpy(storage[0..case.input.len], case.input);
        const normalized = normalizeLineEndingsInPlace(storage[0..case.input.len]);
        try std.testing.expectEqualStrings(case.expected, normalized);
    }
}

test "utf8BackwardBoundary snaps to the codepoint start" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqual(@as(usize, 0), utf8BackwardBoundary(text, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8BackwardBoundary(text, 2));
    try std.testing.expectEqual(@as(usize, 2), utf8BackwardBoundary(text, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8BackwardBoundary(text, 4));
    try std.testing.expectEqual(@as(usize, text.len), utf8BackwardBoundary(text, text.len + 3));
}

test "utf8ForwardBoundary snaps past the codepoint tail" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqual(@as(usize, 0), utf8ForwardBoundary(text, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8ForwardBoundary(text, 2));
    try std.testing.expectEqual(@as(usize, 4), utf8ForwardBoundary(text, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8ForwardBoundary(text, 4));
    try std.testing.expectEqual(@as(usize, text.len), utf8ForwardBoundary(text, text.len + 3));
}

test "appendTerminalSafeLine keeps tabs and shows a file's control sequences as text" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try appendTerminalSafeLine(alloc, &out, "a\tb\x1b[2J\x1b[Hc\u{9b}31md\xffe\r");
    try std.testing.expectEqualStrings("a\tb\\x1b[2J\\x1b[Hc\\u{009b}31md\\xffe", out.items);

    // Only a trailing carriage return ends a line; one inside it would return
    // to the start of the row and draw over its gutter.
    out.clearRetainingCapacity();
    try appendTerminalSafeLine(alloc, &out, "good\rbad\r");
    try std.testing.expectEqualStrings("good\\x0dbad", out.items);
}

test "dupeValidUtf8 escapes only bytes outside valid sequences" {
    const alloc = std.testing.allocator;
    const kept = try dupeValidUtf8(alloc, "tab\tesc\x1b ok ⋯");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("tab\tesc\x1b ok ⋯", kept);

    // A truncated sequence and an encoded surrogate are invalid byte by byte,
    // as `encodeTerminalSafe` sees them.
    const fixed = try dupeValidUtf8(alloc, "a\xff\xfe\x00\xc3(b\xed\xa0\x80");
    defer alloc.free(fixed);
    try std.testing.expectEqualStrings("a\\xff\\xfe\x00\\xc3(b\\xed\\xa0\\x80", fixed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fixed));
}
