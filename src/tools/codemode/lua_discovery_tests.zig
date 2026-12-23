const std = @import("std");
const bindings = @import("bindings.zig");
const lua_host = @import("lua_host.zig");
const sandbox_mod = @import("sandbox.zig");

const Host = lua_host.Host;
const Allocator = std.mem.Allocator;

// T-72 phase B contract (conductor-written red tests). The Lua host grows the
// discovery face host.zig already ships: tools.list(), searchTools(query,
// {limit=N}), describeTool(name), text(s). The sandbox becomes generic over
// the host type so codemode_tool can pick the engine. Do not weaken any
// assertion; the phase A tests in lua_host_tests.zig stay byte-identical.

const schema_read_file: [:0]const u8 = "{\"description\":\"Read a file from the workspace\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"The file path\"}}}}";
const schema_grep: [:0]const u8 = "{\"description\":\"Search file contents with a pattern\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}}}}";

const schema_write: [:0]const u8 = "{\"description\":\"Write content to a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}}}}";

const two_schemas = [_]bindings.ToolSchema{
    .{ .name = "read_file", .schema_json = schema_read_file },
    .{ .name = "grep_files", .schema_json = schema_grep },
};

fn withSchemas(host: *Host) void {
    host.setToolFace(&.{ .{ .name = "read_file" }, .{ .name = "grep_files" } });
    host.setToolSchemas(&two_schemas);
}

test "lua discovery tools.list returns name description parameters per schema" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    withSchemas(&host);
    var r = try host.eval(
        \\local list = tools.list()
        \\if #list ~= 2 then error("count " .. #list) end
        \\local e = list[1]
        \\if e.name ~= "read_file" then error(e.name) end
        \\if e.description ~= "Read a file from the workspace" then error(e.description) end
        \\if e.parameters.properties.path.type ~= "string" then error("params") end
        \\return "ok"
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("ok", r.value);
}

test "lua discovery tools.list with no schemas is an empty list" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r = try host.eval("return #tools.list()");
    defer r.deinit();
    try std.testing.expectEqualStrings("0", r.value);
}

test "lua discovery searchTools finds tools by description and caps by limit" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    withSchemas(&host);
    var r = try host.eval(
        \\local hits = searchTools("pattern")
        \\if #hits ~= 1 then error("hits " .. #hits) end
        \\if hits[1].name ~= "grep_files" then error(hits[1].name) end
        \\local capped = searchTools("file", {limit=1})
        \\if #capped ~= 1 then error("cap " .. #capped) end
        \\return "ok"
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("ok", r.value);
}

test "lua discovery searchTools rejects a bad limit and a missing query" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    withSchemas(&host);
    try std.testing.expectError(error.ScriptError, host.eval("return searchTools()"));
    try std.testing.expectError(error.ScriptError, host.eval("return searchTools(\"x\", {limit=0})"));
    try std.testing.expectError(error.ScriptError, host.eval("return searchTools(\"x\", {limit=1.5})"));
}

test "lua discovery describeTool returns the full entry for a listed tool" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    withSchemas(&host);
    var r = try host.eval(
        \\local e = describeTool("grep_files")
        \\if e.name ~= "grep_files" then error(e.name) end
        \\if e.parameters.properties.pattern.type ~= "string" then error("params") end
        \\return "ok"
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("ok", r.value);
}

test "lua discovery describeTool unknown name raises with a suggestion" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    withSchemas(&host);
    try std.testing.expectError(error.ScriptError, host.eval("return describeTool(\"grep_filez\")"));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "grep_files") != null);
}

test "lua discovery text() writes the text buffer under the capture cap" {
    var host = Host.init(std.testing.allocator, .{ .output_buffer_bytes = 32 });
    defer host.deinit();
    var r = try host.eval(
        \\text(string.rep("a", 20))
        \\text(string.rep("b", 20))
        \\return "done"
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("done", r.value);
    try std.testing.expect(r.text.len <= 32);
    try std.testing.expect(r.text_dropped_bytes > 0);
}

test "lua discovery tools.list catalog budget drops non-exempt schemas and names them in omitted" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolFace(&.{ .{ .name = "read_file" }, .{ .name = "write_file" } });
    host.setToolSchemas(&.{
        .{ .name = "read_file", .schema_json = schema_read_file },
        .{ .name = "write_file", .schema_json = schema_write },
    });
    // Tier zero (read_file) is always listed and never consumes the entries
    // budget; budget below the notice floor leaves zero room for write_file.
    host.catalog_budget = 200;
    var r = try host.eval(
        \\local list = tools.list()
        \\if #list ~= 1 then error("listed " .. #list) end
        \\if list[1].name ~= "read_file" then error(list[1].name) end
        \\if not list.omitted then error("no omitted") end
        \\if list.omitted[1].name ~= "write_file" then error("omitted name") end
        \\if not list.hint then error("no hint") end
        \\return "ok"
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("ok", r.value);
}
test "lua sandbox runs evals on the dedicated thread through the generic sandbox" {
    const LuaSandbox = sandbox_mod.SandboxFor(lua_host.Host);
    var sandbox = LuaSandbox.init(std.testing.allocator, .{ .timeout_ms = 5_000 });
    var cancel_flag = std.atomic.Value(bool).init(false);
    sandbox.cancel_flag = &cancel_flag;
    defer sandbox.deinit();
    try sandbox.start();

    const caller_thread = std.Thread.getCurrentId();
    var result = try sandbox.eval("return 40 + 2");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.value);
    try std.testing.expect(sandbox.eval_thread_id.? != caller_thread);

    var second = try sandbox.eval("return 6 * 7");
    defer second.deinit();
    try std.testing.expectEqualStrings("42", second.value);
}

test "lua sandbox cancel interrupts a busy loop and returns Cancelled" {
    const LuaSandbox = sandbox_mod.SandboxFor(lua_host.Host);
    var sandbox = LuaSandbox.init(std.testing.allocator, .{ .timeout_ms = 60_000 });
    var cancel_flag = std.atomic.Value(bool).init(false);
    sandbox.cancel_flag = &cancel_flag;
    defer sandbox.deinit();
    try sandbox.start();
    cancel_flag.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, sandbox.eval("while true do end"));
}

test {
    _ = @import("lua_host_tests.zig");
}

// T-72-lua-fix-b1 regressions. B1: the discovery globals must honor the
// deadline and the cancel flag like every other conversion path. B2: a
// schema parse that runs out of conversion arena is a memory death, not a
// malformed schema. B3: the generic sandbox's own methods must type-check
// on the Lua instantiation.

test "lua discovery searchTools past the deadline returns Timeout deterministically" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 0 });
    defer host.deinit();
    withSchemas(&host);
    try std.testing.expectError(error.Timeout, host.eval("searchTools(\"file\")"));
    try std.testing.expect(host.timed_out);
}

test "lua discovery text past the deadline returns Timeout deterministically" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 0 });
    defer host.deinit();
    withSchemas(&host);
    try std.testing.expectError(error.Timeout, host.eval("text(\"hi\")"));
    try std.testing.expect(host.timed_out);
}

test "lua discovery describeTool unknown name past the deadline returns Timeout" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 0 });
    defer host.deinit();
    withSchemas(&host);
    try std.testing.expectError(error.Timeout, host.eval("return describeTool(\"nope\")"));
    try std.testing.expect(host.timed_out);
}

test "lua discovery searchTools with a set cancel flag returns Cancelled deterministically" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    withSchemas(&host);
    var flag = std.atomic.Value(bool).init(true);
    host.cancel_flag = &flag;
    try std.testing.expectError(error.Cancelled, host.eval("searchTools(\"file\")"));
    try std.testing.expect(host.cancelled());
}

/// One valid schema whose description fills it to about 4000 bytes, so the
/// conversion arena cannot hold its parse at a tight memory limit.
fn bigValidSchema(buf: *[4200:0]u8) [:0]const u8 {
    const prefix = "{\"description\":\"";
    const suffix = "\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}";
    const fill_len = 4000 - prefix.len - suffix.len;
    @memcpy(buf[0..prefix.len], prefix);
    @memset(buf[prefix.len..][0..fill_len], 'a');
    @memcpy(buf[prefix.len + fill_len ..][0..suffix.len], suffix);
    const total = prefix.len + fill_len + suffix.len;
    buf[total] = 0;
    return buf[0..total :0];
}

test "lua discovery tools.list schema parse out of memory reports MemoryLimit" {
    var buf: [4200:0]u8 = undefined;
    const schema_json = bigValidSchema(&buf);
    const schemas = [_]bindings.ToolSchema{.{ .name = "read_file", .schema_json = schema_json }};
    const face = [_]bindings.Tool{.{ .name = "read_file" }};
    for ([_]usize{ 16384, 24576 }) |limit| {
        var host = Host.init(std.testing.allocator, .{ .memory_limit_bytes = limit });
        defer host.deinit();
        host.setToolFace(&face);
        host.setToolSchemas(&schemas);
        try std.testing.expectError(error.MemoryLimit, host.eval("return #tools.list()"));
    }
    var ok = Host.init(std.testing.allocator, .{ .memory_limit_bytes = 49152 });
    defer ok.deinit();
    ok.setToolFace(&face);
    ok.setToolSchemas(&schemas);
    var r = try ok.eval("return #tools.list()");
    defer r.deinit();
    try std.testing.expectEqualStrings("1", r.value);
}

test "lua sandbox cancelRequested reads the flag on the generic Lua instantiation" {
    const LuaSandbox = sandbox_mod.SandboxFor(lua_host.Host);
    var sb = LuaSandbox.init(std.testing.allocator, .{});
    defer sb.deinit();
    try std.testing.expect(!sb.cancelRequested());
    var flag = std.atomic.Value(bool).init(true);
    sb.cancel_flag = &flag;
    try std.testing.expect(sb.cancelRequested());
}
