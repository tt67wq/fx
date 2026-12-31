//! The interactive app's instances besides main, and how the main loop works
//! for each one. Every instance runs main's own code on its own conversation,
//! so the loop handles its events exactly like main's: in that agent's
//! context, with its transcript and paced text on the screen, swapped back
//! before anything paints.

const std = @import("std");
const agents = @import("../agents/agents.zig");
const composer_stash = @import("../input/composer_stash.zig");
const input_action = @import("../input/input_action.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const ui_render = @import("../../ui/render.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const agents_menu_presentation = @import("../../ui/footer/agents_menu_presentation.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const command_admission = @import("../permissions/command_admission.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const watch_event = @import("../execution/watch_event.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const AssistantPacer = assistant_pacer.AssistantPacer;

/// What the screen holds for an agent while another agent is on it: the
/// agent's transcript, the assistant text still waiting to be paced out, and
/// the composer's unsent draft. The agent on screen keeps an empty one.
pub const ScreenSlot = struct {
    transcript: transcript_runtime.TranscriptSlot = .{},
    pacer: AssistantPacer = .{},
    draft: composer_stash.State = .{},

    pub fn deinit(self: *ScreenSlot, alloc: Allocator) void {
        TranscriptRuntime.deinitSlot(&self.transcript, alloc);
        self.pacer.deinit(alloc);
        self.draft.deinit(alloc);
        self.* = undefined;
    }
};

/// A hosted instance the app runs as a full agent. Heap-allocated, so its
/// address stays fixed for its worker thread and for the loop's context
/// pointer.
pub const ChildAgent = struct {
    /// The instance's session id. Owned.
    id: []u8,
    agent: agents.Agent = .{},
    screen: ScreenSlot = .{},
    /// Whether this process has built the agent's notebook from its saved
    /// conversation. Later turns append to it live.
    view_built: bool = false,
    /// Whether this agent holds its own session, opened on its first run in
    /// this process and kept until main's session ends.
    session_attached: bool = false,

    /// Whether a turn of its is running, waiting to run, or finished with
    /// its events not yet applied. Its paced output is checked where its
    /// screen is; see `turnGoing`.
    fn workGoing(self: *ChildAgent) bool {
        return turnInFlight(&self.agent) or self.agent.worker.hasPendingEvents();
    }
};

/// The agent list ↓, Ctrl+X, and `/agents` open. Its rows are every open
/// agent in switch order, built each time it is drawn so each shows what it
/// is doing now. The highlighted row's agent is the one on screen: moving
/// through the list previews each agent, Enter keeps the one shown, and Esc
/// or Ctrl+X go back to `origin`.
pub const AgentsMenu = struct {
    open: bool = false,
    /// The selected agent's place in the switch list, from 0.
    selected: usize = 0,
    window_start: usize = 0,
    /// The agent on screen when the list opened, null for the first
    /// instance. Compared by address only, so it is never read after its
    /// agent closes. Meaningful while `open`.
    origin: ?*ChildAgent = null,
    /// Backs the rows the last projection showed. Owned.
    rows: std.ArrayList(render_input.AgentsMenuRow) = .empty,

    pub fn deinit(self: *AgentsMenu, alloc: Allocator) void {
        self.rows.deinit(alloc);
        self.* = .{};
    }
};

/// What an instance is doing, as the instance list shows it, most urgent
/// first.
const InstanceState = enum {
    needs_approval,
    has_question,
    /// A request only the user can continue, such as one out of credits.
    needs_you,
    working,
    finished,
    idle,

    pub fn label(self: InstanceState) []const u8 {
        return switch (self) {
            .needs_approval => "needs approval",
            .has_question => "has a question",
            .needs_you => "needs you",
            .working => "working",
            .finished => "finished",
            .idle => "idle",
        };
    }
};

/// `request_waits` is whether the agent's status row shows a request that
/// waits for the user.
fn instanceState(agent: *agents.Agent, request_waits: bool) InstanceState {
    if (agent.approval_prompt.isActive()) return .needs_approval;
    if (agent.question_prompt.isActive()) return .has_question;
    if (request_waits) return .needs_you;
    if (turnInFlight(agent)) return .working;
    if (agent.finished_unseen) return .finished;
    return .idle;
}

/// Whether one of `agent`'s turns is going or queued.
fn turnInFlight(agent: *agents.Agent) bool {
    return agent.worker.isProcessing() or agent.worker.queuedPromptCount() > 0;
}

/// The app `agent` belongs to. A hosted instance records its app when the
/// app creates it; main is the app's `main_agent` field, so it needs no
/// record.
pub fn appOf(comptime App: type, agent: *@FieldType(App, "main_agent")) *App {
    if (comptime @hasField(@FieldType(App, "main_agent"), "app")) {
        if (agent.app) |owner| return @ptrCast(@alignCast(owner));
    }
    return @alignCast(@fieldParentPtr("main_agent", agent));
}

/// One hosted agent as the switch order sees it. Every hosted agent is an
/// instance (ISSUE-87 removed subagents).
const OrderEntry = struct { role: agents.Role = .instance };

/// The switch order over the first instance and `entries`, written to
/// `out` as positions: 0 for the first instance, k + 1 for `entries[k]`. The
/// instances come in launch order. `out.len` is `entries.len + 1`.
fn switchOrder(entries: []const OrderEntry, out: []usize) void {
    std.debug.assert(out.len == entries.len + 1);
    out[0] = 0;
    for (entries, 0..) |_, index| out[index + 1] = index + 1;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        /// Runs `body` in `child`'s context: the loop's agent in context is
        /// `child`, and its transcript and pacer are on the screen. Both are
        /// put back before this returns, so nothing paints in between.
        pub fn visit(
            app: *App,
            child: *ChildAgent,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            try visitScreen(app, &child.agent, &child.screen, context, body);
        }

        /// Runs `body` for a hidden agent, main or an instance, with `agent` in
        /// context and `screen`'s transcript and pacer on the screen.
        fn visitScreen(
            app: *App,
            agent: *agents.Agent,
            screen: *ScreenSlot,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            const previous = app.screen_owner;
            app.screen_owner = agent;
            app.shell.swapSlot(&screen.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &screen.pacer);
            defer {
                std.mem.swap(AssistantPacer, &app.pacer, &screen.pacer);
                app.shell.swapSlot(&screen.transcript);
                app.screen_owner = previous;
            }
            try body(context, app, agent);
        }

        /// True when `child` has events for the loop to handle or assistant
        /// text left to pace out.
        pub fn hasPendingWork(child: *ChildAgent) bool {
            return child.agent.worker.hasPendingEvents() or child.screen.pacer.hasPending();
        }

        /// Handles the work of every hidden agent that has any, each in its
        /// own context, so it keeps working while another is on screen:
        /// main while an instance is on screen, and every instance but the
        /// one on screen. The agent on screen is handled in the loop's own
        /// context.
        pub fn tickChildren(
            app: *App,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            if (app.agent_on_screen != null and
                (app.main_agent.worker.hasPendingEvents() or app.main_screen.pacer.hasPending() or
                    approvalOutOfDate(&app.main_agent)))
            {
                try visitScreen(app, &app.main_agent, &app.main_screen, context, body);
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                if (!hasPendingWork(child) and !approvalOutOfDate(&child.agent)) continue;
                try visit(app, child, context, body);
            }
        }

        /// Whether `agent`'s approval prompt no longer matches its worker: the
        /// worker waits on a decision the prompt doesn't show, or the prompt
        /// shows one the worker stopped waiting on. A waiting worker queues no
        /// event, so a hidden agent is visited for this too. A
        /// `/permissions remember` prompt isn't the worker's, so it doesn't
        /// count.
        fn approvalOutOfDate(agent: *agents.Agent) bool {
            const prompt = &agent.approval_prompt;
            const shown = prompt.isActive() and prompt.rule_management == null;
            return agent.worker.awaitsPermissionDecision() != shown;
        }

        /// Whether the agent list has an agent to switch to besides the one on
        /// screen.
        pub fn hasAnotherAgent(app: *App) bool {
            return openAgentCount(app) > 1;
        }

        /// How many agents are open: the instances, the first one included.
        fn openAgentCount(app: *App) usize {
            return @as(usize, if (firstOpen(app)) 1 else 0) + app.child_agents.items.len;
        }

        /// The agent list's rows, in order: the instances in launch order,
        /// the first one as null.
        pub fn switchList(app: *App, out: *std.ArrayList(?*ChildAgent)) !void {
            const hosted = app.child_agents.items;
            const entries = try app.alloc.alloc(OrderEntry, hosted.len);
            defer app.alloc.free(entries);
            for (entries) |*entry| entry.* = .{};
            const order = try app.alloc.alloc(usize, hosted.len + 1);
            defer app.alloc.free(order);
            switchOrder(entries, order);
            try out.ensureUnusedCapacity(app.alloc, order.len);
            for (order) |position| {
                if (position == 0 and !firstOpen(app)) continue;
                out.appendAssumeCapacity(if (position == 0) null else hosted[position - 1]);
            }
        }

        /// How the waiting note names agent `child`, null for the first
        /// instance: by its place, "fx 3", while several are open, else
        /// "main". May use `buf`.
        pub fn noteName(app: *App, child: ?*ChildAgent, buf: []u8) []const u8 {
            if (openInstanceCount(app) <= 1) return "main";
            const number = instanceNumber(app, child) orelse return "fx";
            return std.mem.print(buf, "fx {d}", .{number}) catch "fx";
        }

        /// Instance `child`'s place among the open instances, from 1, as
        /// the footer counts them; null `child` is the first instance.
        pub fn instanceNumber(app: *App, child: ?*ChildAgent) ?usize {
            var number: usize = 0;
            if (firstOpen(app)) {
                number += 1;
                if (child == null) return number;
            }
            for (app.child_agents.items) |value| {
                if (value.agent.role != .instance) continue;
                number += 1;
                if (value == child) return number;
            }
            return null;
        }

        /// The footer note for a hidden agent waiting on the user, such as
        /// "reviewer needs approval", or the finished note, or empty. It
        /// waits on an approval, a question, or a request only the user can
        /// continue, such as one out of credits. The footer follows it with
        /// the agent indicator, which names the key that opens the agent
        /// list. fx never switches on its own. `buf` backs the returned text.
        pub fn waitingNote(app: *App, buf: []u8) []const u8 {
            // The first waiting agent the note names, null for the first
            // instance, which `main_agent` holds.
            var first: ?*ChildAgent = null;
            var found = false;
            var state: InstanceState = .needs_approval;
            var count: usize = 0;
            if (app.agent_on_screen != null and firstOpen(app)) {
                const main_waiting = app.main_agent.approval_prompt.request != null;
                const asks = app.main_agent.question_prompt.isActive();
                if (main_waiting or asks or requestWaitsForUser(app, null)) {
                    found = true;
                    state = if (main_waiting) .needs_approval else if (asks) .has_question else .needs_you;
                    count += 1;
                }
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                const approval = child.agent.approval_prompt.isActive();
                const asks = child.agent.question_prompt.isActive();
                if (!approval and !asks and !requestWaitsForUser(app, child)) continue;
                if (!found) {
                    first = child;
                    found = true;
                    state = if (approval) .needs_approval else if (asks) .has_question else .needs_you;
                }
                count += 1;
            }
            if (!found) return finishedNote(app, buf);
            var name_buf: [32]u8 = undefined;
            const name = noteName(app, first, &name_buf);
            return if (count > 1)
                std.mem.print(buf, "{s} and {d} more need you", .{ name, count - 1 }) catch ""
            else
                std.mem.print(buf, "{s} {s}", .{ name, state.label() }) catch "";
        }

        /// The key that opens the agent list from the composer as it is now:
        /// ↓ while it is idle, else Ctrl+X.
        pub fn switchKey(app: *App) []const u8 {
            return if (composerIdle(app)) "↓" else "ctrl+x";
        }

        /// Whether ↓ in the composer opens the agent list: nothing typed,
        /// pasted, or attached, and no prompt recalled from history, where ↓
        /// moves forward through history instead.
        pub fn composerIdle(app: *App) bool {
            if (comptime !@hasField(App, "input_runtime")) return true;
            const input = &app.input_runtime;
            if (input.edit_state.input.items.len > 0) return false;
            if (input.entities.pasted_blocks.items.len > 0) return false;
            if (agents.screenAgentOf(app).pending_images.items.len > 0) return false;
            return input.composer_history.activeIndex() == null;
        }

        fn positionIn(order: []const ?*ChildAgent, agent: ?*ChildAgent) ?usize {
            for (order, 0..) |value, index| if (value == agent) return index;
            return null;
        }

        /// Whether any agent has a turn running or waiting: the main
        /// agent's or a hosted agent's. Every agent uses the same tool
        /// servers, so a reload of them waits until none has.
        pub fn anyWorkGoing(app: *App) bool {
            if (app.main_agent.worker.isProcessing() or app.main_agent.worker.queuedPromptCount() > 0) return true;
            for (app.child_agents.items) |child| if (child.workGoing()) return true;
            return false;
        }

        fn targetAgent(app: *App, target: ?*ChildAgent) *AppAgent {
            return if (target) |child| &child.agent else &app.main_agent;
        }

        /// Notes, after each tick, every instance one of whose turns ended
        /// while it wasn't on screen, until it is shown. Redraws the footer
        /// when one starts or ends a turn, for its note and the list.
        pub fn noteFinishedTurns(app: *App) void {
            var changed = false;
            if (firstOpen(app)) changed = noteFinished(&app.main_agent, app.agent_on_screen == null) or changed;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                changed = noteFinished(&child.agent, child == app.agent_on_screen) or changed;
            }
            if (changed) app.shell.render_requests.request(.footer);
        }

        /// Updates `agent`'s marks; whether either changed.
        fn noteFinished(agent: *AppAgent, on_screen: bool) bool {
            const going = turnInFlight(agent);
            const finished = if (on_screen) false else agent.finished_unseen or (agent.was_working and !going);
            const changed = going != agent.was_working or finished != agent.finished_unseen;
            agent.was_working = going;
            agent.finished_unseen = finished;
            return changed;
        }

        /// The footer note for hidden instances whose turns ended since they
        /// were last shown, such as "fx 7 finished", or empty. Only while
        /// several instances are open.
        pub fn finishedNote(app: *App, buf: []u8) []const u8 {
            if (openInstanceCount(app) <= 1) return "";
            var first: ?*ChildAgent = null;
            var found = false;
            var count: usize = 0;
            if (firstOpen(app) and app.agent_on_screen != null and app.main_agent.finished_unseen) {
                found = true;
                count += 1;
            }
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance or child == app.agent_on_screen or !child.agent.finished_unseen) continue;
                if (!found) first = child;
                found = true;
                count += 1;
            }
            if (!found) return "";
            var name_buf: [32]u8 = undefined;
            const name = noteName(app, first, &name_buf);
            return if (count > 1)
                std.mem.print(buf, "{s} and {d} more finished", .{ name, count - 1 }) catch ""
            else
                std.mem.print(buf, "{s} finished", .{name}) catch "";
        }

        pub fn menuActive(app: *App) bool {
            if (comptime !@hasField(App, "instances")) return false;
            return app.instances.agents_menu.open;
        }

        /// Opens the agent list on the agent on screen, which Esc and Ctrl+X
        /// go back to.
        pub fn openMenu(app: *App) !void {
            if (comptime !@hasField(App, "instances")) return;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            const menu = &app.instances.agents_menu;
            menu.selected = positionIn(order.items, app.agent_on_screen) orelse 0;
            menu.window_start = 0;
            menu.origin = app.agent_on_screen;
            menu.open = true;
            debug_trace.eventf("host", "agents_menu_opened", .{}, "agents={d} position={d} agent={s}", .{
                order.items.len,
                menu.selected + 1,
                nameOf(app.agent_on_screen),
            });
            app.shell.render_requests.request(.footer);
        }

        /// Closes the list, keeping on screen the agent it shows. Another
        /// surface taking the footer closes it this way.
        pub fn closeMenu(app: *App) bool {
            if (!menuActive(app)) return false;
            endMenu(app);
            debug_trace.eventf("host", "agents_menu_closed", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        fn endMenu(app: *App) void {
            const menu = &app.instances.agents_menu;
            menu.open = false;
            menu.origin = null;
            app.shell.render_requests.request(.footer);
        }

        /// Esc and Ctrl+X: closes the list and puts back the agent it opened
        /// on. If that agent closed meanwhile, the one shown stays.
        pub fn backMenu(app: *App) !bool {
            if (!menuActive(app)) return false;
            const origin = app.instances.agents_menu.origin;
            endMenu(app);
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            if (positionIn(order.items, origin) != null) {
                try show(app, origin);
            } else {
                debug_trace.logf("host", "agents menu origin closed; keeping agent={s}", .{nameOf(app.agent_on_screen)});
            }
            debug_trace.eventf("host", "agents_menu_back", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        /// Moves the list's selection by `delta`, keeping it in view in
        /// `row_budget` rows, and shows the agent it lands on: the list
        /// previews by switching.
        pub fn moveMenu(app: *App, delta: i32, row_budget: u16) !bool {
            if (!menuActive(app)) return false;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            if (order.items.len == 0) return true;
            const menu = &app.instances.agents_menu;
            const last: i64 = @intCast(order.items.len - 1);
            const current: i64 = @intCast(@min(menu.selected, order.items.len - 1));
            menu.selected = @intCast(std.math.clamp(current + delta, 0, last));
            menu.window_start = agents_menu_presentation.windowStart(menuProjection(app), row_budget);
            app.shell.render_requests.request(.footer);
            const target = order.items[menu.selected];
            if (target == app.agent_on_screen) return true;
            try show(app, target);
            debug_trace.eventf("host", "agents_menu_previewed", .{}, "position={d} agent={s}", .{ menu.selected + 1, nameOf(target) });
            return true;
        }

        /// Enter: closes the list, keeping the agent it shows.
        pub fn submitMenu(app: *App) !bool {
            if (!menuActive(app)) return false;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            const selected = app.instances.agents_menu.selected;
            endMenu(app);
            // The preview already shows the selected agent; a list that
            // changed under it shows it now.
            if (order.items.len > 0) {
                const chosen = order.items[@min(selected, order.items.len - 1)];
                if (chosen != app.agent_on_screen) try show(app, chosen);
            }
            debug_trace.eventf("host", "agents_menu_chosen", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        /// The agent list as the footer draws it now, or an inactive one.
        pub fn menuProjection(app: *App) render_input.AgentsMenuProjection {
            if (!menuActive(app)) return .{};
            const menu = &app.instances.agents_menu;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            switchList(app, &order) catch return .{};
            menu.rows.clearRetainingCapacity();
            menu.rows.ensureTotalCapacity(app.alloc, order.items.len) catch return .{};
            // Instances come in launch order, so each one's number is its
            // place in the list.
            var number: usize = 0;
            for (order.items) |target| {
                const agent = targetAgent(app, target);
                number += 1;
                menu.rows.appendAssumeCapacity(.{
                    .number = number,
                    .subagent_name = "",
                    .title = agent.session_title.items,
                    .profile = agent.profile.profile.name,
                    .state = instanceState(agent, requestWaitsForUser(app, target)).label(),
                    .on_screen = target == menu.origin,
                });
            }
            if (menu.selected >= menu.rows.items.len) menu.selected = menu.rows.items.len -| 1;
            return .{ .rows = menu.rows.items, .selected = menu.selected, .window_start = menu.window_start };
        }

        /// Whether the first instance, kept in `main_agent`, still runs.
        pub fn firstOpen(app: anytype) bool {
            if (comptime !@hasField(App, "instances")) return true;
            return app.instances.first_open;
        }

        /// The first instance still open: `main_agent` until it closes, then
        /// the earliest launched one still running. Everything that
        /// means "the first instance" asks here. Null only once every
        /// instance has closed, while the host ends.
        pub fn firstInstance(app: anytype) ?*AppAgent {
            if (firstOpen(app)) return &app.main_agent;
            for (app.child_agents.items) |child| if (child.agent.role == .instance) return &child.agent;
            return null;
        }

        /// How many instances are open, the first one included.
        pub fn openInstanceCount(app: *App) usize {
            var count: usize = if (firstOpen(app)) 1 else 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) count += 1;
            }
            return count;
        }

        /// Instance `agent`'s place in launch order: 0 for the first.
        fn instanceOrdinal(app: *App, agent: *const AppAgent) usize {
            var ordinal: usize = 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                ordinal += 1;
                if (&child.agent == agent) return ordinal;
            }
            return 0;
        }

        /// The footer's agent indicator, on its right: the agent on screen
        /// and the key that opens the agent list, such as "fx 2/3 ↓", or
        /// "fx 2/3 · ctrl+x" while the composer holds a draft. Empty with a
        /// single agent, as before instances existed. Valid until the next
        /// call.
        pub fn footerIndicator(app: *App) []const u8 {
            if (openAgentCount(app) <= 1) return "";
            var name_buf: [32]u8 = undefined;
            const name = footerName(app, &name_buf);
            const key = switchKey(app);
            const separator = if (composerIdle(app)) " " else " · ";
            return std.mem.print(&app.instances.label_buf, "{s}{s}{s}", .{ name, separator, key }) catch key;
        }

        /// The agent on screen as the indicator names it: the instance's
        /// place among the instances while there are several, else "main".
        /// May use `buf`.
        fn footerName(app: *App, buf: []u8) []const u8 {
            const total = openInstanceCount(app);
            if (total <= 1) return "main";
            const position = instanceNumber(app, app.agent_on_screen) orelse 1;
            return std.mem.print(buf, "fx {d}/{d}", .{ position, total }) catch "fx";
        }

        /// Puts `target`, or main when null, on screen, then clears the
        /// terminal and redraws the arriving agent's conversation from the top.
        /// Neither agent's work stops.
        pub fn show(app: *App, target: ?*ChildAgent) !void {
            const from = app.agent_on_screen;
            if (from == target) return;
            attach(app, target);
            if (target) |child| {
                if (!child.view_built) buildSavedView(app, agents.screenAgentOf(app), child);
            }
            debug_trace.eventf("host", "agent_switched", .{}, "agent={s} from={s}", .{ nameOf(target), nameOf(from) });
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf("host", "screen_reprinted", .{}, "agent={s} entries={d}", .{
                nameOf(target),
                app.shell.notebook.entries.items.len,
            });
        }

        /// Builds the view of an instance shown before it has run in this
        /// process from its saved conversation. Runs with it on screen:
        /// its saved conversation, as on resume, or fx's welcome when it has
        /// none yet, as on a fresh start.
        fn buildView(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            if (history.len > 0) return app_session_runtime.Runtime(App).rebuildChildView(app, agent, history);
            const welcome = try ui_render.welcomeMessage(app.alloc);
            defer app.alloc.free(welcome);
            try app.writeTranscriptClassified(welcome, true, .welcome);
        }

        fn buildSavedView(app: *App, agent: *AppAgent, child: *ChildAgent) void {
            child.view_built = true;
            buildView(app, agent, child.agent.session.agent.history.items) catch |err| {
                debug_trace.logf("host", "instance view failed agent={s} err={s}", .{ child.id, @errorName(err) });
            };
        }

        /// Moves the composer's draft and the screen's transcript and paced
        /// text back to the agent leaving, takes the arriving agent's out of
        /// its slot, and makes it the loop's agent in context. Paints nothing.
        fn attach(app: *App, target: ?*ChildAgent) void {
            const leaving = screenOf(app, app.agent_on_screen);
            const arriving = screenOf(app, target);
            if (leaving == arriving) return;
            leaving.draft = composer_stash.State.capture(app.input_runtime.composerStashView());
            app.shell.swapSlot(&leaving.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &leaving.pacer);
            app.shell.swapSlot(&arriving.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &arriving.pacer);
            arriving.draft.restore(app.alloc, app.input_runtime.composerStashView());
            app.agent_on_screen = target;
            app.screen_owner = if (target) |child| &child.agent else null;
        }

        /// Whether a turn of `child`'s is going, its paced output included.
        fn turnGoing(app: *App, child: *ChildAgent) bool {
            const pacer = if (app.agent_on_screen == child) &app.pacer else &child.screen.pacer;
            return child.workGoing() or pacer.hasPending();
        }

        fn screenOf(app: *App, child: ?*ChildAgent) *ScreenSlot {
            return if (child) |value| &value.screen else &app.main_screen;
        }

        /// Whether agent `target`'s status row, null for the first instance,
        /// shows a request that waits for the user: the screen's row for the
        /// agent on it, the one kept with its transcript for a hidden one.
        fn requestWaitsForUser(app: *App, target: ?*ChildAgent) bool {
            if (target == app.agent_on_screen) {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
                return app.shell.worker_status_state().waitsForUser();
            }
            return screenOf(app, target).transcript.notebook.worker_status.waitsForUser();
        }

        fn nameOf(child: ?*ChildAgent) []const u8 {
            return if (child) |value| value.id else "main";
        }

        /// Stops every hosted instance and closes its session, each in its
        /// own context: its worker stops and is joined, its last finished
        /// turns are saved, its session closes, and its state is freed. Runs
        /// before main's persistence closes, because an instance borrows
        /// main's session store.
        pub fn shutdownChildren(app: *App) void {
            attach(app, null);
            var index = app.child_agents.items.len;
            while (index > 0) {
                index -= 1;
                const child = app.child_agents.items[index];
                visit(app, child, {}, shutdownInContext) catch |err| {
                    app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
                };
            }
        }

        /// Stops every hosted instance's worker. Runs before main's worker
        /// is joined.
        pub fn stopChildren(app: *App, comptime mode: enum { cooperative, force }) void {
            // Main's own shutdown writes to its transcript, so it goes back on
            // screen first.
            attach(app, null);
            for (app.child_agents.items) |child| {
                child.agent.worker.requestCancel();
                child.agent.worker.requestShutdown();
                switch (mode) {
                    .cooperative => child.agent.managed_executions.shutdown(),
                    .force => child.agent.managed_executions.terminateForProcessExit(),
                }
            }
            for (app.child_agents.items) |child| {
                if (child.agent.worker_thread) |thread| thread.join();
                child.agent.worker_thread = null;
            }
        }

        /// Once a second, gives each watched shell session's new output or
        /// its end to its agent as a framed message
        /// (`execution/watch_event.zig`). An idle agent starts a turn; a busy
        /// one takes the message at its next steering boundary. A quiet watch
        /// costs one counter read, no model call.
        pub fn tickWatches(app: *App) void {
            tickWatchesAt(app, io_mod.milliTimestamp());
        }

        fn tickWatchesAt(app: *App, now_ms: i64) void {
            if (!watch_event.pollDue(now_ms, app.watch_last_poll_ms, watch_event.poll_gap_ms)) return;
            app.watch_last_poll_ms = now_ms;
            tickAgentWatches(app, &app.main_agent, now_ms);
            for (app.child_agents.items) |child| tickAgentWatches(app, &child.agent, now_ms);
        }

        fn tickAgentWatches(app: *App, agent: *AppAgent, now_ms: i64) void {
            const runtime = &agent.managed_executions;
            if (runtime.watch_count.load(.monotonic) == 0) return;
            while (true) {
                // An ordinary output event needs a message queue place; a
                // full queue defers it to a later poll. A final event always
                // goes, as a report.
                var reserved = agent.worker.reserveAgentMessage();
                var event = runtime.takeWatchEvent(app.alloc, now_ms, reserved) catch |err| {
                    if (reserved) agent.worker.releaseAgentMessage();
                    debug_trace.logf("watch", "event=poll_failed err={s}", .{@errorName(err)});
                    return;
                } orelse {
                    if (reserved) agent.worker.releaseAgentMessage();
                    return;
                };
                defer event.deinit(app.alloc);
                if (event.final and reserved) {
                    agent.worker.releaseAgentMessage();
                    reserved = false;
                }
                postWatchEvent(app, agent, &event, &reserved) catch |err| {
                    if (reserved) agent.worker.releaseAgentMessage();
                    debug_trace.logf("watch", "event=post_failed session={s} err={s}", .{ event.execution_id, @errorName(err) });
                };
            }
        }

        /// Frames one watch event and posts it to the agent's worker queue.
        /// An ordinary message consumes the queue place `reserved` held; a
        /// final report never needs one.
        fn postWatchEvent(app: *App, agent: *AppAgent, event: *const managed_execution.Runtime.WatchEvent, reserved: *bool) !void {
            const framed = try watch_event.frame(app.alloc, event.execution_id, event.body, event.output_file);
            defer app.alloc.free(framed);
            if (!event.final) reserved.* = false;
            try app.postAgentMessage(agent, framed, .child, if (event.final) .report else .message);
            debug_trace.logf("watch", "event=posted session={s} final={}", .{ event.execution_id, event.final });
        }

        /// Adds a new top-level instance, last among the hosted agents, with a
        /// placeholder id until its session names it.
        pub fn addInstance(app: *App) !*ChildAgent {
            const child = try app.alloc.create(ChildAgent);
            errdefer app.alloc.destroy(child);
            child.* = .{ .id = try app.alloc.dupe(u8, "instance"), .agent = .{ .app = @ptrCast(app) } };
            errdefer app.alloc.free(child.id);
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            try app.child_agents.append(app.alloc, child);
            return child;
        }

        /// Names instance `child` by its session's id and registers it in the
        /// trace, with the host as its parent.
        pub fn nameInstance(app: *App, child: *ChildAgent, session_id: ?[]const u8) !void {
            const id = try app.alloc.dupe(u8, session_id orelse "instance");
            app.alloc.free(child.id);
            child.id = id;
            child.agent.worker.trace_agent = child.id;
            child.agent.worker.trace_registered = true;
            debug_trace.eventf("host", "agent_registered", .{}, "agent={s} parent=host", .{child.id});
        }

        /// Closes instance `child`: its turn is cancelled and its teardown
        /// runs. When it is on screen, the next instance is shown first. The
        /// rest of the host keeps running.
        pub fn closeInstance(app: *App, child: *ChildAgent) !void {
            if (app.agent_on_screen == child) try show(app, nextInstanceAfter(app, child));
            child.agent.worker.requestCancel();
            debug_trace.eventf("host", "instance_closed", .{}, "agent={s}", .{child.id});
            dropHosted(app, child);
        }

        /// Closes the first instance, as `closeInstance` closes a launched
        /// one. The next instance in launch order takes over, the host keeps
        /// running, and the first's slot stays closed. Call only while
        /// another instance runs.
        pub fn closeFirstInstance(app: *App) !void {
            const next = instanceAfterFirst(app) orelse return error.LastInstance;
            const first = &app.main_agent;
            if (app.agent_on_screen == null) try show(app, next);
            first.worker.requestCancel();
            debug_trace.eventf("host", "instance_closed", .{}, "agent=first", .{});
            visitScreen(app, first, &app.main_screen, {}, shutdownInContext) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(&next.agent, err);
            };
            app.main_screen.deinit(app.alloc);
            app.main_screen = .{};
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            app.instances.first_open = false;
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
        }

        /// A plain resume request on an instance that has saved nothing moves
        /// on to the first open instance that has, because resuming any
        /// session of the host brings its whole group back.
        pub fn liftResumeIntent(app: *App) void {
            var holder: ?*AppAgent = null;
            var saved: ?*AppAgent = null;
            if (firstOpen(app)) noteResumeCandidate(&app.main_agent, &holder, &saved);
            for (app.child_agents.items) |child| {
                noteResumeCandidate(&child.agent, &holder, &saved);
            }
            const from = holder orelse return;
            const to = saved orelse return;
            if (from == to or app_session_runtime.Runtime(App).savedSessionId(from) != null) return;
            from.session_persistence.resume_handoff_intent = .none;
            to.session_persistence.resume_handoff_intent = .requested;
            debug_trace.logf("host", "resume_intent_moved reason=unsaved_instance", .{});
        }

        fn noteResumeCandidate(agent: *AppAgent, holder: *?*AppAgent, saved: *?*AppAgent) void {
            if (holder.* == null and agent.session_persistence.resume_handoff_intent == .requested) holder.* = agent;
            if (saved.* == null and app_session_runtime.Runtime(App).savedSessionId(agent) != null) saved.* = agent;
        }

        /// The open instance after `child` in launch order, wrapping to the
        /// first open one; null is the first instance in `main_agent`.
        fn nextInstanceAfter(app: *App, child: *const ChildAgent) ?*ChildAgent {
            var seen = false;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .instance) continue;
                if (seen) return entry;
                if (entry == child) seen = true;
            }
            if (firstOpen(app)) return null;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role == .instance and entry != child) return entry;
            }
            return null;
        }

        /// The open instance after the first one in `main_agent`.
        fn instanceAfterFirst(app: *App) ?*ChildAgent {
            for (app.child_agents.items) |entry| if (entry.agent.role == .instance) return entry;
            return null;
        }

        /// Tears down hosted instance `child` and drops it from the list.
        pub fn dropHosted(app: *App, child: *ChildAgent) void {
            visit(app, child, {}, shutdownInContext) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
            };
            {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                for (app.child_agents.items, 0..) |entry, index| if (entry == child) {
                    _ = app.child_agents.orderedRemove(index);
                    break;
                };
            }
            child.screen.deinit(app.alloc);
            app.alloc.free(child.id);
            app.alloc.destroy(child);
        }

        pub fn findChild(app: *App, id: []const u8) ?*ChildAgent {
            for (app.child_agents.items) |child| if (std.mem.eql(u8, child.id, id)) return child;
            return null;
        }

        /// Saves and closes `agent`'s session. When the user quit from this
        /// instance's screen, keeps the resume command it makes for the exit
        /// to print.
        fn finalizeInstancePersistence(app: *App, agent: *agents.Agent) void {
            const Session = app_session_runtime.Runtime(App);
            if (comptime @hasField(App, "instances")) {
                if (agent.session_persistence.resume_handoff_intent != .none) {
                    const handoff = Session.finalizePersistenceWithResumeHandoff(app, agent);
                    if (app.instances.exit_handoff == null) {
                        app.instances.exit_handoff = handoff;
                    } else if (handoff) |value| {
                        var owned = value;
                        owned.deinit(app.alloc);
                    }
                    return;
                }
            }
            Session.finalizePersistence(app, agent);
        }

        fn shutdownInContext(_: void, app: *App, agent: *agents.Agent) anyerror!void {
            agent.worker.requestShutdown();
            agent.managed_executions.shutdown();
            if (agent.worker_thread) |thread| thread.join();
            agent.worker_thread = null;
            app_worker_runtime.Runtime(App).settleFinishedPromptsForShutdown(app, agent) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(agent, err);
            };
            agent.managed_executions.deinit();
            finalizeInstancePersistence(app, agent);
            agent.worker.deinit(std.heap.c_allocator);
            app.clearPendingImages(agent);
            agent.pending_images.deinit(app.alloc);
            agent.session_title.deinit(app.alloc);
            app_session_runtime.Runtime(App).deinitPersistence(app, agent);
            agent.session.deinit(app.alloc);
            agent.approval_prompt.deinit(app.alloc);
            agent.question_prompt.deinit(app.alloc);
            app_permission_runtime.Runtime(App).deinitSessionGrants(app, agent);
            agent.change_tracker.deinit(std.heap.c_allocator);
            for (agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
            agent.diff_entries.deinit(std.heap.c_allocator);
            agent.context_snapshot.deinit(app.alloc);
            agent.profile.deinit();
            agent.* = .{};
        }

        /// Frees every child agent's screen and storage. Call `shutdownChildren`
        /// first.
        pub fn deinitChildren(app: *App) void {
            for (app.child_agents.items) |child| {
                child.screen.deinit(app.alloc);
                app.alloc.free(child.id);
                app.alloc.destroy(child);
            }
            app.child_agents.deinit(app.alloc);
            app.child_agents = .empty;
            app.main_screen.deinit(app.alloc);
            app.main_screen = .{};
        }
    };
}

test "the switch order lists instances in launch order" {
    const entries = [_]OrderEntry{ .{}, .{}, .{} };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, &order);
}

test "the switch order holds for fuzzed hosts" {
    try std.testing.fuzz({}, fuzzSwitchOrder, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").switch_order.*),
    });
}

fn fuzzSwitchOrder(_: void, smith: *std.testing.Smith) !void {
    var buf: [24]OrderEntry = undefined;
    var len: usize = 0;
    while (len < buf.len and !smith.eos()) : (len += 1) {
        _ = smith.boolWeighted(1, 1);
        buf[len] = .{};
    }
    var order: [buf.len + 1]usize = undefined;
    switchOrder(buf[0..len], order[0 .. len + 1]);
    try std.testing.expectEqual(len + 1, order[0 .. len + 1].len);
    try std.testing.expectEqual(@as(usize, 0), order[0]);
    for (order[0 .. len + 1], 0..) |position, index| try std.testing.expectEqual(index, position);
}

const WatchTestAgent = struct {
    managed_executions: managed_execution.Runtime,
    worker: worker_runtime.WorkerRuntime = .{},
};

const WatchTestChild = struct { agent: WatchTestAgent };

const WatchPosted = struct { text: []u8, mail: agent_frame.MailKind, author: types.MessageAuthor };

/// The queue half of the real seam (`App.postAgentMessage`): the framed text
/// reaches the agent's worker as mail, with the place a message reserved.
const WatchTestApp = struct {
    alloc: Allocator,
    main_agent: WatchTestAgent,
    child_agents: std.ArrayList(*WatchTestChild) = .empty,
    watch_last_poll_ms: i64 = 0,
    posted: std.ArrayList(WatchPosted) = .empty,

    pub fn postAgentMessage(self: *@This(), agent: *WatchTestAgent, text: []const u8, author: types.MessageAuthor, mail: agent_frame.MailKind) !void {
        var prompt = worker_runtime.QueuedPrompt{
            .prompt = try self.alloc.dupe(u8, text),
            .images = &.{},
            .model = try self.alloc.dupe(u8, "model"),
            .api_key = try self.alloc.dupe(u8, "key"),
            .permission_mode = .auto,
            .history = try self.alloc.alloc(types.HistoryTurn, 0),
            .grants = try self.alloc.alloc(types.PermissionGrant, 0),
        };
        prompt.author = author;
        prompt.mail = mail;
        if (mail == .message) {
            try agent.worker.postReservedMail(self.alloc, prompt);
        } else {
            try agent.worker.postMail(self.alloc, prompt);
        }
        try self.posted.append(self.alloc, .{
            .text = try self.alloc.dupe(u8, text),
            .mail = mail,
            .author = author,
        });
    }

    fn deinit(self: *@This()) void {
        for (self.posted.items) |post| self.alloc.free(post.text);
        self.posted.deinit(self.alloc);
        self.child_agents.deinit(self.alloc);
        self.main_agent.worker.deinit(self.alloc);
        self.main_agent.managed_executions.deinit();
    }

    fn startWatched(self: *@This(), id: []const u8, command: []const u8) !void {
        const runtime = &self.main_agent.managed_executions;
        const command_ctx = command_admission.CommandContext{
            .command = command,
            .resolved_cwd = "/tmp",
            .target_os = @import("builtin").target.os.tag,
            .environment = .legacy,
        };
        var started = try runtime.startCaptured(self.alloc, .{
            .execution_id = id,
            .command = command,
            .cwd = "/tmp",
            .environment = .legacy,
            .authority = .{ .shell_allowed = .{
                .fingerprint = .init(command_ctx),
                .source = .yolo,
            } },
            .max_output_bytes = 4096,
            .timeout_ms = 30_000,
            .command_artifact_dir = null,
            .yield_time_ms = 0,
        });
        defer started.deinit(self.alloc);
        try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
        try runtime.watchCaptured(id);
    }

    fn awaitOutput(self: *@This(), id: []const u8, needle: []const u8) !void {
        const runtime = &self.main_agent.managed_executions;
        for (0..50) |_| {
            var observed = try runtime.wait(self.alloc, id, 200, null);
            defer observed.deinit(self.alloc);
            try runtime.commitDelivery(observed.snapshot.execution_id, observed.reservation_id);
            if (std.mem.find(u8, observed.snapshot.output_delta, needle) != null) return;
        }
        return error.TestExpectedEqual;
    }

    fn stopWatched(self: *@This(), id: []const u8) !void {
        const runtime = &self.main_agent.managed_executions;
        var stopped = try runtime.stop(self.alloc, id, false);
        defer stopped.deinit(self.alloc);
        try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);
    }
};

test "watch tick wakes an idle agent with a framed message and ends a watch as a report" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var app = WatchTestApp{
        .alloc = alloc,
        .main_agent = .{ .managed_executions = managed_execution.Runtime.init(alloc) },
    };
    defer app.deinit();
    try app.startWatched("watch-tick", "sleep 0.2; printf 'hello\\n'; sleep 5");
    try app.awaitOutput("watch-tick", "hello");

    const Agents = Runtime(WatchTestApp);
    Agents.tickWatchesAt(&app, 1_000);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    const first = app.posted.items[0];
    try std.testing.expectEqual(agent_frame.MailKind.message, first.mail);
    try std.testing.expectEqual(types.MessageAuthor.child, first.author);
    try std.testing.expect(agent_frame.isFrame(first.text));
    try std.testing.expect(std.mem.startsWith(u8, first.text, agent_frame.watch_header));
    try std.testing.expect(std.mem.find(u8, first.text, "hello") != null);

    // The idle agent's turn queue holds the frame: its worker thread wakes
    // on the queue's condition and starts a turn from it.
    const worker = &app.main_agent.worker;
    try std.testing.expectEqual(@as(usize, 1), worker.queuedPromptCount());
    try std.testing.expect(worker.queued_prompts.items[0].delivery.isContinuation());
    try std.testing.expectEqualStrings(first.text, worker.queued_prompts.items[0].prompt);

    // The command's end goes at once as a report, inside the throttle gap
    // and without a message place.
    try app.stopWatched("watch-tick");
    Agents.tickWatchesAt(&app, 2_000);
    try std.testing.expectEqual(@as(usize, 2), app.posted.items.len);
    const last = app.posted.items[1];
    try std.testing.expectEqual(agent_frame.MailKind.report, last.mail);
    try std.testing.expect(std.mem.find(u8, last.text, "watch ended:") != null);
}

test "a watch message joins a busy agent's running turn for its next boundary" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    var app = WatchTestApp{
        .alloc = alloc,
        .main_agent = .{ .managed_executions = managed_execution.Runtime.init(alloc) },
    };
    defer app.deinit();
    const worker = &app.main_agent.worker;
    worker.worker_processing = true;
    worker.active_turn_id = 9;
    try app.startWatched("watch-busy", "sleep 0.2; printf 'hello\\n'; sleep 5");
    try app.awaitOutput("watch-busy", "hello");

    Runtime(WatchTestApp).tickWatchesAt(&app, 1_000);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expectEqual(agent_frame.MailKind.message, app.posted.items[0].mail);

    // Nothing older waits, so the frame joins the running turn: the next
    // steering boundary takes it with its untrusted author, not as the
    // user's feedback.
    const queued = worker.queued_prompts.items[0];
    try std.testing.expectEqual(@as(?u64, 9), queued.delivery.activeTurnId());
    try std.testing.expectEqual(types.MessageAuthor.child, queued.author);
    try std.testing.expectEqualStrings(app.posted.items[0].text, queued.prompt);
    try app.stopWatched("watch-busy");
}
