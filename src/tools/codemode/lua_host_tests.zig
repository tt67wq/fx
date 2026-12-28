const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const bindings = @import("bindings.zig");
const lua_host = @import("lua_host.zig");

const Host = lua_host.Host;
const Allocator = std.mem.Allocator;

// T-72 phase A contract (conductor-written red tests). The Lua host mirrors
// host.zig's surface: same Options/Result/EvalError semantics, sync tools.call
// instead of async promises. The worker implements lua_host.zig until these
// go green; do not weaken any assertion.

const EchoBackend = struct {
    calls: usize = 0,
    last_args: ?[]u8 = null,
    fn call(raw_ctx: ?*anyopaque, allocator: Allocator, _: bindings.Tool, args_json: []const u8) anyerror![]u8 {
        const self: *EchoBackend = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        if (self.last_args) |old| allocator.free(old);
        self.last_args = try allocator.dupe(u8, args_json);
        return allocator.dupe(u8, "{\"content\":\"pong\"}");
    }
    fn deinit(self: *EchoBackend, allocator: Allocator) void {
        if (self.last_args) |old| allocator.free(old);
    }
};

fn withBackend(host: *Host, backend: *EchoBackend) void {
    host.setToolBackend(.{ .ctx = backend, .call = EchoBackend.call });
}

test "lua host returns the script return value as result text" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval("return 40 + 2");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.value);
}

test "lua host returns string results verbatim and table results as JSON" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r1 = try host.eval("return \"hello\"");
    defer r1.deinit();
    try std.testing.expectEqualStrings("hello", r1.value);
    var r2 = try host.eval("return {ok=true, n=7}");
    defer r2.deinit();
    // JSON object: order-insensitive check via substring presence.
    try std.testing.expect(std.mem.find(u8, r2.value, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, r2.value, "\"n\":7") != null);
}

test "lua host nil return is empty result text" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval("local x = 1");
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.value);
}

test "lua host print goes to text buffer and console.log to console buffer" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval("print(\"out\") console.log(\"err\") return 1");
    defer result.deinit();
    try std.testing.expect(std.mem.find(u8, result.text, "out") != null);
    try std.testing.expect(std.mem.find(u8, result.console, "err") != null);
}

test "lua host tools.call forwards name and args JSON to the backend" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = EchoBackend{};
    defer backend.deinit(std.testing.allocator);
    withBackend(&host, &backend);
    var result = try host.eval(
        \\local r = tools.call("read_file", {path="/tmp/x"})
        \\return r.content
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("pong", result.value);
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
    try std.testing.expect(std.mem.find(u8, backend.last_args.?, "\"/tmp/x\"") != null);
}

test "lua host sync prefix binds the undefined global, not the call result (ISSUE-73)" {
    // `sync` is not a Lua global or keyword. `local r = sync tools.call(...)`
    // parses as `local r = sync` (nil) followed by a discarded tools.call, so
    // the script sees nil even though the nested tool ran. This pins the trap
    // the model-facing description used to teach; the face is bare tools.call.
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = EchoBackend{};
    defer backend.deinit(std.testing.allocator);
    withBackend(&host, &backend);
    var result = try host.eval(
        \\local r = sync tools.call("read_file", {path="/tmp/x"})
        \\return type(r)
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("nil", result.value);
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
}

test "lua host refuses a tool outside the injected face" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = EchoBackend{};
    defer backend.deinit(std.testing.allocator);
    withBackend(&host, &backend);
    try std.testing.expectError(error.ScriptError, host.eval(
        \\return tools.call("not_a_tool", {})
    ));
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

// ISSUE-78: tools.call on an unknown name reuses the did-you-mean raise the
// describeTool path uses, so the model gets the same self-correction hint
// on both faces. The backend is never called for an unknown name.
test "lua host unknown tools.call name suggests the closest tool" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = EchoBackend{};
    defer backend.deinit(std.testing.allocator);
    withBackend(&host, &backend);
    host.setToolSchemas(&.{
        .{ .name = "read_file", .schema_json = "{\"description\":\"Read a file\",\"inputSchema\":{\"type\":\"object\"}}" },
        .{ .name = "grep_files", .schema_json = "{\"description\":\"Search files\",\"inputSchema\":{\"type\":\"object\"}}" },
    });
    try std.testing.expectError(error.ScriptError, host.eval(
        \\return tools.call("read_fil", {})
    ));
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "unknown codemode tool: read_fil") != null);
    try std.testing.expect(std.mem.find(u8, msg, "did you mean: read_file") != null);
    try std.testing.expect(std.mem.find(u8, msg, "use searchTools(\"read_fil\") to discover tools") != null);
}

// ISSUE-78: an InvalidToolArguments rejection carries the backend's
// field-level detail so the model can fix the key itself. Other errors
// keep the plain error-name message, and a backend without a detail
// keeps it too.
const RejectBackend = struct {
    detail: ?[]const u8 = null,
    fn call(_: ?*anyopaque, _: Allocator, _: bindings.Tool, _: []const u8) anyerror![]u8 {
        return error.InvalidToolArguments;
    }
    fn callOther(_: ?*anyopaque, _: Allocator, _: bindings.Tool, _: []const u8) anyerror![]u8 {
        return error.FileNotFound;
    }
    fn argumentError(raw_ctx: ?*anyopaque) ?[]const u8 {
        const self: *RejectBackend = @ptrCast(@alignCast(raw_ctx.?));
        return self.detail;
    }
};

test "lua host argument rejection appends the backend field detail" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = RejectBackend{ .detail = "run_command requires field \"command\"; received fields: cmd" };
    host.setToolBackend(.{ .ctx = &backend, .call = RejectBackend.call, .argument_error = RejectBackend.argumentError });
    try std.testing.expectError(error.ScriptError, host.eval(
        \\return tools.call("run_command", { cmd = "echo nope" })
    ));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "codemode tool run_command failed: InvalidToolArguments: run_command requires field \"command\"; received fields: cmd") != null);
}

test "lua host argument rejection without detail keeps the plain error" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = RejectBackend{ .detail = null };
    host.setToolBackend(.{ .ctx = &backend, .call = RejectBackend.call, .argument_error = RejectBackend.argumentError });
    try std.testing.expectError(error.ScriptError, host.eval(
        \\return tools.call("run_command", {})
    ));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "codemode tool run_command failed: InvalidToolArguments") != null);
    try std.testing.expect(std.mem.find(u8, msg, "InvalidToolArguments: ") == null);
}

test "lua host non-argument failure never reads the argument detail" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    // A stale detail from an earlier rejection must not annotate a
    // different error: only InvalidToolArguments reads the hook.
    var backend = RejectBackend{ .detail = "stale detail" };
    host.setToolBackend(.{ .ctx = &backend, .call = RejectBackend.callOther, .argument_error = RejectBackend.argumentError });
    try std.testing.expectError(error.ScriptError, host.eval(
        \\return tools.call("read_file", { path = "missing.txt" })
    ));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "codemode tool read_file failed: FileNotFound") != null);
    try std.testing.expect(std.mem.find(u8, msg, "stale detail") == null);
}

test "lua host syntax error is ScriptError at compile stage" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("this is not lua !!!"));
    try std.testing.expectEqual(lua_host.ErrorStage.compile, host.lastExceptionStage());
}

// ISSUE-74: embedding Python/shell in [[...]] breaks when the payload itself
// contains [[ (list[list[int]]) or ]] (numpy indexing). The compile error must
// teach the [==[ upgrade instead of leaving the model to guess.
test "lua host bracket syntax error hints at leveled long strings" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("local s = [[x = a[[0]] ]]"));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "[==[") != null);
}

test "lua host plain syntax error carries no bracket hint" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("this is not lua !!!"));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "[==[") == null);
}

test "lua host runtime error is ScriptError at runtime stage with message" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("error(\"boom\")"));
    try std.testing.expectEqual(lua_host.ErrorStage.runtime, host.lastExceptionStage());
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "boom") != null);
}

test "lua host kills a busy loop at the timeout budget" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 1000 });
    defer host.deinit();
    const start = io_mod.milliTimestamp();
    try std.testing.expectError(error.Timeout, host.eval("while true do end"));
    const elapsed = io_mod.milliTimestamp() - start;
    try std.testing.expect(elapsed < 3000);
    try std.testing.expect(host.timed_out);
}

test "lua host cancel flag interrupts a busy loop as Cancelled" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 30000 });
    defer host.deinit();
    var flag = std.atomic.Value(bool).init(false);
    host.cancel_flag = &flag;
    const Setter = struct {
        fn run(f: *std.atomic.Value(bool)) void {
            io_mod.sleep(300 * std.time.ns_per_ms);
            f.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Setter.run, .{&flag});
    defer thread.join();
    try std.testing.expectError(error.Cancelled, host.eval("while true do end"));
    try std.testing.expect(host.cancelled());
}

test "lua host store persists writes only after a successful eval" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var ok = try host.eval("store(\"k\", \"v1\") return 1");
    ok.deinit();
    const json = (try host.storeWritesJson(std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"v1\"") != null);
    // A failing eval must not surface its store writes.
    try std.testing.expectError(error.ScriptError, host.eval("store(\"k\", \"bad\") error(\"no\")"));
    const after = try host.storeWritesJson(std.testing.allocator);
    if (after) |j| {
        defer std.testing.allocator.free(j);
        try std.testing.expect(std.mem.find(u8, j, "bad") == null);
    }
}

test "lua host second eval starts from a clean state" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r1 = try host.eval("leaked_global = 5 return 1");
    r1.deinit();
    var r2 = try host.eval("return tostring(leaked_global)");
    defer r2.deinit();
    try std.testing.expectEqualStrings("nil", r2.value);
}

// Regression tests for the round-2 review findings (T-72-lua-fix-a2). These
// pin the memory-safety and budget guarantees the original 12 did not cover.

test "lua host pcall-wrapped busy loop still times out" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 300 });
    defer host.deinit();
    const start = io_mod.milliTimestamp();
    try std.testing.expectError(error.Timeout, host.eval("for i=1,5 do pcall(function() while true do end end) end return 1"));
    try std.testing.expect(host.timed_out);
    try std.testing.expect(io_mod.milliTimestamp() - start < 5000);
}

test "lua host pcall-wrapped busy loop still cancels" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 30000 });
    defer host.deinit();
    var flag = std.atomic.Value(bool).init(false);
    host.cancel_flag = &flag;
    const Setter = struct {
        fn run(f: *std.atomic.Value(bool)) void {
            io_mod.sleep(200 * std.time.ns_per_ms);
            f.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Setter.run, .{&flag});
    defer thread.join();
    try std.testing.expectError(error.Cancelled, host.eval("for i=1,5 do pcall(function() while true do end end) end return 1"));
    try std.testing.expect(host.cancelled());
}

test "lua host coroutine busy loop dies at the timeout budget" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 300 });
    defer host.deinit();
    try std.testing.expectError(error.Timeout, host.eval("local co = coroutine.create(function() while true do end end) return coroutine.resume(co)"));
    try std.testing.expect(host.timed_out);
}

test "lua host deeply nested table renders without corrupting the stack" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r = try host.eval("local t = {} local cur = t for i=1,70 do cur.n = {} cur = cur.n end return t");
    defer r.deinit();
    // 70 nested objects: the JSON carries one '{' per level.
    var opens: usize = 0;
    for (r.value) |ch| {
        if (ch == '{') opens += 1;
    }
    try std.testing.expect(opens >= 70);
}

test "lua host deeply nested table survives store and load both directions" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r = try host.eval(
        \\local t = {} local cur = t
        \\for i=1,70 do cur.n = {} cur = cur.n end
        \\store("deep", t)
        \\local v = load("deep")
        \\return type(v)
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("table", r.value);
}

test "lua host boolean table key renders as a JSON object" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r = try host.eval("return {[true]=1}");
    defer r.deinit();
    try std.testing.expectEqualStrings("{\"true\":1}", r.value);
}

test "lua host store of a function raises instead of persisting null" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("store(\"k\", print) return 1"));
    const writes = try host.storeWritesJson(std.testing.allocator);
    try std.testing.expect(writes == null);
}

test "lua host refused store write leaks nothing" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    // Over the per-value cap: refused, and std.testing.allocator proves the
    // arena and JSON text are freed on the error path.
    try std.testing.expectError(error.ScriptError, host.eval("store(\"k\", string.rep(\"x\", 300000)) return 1"));
}

test "lua host non-string error object keeps a message" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("error({code=1})"));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(msg.len > 0);
}

test "lua host caught oom does not poison a later plain error" {
    var host = Host.init(std.testing.allocator, .{ .memory_limit_bytes = 1024 * 1024 });
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval(
        \\pcall(function()
        \\  local t = {}
        \\  for i=1,100000 do t[i] = string.rep("x", 1000) end
        \\end)
        \\collectgarbage()
        \\error("plain script error after an oom")
    ));
    const msg = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, msg, "plain script error after an oom") != null);
}

test "lua host hostile tostring key does not abort the process" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var r = try host.eval("local k = setmetatable({}, {__tostring=function() error(\"boom\") end}) return {[k]=1}");
    defer r.deinit();
    try std.testing.expect(std.mem.find(u8, r.value, "table:") != null);
}

test "lua host hostile tostring in print is a caught script error" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("print(setmetatable({}, {__tostring=function() error(\"boom\") end})) return 1"));
}

test "lua host rejects a precompiled binary chunk" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("\x1bLua\x54\x00not text"));
    try std.testing.expectEqual(lua_host.ErrorStage.compile, host.lastExceptionStage());
}

test "lua host cyclic table raises instead of truncating" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("local t = {} t.self = t return t"));
}

// Regression tests for the round-3 arbitration (T-72-lua-fix-a3): the
// host-owned conversion arena, the shared memory/deadline budget over the
// conversion, and the console errdefer.

test "lua host load of a huge injected array hits the memory limit without leaking" {
    var host = Host.init(std.testing.allocator, .{ .memory_limit_bytes = 1024 * 1024 });
    defer host.deinit();
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(std.testing.allocator);
    try json.appendSlice(std.testing.allocator, "{\"x\":[");
    var i: usize = 0;
    while (i < 20000) : (i += 1) {
        if (i > 0) try json.append(std.testing.allocator, ',');
        try json.append(std.testing.allocator, '1');
    }
    try json.appendSlice(std.testing.allocator, "]}");
    host.store_initial = json.items;
    // std.testing.allocator proves the host-owned arena is freed on deinit
    // even though the conversion raised out of the load.
    try std.testing.expectError(error.MemoryLimit, host.eval("return load('x')"));
}

test "lua host render of an exponential shared DAG hits the memory limit without leaking" {
    var host = Host.init(std.testing.allocator, .{ .memory_limit_bytes = 1024 * 1024 });
    defer host.deinit();
    try std.testing.expectError(error.MemoryLimit, host.eval("local t = {v=1} for i=1,18 do t = {a=t, b=t} end return t"));
}

test "lua host conversion past the deadline returns Timeout deterministically" {
    // timeout_ms = 0 makes the deadline already due when the conversion runs,
    // so the conversion's own budget check raises Timeout without timing luck.
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 0 });
    defer host.deinit();
    try std.testing.expectError(error.Timeout, host.eval("return {a=1, b=2}"));
    try std.testing.expect(host.timed_out);
}

test "lua host conversion with a set cancel flag returns Cancelled deterministically" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var flag = std.atomic.Value(bool).init(true);
    host.cancel_flag = &flag;
    try std.testing.expectError(error.Cancelled, host.eval("return {a=1, b=2}"));
    try std.testing.expect(host.cancelled());
}

test "lua host console and store commit leak nothing at any allocation failure" {
    const testing_allocator = @import("../../core/shared/testing_allocator.zig");
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var host = Host.init(alloc, .{});
            defer host.deinit();
            var r = host.eval("store(\"k\", \"v\") console.log(string.rep(\"c\", 12345)) return 1") catch {
                // Every eval failure here is the induced allocation failure;
                // report it as OutOfMemory so the sweep checks full cleanup.
                return error.OutOfMemory;
            };
            r.deinit();
        }
    };
    // A hand-written sweep, not checkAllAllocationFailures: Lua's string hash
    // seed mixes in the clock and addresses, so the allocation count drifts
    // between runs and a strict cross-run sequence check is flaky. Count this
    // run's allocations once, then fail each index and require an error to
    // propagate and zero leaks after host.deinit at every point.
    var counter = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .resize_fail_index = 0 });
    try Case.run(counter.allocator());
    const count = counter.alloc_index;
    try std.testing.expect(count > 0);
    var failures_seen: usize = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{
            .fail_index = i,
            .resize_fail_index = 0,
        });
        if (Case.run(failing.allocator())) |_| {
            // A recoverable path (such as the capture cap) may absorb the
            // induced failure; cleanup must still be complete.
        } else |err| {
            try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), err);
            try std.testing.expect(failing.has_induced_failure);
            failures_seen += 1;
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    try std.testing.expect(failures_seen > 0);
}
