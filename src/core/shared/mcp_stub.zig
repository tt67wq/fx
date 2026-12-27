//! Inert compatibility surface for the removed MCP engine (no servers, no connections).

const DeletedToolMcpRuntime = struct {
    pub const RuntimeCapabilities = struct {};
    pub const ValidationResult = union(enum) { valid, invalid: []const u8, not_available };
    pub const CallResult = struct {};
    pub const SearchResult = struct {};
    pub const ToolSchemaResult = struct {};
    pub const DefinitionSnapshot = struct {};
    pub const SelectedTool = struct {};
    pub const Binding = struct {};
    pub const Progress = struct {};
    pub const Status = enum { ok };
};
const DeletedMcpCallCapability = struct {
    pub const Capability = struct {};
    pub const Authorization = union(enum) { allow: struct {}, deny: []const u8 };
    pub const CallOutcome = struct {};
};

pub const ns_access_policy = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const testing_allocator = @import("testing_allocator.zig");
    pub const View = struct {
        attention_start: ?usize = null,
        layout: Layout = .{ .lead = 0, .choices = 0, .gap = 0, .tools = 0, .window = 1 },
        servers: []const ServerIdentity = &.{},
        owner_id: []u8 = &.{},
        tools: []const ToolIdentity = &.{},
        parent_id: []u8 = &.{},
        runtime_generation: u64 = 0,

        pub fn deinit(_: anytype, _: anytype) void {}
        pub fn clone(_: anytype, _: anytype) !View {
            return undefined;
        }
        pub fn server(_: anytype, _: anytype) ?ServerIdentity {
            return null;
        }
        pub fn tool(_: anytype, _: anytype) ?ToolIdentity {
            return null;
        }
    };
    pub const Layout = struct {
        lead: usize,
        choices: usize,
        gap: usize,
        tools: usize,
        window: usize,
    };
    pub fn authorityGeneration(_: anytype) u64 {
        return 0;
    }
    pub const ServerIdentity = struct {
        name: []u8 = &.{},
        connection_generation: u64 = 0,
        catalog_generation: u64 = 0,
        auth_generation: u64 = 0,
        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const ToolIdentity = struct {
        name: []u8 = &.{},
        server_name: []u8 = &.{},
        pub fn deinit(_: anytype, _: anytype) void {}
    };
};
pub const ns_catalog_state = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const text_utils = @import("text_utils.zig");
};
pub const ns_config = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
};
pub const ns_config_file = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const io_mod = @import("io.zig");
    pub fn read(_: anytype, _: anytype) !?[]u8 {
        return null;
    }
};
pub const ns_credentials = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const debug_trace = @import("debug_trace.zig");
    const io_mod = @import("io.zig");
    const json_decode = @import("json_decode.zig");
    const native_keychain = @import("../hosts/native_keychain.zig");
    const profile_paths = @import("profile_paths.zig");
    const secret = @import("../auth/secret.zig");
};
pub const ns_elicitation = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const testing_allocator = @import("testing_allocator.zig");
    pub const Capabilities = packed struct {
        form: bool = false,
        url: bool = false,

        pub fn supports(_: anytype, _: anytype) bool {
            return false;
        }
        pub fn any(_: anytype) bool {
            return false;
        }
    };
    pub const Wire = struct {};
    pub const Operation = union(enum) { none };
};
pub const ns_elicitation_interaction = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const json_decode = @import("json_decode.zig");
    const mem_utils = @import("mem_utils.zig");
    const testing_allocator = @import("testing_allocator.zig");
    const text_utils = @import("text_utils.zig");
    const tool_mcp_runtime = DeletedToolMcpRuntime;
    const types = @import("types.zig");
    pub fn respond(_: anytype, _: anytype, _: anytype, _: anytype) anyerror![]const u8 {
        return &.{};
    }
};
pub const ns_health = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    pub const LocalConfigInspection = struct {
        profile_diagnostic: ns_mcp_contract.ProfileConfigDiagnostic = .clear,
        snapshot: LocalConfigSnapshot,
        inspection_error: ?[]const u8 = null,

        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const InspectLocalConfigFn = *const fn (
        Allocator,
        []const u8,
    ) error{OutOfMemory}!LocalConfigInspection;
    pub const ConfiguredServerSnapshot = struct {
        configured_name: []u8,
        source: ns_mcp_contract.ConfigSource,
        scope: ns_mcp_contract.ConfigScope,
        workspace_admission: ?ns_mcp_contract.WorkspaceAdmission = null,
        required: bool,
        transport: ns_mcp_contract.McpTransport,

        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const ConfigurationIssue = struct {
        message: []u8,
    };
    pub const LocalConfigSnapshot = struct {
        servers: []ConfiguredServerSnapshot,
        configuration_issues: []ConfigurationIssue,
    };

    pub fn inspectLocalConfigUnavailable(alloc: Allocator, _: []const u8) error{OutOfMemory}!LocalConfigInspection {
        _ = alloc;
        return undefined;
    }
    pub fn noInspectLocal(_: Allocator, _: []const u8) error{OutOfMemory}!LocalConfigInspection {
        return .{ .snapshot = .{ .servers = &.{}, .configuration_issues = &.{} } };
    }
};
pub const ns_host = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const debug_trace = @import("debug_trace.zig");
    const tool_dispatch = @import("../tooling/tool_dispatch.zig");
    pub const LoadFn = *const fn (
        gpa: Allocator,
        workspace_root: []const u8,
        builtins: tool_dispatch.Registry,
        extras: Extras,
    ) anyerror!?*Host;
    pub const Extras = struct {
        questions: ns_elicitation.Capabilities = .{},
        notify: ?ns_runtime.Notify = null,
        slash_commands: bool = false,

        reuse: ?*Host = null,
    };
    pub const Host = struct {
        gpa: Allocator,
        runtime: Runtime,
        catalog: Catalog,
        notes: []const []const u8 = &.{},
        notes_mutex: std.Io.Mutex = .init,
        leases: usize = 0,
        retired: bool = false,

        pub fn stop(_: anytype) void {}
        pub fn retire(_: anytype) void {}
    };
    pub const Catalog = struct {
        gpa: Allocator,
        io: std.Io,
        runtime: *Runtime,
        builtins: tool_dispatch.Registry,
        names: tool_names.Registry,
        mutex: std.Io.Mutex = .init,
        lists: []List,
        serials: u64 = 0,

        pub fn wire(_: anytype, _: anytype) void {}
        pub fn snapshotToolNames(_: anytype, _: anytype, _: anytype) ![][]u8 {
            return undefined;
        }

        pub fn snapshotAccessView(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype) !?ns_access_policy.View {
            return null;
        }

        pub fn modelSnapshot(_: anytype, _: anytype) !ns_model_catalog.Snapshot {
            return .{};
        }
        pub fn runtimeCapabilities(_: anytype) DeletedToolMcpRuntime.RuntimeCapabilities {
            return undefined;
        }

        pub fn hasTool(_: anytype, _: anytype, _: anytype) bool {
            return false;
        }
        pub fn validateTool(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype) !DeletedToolMcpRuntime.ValidationResult {
            return undefined;
        }
        pub fn callTool(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype) !?DeletedToolMcpRuntime.CallResult {
            return null;
        }
        pub fn searchTools(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype) !DeletedToolMcpRuntime.SearchResult {
            return undefined;
        }
        pub fn toolSchema(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype) !?DeletedToolMcpRuntime.ToolSchemaResult {
            return null;
        }
        pub fn snapshotToolDefinition(_: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype, _: anytype) !DeletedToolMcpRuntime.DefinitionSnapshot {
            return undefined;
        }
    };
    const tool_names = inert_registry;
    pub const List = struct {
        bytes: std.ArrayList(u8) = .empty,
        spans: std.ArrayList(Span) = .empty,
    };
    pub const Span = struct { raw_start: u32 = 0, raw_len: u32 = 0, name_start: u32 = 0, name_len: u32 = 0 };
    pub const Runtime = ns_runtime.Runtime;
    pub fn signalServersForExit() void {}
    pub fn waitRetired() void {}
    pub const Notice = union(enum) {
        authorize: struct { server: []const u8, url: []const u8 },
        signed_in: []const u8,
        sign_in_failed: struct { server: []const u8, reason: []const u8 },
        needs_login: []const u8,
        not_saved: struct { server: []const u8, reason: []const u8 },
    };
    pub const Notify = struct { context: *anyopaque = undefined, notice: *const fn (context: *anyopaque, notice: Notice) void = undefined };
    pub const Status = struct {
        name: []const u8 = &.{},
        source: ns_mcp_contract.ConfigSource = @fromBackingInt(@intCast(0)),
        transport: ns_mcp_contract.McpTransport = @fromBackingInt(@intCast(0)),
        state: ns_runtime.State = .idle,
        version: ?[]const u8 = null,
        tools: usize = 0,
        last_error: ?[]const u8 = null,
        needs_login: bool = false,
        signed_in: bool = false,
        signing_in: bool = false,
        missing: ?[]const u8 = null,
        instructions: ?[]const u8 = null,
    };
    pub const menu = ns_menu;
    pub fn noLoadHost(gpa: Allocator, workspace_root: []const u8, builtins: tool_dispatch.Registry, extras: Extras) anyerror!?*Host {
        _ = gpa;
        _ = workspace_root;
        _ = builtins;
        _ = extras;
        return null;
    }
};
pub const ns_login = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const browser_callback = @import("../auth/browser_callback.zig");
};
pub const ns_mcp = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
};
pub const ns_mcp_call = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    pub const OwnerId = enum {};
};
pub const ns_mcp_call_bridge = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const capability_mod = DeletedMcpCallCapability;
    const command_runner = @import("../execution/command_runner.zig");
    const debug_trace = @import("debug_trace.zig");
    const io_mod = @import("io.zig");
    pub const Registration = struct {
        owner: ns_mcp_call.OwnerId,
        capability: capability_mod.Capability,
        hold: std.atomic.Value(u32) = .init(0),
        in_use: u32 = 0,
        token_hex: [wire.token_hex_len]u8,
        variables: [2]command_runner.EnvironmentVariable = undefined,
    };
    const wire = ns_mcp_call_wire;
    pub const supported = false;
};
pub const ns_mcp_call_client = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const capability_mod = DeletedMcpCallCapability;
    const io_mod = @import("io.zig");
};
pub const ns_mcp_call_wire = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const capability_mod = DeletedMcpCallCapability;
    pub const token_hex_len: usize = 64;
};
pub const ns_mcp_contract = struct {
    pub const max_profile_config_warning_key_bytes: usize = 128;
    pub const InspectProfileConfigFn = *const fn (
        Allocator,
    ) error{OutOfMemory}!ProfileConfigDiagnostic;
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    pub const ProfileConfigDiagnostic = union(enum) {
        clear,
        warning: ProfileConfigWarning,
        failed: anyerror,
    };
    pub const ProfileConfigWarning = struct {
        cause: ProfileConfigWarningCause,
        key_bytes: [max_profile_config_warning_key_bytes]u8 = undefined,
        key_len: u16 = 0,
        additional_matches: usize = 0,

        pub fn key(_: anytype) ?[]const u8 {
            return null;
        }
    };
    pub const ProfileConfigWarningCause = enum {
        ignored_mcp_servers_alias,
        suspicious_server_key,
        suspicious_key_scan_indeterminate,
    };
    pub const LoadFn = *const fn (
        gpa: Allocator,
        workspace_root: []const u8,
        builtins: tool_dispatch.Registry,
        extras: Extras,
    ) anyerror!?*Host;
    const tool_dispatch = @import("../tooling/tool_dispatch.zig");
    pub const Extras = ns_host.Extras;
    pub const Host = struct {
        gpa: Allocator,
        runtime: Runtime,
        catalog: Catalog,
        notes_mutex: std.Io.Mutex = .init,
        retired: bool = false,
    };
    pub const Catalog = struct {
        gpa: Allocator,
        io: std.Io,
        runtime: *Runtime,
        builtins: tool_dispatch.Registry,
        names: tool_names.Registry,
        mutex: std.Io.Mutex = .init,
        lists: []List,
        serials: u64 = 0,
    };
    pub const McpServerConfig = struct {
        name: []const u8 = &.{},
        source: ConfigSource = @fromBackingInt(@intCast(0)),
        scope: ConfigScope = @fromBackingInt(@intCast(0)),
        required: bool = false,
        always_loaded: bool = false,
        transport: McpTransport = @fromBackingInt(@intCast(0)),
        command: ?[]const u8 = null,
        args: []const []const u8 = &.{},
        cwd: ?[]const u8 = null,
        url: ?[]const u8 = null,

        pub fn deinit(_: anytype, _: anytype) void {}
    };
    const tool_names = inert_registry;
    pub const Progress = struct {
        progress: f64 = 0,
        total: ?f64 = null,
        message: ?[]const u8 = null,
    };
    pub const ProgressSink = struct {
        context: *anyopaque = undefined,
        callback: *const fn (*anyopaque, Progress) void = undefined,
    };
    pub const List = struct {
        bytes: std.ArrayList(u8) = .empty,
        spans: std.ArrayList(Span) = .empty,
    };
    pub const Span = struct { raw_start: u32 = 0, raw_len: u32 = 0, name_start: u32 = 0, name_len: u32 = 0 };
    pub const Runtime = ns_runtime.Runtime;
    pub const ConfigSource = enum { profile, workspace };
    pub const ConfigScope = enum { profile, workspace };
    pub const McpTransport = enum { stdio, http };
    pub const WorkspaceAdmission = enum { pending, approved, rejected };
    pub fn noInspectProfile(_: Allocator) error{OutOfMemory}!ProfileConfigDiagnostic {
        return .clear;
    }
};
pub const ns_menu = struct {
    //! The `/mcp` menu's logic: fx's picker
    //! showing servers. A server's actions are choices that run the `/mcp`
    //! verbs, so the menu adds nothing of its own. Pure: the shell's state owns
    //! one, and the footer draws it.
    //!
    //! TLA+ model: `tests/tla/mcp_host/HostLifecycle.tla`.

    const std = @import("std");
    const fuzzy_match = @import("fuzzy_match.zig");
    const text_utils = @import("text_utils.zig");
    const runtime = ns_runtime;

    pub const Screen = enum { list, server, confirm };

    pub const Choice = enum {
        login,
        logout,
        approve,
        reject,
        remove,

        pub fn label(c: Choice) []const u8 {
            return switch (c) {
                .login => "Log in",
                .logout => "Log out",
                .approve => "Approve",
                .reject => "Reject",
                .remove => "Remove",
            };
        }

        /// The `/mcp` verb it runs.
        pub fn verb(c: Choice) []const u8 {
            return @tagName(c);
        }

        /// Remove, approve, and reject ask first; login and logout are quick to undo.
        pub fn asks(c: Choice) bool {
            return switch (c) {
                .remove, .approve, .reject => true,
                .login, .logout => false,
            };
        }

        /// Remove and Reject ask on the choice's own row, with yes and no. An
        /// approval keeps its own screen: it shows everything it trusts.
        pub fn asksOnRow(c: Choice) bool {
            return c == .remove or c == .reject;
        }
    };

    /// One server as the menu shows it; borrowed from the host's snapshot.
    pub const Row = struct {
        status: runtime.Status,
        /// What it connects to or runs: what an approval trusts.
        target: ?[]const u8 = null,
    };

    pub const max_choices = 4;

    /// The choices a server offers: its next step first, Remove last.
    pub fn choices(row: Row, out: *[max_choices]Choice) []const Choice {
        const s = row.status;
        const project = s.source == .workspace;
        var n: usize = 0;
        if (s.state == .waiting_for_approval or s.state == .rejected) {
            out[n] = .approve;
            n += 1;
        } else if (s.needs_login) {
            out[n] = .login;
            n += 1;
        }
        if (s.signed_in and s.state != .waiting_for_approval and s.state != .rejected) {
            out[n] = .logout;
            n += 1;
        }
        if (project and s.state != .rejected) {
            out[n] = .reject;
            n += 1;
        }
        out[n] = .remove;
        n += 1;
        return out[0..n];
    }

    /// Servers match by name, as fx's other menus match, and the list keeps its
    /// own order (`fuzzy_match.Filter`); an empty filter keeps everything.
    const ServerMatches = struct {
        rows: []const Row,
        filter: []const u8,

        pub fn matchAt(self: ServerMatches, position: usize) ?fuzzy_match.Match {
            return fuzzy_match.match(self.filter, &.{.{ .text = self.rows[position].status.name }});
        }
    };

    /// What the menu knows of the open server's tools.
    pub const Tools = union(enum) {
        loading,
        needs_login,
        needs_approval,
        failed: []const u8,
        ready: []const Tool,
    };

    pub const Tool = struct { name: []const u8, description: []const u8 };

    /// A tool matches by its name or by the words of what it says it does, so a
    /// terse name is still found.
    const ToolMatches = struct {
        tools: []const Tool,
        filter: []const u8,

        pub fn matchAt(self: ToolMatches, position: usize) ?fuzzy_match.Match {
            const t = self.tools[position];
            return fuzzy_match.match(self.filter, &.{ .{ .text = t.name }, .{ .text = t.description, .kind = .text } });
        }
    };

    fn toolFilter(tools: []const Tool, filter: []const u8) fuzzy_match.Filter(ToolMatches) {
        return .init(.{ .tools = tools, .filter = filter }, tools.len);
    }

    /// How many tools `filter` keeps.
    pub fn toolCount(tools: Tools, filter: []const u8) usize {
        const all = switch (tools) {
            .ready => |t| t,
            else => return 0,
        };
        return toolFilter(all, filter).count();
    }

    /// The `n`th tool `filter` keeps.
    pub fn nthTool(tools: []const Tool, filter: []const u8, n: usize) ?Tool {
        return tools[toolFilter(tools, filter).at(n) orelse return null];
    }

    /// A server's screen below its title: its facts and a blank, its choices,
    /// then a blank and either the tools' heading and the tools, or one line
    /// saying why there are none.
    pub const Layout = struct {
        lead: usize,
        choices: usize,
        gap: usize,
        tools: usize,
        /// Lines the screen shows below its title.
        window: usize,
        /// While a sign-in waits for the browser: its address, wrapped, after
        /// the heading. Nothing there is selectable.
        waiting: usize = 0,

        pub fn lines(l: Layout) usize {
            return l.lead + l.choices + l.gap + l.waiting + l.tools;
        }

        pub fn selectable(l: Layout) usize {
            return l.choices + l.tools;
        }

        /// The line the `cursor`th selectable item is on.
        pub fn line(l: Layout, cursor: usize) usize {
            return if (cursor < l.choices) l.lead + cursor else l.lead + l.choices + l.gap + l.waiting + (cursor - l.choices);
        }

        /// Content lines shown; when everything doesn't fit, a row goes to the
        /// count of what's below.
        pub fn shown(l: Layout) usize {
            return if (l.lines() <= l.window) l.lines() else @max(l.window -| 1, 1);
        }
    };

    /// Whether a server's screen shows its last error; a login it needs is
    /// already its status.
    pub fn showsError(row: Row) bool {
        return row.status.last_error != null and !row.status.needs_login;
    }

    /// The tools as the screen tells them: a server that needs a login or an
    /// approval says so, rather than as a failure, even while a load is still on
    /// its way.
    pub fn toolsFor(row: Row, tools: Tools) Tools {
        if (tools == .ready) return tools;
        if (row.status.state == .waiting_for_approval) return .needs_approval;
        return if (row.status.needs_login) .needs_login else tools;
    }

    /// A server's screen with `filter` typed, which narrows its tools.
    pub fn serverLayout(row: Row, tools: Tools, filter: []const u8, window: usize) Layout {
        var buf: [max_choices]Choice = undefined;
        return .{
            // http or runs, file, status, protocol when known, and error when
            // there is one; then a blank.
            .lead = 3 + @as(usize, @intFromBool(row.status.version != null)) + @intFromBool(showsError(row)) + 1,
            .choices = choices(row, &buf).len,
            // A blank, then the heading or the reason there are no tools.
            .gap = 2,
            .tools = toolCount(tools, filter),
            .window = window,
        };
    }

    pub const name_capacity = 256;

    pub const State = struct {
        active: bool = false,
        screen: Screen = .list,
        selected_len: usize = 0,
        selected_buf: [name_capacity]u8 = undefined,
        /// On a server's screen: the selected item (its choices, then its
        /// tools), and the first line shown.
        cursor: usize = 0,
        top: usize = 0,
        confirm: ?Choice = null,
        /// On a question asked on its row: "no" is chosen instead of "yes".
        answer_no: bool = false,
        /// The list's filter, kept while a server's screen filters its tools.
        list_filter_len: usize = 0,
        list_filter_buf: [name_capacity]u8 = undefined,

        /// The selected server, kept by name so a reload doesn't move it.
        pub fn selectedName(s: *const State) []const u8 {
            return s.selected_buf[0..s.selected_len];
        }

        pub fn listFilter(s: *const State) []const u8 {
            return s.list_filter_buf[0..s.list_filter_len];
        }

        /// Keeps the list's filter, up to `name_capacity` bytes and never
        /// inside a character.
        pub fn keepListFilter(s: *State, filter: []const u8) void {
            var n = @min(filter.len, name_capacity);
            while (n > 0 and n < filter.len and filter[n] & 0xC0 == 0x80) n -= 1;
            s.list_filter_len = n;
            @memcpy(s.list_filter_buf[0..n], filter[0..n]);
        }

        fn select(s: *State, name: []const u8) void {
            s.selected_len = @min(name.len, name_capacity);
            @memcpy(s.selected_buf[0..s.selected_len], name[0..s.selected_len]);
        }

        /// Where the selection is in `rows`; the first row when it isn't there.
        pub fn selectedIndex(s: *const State, rows: []const Row) ?usize {
            if (rows.len == 0) return null;
            for (rows, 0..) |r, i| if (std.mem.eql(u8, r.status.name, s.selectedName())) return i;
            return 0;
        }
    };

    /// ← and → only choose between yes and no on a question asked on its row.
    pub const Key = enum { up, down, left, right, enter, escape };

    pub const Effect = union(enum) {
        none,
        close,
        /// A server opened: load its tools.
        open: []const u8,
        /// Back to the list: its tools aren't needed any more.
        back,
        run: struct { choice: Choice, server: []const u8 },
    };

    pub const View = struct {
        /// The servers the list shows, after the filter: the ones that work,
        /// then the ones that need attention, each by name.
        rows: []const Row,
        /// Where the servers that need attention start in `rows`; null when the
        /// list shows none.
        attention_start: ?usize = null,
        /// The open server, found by name among all servers; null once it's gone.
        open: ?Row = null,
        layout: Layout = .{ .lead = 0, .choices = 0, .gap = 0, .tools = 0, .window = 1 },
    };

    /// The lines a server's screen has below its title: the inline panel's 13
    /// rows less the title. That fits `http`, `file`, `status`, a blank, two
    /// choices, a blank, and a waiting sign-in's heading with four rows of
    /// address. A shorter panel moves its own view to keep the selection.
    pub const server_window: usize = 12;

    /// What `s` shows of `rows` with `filter` typed, the list's rows going into
    /// `buf`. On a server's screen `filter` narrows its tools instead.
    pub fn viewOf(s: *const State, rows: []const Row, filter: []const u8, tools: Tools, buf: []Row) View {
        var n: usize = 0;
        var open_row: ?Row = null;
        var attention_start: usize = 0;
        const servers: fuzzy_match.Filter(ServerMatches) = .init(.{ .rows = rows, .filter = filter }, rows.len);
        // The servers that work first, then the ones that need attention, each
        // group by name.
        for ([_]bool{ false, true }) |attention_pass| {
            if (attention_pass) attention_start = n;
            const group_start = n;
            for (rows, 0..) |r, position| {
                if (needsAttention(r.status) != attention_pass) continue;
                if (s.screen != .list and std.mem.eql(u8, r.status.name, s.selectedName())) open_row = r;
                if (n == buf.len or !servers.keeps(position)) continue;
                buf[n] = r;
                n += 1;
            }
            std.sort.insertion(Row, buf[group_start..n], {}, byName);
        }
        var v: View = .{ .rows = buf[0..n], .attention_start = if (attention_start < n) attention_start else null, .open = open_row };
        if (open_row) |r| v.layout = serverLayout(r, tools, filter, server_window);
        return v;
    }

    /// Alphabetical, ignoring case, like a directory listing.
    fn byName(_: void, a: Row, b: Row) bool {
        return std.ascii.lessThanIgnoreCase(a.status.name, b.status.name);
    }

    /// A new tool filter on a server's screen selects the first tool it keeps,
    /// so Enter can't run a choice by surprise; with no filter, or no tool
    /// left, the selection goes back to the first choice.
    pub fn filterChanged(s: *State, view: View, filtering: bool) void {
        if (s.screen != .server) return;
        const l = view.layout;
        s.cursor = if (filtering and l.tools > 0) l.choices else 0;
        s.top = 0;
        keepVisible(s, l);
    }

    pub fn open(s: *State) void {
        s.* = .{ .active = true };
    }

    /// Keeps a server's screen valid after its choices or tools changed, or
    /// after the server went away.
    pub fn settle(s: *State, view: View) Effect {
        if (s.screen == .list) return .none;
        if (view.open == null) {
            s.screen = .list;
            s.confirm = null;
            s.cursor = 0;
            s.top = 0;
            return .back;
        }
        const l = view.layout;
        if (l.selectable() > 0) s.cursor = @min(s.cursor, l.selectable() - 1) else s.cursor = 0;
        keepVisible(s, l);
        return .none;
    }

    pub fn press(s: *State, view: View, key: Key) Effect {
        switch (s.screen) {
            .list => {
                const i = s.selectedIndex(view.rows) orelse return if (key == .escape) .close else .none;
                switch (key) {
                    .up => s.select(view.rows[i -| 1].status.name),
                    .down => s.select(view.rows[@min(i + 1, view.rows.len - 1)].status.name),
                    .left, .right => {},
                    .enter => {
                        const name = view.rows[i].status.name;
                        s.select(name);
                        s.screen = .server;
                        s.cursor = 0;
                        s.top = 0;
                        return .{ .open = name };
                    },
                    .escape => return .close,
                }
                return .none;
            },
            .server => {
                const r = view.open orelse return settle(s, view);
                const l = view.layout;
                switch (key) {
                    .up => s.cursor -|= 1,
                    .down => if (s.cursor + 1 < l.selectable()) {
                        s.cursor += 1;
                    },
                    .left, .right => {},
                    .enter => {
                        var buf: [max_choices]Choice = undefined;
                        const cs = choices(r, &buf);
                        if (s.cursor >= cs.len) return .none;
                        const c = cs[s.cursor];
                        if (!c.asks()) return .{ .run = .{ .choice = c, .server = r.status.name } };
                        s.screen = .confirm;
                        s.confirm = c;
                        s.answer_no = false;
                        return .none;
                    },
                    .escape => {
                        s.screen = .list;
                        s.cursor = 0;
                        s.top = 0;
                        return .back;
                    },
                }
                keepVisible(s, l);
                return .none;
            },
            // Only the answer moves while a confirmation is open: ← chooses yes
            // and → no, and Enter on no is Esc.
            .confirm => {
                const r = view.open orelse return settle(s, view);
                const c = s.confirm.?;
                switch (key) {
                    .left => if (c.asksOnRow()) {
                        s.answer_no = false;
                    },
                    .right => if (c.asksOnRow()) {
                        s.answer_no = true;
                    },
                    .enter => if (c.asksOnRow() and s.answer_no) {
                        s.screen = .server;
                        s.confirm = null;
                        s.answer_no = false;
                    } else {
                        // A removed server has no screen to come back to.
                        s.screen = if (c == .remove) .list else .server;
                        s.confirm = null;
                        if (c == .remove) {
                            s.cursor = 0;
                            s.top = 0;
                        }
                        return .{ .run = .{ .choice = c, .server = r.status.name } };
                    },
                    .escape => {
                        s.screen = .server;
                        s.confirm = null;
                        s.answer_no = false;
                    },
                    .up, .down => {},
                }
                return .none;
            },
        }
    }

    fn keepVisible(s: *State, l: Layout) void {
        if (l.lines() <= l.window or s.cursor == 0) {
            s.top = 0;
            return;
        }
        const at = l.line(s.cursor);
        const shown = l.shown();
        if (at < s.top) s.top = at;
        if (at >= s.top + shown) s.top = at + 1 - shown;
        s.top = @min(s.top, l.lines() - shown);
    }

    /// How long news of a sign-in stays on the status line.
    pub const news_ms: i64 = 5000;

    /// The link a waiting sign-in offers when the browser didn't open, in the
    /// transcript and on the server's screen alike.
    pub const sign_in_link_label = "Open the sign-in page";

    /// The longest the status line waits for servers to finish starting.
    pub const startup_quiet_ms: i64 = 10_000;

    /// Whether servers started `since_start_ms` ago are done starting: none is
    /// still idle, connecting, or retrying, or `startup_quiet_ms` passed. Until
    /// then the count of servers that need the user would climb while they
    /// report in, so the status line waits and shows the total once.
    pub fn startupSettled(statuses: []const runtime.Status, since_start_ms: i64) bool {
        if (since_start_ms >= startup_quiet_ms) return true;
        for (statuses) |s| switch (s.state) {
            .idle, .connecting, .retrying => if (!needsAttention(s)) return false,
            else => {},
        };
        return true;
    }

    /// The servers the user already saw needing attention, by name, so the
    /// status line can stop repeating them once they've sent a prompt.
    pub const Seen = struct {
        pub const capacity = 128;
        hashes: [capacity]u64 = undefined,
        len: usize = 0,
        /// More servers needed attention than fit; every one counts as seen.
        overflowed: bool = false,

        /// Remembers every server in `statuses` that needs attention now.
        pub fn record(seen: *Seen, statuses: []const runtime.Status) void {
            seen.* = .{};
            for (statuses) |s| {
                if (!needsAttention(s)) continue;
                if (seen.len == capacity) {
                    seen.overflowed = true;
                    return;
                }
                seen.hashes[seen.len] = nameHash(s.name);
                seen.len += 1;
            }
        }

        pub fn contains(seen: *const Seen, name: []const u8) bool {
            if (seen.overflowed) return true;
            const h = nameHash(name);
            for (seen.hashes[0..seen.len]) |x| if (x == h) return true;
            return false;
        }

        fn nameHash(name: []const u8) u64 {
            return std.hash.Wyhash.hash(0, name);
        }
    };

    /// The servers in `statuses` that need attention and aren't in `seen`,
    /// copied into `out`: what the status line still has to say.
    pub fn unseen(statuses: []const runtime.Status, seen: *const Seen, out: []runtime.Status) []runtime.Status {
        var n: usize = 0;
        for (statuses) |s| {
            if (n == out.len) break;
            if (!needsAttention(s) or seen.contains(s.name)) continue;
            out[n] = s;
            n += 1;
        }
        return out[0..n];
    }

    /// What the status line says about MCP, written into `buf`: fresh news,
    /// else the sign-in waiting for the browser, else what needs the user until
    /// it's handled. Empty when nothing does: `/mcp` lists every server.
    /// `notes` counts config problems, which `/mcp list` shows.
    pub fn statusLine(buf: []u8, statuses: []const runtime.Status, signing_in: ?[]const u8, news: ?[]const u8, notes: usize) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        if (news) |text| {
            writeSafe(&w, text);
            return whole(w.buffered());
        }
        if (signing_in) |name| {
            w.writeAll("Signing in to ") catch {};
            writeSafe(&w, name);
            w.writeAll(" · /mcp") catch {};
            return whole(w.buffered());
        }
        var needs: usize = 0;
        var first: ?runtime.Status = null;
        for (statuses) |s| {
            if (!needsAttention(s)) continue;
            if (needs == 0) first = s;
            needs += 1;
        }
        if (needs == 1) {
            writeSafe(&w, first.?.name);
            w.print(" {s} · /mcp", .{attention(first.?).?}) catch {};
        } else if (needs > 1) {
            w.print("{d} MCP need attention · /mcp", .{needs}) catch {};
        } else if (notes > 0) {
            w.print("MCP config has {d} problem{s} · /mcp list", .{ notes, if (notes == 1) "" else "s" }) catch {};
        }
        return whole(w.buffered());
    }

    /// Whether a server waits on the user: the servers the status line counts,
    /// and the list's "Needs attention" group. A disabled or rejected server
    /// was the user's choice, so it doesn't.
    pub fn needsAttention(s: runtime.Status) bool {
        return s.state != .disabled and s.state != .rejected and attention(s) != null;
    }

    /// What a server needs from the user, if anything.
    fn attention(s: runtime.Status) ?[]const u8 {
        if (s.needs_login) return "needs login";
        return switch (s.state) {
            .waiting_for_approval => "is waiting for approval",
            .failed => "failed",
            .missing_env => "needs a variable",
            .invalid_env => "can't use a variable",
            else => null,
        };
    }

    /// Names and reasons come from config and servers: control characters,
    /// C1 included, become `?`.
    fn writeSafe(w: *std.Io.Writer, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            const c1 = c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f;
            if (c < 0x20 or c == 0x7f or c1) {
                w.writeByte('?') catch return;
                if (c1) i += 1;
            } else w.writeByte(c) catch return;
        }
    }

    /// A full buffer may end inside a character; drop the partial one.
    fn whole(bytes: []const u8) []const u8 {
        var end = bytes.len;
        while (end > 0 and !std.unicode.utf8ValidateSlice(bytes[0..end])) end -= 1;
        return bytes[0..end];
    }

    const testing = std.testing;

    fn testRow(name: []const u8, state: runtime.State, extra: struct {
        source: @FieldType(runtime.Status, "source") = .profile,
        transport: @FieldType(runtime.Status, "transport") = .http,
        needs_login: bool = false,
        signed_in: bool = false,
    }) Row {
        return .{ .status = .{
            .name = name,
            .source = extra.source,
            .transport = extra.transport,
            .state = state,
            .needs_login = extra.needs_login,
            .signed_in = extra.signed_in,
        } };
    }

    fn choiceList(r: Row, buf: *[max_choices]Choice) []const Choice {
        return choices(r, buf);
    }
};
pub const ns_model = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const context_limits = @import("../config/context_limits.zig");
    const debug_trace = @import("debug_trace.zig");
    const lexical_relevance = @import("lexical_relevance.zig");
    const permissions = @import("../permissions/permissions.zig");
    const tool_dispatch = @import("../tooling/tool_dispatch.zig");
    const tool_mcp_runtime = DeletedToolMcpRuntime;
    const tool_result_limits = @import("../tooling/tool_result_limits.zig");
    const tool_runtime = @import("../tooling/tool_runtime.zig");
    const types = @import("types.zig");
};
pub const ns_model_catalog = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const mcp_call_capability = DeletedMcpCallCapability;
    const model_context_encoding = @import("model_context_encoding.zig");
    const sort_utils = @import("sort_utils.zig");
    const testing_allocator = @import("testing_allocator.zig");
    pub const Snapshot = struct {
        servers: []ServerSummary = &.{},

        pub fn empty(_: anytype) !Snapshot {
            return .{};
        }

        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const Doc = struct {
        entries: std.ArrayList(Entry) = .empty,
    };
    pub const Entry = struct {
        name: []u8,
        url: []u8,
        workspace: ?[]u8 = null,
        credential: []u8,
    };
    pub const ServerSummary = struct { name: []u8 = &.{}, availability: Availability = .ready, tool_count: ?usize = null, always_loaded: bool = false };
    pub const Availability = enum { ready, discovering, available_on_demand, authentication_required, disabled, failed, unavailable };
    pub const BaselineEntry = struct { name: []u8 = &.{}, availability: Availability = .ready };
    pub const PromptSection = struct { text: []u8 = &.{}, notice: ?[]u8 = null };
    pub fn render(_: anytype, _: anytype) !PromptSection {
        return .{ .text = &.{} };
    }
    pub const Report = struct { snapshot: Snapshot = .{}, change_notice: ?[]u8 = null };
    pub fn renderChangeNotice(_: anytype, _: anytype, _: anytype) !?[]u8 {
        return null;
    }
};
pub const ns_mrtr = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const testing_allocator = @import("testing_allocator.zig");
};
pub const ns_operation_control = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    pub fn monotonicMillis(_: anytype) u64 {
        return 0;
    }
};
pub const ns_project_config = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const mem_utils = @import("mem_utils.zig");
    const profile_paths = @import("profile_paths.zig");
    const testing_allocator = @import("testing_allocator.zig");
    const text_utils = @import("text_utils.zig");
    pub const ProfileParseResult = struct {
        configs: std.ArrayList(McpServerConfig) = .empty,
        diagnostic: ?ProfileDiagnostic = null,
        mutation_allowed: bool = true,

        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const McpServerConfig = ns_mcp_contract.McpServerConfig;
    pub const ProfileDiagnostic = ns_mcp_contract.ProfileConfigWarning;
    pub const ProjectMcpAction = union(enum) {
        approve: []const u8,
        reject: []const u8,
        approve_all,
        reset,
    };
    pub const WorkspaceDiagnostic = struct {
        profile: bool = false,
        server_name: ?[]u8 = null,
        environment_variable: ?[]u8 = null,
        environment_field: ?WorkspaceEnvironmentField = null,
        cause: WorkspaceDiagnosticCause,

        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const WorkspaceEnvironmentField = enum { command, argument, environment, http_header };
    pub const WorkspaceDiagnosticCause = enum { invalid_json, root_must_be_object, servers_must_be_object, invalid_entry, missing_environment_variable, environment_expansion_limit_exceeded, approved_rejected_overlap, ignored_alias, ignored_key };
    pub fn parseChoices(_: anytype, _: anytype, _: anytype) !ProjectMcpChoices {
        return undefined;
    }
    pub const ProjectMcpChoices = struct {
        enable_all: bool = false,
        approved: [][]u8 = &.{},
        rejected: [][]u8 = &.{},
        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub const ProjectMcpTransition = struct { choices: ProjectMcpChoices = .{}, authority_reduced: bool = false };
    pub fn applyAction(_: anytype, _: anytype, _: anytype) !ProjectMcpTransition {
        return undefined;
    }
    pub const enabled_servers_key = "enabledMcpjsonServers";
    pub const disabled_servers_key = "disabledMcpjsonServers";
    pub const enable_all_key = "enableAllProjectMcpServers";

    pub fn parseProfileServers(_: anytype, _: anytype, _: anytype) !std.ArrayList(McpServerConfig) {
        return .empty;
    }
    pub fn parseProfileJson(_: anytype, _: anytype) !std.ArrayList(McpServerConfig) {
        return .empty;
    }
    pub fn parseProfileDocument(_: anytype, _: anytype) !ProfileParseResult {
        return .{};
    }
    pub fn noteIgnoredKeys(_: anytype, _: anytype, _: anytype) void {}
};
pub const ns_runtime = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const debug_trace = @import("debug_trace.zig");
    const io_mod = @import("io.zig");
    const json_decode = @import("json_decode.zig");
    const observation = @import("../agent/runtime/observation.zig");
    const secret = @import("../auth/secret.zig");
    const text_utils = @import("text_utils.zig");
    const tool_mcp_runtime = DeletedToolMcpRuntime;
    const url_opener = @import("../hosts/url_opener.zig");
    pub const Notify = ns_host.Notify;
    pub const Notice = struct {};
    pub const Runtime = struct {
        pub fn servers(_: anytype) []const Server {
            return &.{};
        }

        pub fn statusesNow(_: anytype, _: anytype) ![]ns_host.Status {
            return &.{};
        }

        pub fn prepare(_: anytype, _: anytype) !void {}
        pub fn statuses(_: anytype, _: anytype) ![]Status {
            return &.{};
        }
        pub fn login(_: anytype, _: anytype, _: anytype) !void {}

        pub fn tools(_: anytype, _: anytype, _: anytype, _: anytype) anyerror!ToolsResult {
            return .unknown_server;
        }
    };
    pub const Status = ns_host.Status;
    pub fn signalServersForExit() void {}
    pub const Held = enum { ready, waiting_for_approval, pending, failed };
    pub const Server = struct { name: []const u8 = &.{}, held: Held = .ready, source: ns_mcp_contract.ConfigSource = @fromBackingInt(@intCast(0)), transport: ns_mcp_contract.McpTransport = @fromBackingInt(@intCast(0)), url: ?[]const u8 = null, command: ?[]const u8 = null };
    pub fn servers(_: anytype) []const Server {
        return &.{};
    }
    pub const State = enum { idle, connecting, ready, retrying, failed, disabled, waiting_for_approval, rejected, unsupported, missing_env, invalid_env };
    pub const Tool = struct { name: []const u8 = &.{}, raw: []const u8 = &.{} };
    pub const ToolsResult = union(enum) { tools: []Tool, needs_login, failed: []const u8, unknown_server };
};
pub const ns_selected_schema = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const context_limits = @import("../config/context_limits.zig");
    const model_context_encoding = @import("model_context_encoding.zig");
    const model_tool_schema = @import("../tooling/model_tool_schema.zig");
    const testing_allocator = @import("testing_allocator.zig");
    const tool_mcp_runtime = DeletedToolMcpRuntime;
};
pub const ns_tool_lookup = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const model_context_encoding = @import("model_context_encoding.zig");
    const text_utils = @import("text_utils.zig");
    const tool_args = @import("../tooling/tool_args.zig");
    pub fn writeHelp(arena: anytype, out: anytype, schema_json: anytype) !void {
        _ = arena;
        _ = out;
        _ = schema_json;
        return undefined;
    }
    pub const HelpError = error{ InvalidToolSchema, OutOfMemory, WriteFailed };
    pub const Page = struct {
        problem: ?[]const u8 = null,

        next_cursor: ?[]const u8 = null,

        tools: usize = 0,
    };
    pub const PageError = error{ OutOfMemory, WriteFailed, InvalidSearchPage };
    pub fn writeToolLines(_: anytype, _: anytype, _: anytype) PageError!Page {
        return undefined;
    }
};
pub const ns_tool_names = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const collections = @import("collections.zig");
    const tool_dispatch = @import("../tooling/tool_dispatch.zig");
};
pub const ns_verbs = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const builtin_commands = @import("../../builtins/commands.zig");
    const cli_flags = @import("../cli/cli_flags.zig");
    const command_specs = @import("../slash_commands/command_specs.zig");
    const config_runtime = @import("../config/config_runtime.zig");
    const debug_trace = @import("debug_trace.zig");
    const io_mod = @import("io.zig");
    const profile_paths = @import("profile_paths.zig");
    const secret = @import("../auth/secret.zig");
    const settings_messages = @import("../cli/settings_messages.zig");
    const text_utils = @import("text_utils.zig");
    pub fn run(_: anytype, _: anytype) u8 {
        return 0;
    }
    pub const Notify = ns_host.Notify;
    pub fn statusText(_: anytype, _: anytype) ![]const u8 {
        return "";
    }
    pub fn describe(_: anyerror) []const u8 {
        return "";
    }
    pub fn toolDescription(_: anytype, _: anytype) !?[]const u8 {
        return null;
    }
    pub fn canOpenBrowser() bool {
        return false;
    }
    pub fn isValidServerName(_: anytype) bool {
        return false;
    }
    pub const Parsed = union(enum) { command: Command, usage, moved };
    pub const Surface = enum { cli, shell };
    pub const Verb = enum { list, show, add, remove, login, logout, approve, reject, call };
    pub const Command = union(enum) { help: ?Verb, list: struct { json: bool = false }, show: struct { name: []const u8 = "", json: bool = false }, add: struct { name: []const u8 = "" }, remove: struct { name: []const u8 = "" }, login: struct { name: ?[]const u8 = null }, logout: []const u8, approve: struct { name: ?[]const u8 = null }, reject: []const u8, call: struct { name: []const u8 = "" } };
    pub fn parse(_: anytype, _: anytype, _: anytype) !Parsed {
        return .{ .command = .{ .help = null } };
    }
};
pub const ns_workspace_config = struct {
    const std = @import("std");
    const Allocator = std.mem.Allocator;
    const io_mod = @import("io.zig");
    pub fn readFile(_: anytype, _: anytype) !?[]u8 {
        return null;
    }
    pub const Loaded = struct {
        configs: []const ns_mcp_contract.McpServerConfig = &.{},
        diagnostics: []const ns_project_config.WorkspaceDiagnostic = &.{},
        notes: usize = 0,
        pub fn deinit(_: anytype, _: anytype) void {}
    };
    pub fn load(_: anytype, _: anytype, _: anytype, _: anytype) !Loaded {
        return .{};
    }
};

const inert_registry = struct {
    pub const Registry = struct {
        pub fn len(_: anytype) usize {
            return 0;
        }
    };
};
