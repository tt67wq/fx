//! PUC Lua 5.4 codemode host (ISSUE-72, phase A). Mirrors host.zig's surface
//! with a synchronous tools.call instead of async promises. Each eval runs in
//! a fresh lua_State so globals never leak between evals; the engine is not
//! allocated until the first eval. Bridge/tool wiring is phase B.

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const bindings = @import("bindings.zig");
const store_mod = @import("store.zig");
const json_decode = @import("../../core/shared/json_decode.zig");

// Zig 0.17 removed @cImport; build.zig translates the vendored umbrella
// header (vendor/lua/fx_lua.h) into this module.
const c = @import("lua");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    memory_limit_bytes: usize = 64 * 1024 * 1024,
    timeout_ms: u64 = 30_000,
    output_buffer_bytes: usize = 1024 * 1024,
};

/// Which stage of one eval produced the last ScriptError.
pub const ErrorStage = enum {
    /// The script did not parse.
    compile,
    /// The script ran and raised.
    runtime,
};

pub const EvalError = error{
    RuntimeInitFailed,
    ContextInitFailed,
    BindingFailed,
    ScriptError,
    Timeout,
    MemoryLimit,
    Cancelled,
};

pub const Result = struct {
    value: []u8,
    text: []u8,
    console: []u8,
    text_dropped_bytes: usize,
    console_dropped_bytes: usize,
    capture_limit_bytes: usize,
    allocator: Allocator,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.value);
        self.allocator.free(self.text);
        self.allocator.free(self.console);
        self.* = undefined;
    }
};

/// The captured script-facing output moved out of the host buffers. The
/// caller owns both slices and frees them with the host allocator.
pub const PartialOutput = struct {
    text: []const u8 = "",
    console: []const u8 = "",
    text_dropped_bytes: usize = 0,
    console_dropped_bytes: usize = 0,
    capture_limit_bytes: usize = 0,
};

/// Counting allocator handed to lua_newstate. Tracks live bytes against the
/// configured limit. Also carries the host pointer so the instruction hook
/// and the C closures can reach the host through lua_getallocf.
const AllocCtx = struct {
    allocator: Allocator,
    limit: usize,
    used: usize = 0,
    host: *Host,
};

/// Nesting bound for the JSON converters. Deep enough for legitimate nested
/// tool results and stored values; beyond it the converters raise instead of
/// silently truncating. Cycles are caught earlier by the ancestor set.
const max_json_depth = 128;

/// A single-threaded Lua host. Do not move a host after its first eval: the
/// counting allocator and the instruction hook keep a pointer to it.
pub const Host = struct {
    allocator: Allocator,
    options: Options,
    store: store_mod.Store,
    text_buf: std.ArrayList(u8) = .empty,
    console_buf: std.ArrayList(u8) = .empty,
    text_dropped_bytes: usize = 0,
    console_dropped_bytes: usize = 0,
    timed_out: bool = false,
    cancelled_flag: bool = false,
    last_script_error: ?[]u8 = null,
    last_error_stage: ErrorStage = .runtime,
    deadline_ms: i64 = 0,
    /// Cancel source shared with the caller. Read from the hook and eval on
    /// the host's own thread; the writer is any thread.
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    tool_backend: ?bindings.Backend = null,
    tool_schemas: ?[]const bindings.ToolSchema = null,
    tool_face: []const bindings.Tool = &bindings.tools,
    /// The session's folded codemode store as raw JSON, injected before eval;
    /// borrowed for the call's lifetime. Null starts the store empty.
    store_initial: ?[]const u8 = null,
    /// The last successful eval's buffered writes, kept so a later failed
    /// eval never surfaces its own writes (T-13). Owned by the host.
    committed_writes: ?[]u8 = null,
    /// Latches true on the first eval so runtimeCreated mirrors host.zig's
    /// lazy engine initialization even though each eval closes its state.
    state_created: bool = false,
    alloc_ctx: AllocCtx = undefined,

    pub fn init(allocator: Allocator, options: Options) Host {
        return .{ .allocator = allocator, .options = options, .store = store_mod.Store.init(allocator) };
    }

    pub fn deinit(self: *Host) void {
        self.store.deinit();
        self.text_buf.deinit(self.allocator);
        self.console_buf.deinit(self.allocator);
        if (self.last_script_error) |message| self.allocator.free(message);
        self.last_script_error = null;
        if (self.committed_writes) |writes| self.allocator.free(writes);
        self.committed_writes = null;
    }

    pub fn takePartialOutput(self: *Host) PartialOutput {
        const text = self.text_buf.toOwnedSlice(self.allocator) catch "";
        const console = self.console_buf.toOwnedSlice(self.allocator) catch "";
        return .{
            .text = text,
            .console = console,
            .text_dropped_bytes = self.text_dropped_bytes,
            .console_dropped_bytes = self.console_dropped_bytes,
            .capture_limit_bytes = self.options.output_buffer_bytes,
        };
    }

    pub fn lastExceptionMessage(self: *const Host) ?[]const u8 {
        return self.last_script_error;
    }

    pub fn lastErrorStage(self: *const Host) ErrorStage {
        return self.last_error_stage;
    }

    pub fn runtimeCreated(self: Host) bool {
        return self.state_created;
    }

    pub fn cancelled(self: Host) bool {
        return self.cancelled_flag;
    }

    pub fn setToolBackend(self: *Host, backend: bindings.Backend) void {
        self.tool_backend = backend;
    }

    pub fn setToolSchemas(self: *Host, schemas: []const bindings.ToolSchema) void {
        self.tool_schemas = schemas;
    }

    pub fn setToolFace(self: *Host, face: []const bindings.Tool) void {
        self.tool_face = face;
    }

    fn cancelRequested(self: Host) bool {
        const flag = self.cancel_flag orelse return self.cancelled_flag;
        return flag.load(.seq_cst);
    }

    /// The last successful eval's buffered store writes as one
    /// codemode_store body, or null when nothing was written. The caller
    /// owns the result; a failed eval's writes are never committed (T-13).
    pub fn storeWritesJson(self: *Host, allocator: Allocator) error{OutOfMemory}!?[]u8 {
        const src = self.committed_writes orelse return null;
        return try allocator.dupe(u8, src);
    }

    pub fn eval(self: *Host, script: []const u8) (EvalError || Allocator.Error)!Result {
        try self.store.reset(self.store_initial);
        self.text_buf.clearRetainingCapacity();
        self.console_buf.clearRetainingCapacity();
        self.text_dropped_bytes = 0;
        self.console_dropped_bytes = 0;
        self.timed_out = false;
        self.cancelled_flag = false;
        if (self.last_script_error) |message| {
            self.allocator.free(message);
            self.last_script_error = null;
        }
        self.last_error_stage = .runtime;
        const timeout_ms: i64 = std.math.cast(i64, self.options.timeout_ms) orelse std.math.maxInt(i64);
        self.deadline_ms = io_mod.milliTimestamp() +| timeout_ms;

        self.alloc_ctx = .{
            .allocator = self.allocator,
            .limit = self.options.memory_limit_bytes,
            .host = self,
        };
        const state = c.lua_newstate(luaAlloc, &self.alloc_ctx) orelse return error.RuntimeInitFailed;
        defer c.lua_close(state);
        self.state_created = true;

        // A panic backstop: re-raise so any protected frame still catches an
        // error that would otherwise reach abort(). The installation and the
        // rendering below run under protection so this is a last resort.
        _ = c.lua_atpanic(state, panicHandler);

        // Global installation can raise (a tight memory limit makes luaopen
        // fail); run it protected so the failure maps to an error, not abort.
        c.lua_pushcclosure(state, installGlobalsCallback, 0);
        const install_status = c.lua_pcallk(state, 0, 0, 0, 0, null);
        if (install_status != c.LUA_OK) {
            if (install_status == c.LUA_ERRMEM) return error.MemoryLimit;
            self.captureErrorMessage(state);
            return error.BindingFailed;
        }

        // Mode "t" accepts text chunks only; a precompiled binary chunk is
        // refused so the sandbox never loads bytecode.
        const load_status = c.luaL_loadbufferx(state, script.ptr, script.len, "codemode.lua", "t");
        if (load_status != c.LUA_OK) {
            self.last_error_stage = .compile;
            return self.mapLuaError(state, load_status);
        }

        // The instruction hook enforces the deadline and the cancel flag
        // while the chunk runs; cancel is checked first so it wins.
        c.lua_sethook(state, instructionHook, c.LUA_MASKCOUNT, 10_000);
        const run_status = c.lua_pcallk(state, 0, 1, 0, 0, null);
        if (run_status != c.LUA_OK) {
            self.last_error_stage = .runtime;
            return self.mapLuaError(state, run_status);
        }

        // A budget death is authoritative even when the script caught the
        // hook's error (pcall) or a coroutine.resume swallowed it: the eval
        // must not report success past its budget (host.zig parity).
        if (self.cancelRequested()) {
            self.cancelled_flag = true;
            return error.Cancelled;
        }
        if (self.timed_out) return error.Timeout;

        // Render under protection: a hostile __tostring or a conversion error
        // must surface as a ScriptError, never abort the process.
        c.lua_pushcclosure(state, renderResultCallback, 0);
        c.lua_pushvalue(state, -2);
        const render_status = c.lua_pcallk(state, 1, 1, 0, 0, null);
        if (render_status != c.LUA_OK) {
            self.last_error_stage = .runtime;
            return self.mapLuaError(state, render_status);
        }
        var rendered_len: usize = 0;
        const rendered_ptr = c.lua_tolstring(state, -1, &rendered_len) orelse return error.ScriptError;
        const rendered = try self.allocator.dupe(u8, rendered_ptr[0..rendered_len]);
        errdefer self.allocator.free(rendered);
        const text = try self.text_buf.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(text);
        const console = try self.console_buf.toOwnedSlice(self.allocator);

        // Commit this eval's store writes only now that it succeeded; a
        // later failed eval leaves these intact and never adds its own. An
        // allocation failure here propagates rather than silently dropping.
        const writes = self.store.writesJson(self.allocator) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
        if (self.committed_writes) |old| self.allocator.free(old);
        self.committed_writes = writes;

        return .{
            .value = rendered,
            .text = text,
            .console = console,
            .text_dropped_bytes = self.text_dropped_bytes,
            .console_dropped_bytes = self.console_dropped_bytes,
            .capture_limit_bytes = self.options.output_buffer_bytes,
            .allocator = self.allocator,
        };
    }

    /// Maps a non-OK Lua status to the host error set. Cancel wins over
    /// timeout. Memory is classified per error (status or the engine's OOM
    /// message), never from a sticky flag, so a caught OOM does not poison a
    /// later ordinary error. Anything else is a ScriptError whose message is
    /// kept for the model.
    fn mapLuaError(self: *Host, state: *c.lua_State, status: c_int) EvalError {
        if (self.cancelled_flag or self.cancelRequested()) {
            self.cancelled_flag = true;
            return error.Cancelled;
        }
        if (self.timed_out) return error.Timeout;
        if (status == c.LUA_ERRMEM or errorIsOutOfMemory(state)) return error.MemoryLimit;
        self.captureErrorMessage(state);
        return error.ScriptError;
    }

    /// Keeps the script-visible error text. A plain string or number is read
    /// directly; any other error object is rendered through a protected
    /// luaL_tolstring so error({code=1}) still yields a message and a hostile
    /// __tostring cannot abort.
    fn captureErrorMessage(self: *Host, state: *c.lua_State) void {
        var len: usize = 0;
        if (c.lua_tolstring(state, -1, &len)) |ptr| {
            self.last_script_error = self.allocator.dupe(u8, ptr[0..len]) catch null;
            return;
        }
        c.lua_pushcclosure(state, tostringCallback, 0);
        c.lua_pushvalue(state, -2);
        const status = c.lua_pcallk(state, 1, 1, 0, 0, null);
        if (status == c.LUA_OK) {
            var len2: usize = 0;
            if (c.lua_tolstring(state, -1, &len2)) |ptr| {
                self.last_script_error = self.allocator.dupe(u8, ptr[0..len2]) catch null;
            }
        }
        // Drop the rendered string (or the protection's error), keeping the
        // original error object on top for the caller's stack discipline.
        c.lua_settop(state, -2);
    }
};

/// True when the error object on top of the stack carries the engine's
/// out-of-memory message. Read per error, mirroring host.zig isOutOfMemory.
fn errorIsOutOfMemory(state: *c.lua_State) bool {
    var len: usize = 0;
    const ptr = c.lua_tolstring(state, -1, &len) orelse return false;
    return std.mem.find(u8, ptr[0..len], "not enough memory") != null;
}

/// Protected luaL_tolstring of argument 1, leaving the string as the result.
fn tostringCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    var len: usize = 0;
    _ = c.luaL_tolstring(l, 1, &len);
    return 1;
}

/// Panic backstop: re-raise the pending error so a protected frame, if one
/// exists, catches it instead of the default abort().
fn panicHandler(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    _ = c.lua_error(l);
    return 0;
}

/// The counting allocator. Honors the byte limit by refusing the allocation
/// (Lua then raises a memory error). Lua casts every block to structs holding
/// doubles and pointers, so the memory must carry LUAI_MAXALIGN alignment,
/// not u8 alignment.
fn luaAlloc(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const ctx: *AllocCtx = @ptrCast(@alignCast(ud orelse return null));
    if (nsize == 0) {
        if (ptr) |p| {
            const mem: []align(16) u8 = @as([*]align(16) u8, @ptrCast(@alignCast(p)))[0..osize];
            ctx.allocator.free(mem);
            ctx.used -|= osize;
        }
        return null;
    }
    const old: usize = if (ptr != null) osize else 0;
    const new_total = ctx.used - old + nsize;
    if (new_total > ctx.limit) return null;
    const new_mem = ctx.allocator.alignedAlloc(u8, .@"16", nsize) catch return null;
    if (ptr) |p| {
        const old_mem: []align(16) u8 = @as([*]align(16) u8, @ptrCast(@alignCast(p)))[0..osize];
        const copy_len = @min(osize, nsize);
        @memcpy(new_mem[0..copy_len], old_mem[0..copy_len]);
        ctx.allocator.free(old_mem);
    }
    ctx.used = new_total;
    return new_mem.ptr;
}

fn hostFromState(state: ?*c.lua_State) ?*Host {
    const l = state orelse return null;
    var ud: ?*anyopaque = null;
    _ = c.lua_getallocf(l, &ud);
    const ctx: *AllocCtx = @ptrCast(@alignCast(ud orelse return null));
    return ctx.host;
}

/// Instruction hook: raises a Lua error when the cancel flag is set or the
/// deadline passes. Cancel is checked first so it wins when both apply. Once
/// a budget death is latched the hook escalates to every instruction and
/// re-raises immediately, so a script that catches the error in pcall cannot
/// settle back into a long spin between hook checks.
fn instructionHook(state: ?*c.lua_State, _: [*c]c.lua_Debug) callconv(.c) void {
    const l = state orelse return;
    const host = hostFromState(l) orelse return;
    if (host.cancelled_flag or host.cancelRequested()) {
        host.cancelled_flag = true;
        c.lua_sethook(l, instructionHook, c.LUA_MASKCOUNT, 1);
        raiseError(l, "codemode cancelled");
    }
    if (host.timed_out or (host.deadline_ms != 0 and io_mod.milliTimestamp() >= host.deadline_ms)) {
        host.timed_out = true;
        c.lua_sethook(l, instructionHook, c.LUA_MASKCOUNT, 1);
        raiseError(l, "codemode timed out");
    }
}

/// Raises a Lua error with a plain message (no format interpretation).
fn raiseError(state: *c.lua_State, message: []const u8) noreturn {
    _ = c.lua_pushlstring(state, message.ptr, message.len);
    _ = c.lua_error(state);
    unreachable;
}

const AppendOutcome = enum { complete, truncated, out_of_memory };

/// Appends what fits under the capture cap and counts the dropped bytes, so
/// the text and console streams never cross. Mirrors host.zig appendCapped.
fn appendCapped(host: *Host, out: *std.ArrayList(u8), dropped: *usize, bytes: []const u8) AppendOutcome {
    if (bytes.len == 0) return .complete;
    const remaining = host.options.output_buffer_bytes -| out.items.len;
    if (remaining == 0) {
        dropped.* += bytes.len;
        return .truncated;
    }
    const take = @min(bytes.len, remaining);
    out.appendSlice(host.allocator, bytes[0..take]) catch return .out_of_memory;
    if (take < bytes.len) {
        dropped.* += bytes.len - take;
        return .truncated;
    }
    return .complete;
}

/// Opens only the safe libraries and installs the host globals. io, os,
/// package and debug are never opened; the reachable base loaders are
/// removed so a script cannot escape the sandbox. Runs as a protected C
/// closure so a library-open failure maps to an error instead of aborting.
fn installGlobalsCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    // base sets its functions directly on the global table.
    _ = c.luaopen_base(l);
    c.lua_settop(l, -2);
    const libs = [_]struct { name: [*:0]const u8, open: c.lua_CFunction }{
        .{ .name = c.LUA_TABLIBNAME, .open = c.luaopen_table },
        .{ .name = c.LUA_STRLIBNAME, .open = c.luaopen_string },
        .{ .name = c.LUA_MATHLIBNAME, .open = c.luaopen_math },
        .{ .name = c.LUA_UTF8LIBNAME, .open = c.luaopen_utf8 },
        .{ .name = c.LUA_COLIBNAME, .open = c.luaopen_coroutine },
    };
    for (libs) |lib| {
        c.luaL_requiref(l, lib.name, lib.open, 1);
        c.lua_settop(l, -2);
    }

    // Drop the base loaders that could reach the filesystem or the package
    // system. collectgarbage stays: it cannot escape the sandbox.
    for ([_][*:0]const u8{ "dofile", "loadfile", "load", "loadstring", "require" }) |name| {
        c.lua_pushnil(l);
        c.lua_setglobal(l, name);
    }

    registerClosure(l, "print", printCallback);
    registerClosure(l, "store", storeCallback);
    registerClosure(l, "load", loadCallback);

    c.lua_newtable(l);
    c.lua_pushcclosure(l, consoleLogCallback, 0);
    c.lua_setfield(l, -2, "log");
    c.lua_setglobal(l, "console");

    c.lua_newtable(l);
    c.lua_pushcclosure(l, toolsCallCallback, 0);
    c.lua_setfield(l, -2, "call");
    c.lua_setglobal(l, "tools");
    return 0;
}

fn registerClosure(state: *c.lua_State, name: [*:0]const u8, func: c.lua_CFunction) void {
    c.lua_pushcclosure(state, func, 0);
    c.lua_setglobal(state, name);
}

/// Renders the chunk's return value (argument 1) to a string result. Runs as
/// a protected C closure. The arena used for table JSON is freed before any
/// raise so an error never leaks it.
fn renderResultCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    const host = hostFromState(l) orelse return 0;
    const idx: c_int = 1;
    switch (c.lua_type(l, idx)) {
        c.LUA_TNIL, c.LUA_TNONE => {
            _ = c.lua_pushlstring(l, "", 0);
            return 1;
        },
        c.LUA_TSTRING => {
            var len: usize = 0;
            const ptr = c.lua_tolstring(l, idx, &len);
            _ = c.lua_pushlstring(l, ptr, len);
            return 1;
        },
        c.LUA_TNUMBER => {
            const owned = if (c.lua_isinteger(l, idx) != 0)
                host.allocator.print("{d}", .{c.lua_tointegerx(l, idx, null)})
            else
                host.allocator.print("{d}", .{c.lua_tonumberx(l, idx, null)});
            const bytes = owned catch raiseError(l, "out of memory");
            _ = c.lua_pushlstring(l, bytes.ptr, bytes.len);
            host.allocator.free(bytes);
            return 1;
        },
        c.LUA_TTABLE => {
            var arena_state = std.heap.ArenaAllocator.init(host.allocator);
            const arena = arena_state.allocator();
            const json = blk: {
                const value = luaToJsonTop(arena, l, idx) catch |err| {
                    arena_state.deinit();
                    raiseConversionError(l, err);
                };
                break :blk jsonStringifyAlloc(arena, value) catch {
                    arena_state.deinit();
                    raiseError(l, "out of memory");
                };
            };
            _ = c.lua_pushlstring(l, json.ptr, json.len);
            arena_state.deinit();
            return 1;
        },
        else => {
            // Lua's tostring; a hostile __tostring raises into the protection.
            var len: usize = 0;
            _ = c.luaL_tolstring(l, idx, &len);
            return 1;
        },
    }
}

/// print(...): tab-separated args plus a newline, into the text buffer.
fn printCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    const host = hostFromState(l) orelse return 0;
    const n = c.lua_gettop(l);
    var i: c_int = 1;
    while (i <= n) : (i += 1) {
        if (i > 1) _ = appendCapped(host, &host.text_buf, &host.text_dropped_bytes, "\t");
        appendArg(host, l, i, &host.text_buf, &host.text_dropped_bytes);
    }
    _ = appendCapped(host, &host.text_buf, &host.text_dropped_bytes, "\n");
    return 0;
}

/// console.log(...): space-separated args plus a newline, into the console
/// buffer, mirroring host.zig.
fn consoleLogCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    const host = hostFromState(l) orelse return 0;
    const n = c.lua_gettop(l);
    var i: c_int = 1;
    while (i <= n) : (i += 1) {
        if (i > 1) _ = appendCapped(host, &host.console_buf, &host.console_dropped_bytes, " ");
        appendArg(host, l, i, &host.console_buf, &host.console_dropped_bytes);
    }
    _ = appendCapped(host, &host.console_buf, &host.console_dropped_bytes, "\n");
    return 0;
}

/// Renders one argument through Lua's tostring and appends it under the cap.
fn appendArg(host: *Host, l: *c.lua_State, idx: c_int, out: *std.ArrayList(u8), dropped: *usize) void {
    c.lua_pushvalue(l, idx);
    var len: usize = 0;
    const ptr = c.luaL_tolstring(l, -1, &len);
    _ = appendCapped(host, out, dropped, ptr[0..len]);
    c.lua_settop(l, -3);
}

/// store(key, value): buffers a write; nil deletes. Writes reach the session
/// only after the eval succeeds (T-13). The arena is freed before any raise
/// so a refused write leaks nothing.
fn storeCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    const host = hostFromState(l) orelse return 0;
    var key_len: usize = 0;
    const key_ptr = c.luaL_checklstring(l, 1, &key_len);
    const key = key_ptr[0..key_len];
    if (c.lua_gettop(l) < 2 or c.lua_type(l, 2) == c.LUA_TNIL) {
        host.store.set(key, null) catch |err| raiseStoreError(l, err);
        return 0;
    }
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    const arena = arena_state.allocator();
    const value = luaToJsonTop(arena, l, 2) catch |err| {
        arena_state.deinit();
        raiseConversionError(l, err);
    };
    const json = jsonStringifyAlloc(arena, value) catch {
        arena_state.deinit();
        raiseError(l, "store() out of memory");
    };
    // store.set copies the value on success and stores nothing on refusal,
    // so the arena can be freed before the error is raised.
    const set_result = host.store.set(key, json);
    arena_state.deinit();
    set_result catch |err| raiseStoreError(l, err);
    return 0;
}

fn raiseStoreError(l: *c.lua_State, err: store_mod.Store.SetError) noreturn {
    switch (err) {
        error.OutOfMemory => raiseError(l, "store() out of memory"),
        error.ValueTooLarge => raiseError(l, "store() value is too large"),
        error.StoreFull => raiseError(l, "store is full"),
    }
}

/// load(key): the stored JSON parsed fresh into a Lua value, or nil.
fn loadCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    const host = hostFromState(l) orelse return 0;
    var key_len: usize = 0;
    const key_ptr = c.luaL_checklstring(l, 1, &key_len);
    const json = host.store.get(key_ptr[0..key_len]) orelse {
        c.lua_pushnil(l);
        return 1;
    };
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    const arena = arena_state.allocator();
    const parsed = json_decode.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
        arena_state.deinit();
        c.lua_pushnil(l);
        return 1;
    };
    jsonValueToLua(l, parsed, 0) catch |err| {
        arena_state.deinit();
        raiseConversionError(l, err);
    };
    arena_state.deinit();
    return 1;
}

/// tools.call(name, args): synchronous. Whitelist-checks the name against the
/// injected face, serializes the args table to JSON, forwards to the backend,
/// and parses the JSON response into a Lua table. An unknown name raises
/// before the backend is ever called. The arena and the backend result are
/// freed before any raise so an error leaks nothing.
fn toolsCallCallback(state: ?*c.lua_State) callconv(.c) c_int {
    const l = state orelse return 0;
    const host = hostFromState(l) orelse return 0;

    if (host.cancelRequested()) {
        host.cancelled_flag = true;
        raiseError(l, "codemode cancelled");
    }
    if (host.deadline_ms != 0 and io_mod.milliTimestamp() >= host.deadline_ms) {
        host.timed_out = true;
        raiseError(l, "codemode timed out");
    }
    if (c.lua_gettop(l) < 1) raiseError(l, "tools.call requires a tool name");

    var name_len: usize = 0;
    const name_ptr = c.luaL_checklstring(l, 1, &name_len);
    const name = name_ptr[0..name_len];
    const tool = bindings.findIn(host.tool_face, name) orelse {
        var buf: [256]u8 = undefined;
        const msg = std.mem.print(&buf, "unknown tool: {s}", .{name}) catch "unknown tool";
        raiseError(l, msg);
    };

    const backend = host.tool_backend orelse raiseError(l, "codemode tool has no backend");

    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    const arena = arena_state.allocator();
    const args_json: []const u8 = blk: {
        if (c.lua_gettop(l) >= 2 and c.lua_type(l, 2) == c.LUA_TTABLE) {
            const value = luaToJsonTop(arena, l, 2) catch |err| {
                arena_state.deinit();
                raiseConversionError(l, err);
            };
            break :blk jsonStringifyAlloc(arena, value) catch {
                arena_state.deinit();
                raiseError(l, "tools.call args are not JSON-serializable");
            };
        }
        if (c.lua_gettop(l) >= 2 and c.lua_type(l, 2) == c.LUA_TSTRING) {
            var len: usize = 0;
            const ptr = c.lua_tolstring(l, 2, &len);
            break :blk ptr[0..len];
        }
        break :blk "{}";
    };

    const result = backend.call(backend.ctx, host.allocator, tool, args_json) catch |err| {
        arena_state.deinit();
        var buf: [512]u8 = undefined;
        const msg = std.mem.print(&buf, "codemode tool {s} failed: {s}", .{ tool.name, @errorName(err) }) catch "codemode tool call failed";
        raiseError(l, msg);
    };

    const parsed = json_decode.parseFromSliceLeaky(std.json.Value, arena, result, .{}) catch {
        // A non-JSON response still reaches the script as a raw string.
        _ = c.lua_pushlstring(l, result.ptr, result.len);
        host.allocator.free(result);
        arena_state.deinit();
        return 1;
    };
    jsonValueToLua(l, parsed, 0) catch |err| {
        host.allocator.free(result);
        arena_state.deinit();
        raiseConversionError(l, err);
    };
    host.allocator.free(result);
    arena_state.deinit();
    return 1;
}

/// Maps a converter error to a Lua error. Called only after the caller has
/// freed its arena and any backend result, so raising leaks nothing.
fn raiseConversionError(l: *c.lua_State, err: anyerror) noreturn {
    if (err == error.OutOfMemory) raiseError(l, "out of memory");
    raiseError(l, "value is not JSON-serializable");
}

/// Serializes a JSON value with the shared allocating writer, mirroring
/// store.zig. The caller owns the returned slice.
fn jsonStringifyAlloc(allocator: Allocator, value: std.json.Value) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Top-level Lua -> JSON conversion. Holds an ancestor set on the Lua stack
/// so a cyclic table raises instead of recursing forever.
fn luaToJsonTop(arena: Allocator, l: *c.lua_State, idx: c_int) error{ OutOfMemory, NotSerializable }!std.json.Value {
    const abs = c.lua_absindex(l, idx);
    c.lua_newtable(l);
    const seen = c.lua_gettop(l);
    const value = luaToJsonValue(arena, l, abs, 0, seen) catch |err| {
        c.lua_settop(l, seen - 1);
        return err;
    };
    c.lua_settop(l, seen - 1);
    return value;
}

/// Builds a std.json.Value from the Lua value at idx, in the arena. Tables
/// become arrays when their keys are exactly 1..n, objects otherwise. Values
/// JSON cannot carry (functions, threads, userdata), cycles, and nesting past
/// the bound return NotSerializable so the caller raises.
fn luaToJsonValue(arena: Allocator, l: *c.lua_State, idx: c_int, depth: usize, seen: c_int) error{ OutOfMemory, NotSerializable }!std.json.Value {
    if (depth > max_json_depth) return error.NotSerializable;
    switch (c.lua_type(l, idx)) {
        c.LUA_TNIL => return .null,
        c.LUA_TBOOLEAN => return .{ .bool = c.lua_toboolean(l, idx) != 0 },
        c.LUA_TNUMBER => {
            if (c.lua_isinteger(l, idx) != 0) return .{ .integer = c.lua_tointegerx(l, idx, null) };
            return .{ .float = c.lua_tonumberx(l, idx, null) };
        },
        c.LUA_TSTRING => {
            var len: usize = 0;
            const ptr = c.lua_tolstring(l, idx, &len);
            return .{ .string = try arena.dupe(u8, ptr[0..len]) };
        },
        c.LUA_TTABLE => return try tableToJson(arena, l, idx, depth, seen),
        else => return error.NotSerializable,
    }
}

fn tableToJson(arena: Allocator, l: *c.lua_State, idx: c_int, depth: usize, seen: c_int) error{ OutOfMemory, NotSerializable }!std.json.Value {
    // Reserve Lua stack for this frame's pushes before recursing; the C
    // stack guarantee is only LUA_MINSTACK and overflow corrupts the heap.
    if (c.lua_checkstack(l, 8) == 0) return error.OutOfMemory;
    const abs = c.lua_absindex(l, idx);

    // Cycle guard: a table already on the ancestor path cannot be serialized.
    const ptr = c.lua_topointer(l, abs);
    _ = c.lua_rawgetp(l, seen, ptr);
    const is_cycle = c.lua_type(l, -1) != c.LUA_TNIL;
    c.lua_settop(l, -2);
    if (is_cycle) return error.NotSerializable;
    c.lua_pushboolean(l, 1);
    c.lua_rawsetp(l, seen, ptr);

    const Entry = struct { key: std.json.Value, val: std.json.Value, int_key: ?i64 };
    var entries: std.ArrayList(Entry) = .empty;
    var all_int = true;
    var maxn: i64 = 0;
    c.lua_pushnil(l);
    while (c.lua_next(l, abs) != 0) {
        const val = try luaToJsonValue(arena, l, -1, depth + 1, seen);
        const kt = c.lua_type(l, -2);
        var int_key: ?i64 = null;
        var keyv: std.json.Value = undefined;
        if (kt == c.LUA_TNUMBER and c.lua_isinteger(l, -2) != 0) {
            const n = c.lua_tointegerx(l, -2, null);
            int_key = n;
            if (n < 1) all_int = false;
            if (n > maxn) maxn = n;
            keyv = .{ .integer = n };
        } else if (kt == c.LUA_TNUMBER) {
            all_int = false;
            keyv = .{ .string = try arena.print("{d}", .{c.lua_tonumberx(l, -2, null)}) };
        } else if (kt == c.LUA_TSTRING) {
            all_int = false;
            var len: usize = 0;
            const kptr = c.lua_tolstring(l, -2, &len);
            keyv = .{ .string = try arena.dupe(u8, kptr[0..len]) };
        } else if (kt == c.LUA_TBOOLEAN) {
            all_int = false;
            keyv = .{ .string = if (c.lua_toboolean(l, -2) != 0) "true" else "false" };
        } else {
            // Render the default kind:address form without invoking
            // __tostring, so a hostile metamethod cannot raise mid-traversal.
            all_int = false;
            const kind = std.mem.span(c.lua_typename(l, kt));
            const kp = c.lua_topointer(l, -2);
            const addr: usize = if (kp) |p| @intFromPtr(p) else 0;
            keyv = .{ .string = try arena.print("{s}: 0x{x}", .{ kind, addr }) };
        }
        try entries.append(arena, .{ .key = keyv, .val = val, .int_key = int_key });
        // Pop the value, keeping the key for lua_next. The non-string key
        // branch above pushes nothing extra, so one pop restores the pair.
        c.lua_settop(l, -2);
    }

    // Unmark so a shared (non-cyclic) reference elsewhere still serializes.
    c.lua_pushnil(l);
    c.lua_rawsetp(l, seen, ptr);

    const count = entries.items.len;
    if (all_int and count > 0 and maxn == @as(i64, @intCast(count))) {
        var arr = std.json.Array.init(arena);
        var i: usize = 0;
        while (i < count) : (i += 1) try arr.append(.null);
        for (entries.items) |e| {
            arr.items[@intCast(e.int_key.? - 1)] = e.val;
        }
        return .{ .array = arr };
    }
    var obj: std.json.ObjectMap = .empty;
    for (entries.items) |e| {
        const key_str = switch (e.key) {
            .string => |s| s,
            .integer => |n| try arena.print("{d}", .{n}),
            else => "",
        };
        try obj.put(arena, key_str, e.val);
    }
    return .{ .object = obj };
}

/// Pushes one Lua value representing the JSON value. Objects and arrays become
/// tables. Reserves Lua stack before pushing and bounds nesting; an error is
/// returned (not raised) so the caller can free its arena before raising.
fn jsonValueToLua(l: *c.lua_State, value: std.json.Value, depth: usize) error{ OutOfMemory, NotSerializable }!void {
    if (depth > max_json_depth) return error.NotSerializable;
    if (c.lua_checkstack(l, 8) == 0) return error.OutOfMemory;
    switch (value) {
        .null => c.lua_pushnil(l),
        .bool => |b| c.lua_pushboolean(l, if (b) 1 else 0),
        .integer => |n| c.lua_pushinteger(l, n),
        .float => |f| c.lua_pushnumber(l, f),
        .number_string => |s| _ = c.lua_pushlstring(l, s.ptr, s.len),
        .string => |s| _ = c.lua_pushlstring(l, s.ptr, s.len),
        .array => |arr| {
            c.lua_createtable(l, @intCast(arr.items.len), 0);
            for (arr.items, 1..) |item, i| {
                try jsonValueToLua(l, item, depth + 1);
                c.lua_rawseti(l, -2, @intCast(i));
            }
        },
        .object => |obj| {
            c.lua_createtable(l, 0, @intCast(obj.count()));
            for (obj.keys(), obj.values()) |key, val| {
                _ = c.lua_pushlstring(l, key.ptr, key.len);
                try jsonValueToLua(l, val, depth + 1);
                c.lua_settable(l, -3);
            }
        },
    }
}
