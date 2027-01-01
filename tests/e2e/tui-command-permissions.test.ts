import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawn as nodeSpawn } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { commandReplays, onlySessionId, savedSessionIds, savedText, storeRoot } from "./saved-sessions";
import {
  confirmationReplay,
  fakeGatewayHeldDecision,
  fakeGatewayPermissionDecision,
  fakeGatewaySerializedToolCall,
  fakeGatewayTitleDefault,
  heldFakeGatewayFinalText,
  isVolatileTokenStatusRow,
  startDynamicFakeGateway,
  TITLE_GENERATION_MARKER,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const MODEL = "openai/gpt-5";
const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";

type GatewayRequest = {
  body: string;
  headers: Headers;
};

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
  hostileBin: string;
  profileMarker: string;
  commandMarkers: Record<string, string>;
};

type TerminalFixtureState = {
  pid: number;
  pgid: number;
  sid: number;
  tty_opened: boolean;
  tty_errno: number | null;
  tcsetpgrp_attempted: boolean;
  tcsetpgrp_succeeded: boolean;
};

type TerminalProcessRow = {
  pid: number;
  pgid: number;
  tpgid: number;
  stat: string;
  command: string;
};

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
const heldResponses: Array<ReturnType<typeof heldFakeGatewayFinalText>> = [];
let activeSession: TmuxSession | null = null;

function heldFinalText() {
  const response = heldFakeGatewayFinalText();
  heldResponses.push(response);
  return response;
}

afterEach(async () => {
  for (const response of heldResponses.splice(0)) response.dispose();
  if (activeSession) {
    await activeSession.kill();
    activeSession = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function sse(events: object[]) {
  return new Response(
    `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

function gatewayToolCall(toolName: string, input: object, toolCallId: string) {
  return sse([
    {
      type: "tool-call",
      toolCallId,
      toolName,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

function toolCall(
    command: string,
    options: Record<string, unknown> = {},
    toolCallId = "command_1",
) {
  return gatewayToolCall("shell", {
    request: {
      action: "run",
      yield_time_ms: 30_000,
      timeout_ms: 600_000,
      command,
      ...options,
    },
  }, toolCallId);
}

function permissionDecision(
  decision: "clear" | "caution" = "clear",
  toolCallId = "permission_decision_1",
) {
  return fakeGatewayPermissionDecision(decision, toolCallId, "deterministic test decision");
}

function toolCalls(command: string, callIds: string[]) {
  return sse([
    ...callIds.map((toolCallId) => ({
      type: "tool-call",
      toolCallId,
      toolName: "shell",
      input: {
        request: {
          action: "run",
          command,
          yield_time_ms: 30_000,
          timeout_ms: 600_000,
        },
      },
    })),
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

function twoEffectfulCommandBatch(first: string, second: string) {
  return sse([
    {
      type: "tool-call",
      toolCallId: "history_feedback_first",
      toolName: "shell",
      input: {
        request: {
          action: "run",
          command: first,
          yield_time_ms: 30_000,
          timeout_ms: 600_000,
        },
      },
    },
    {
      type: "tool-call",
      toolCallId: "history_feedback_second",
      toolName: "shell",
      input: {
        request: {
          action: "run",
          command: second,
          yield_time_ms: 30_000,
          timeout_ms: 600_000,
        },
      },
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

function sessionIdFromHome(root: IsolatedRoot): string {
  return onlySessionId(root.home);
}

function latestTraceReportPath(root: IsolatedRoot): string {
  const reports = readdirSync(root.root)
    .filter((entry) => entry.startsWith("fx-trace-") && entry.endsWith(".md"))
    .map((entry) => {
      const path = join(root.root, entry);
      return { path, mtimeMs: statSync(path).mtimeMs };
    })
    .sort((a, b) => b.mtimeMs - a.mtimeMs);

  expect(reports.length).toBeGreaterThan(0);
  return reports[0]!.path;
}

function expectGroupedContinuationRequest(
  body: string,
  feedback: string,
) {
  const first = body.indexOf("first command completed");
  const second = body.indexOf("second command completed");
  const amendment = body.indexOf(feedback);
  expect(first).toBeGreaterThanOrEqual(0);
  expect(second).toBeGreaterThan(first);
  expect(amendment).toBeGreaterThan(second);
}

function expectOrdinaryToolResults(body: string, callIds: string[]) {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const results = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .filter((part) => part.type === "tool-result");

  expect(results).toHaveLength(callIds.length);
  expect(results.map((part) => part.toolCallId).sort()).toEqual([...callIds].sort());
  for (const result of results) {
    const output = result.output as Record<string, unknown> | undefined;
    expect(output?.type).toBe("text");
    const snapshot = JSON.parse(output?.value as string);
    expect(snapshot).toMatchObject({ state: "completed", exit_code: 0 });
    expect(snapshot).not.toHaveProperty("error");
  }
  expect(JSON.stringify(results)).not.toContain("Repeated identical tool call blocked");
}

function toolResultText(body: string, toolCallId: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const result = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((part) => part.type === "tool-result" && part.toolCallId === toolCallId);
  expect(result).toBeDefined();
  const output = result!.output as Record<string, unknown>;
  expect(output.type).toBe("text");
  expect(typeof output.value).toBe("string");
  return output.value as string;
}

function completedToolCallIds(body: string): string[] {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  return (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .filter((part) => part.type === "tool-result")
    .map((part) => part.toolCallId as string);
}

function contentText(value: unknown): string {
  if (typeof value === "string") return value;
  if (Array.isArray(value)) return value.map(contentText).join("");
  if (value && typeof value === "object") {
    const object = value as Record<string, unknown>;
    return [
      contentText(object.text),
      contentText(object.value),
      contentText(object.content),
      contentText(object.output),
    ].join("");
  }
  return "";
}

function promptText(body: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: unknown }>;
  };
  return (request.prompt ?? []).map((message) => contentText(message.content)).join("\n");
}

function latestPromptText(body: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: unknown }>;
  };
  return contentText(request.prompt?.at(-1)?.content);
}

function currentUserText(body: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ role?: string; content?: unknown }>;
  };
  return contentText(
    request.prompt?.findLast((message) => message.role === "user")?.content,
  );
}

function occurrenceCount(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

async function waitForTraceSlice(
  tracePath: string,
  offset: number,
  label: string,
  predicate: (trace: string) => boolean,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let trace = "";
  while (Date.now() < deadline) {
    if (existsSync(tracePath)) {
      trace = readFileSync(tracePath, "utf8").slice(offset);
    }
    if (predicate(trace)) return trace;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${label}.\nTrace:\n${trace}`);
}

function finalText(text: string) {
  return sse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 3 },
        outputTokens: { total: 5 },
      },
    },
  ]);
}

function startFakeGateway(
  responses: Array<Response | ((body: string) => Response | Promise<Response>)>,
  options: {
    classifierDecision?: "clear" | "caution";
    classifierResponses?: Array<Response | (() => Response | Promise<Response>)>;
  } = {},
) {
  const requests: GatewayRequest[] = [];
  const classifierRequests: GatewayRequest[] = [];
  const confirmationRequests: GatewayRequest[] = [];
  const classifierResponses = [...(options.classifierResponses ?? [])];
  const confirmations = confirmationReplay();
  const server = Bun.serve({
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/models") {
        return Response.json({
          data: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
        });
      }
      if (req.method !== "POST") return new Response("not found", { status: 404 });
      const body = await req.text();
      if (body.includes("\"permission_decision\"")) {
        const confirmation = confirmations.replay(body);
        if (confirmation) {
          confirmationRequests.push({ body, headers: req.headers });
          return confirmation;
        }
        classifierRequests.push({ body, headers: req.headers });
        const classifierResponse = classifierResponses.shift();
        const response = classifierResponse
          ? typeof classifierResponse === "function" ? await classifierResponse() : classifierResponse
          : options.classifierDecision === "caution"
            ? fakeGatewayHeldDecision("permission_decision_1", "deterministic test decision")(body)
            : permissionDecision("clear");
        return confirmations.record(body, response);
      }
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
      requests.push({ body, headers: req.headers });
      const response = responses.shift();
      if (!response) return new Response("unexpected request", { status: 500 });
      return typeof response === "function" ? await response(body) : response;
    },
  });
  const gateway = {
    baseUrl: `http://127.0.0.1:${server.port}`,
    chatUrl: `http://127.0.0.1:${server.port}/v4/ai/language-model`,
    requests,
    classifierRequests,
    confirmationRequests,
    stop() {
      server.stop(true);
    },
  };
  gateways.push(gateway);
  return gateway;
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function writeTerminalOwnershipFixture(path: string) {
  writeFileSync(path, `#!/usr/bin/env python3
import json
import os
import signal
import sys
import time

state_path = sys.argv[1]
release_path = sys.argv[2]
tty_fd = None
state = {
    "pid": os.getpid(),
    "pgid": os.getpgrp(),
    "sid": os.getsid(0),
    "tty_opened": False,
    "tty_errno": None,
    "tcsetpgrp_attempted": False,
    "tcsetpgrp_succeeded": False,
}

try:
    tty_fd = os.open("/dev/tty", os.O_RDWR)
    state["tty_opened"] = True
    signal.signal(signal.SIGTTOU, signal.SIG_IGN)
    state["tcsetpgrp_attempted"] = True
    os.tcsetpgrp(tty_fd, state["pgid"])
    state["tcsetpgrp_succeeded"] = True
except OSError as error:
    state["tty_errno"] = error.errno
finally:
    if tty_fd is not None:
        os.close(tty_fd)

pending_path = state_path + ".pending"
with open(pending_path, "w", encoding="utf-8") as handle:
    json.dump(state, handle, sort_keys=True)
    handle.flush()
    os.fsync(handle.fileno())
os.replace(pending_path, state_path)

print("TTY_SESSION_STDOUT_BEGIN", flush=True)
print("TTY_SESSION_STDERR", file=sys.stderr, flush=True)
deadline = time.monotonic() + 20
while not os.path.exists(release_path) and time.monotonic() < deadline:
    time.sleep(0.02)
if not os.path.exists(release_path):
    sys.exit(124)
print("TTY_SESSION_STDOUT_END", flush=True)
`);
  chmodSync(path, 0o755);
}

async function waitForTerminalFixture(path: string): Promise<TerminalFixtureState> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (existsSync(path)) {
      try {
        return JSON.parse(readFileSync(path, "utf8")) as TerminalFixtureState;
      } catch {}
    }
    await Bun.sleep(20);
  }
  throw new Error(`Timed out waiting for terminal fixture state at ${path}`);
}

async function waitForPath(path: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (existsSync(path)) return;
    await Bun.sleep(20);
  }
  throw new Error(`Timed out waiting for path at ${path}`);
}

async function waitForGatewayRequestCount(
  gateway: { requests: GatewayRequest[] },
  count: number,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (gateway.requests.length >= count) return;
    await Bun.sleep(20);
  }
  throw new Error(`Timed out waiting for ${count} Gateway requests`);
}

function paneTty(session: TmuxSession): string {
  return execFileSync(
    "tmux",
    ["display-message", "-t", session.name, "-p", "#{pane_tty}"],
    { encoding: "utf8" },
  ).trim();
}

function terminalProcessRows(ttyPath: string): TerminalProcessRow[] {
  const tty = ttyPath.replace(/^\/dev\//, "");
  let output = "";
  try {
    output = execFileSync(
      "ps",
      ["-t", tty, "-o", "pid=,pgid=,tpgid=,stat=,command="],
      { encoding: "utf8" },
    );
  } catch (error: any) {
    output = error?.stdout?.toString?.() ?? "";
  }
  return output.split("\n").flatMap((line) => {
    const match = line.match(
      /^\s*(\d+)\s+(-?\d+)\s+(-?\d+)\s+(\S+)\s+(.*)$/,
    );
    if (!match) return [];
    return [{
      pid: Number(match[1]),
      pgid: Number(match[2]),
      tpgid: Number(match[3]),
      stat: match[4]!,
      command: match[5]!,
    }];
  });
}

function foregroundFxRow(
  ttyPath: string,
  binary: string,
): TerminalProcessRow & { sid: number } {
  const row = terminalProcessRows(ttyPath).find((entry) =>
    entry.command.includes(binary) &&
    !entry.command.includes("__fx_foreground_session__")
  );
  expect(row).toBeDefined();
  expect(row!.pgid).toBe(row!.tpgid);
  expect(row!.stat).not.toContain("T");
  const sid = Number(execFileSync(
    "python3",
    ["-c", "import os,sys; print(os.getsid(int(sys.argv[1])))", String(row!.pid)],
    { encoding: "utf8" },
  ).trim());
  return { ...row!, sid };
}

function toolResultValue(body: string, toolCallId: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: string | Array<Record<string, unknown>> }>;
  };
  const result = (request.prompt ?? [])
    .flatMap((message) => Array.isArray(message.content) ? message.content : [])
    .find((part) => part.type === "tool-result" && part.toolCallId === toolCallId);
  expect(result).toBeDefined();
  const output = result!.output as Record<string, unknown>;
  expect(output.type).toBe("text");
  return output.value as string;
}

function expectTraceOrder(trace: string, markers: string[]) {
  let offset = 0;
  for (const marker of markers) {
    const index = trace.indexOf(marker, offset);
    if (index < offset) {
      throw new Error(`Missing ordered trace marker ${JSON.stringify(marker)} after byte ${offset}`);
    }
    offset = index + marker.length;
  }
}

function createIsolatedRoot(baseDir = tmpdir()): IsolatedRoot {
  const root = realpathSync(mkdtempSync(join(baseDir, "fx-command-permissions-e2e-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const hostileBin = join(root, "hostile-bin");
  const profileMarker = join(root, "hostile-profile-used");
  const commandMarkers: Record<string, string> = {};
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(hostileBin, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission: {} }),
  );
  writeFileSync(join(home, ".profile"), `printf profile > ${JSON.stringify(profileMarker)}\n`);
  writeFileSync(join(home, ".zprofile"), `printf zprofile > ${JSON.stringify(profileMarker)}\n`);
  writeFileSync(join(workspace, "line\nname"), "");
  writeFileSync(join(workspace, "\x1bname"), "");
  for (const name of ["pwd", "ls", "wc", "printf", "git"]) {
    const script = join(hostileBin, name);
    const marker = join(root, `hostile-${name}-used`);
    commandMarkers[name] = marker;
    writeFileSync(
      script,
      `#!/bin/sh\nprintf used > ${JSON.stringify(marker)}\nexit 99\n`,
    );
    chmodSync(script, 0o755);
  }
  roots.push(root);
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    hostileBin,
    profileMarker,
    commandMarkers,
  };
}

function hostilePath(root: IsolatedRoot) {
  return `${root.hostileBin}:${process.env.PATH ?? "/usr/bin:/bin"}`;
}

function installClipboardFixture(root: IsolatedRoot, script: string) {
  for (const command of ["pbcopy", "xclip", "osascript"]) {
    const path = join(root.hostileBin, command);
    writeFileSync(path, script);
    chmodSync(path, 0o755);
  }
}

function installUrlOpenerFixture(root: IsolatedRoot, script: string) {
  for (const command of ["open", "xdg-open"]) {
    const path = join(root.hostileBin, command);
    writeFileSync(path, script);
    chmodSync(path, 0o755);
  }
}

function gatewayEnv(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  extra: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-command-permission-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_DIRECT_SECRET: "must-not-be-inherited",
    NO_COLOR: "1",
    ...extra,
  };
}

function definedEnv(env: Record<string, string | undefined>) {
  return Object.fromEntries(
    Object.entries(env).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
}

async function launchPermissionResumeHarness(initialResponses: Response[]) {
  const root = createIsolatedRoot();
  const settingsPath = join(root.home, ".fx", "settings.json");
  const markerPath = join(root.workspace, "must-not-exist");
  const initialStderrPath = join(root.root, "permission-resume-initial-stderr.log");
  const resumedStderrPath = join(root.root, "permission-resume-resumed-stderr.log");
  writeFileSync(initialStderrPath, "");
  writeFileSync(resumedStderrPath, "");

  const initialGateway = startFakeGateway(initialResponses);
  const initialSession = await TmuxSession.create({
    cmd: `${FX_BIN} --profile main`,
    cwd: root.workspace,
    env: gatewayEnv(root, initialGateway, { FX_PERMISSION_MODE: undefined }),
    stderrPath: initialStderrPath,
    width: 120,
    height: 40,
  });
  activeSession = initialSession;

  return {
    root,
    settingsPath,
    markerPath,
    initialGateway,
    initialSession,
    initialStderrPath,
    resumedStderrPath,
    readSettings() {
      return JSON.parse(readFileSync(settingsPath, "utf8")) as Record<string, unknown>;
    },
    async resume(responses: Response[]) {
      await initialSession.sendText("/quit");
      await initialSession.waitForSessionEnd(TIMEOUT);
      if (activeSession === initialSession) activeSession = null;

      const gateway = startFakeGateway(responses);
      const session = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main --resume last`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, { FX_PERMISSION_MODE: undefined }),
        stderrPath: resumedStderrPath,
        width: 120,
        height: 40,
      });
      activeSession = session;
      return { gateway, session };
    },
  };
}

function expectUserProfileTrace(tracePath: string) {
  const trace = readFileSync(tracePath, "utf8");
  expect(trace).toContain(
    "shell.run authority=shell_allowed source=yolo " +
      "route=approved_shell environment=user",
  );
  // The user profile runs through the process's captured startup files.
  expect(trace).toContain("command runner snapshot generation=");
  expect(trace).not.toContain("authority=direct_only route=direct_read_only");
}

function expectNoCommandArtifacts(root: IsolatedRoot) {
  const sessions = join(root.home, ".fx", "sessions");
  if (!existsSync(sessions)) return;
  const files = Bun.spawnSync(["find", sessions, "-type", "f"], {
    stdout: "pipe",
    stderr: "pipe",
  }).stdout.toString().trim().split("\n").filter(Boolean);
  // A command's own log files stay outside the session store (D44).
  expect(files.filter((path) => path.endsWith(".log"))).toEqual([]);
}

/// The command replays the saved sessions keep: each is a blob, named by its
/// handle wherever a result refers to it (D44).
function commandReplayFiles(root: IsolatedRoot): string[] {
  if (!existsSync(storeRoot(root.home))) return [];
  return savedSessionIds(root.home).flatMap((id) => commandReplays(root.home, id).map((replay) => replay.name));
}

function expectNoHostileExecutables(root: IsolatedRoot) {
  for (const marker of Object.values(root.commandMarkers)) {
    expect(existsSync(marker)).toBe(false);
  }
}

function largeEffectfulCommand(marker: string) {
  const command = [
    ...Array.from(
      { length: 84 },
      (_, index) => `# large lifecycle ${index.toString().padStart(3, "0")} ${"x".repeat(720)}`,
    ),
    `printf '%s\\n' FX_LARGE_RUN_COMMAND_DONE > ${marker}`,
  ].join("\n");
  expect(Buffer.byteLength(command)).toBeGreaterThan(57 * 1024);
  return command;
}

async function expectSavedShellRun(
    root: IsolatedRoot,
    sessionId: string,
    command: string,
    status: "success" | "failure" = "success",
) {
  const result = await runFx(
    ["session", "--id", sessionId, "--json"],
    { cwd: root.workspace, env: { HOME: root.home } },
  );
  expect(result.code).toBe(0);
  const detail = JSON.parse(result.stdout) as any;
  const step = detail.history
    .flatMap((turn: any) => turn.execution?.tool_steps ?? [])
    .find((entry: any) => entry.tool_calls?.some((call: any) => call.name === "shell"));
  expect(step).toBeDefined();
  const call = step.tool_calls.find((entry: any) => entry.name === "shell");
  expect(JSON.parse(call.arguments_json)).toEqual(
    expect.objectContaining({
      action: "run",
      yield_time_ms: 30_000,
      timeout_ms: 600_000,
      command,
    }),
  );
  expect(step.tool_results).toContainEqual(
    expect.objectContaining({ tool_call_id: call.id, tool_name: "shell", status }),
  );
}

function normalizeVolatileStatusRows(grid: string[]): string[] {
  return grid.map((line) =>
    /^• Streaming \([^)]*\)$/.test(line) ||
      isVolatileTokenStatusRow(line)
      ? "<status>"
      : line.replace(/\s+Full access enabled: fx permission checks disabled$/, "")
  );
}

test("volatile token status rows normalize before transcript grid comparison", () => {
  expect(normalizeVolatileStatusRows(["  (↑10 ↓5)"])).toEqual(["<status>"]);
  expect(normalizeVolatileStatusRows(["  0s (↑10 ↓5)"])).toEqual(["<status>"]);
  expect(normalizeVolatileStatusRows([
    "full access · gpt-5                 Full access enabled: fx permission checks disabled",
  ])).toEqual(["full access · gpt-5"]);
});

describe("effect-aware command permissions", () => {
  test.skipIf(!tmuxAvailable())(
    "TUI yolo executes pwd through the default user profile without prompting",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([toolCall("pwd"), finalText("direct complete")]);
      const tracePath = join(root.root, "trace.log");
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          FX_PERMISSION_MODE: "yolo",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "core",
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run pwd once.");
      const pane = await activeSession.waitForText("direct complete", TIMEOUT);

      expect(pane).not.toContain(COMMAND_APPROVAL_PROMPT);
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1].body).toContain(root.workspace);
      expectUserProfileTrace(tracePath);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI --ask launch flag stays accepted without saving a mode",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        toolCall("touch launch-flag-ask.txt"),
        finalText("launch flag complete"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      const settingsPath = join(root.home, ".fx", "settings.json");
      const settingsBefore = readFileSync(settingsPath, "utf8");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main --ask`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, { FX_PERMISSION_MODE: "yolo" }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Create the launch flag marker.");
      await activeSession.waitForText("launch flag complete", TIMEOUT);

      expect(existsSync(join(root.workspace, "launch-flag-ask.txt"))).toBe(true);
      expect(readFileSync(settingsPath, "utf8")).toBe(settingsBefore);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI yolo user-profile command waits for authoritative arguments after streamed text",
    async () => {
      const root = createIsolatedRoot();
      const streamText = "DIRECT_NO_NOTICE_STREAM_TEXT";
      const gateway = startFakeGateway([
        sse([
          { type: "tool-input-start", id: "command_1", toolName: "shell" },
          { type: "text-delta", id: "answer_1", delta: streamText },
          {
            type: "tool-call",
            toolCallId: "command_1",
            toolName: "shell",
            input: {
              request: {
                action: "run",
                yield_time_ms: 30_000,
                timeout_ms: 600_000,
                command: "pwd",
              },
            },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        finalText("direct auto complete"),
      ]);
      const tracePath = join(root.root, "trace.log");
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          FX_PERMISSION_MODE: "yolo",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "core,permission,tool",
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run pwd once in auto mode.");
      await activeSession.waitForText("direct auto complete", TIMEOUT);

      const scrollback = await activeSession.captureFullScrollback();
      const completedIndex = scrollback.indexOf("└ Ran pwd");
      const streamTextIndex = scrollback.indexOf(streamText);
      expect(completedIndex).toBeGreaterThanOrEqual(0);
      expect(streamTextIndex).toBeGreaterThanOrEqual(0);
      expect(completedIndex).toBeGreaterThan(streamTextIndex);
      expect(scrollback).not.toContain("Preparing command");
      expect(scrollback).not.toContain("Auto agent approved this request");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.classifierRequests).toHaveLength(0);
      expectUserProfileTrace(tracePath);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI keeps command output exclusive to Ctrl-O through resize and resume",
    async () => {
      const root = createIsolatedRoot();
      const stderrPath = join(root.root, "current-command-output-stderr.log");
      const resumedStderrPath = join(root.root, "current-command-output-resumed-stderr.log");
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission_mode: "auto",
          permission: {},
        }),
      );
      writeFileSync(stderrPath, "");
      writeFileSync(resumedStderrPath, "");

      const scripts = [
        {
          name: "fxc110-fast.sh",
          body: "#!/bin/sh\nprintf 'FXC110_FAST_STDOUT\\n'\n",
        },
        {
          name: "fxc110-stream.sh",
          body:
            "#!/bin/sh\nprintf 'FXC110_STREAM_STDOUT\\n'\nsleep 1\nprintf 'FXC110_STREAM_STDERR\\n' >&2\nsleep 1\n",
        },
        {
          name: "fxc110-failed.sh",
          body: "#!/bin/sh\nprintf 'FXC110_FAILED_STDERR\\n' >&2\nexit 7\n",
        },
      ];
      for (const script of scripts) {
        const path = join(root.workspace, script.name);
        writeFileSync(path, script.body);
        chmodSync(path, 0o755);
      }

      const calls = [
        { id: "fxc110-fast", command: "./fxc110-fast.sh" },
        { id: "fxc110-stream", command: "./fxc110-stream.sh" },
        { id: "fxc110-failed", command: "./fxc110-failed.sh" },
      ];
      const gateway = startFakeGateway([
        sse([
          ...calls.map((call) => ({
            type: "tool-input-start",
            id: call.id,
            toolName: "shell",
          })),
          {
            type: "text-delta",
            id: "fxc110-provider-bridge",
            delta: "FXC110_PROVIDER_BRIDGE",
          },
          ...calls.map((call) => ({
            type: "tool-call",
            toolCallId: call.id,
            toolName: "shell",
            input: {
              request: {
                action: "run",
                yield_time_ms: 30_000,
                timeout_ms: 600_000,
                command: call.command,
              },
            },
          })),
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        finalText("FXC110_COMPLETE"),
      ]);
      const outputRows = [
        "│ FXC110_FAST_STDOUT",
        "│ FXC110_STREAM_STDOUT",
        "│ FXC110_STREAM_STDERR",
        "│ FXC110_FAILED_STDERR",
      ];
      const expectNoOutputRows = (text: string) => {
        for (const row of outputRows) expect(text).not.toContain(row);
      };

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          FX_PERMISSION_MODE: "auto",
          FX_TRACE_LOG: join(root.root, "minimal-command-output-trace.log"),
          FX_TRACE_SCOPES: "core,agent,tool,session,command_output",
        }),
        stderrPath,
        width: 120,
        height: 36,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run the prepared command matrix.");
      await activeSession.waitForText("Running ./fxc110-stream.sh", TIMEOUT);
      await Bun.sleep(250);
      const running = await activeSession.captureFullScrollback();
      expect(running).toContain("Running ./fxc110-stream.sh");
      expectNoOutputRows(running);

      await activeSession.waitForText("1 failed", TIMEOUT);
      const completed = await activeSession.captureFullScrollback();
      expect(completed).toContain("3 tool calls");
      expect(completed).toContain("1 failed");
      for (const script of scripts) expect(completed).toContain(script.name);
      expectNoOutputRows(completed);

      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("full detail · ctrl+o close", TIMEOUT);
      await activeSession.waitForText("FXC110_FAILED_STDERR", TIMEOUT);
      const full = await activeSession.capturePane();
      expect(full).toContain("FXC110_FAST_STDOUT");
      expect(full).toContain("FXC110_STREAM_STDOUT");
      expect(full).toContain("FXC110_STREAM_STDERR");
      expect(full).toContain("FXC110_FAILED_STDERR");

      await activeSession.sendKeys("C-o");
      await activeSession.waitForPane(
        pane => pane.includes("3 tool calls") && !pane.includes("full detail · ctrl+o close"),
        TIMEOUT,
      );
      expectNoOutputRows(await activeSession.captureFullScrollback());
      await activeSession.resizeWindow(64, 28);
      expectNoOutputRows(await activeSession.captureFullScrollback());

      await activeSession.kill();
      activeSession = null;
      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main --resume last`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          FX_PERMISSION_MODE: "auto",
        }),
        stderrPath: resumedStderrPath,
        width: 88,
        height: 32,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.waitForText("3 tool calls", TIMEOUT);
      expectNoOutputRows(await activeSession.captureFullScrollback());

      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("full detail · ctrl+o close", TIMEOUT);
      await activeSession.waitForText("FXC110_FAILED_STDERR", TIMEOUT);
      let resumedFull = await activeSession.capturePane();
      await activeSession.sendHexBytes(["1b", "5b", "35", "7e"]);
      await Bun.sleep(100);
      resumedFull += `\n${await activeSession.capturePane()}`;
      expect(resumedFull).toContain("FXC110_FAST_STDOUT");
      expect(resumedFull).toContain("FXC110_STREAM_STDOUT");
      expect(resumedFull).toContain("FXC110_STREAM_STDERR");
      expect(resumedFull).toContain("FXC110_FAILED_STDERR");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.classifierRequests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI reprojects completed command summaries after widening",
    async () => {
      const root = createIsolatedRoot();
      const stderrPath = join(root.root, "command-summary-width-stderr.log");
      const command =
        "printf ok && printf '%s' alpha-beta-gamma-delta-epsilon-zeta-eta-theta-iota-kappa-lambda-mu-nu-xi-omicron-pi-rho-sigma-tau-upsilon-phi-chi-psi-omega >/dev/null";
      const workspaceCommand =
        `printf '%s' ${"absolute-path-prefix-".repeat(7)} ${root.workspace}/file >/dev/null`;
      const gateway = startFakeGateway([
        toolCall(command, {}, "command_summary_width"),
        finalText("COMMAND_SUMMARY_WIDTH_COMPLETE"),
        toolCall(workspaceCommand, {}, "workspace_command_summary_width"),
        finalText("WORKSPACE_COMMAND_SUMMARY_WIDTH_COMPLETE"),
      ]);

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          FX_PERMISSION_MODE: "yolo",
        }),
        stderrPath,
        width: 100,
        height: 32,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run the prepared command.");
      await activeSession.waitForText("COMMAND_SUMMARY_WIDTH_COMPLETE", TIMEOUT);

      const narrow = await activeSession.captureFullScrollback();
      const narrowRow = narrow.split("\n").find((line) => line.includes("└ Ran printf ok"));
      expect(narrowRow).toBeDefined();
      expect(narrowRow).toEndWith("…");
      expect(narrowRow).not.toContain("omega >/dev/null");

      await activeSession.resizeWindow(240, 32);
      const wide = await activeSession.captureFullScrollback();
      const wideRow = wide.split("\n").find((line) => line.includes("└ Ran printf ok"));
      expect(wideRow).toBe(`└ Ran ${command}`);

      await activeSession.sendText("Run the next prepared command.");
      await activeSession.waitForText("WORKSPACE_COMMAND_SUMMARY_WIDTH_COMPLETE", TIMEOUT);
      const workspaceWide = await activeSession.captureFullScrollback();
      const workspaceRow = workspaceWide.split("\n").find((line) =>
        line.includes("└ Ran printf '%s' absolute-path-prefix-"),
      );
      expect(workspaceRow).toContain(" ./file >/dev/null");
      expect(workspaceRow).not.toContain(root.workspace);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI user-profile printf keeps compact output hidden and Ctrl-O complete",
    async () => {
      const root = createIsolatedRoot();
      const tracePath = join(root.root, "direct-printf-trace.log");
      const stderrPath = join(root.root, "direct-printf-stderr.log");
      const resumedStderrPath = join(root.root, "direct-printf-resumed-stderr.log");
      const losslessRows = Array.from(
        { length: 7 },
        (_, index) => `DIRECT_LOSSLESS_${String(index + 1).padStart(2, "0")}`,
      );
      const losslessFormat =
        Array.from({ length: losslessRows.length - 1 }, () => "%s\\n").join("") + "%s";
      const losslessCommand = `printf '${losslessFormat}' ${
        losslessRows.map((row) => JSON.stringify(row)).join(" ")
      }`;
      const lossyRows = [
        "DIRECT_PADDED",
        "DIRECT_LITERAL_</stdout>",
        "DIRECT_LOSSY_03",
        "DIRECT_LOSSY_04",
        "DIRECT_LOSSY_05",
        "DIRECT_LOSSY_06",
        "DIRECT_LOSSY_07",
        "DIRECT_TRAILING",
      ];
      const lossyFormat = "  %s  \\n\\n%s\\n%s\\n%s\\n%s\\n%s\\n%s\\n%s   ";
      const lossyCommand = `printf '${lossyFormat}' ${
        lossyRows.map((row) => JSON.stringify(row)).join(" ")
      }`;
      const gateway = startFakeGateway([
        toolCall(losslessCommand, {}, "direct_printf_lossless"),
        finalText("DIRECT_LOSSLESS_DONE"),
        toolCall(lossyCommand, {}, "direct_printf_lossy"),
        finalText("DIRECT_LOSSY_DONE"),
      ]);
      writeFileSync(stderrPath, "");
      writeFileSync(resumedStderrPath, "");
      const commandOutputText = (text: string): string =>
        text.split("\n").filter((line) => line.trimStart().startsWith("│ ")).join("\n");
      const toolResultValue = (body: string, toolCallId: string): string => {
        const request = JSON.parse(body) as {
          prompt?: Array<{ content?: Array<Record<string, any>> }>;
        };
        const result = (request.prompt ?? [])
          .flatMap((message) => message.content ?? [])
          .find((part) => part.type === "tool-result" && part.toolCallId === toolCallId);
        expect(result).toBeDefined();
        expect(result?.output?.type).toBe("text");
        return String(result?.output?.value ?? "");
      };

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          FX_PERMISSION_MODE: "yolo",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "core,tool,session,command_output",
        }),
        stderrPath,
        width: 72,
        height: 30,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run the lossless direct printf fixture.");
      await activeSession.waitForText("DIRECT_LOSSLESS_DONE", TIMEOUT);
      await activeSession.waitForPane(
        (pane) => pane.includes("DIRECT_LOSSLESS_DONE") && !pane.includes("Streaming ("),
        TIMEOUT,
      );

      const losslessCompact = await activeSession.captureFullScrollback();
      const losslessCompactOutput = commandOutputText(losslessCompact);
      expect(losslessCompactOutput).toBe("");
      expect(losslessCompact).toContain("Ran printf");
      for (const row of losslessRows) expect(losslessCompact).not.toContain(`│ ${row}`);
      expect(commandReplayFiles(root)).toHaveLength(1);
      const losslessGrid = await activeSession.capturePaneGrid();

      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("full detail · ctrl+o close", TIMEOUT);
      await activeSession.waitForText(losslessRows[6]!, TIMEOUT);
      const losslessFull = await activeSession.capturePane();
      const losslessFullOutput = commandOutputText(losslessFull);
      for (const row of losslessRows) expect(losslessFullOutput).toContain(`│ ${row}`);
      expect(losslessFullOutput).not.toContain("<stdout>");
      expect(losslessFullOutput).not.toContain("</stdout>");
      expect(losslessFullOutput).not.toContain("lines more (ctrl+o");
      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("DIRECT_LOSSLESS_DONE", TIMEOUT);
      expect(normalizeVolatileStatusRows(await activeSession.capturePaneGrid())).toEqual(
        normalizeVolatileStatusRows(losslessGrid),
      );

      await activeSession.sendText("Run the lossy direct printf fixture.");
      await activeSession.waitForText("DIRECT_LOSSY_DONE", TIMEOUT);
      await activeSession.waitForPane(
        (pane) => pane.includes("DIRECT_LOSSY_DONE") && !pane.includes("Streaming ("),
        TIMEOUT,
      );
      const lossyCompact = await activeSession.captureFullScrollback();
      const lossyCompactOutput = commandOutputText(lossyCompact);
      expect(lossyCompactOutput).toBe("");
      expect(lossyCompact).toContain("Ran printf");
      for (const row of lossyRows) expect(lossyCompact).not.toContain(`│ ${row}`);
      expect(commandReplayFiles(root)).toHaveLength(2);
      const lossyGrid = await activeSession.capturePaneGrid();

      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("full detail · ctrl+o close", TIMEOUT);
      await activeSession.sendHexBytes(["1b", "5b", "36", "7e"]);
      await activeSession.waitForText(lossyRows[7]!, TIMEOUT);
      const lossyFull = await activeSession.capturePane();
      const lossyFullOutput = commandOutputText(lossyFull);
      for (const row of lossyRows) expect(lossyFullOutput).toContain(row);
      expect(lossyFullOutput.match(/^│ DIRECT_LITERAL_<\/stdout>$/gm)).toHaveLength(1);
      expect(lossyFullOutput).not.toContain("<stdout>");
      expect(lossyFullOutput).not.toContain("exit_code=0");
      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("DIRECT_LOSSY_DONE", TIMEOUT);
      expect(normalizeVolatileStatusRows(await activeSession.capturePaneGrid())).toEqual(
        normalizeVolatileStatusRows(lossyGrid),
      );

      expect(gateway.requests).toHaveLength(4);
      const losslessModelResult = toolResultValue(
        gateway.requests[1]!.body,
        "direct_printf_lossless",
      );
      expect(losslessModelResult).toContain(losslessRows[6]!);
      expect(losslessModelResult).not.toContain("command_output_replay");
      const lossyModelResult = toolResultValue(
        gateway.requests[3]!.body,
        "direct_printf_lossy",
      );
      expect(lossyModelResult).toContain(lossyRows[1]!);
      expect(lossyModelResult).toContain("  DIRECT_PADDED  ");
      expect(lossyModelResult).toContain("DIRECT_TRAILING   ");
      expect(lossyModelResult).not.toContain("command_output_replay");
      expectUserProfileTrace(tracePath);
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const sessionId = sessionIdFromHome(root);
      const publicSession = await runFx(
        ["session", "--id", sessionId, "--json"],
        { cwd: root.workspace, env: { HOME: root.home } },
      );
      expect(publicSession.code).toBe(0);
      expect(publicSession.stdout).not.toContain("command_output_replay");
      expect(publicSession.stdout).not.toContain("command_replay");
      expect(publicSession.stdout).not.toContain("command_process_presentation");
      expect(publicSession.stdout).not.toContain("process_presentation");
      expect(publicSession.stdout).toContain("full_output_handle");
      expect(publicSession.stdout).toContain("fx-command-replay-");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd(TIMEOUT)).toBe(true);
      await activeSession.kill();
      activeSession = null;

      const resumedGateway = startFakeGateway([]);
      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main --resume last`,
        cwd: root.workspace,
        env: gatewayEnv(root, resumedGateway),
        stderrPath: resumedStderrPath,
        width: 72,
        height: 30,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.waitForText("Ran printf", TIMEOUT);
      const resumedCompact = await activeSession.capturePane();
      const resumedCompactOutput = commandOutputText(resumedCompact);
      expect(resumedCompactOutput).toBe("");
      for (const row of lossyRows) expect(resumedCompact).not.toContain(`│ ${row}`);
      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("full detail · ctrl+o close", TIMEOUT);
      await activeSession.sendHexBytes(["1b", "5b", "36", "7e"]);
      await activeSession.waitForText(lossyRows[7]!, TIMEOUT);
      const resumedFull = await activeSession.capturePane();
      const resumedFullOutput = commandOutputText(resumedFull);
      for (const row of lossyRows) expect(resumedFullOutput).toContain(row);
      expect(resumedFullOutput.match(/^│ DIRECT_LITERAL_<\/stdout>$/gm)).toHaveLength(1);
      expect(resumedFullOutput).not.toContain("<stdout>");
      expect(resumedGateway.requests).toHaveLength(0);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI user-profile output preserves compact scrollback across slash commands",
    async () => {
      const root = createIsolatedRoot();
      const stderrPath = join(root.root, "output-setting-removal-stderr.log");
      const commandRows = Array.from(
        { length: 7 },
        (_, index) => `FXC29_COMMAND_${String(index + 1).padStart(2, "0")}`,
      );
      const responseRows = Array.from(
        { length: 10 },
        (_, index) => `FXC29_RESPONSE_${String(index + 1).padStart(2, "0")}`,
      );
      const command = `printf '${Array.from({ length: 7 }, () => "%s\\n").join("")}' ${
        commandRows.map((row) => JSON.stringify(row)).join(" ")
      }`;
      const gateway = startFakeGateway([
        toolCall(command, {}, "fxc29_compact_output"),
        finalText(responseRows.join("\n")),
      ]);
      const settingsPath = join(root.home, ".fx", "settings.json");
      writeFileSync(
        settingsPath,
        JSON.stringify({
          sandbox: "none",
          permission: {},
          output_level: { legacy: true },
          workspaces: {
            [root.workspace]: { output_level: ["quiet", 7] },
          },
        }),
      );
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, { FX_PERMISSION_MODE: "yolo" }),
        stderrPath,
        width: 90,
        height: 30,
        minimumHistoryLines: 1_000,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("/output quiet");
      await activeSession.waitForText(responseRows.at(-1)!, TIMEOUT);
      expect(promptText(gateway.requests[0]!.body)).toContain("/output quiet");
      expect(gateway.requests).toHaveLength(2);
      const compact = await activeSession.captureFullScrollback();
      expect(compact).toContain("Ran printf");
      for (const row of commandRows) expect(compact).not.toContain(`│ ${row}`);

      await activeSession.sendKeys("C-o");
      await activeSession.waitForText("full detail · ctrl+o close", TIMEOUT);
      await activeSession.waitForText(commandRows.at(-1)!, TIMEOUT);
      const full = await activeSession.capturePane();
      for (const row of commandRows) expect(full).toContain(`│ ${row}`);
      await activeSession.sendKeys("C-o");
      await activeSession.waitForText(responseRows.at(-1)!, TIMEOUT);

      const extractResponses = (scrollback: string) =>
        [...scrollback.matchAll(/FXC29_RESPONSE_\d{2}/g)].map((match) => match[0]);
      const beforeSlashCommands = await activeSession.captureFullScrollback();
      expect(extractResponses(beforeSlashCommands)).toEqual(responseRows);

      await activeSession.sendText("/sound on");
      await activeSession.waitForText("* sound: on", TIMEOUT);
      await activeSession.sendText("/settings");
      await activeSession.waitForText("←→ change", TIMEOUT);
      await activeSession.sendKeys("Escape");
      await activeSession.waitForPane(
        (pane) => !pane.includes("←→ change"),
        TIMEOUT,
      );
      await activeSession.waitForText(responseRows.at(-1)!, TIMEOUT);

      const afterSlashCommands = await activeSession.captureFullScrollback();
      expect(extractResponses(afterSlashCommands)).toEqual(responseRows);
      expect(afterSlashCommands.indexOf("* sound: on")).toBeGreaterThan(
        afterSlashCommands.indexOf(responseRows.at(-1)!),
      );
      expect(afterSlashCommands).toContain("Ran printf");
      for (const row of commandRows) {
        expect(afterSlashCommands).not.toContain(`│ ${row}`);
      }
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).output_level).toEqual({
        legacy: true,
      });
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd(TIMEOUT)).toBe(true);
      await activeSession.kill();
      activeSession = null;
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI yolo completes more than twenty-five serial user-profile commands when unlimited",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        ...Array.from(
          { length: 26 },
          (_, index) => toolCall("pwd", {}, `command_${index + 1}`),
        ),
        finalText("unlimited direct commands complete"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          FX_PERMISSION_MODE: "yolo",
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run pwd until you can answer.");
      await activeSession.waitForText("unlimited direct commands complete", TIMEOUT);

      const scrollback = await activeSession.captureFullScrollback();
      expect(scrollback).not.toContain(
        "Agent step limit reached; continue with a follow-up prompt if needed.",
      );
      expect(gateway.requests).toHaveLength(27);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd()).toBe(true);
      await activeSession.kill();
      activeSession = null;
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI trace distinguishes failed edits from failed commands",
    async () => {
      const root = createIsolatedRoot();
      const fixturePath = join(root.workspace, "duplicate.txt");
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(fixturePath, "same twice same\n");
      writeFileSync(stderrPath, "");
      installClipboardFixture(root, "#!/bin/sh\nexit 1\n");
      const rootPrompt = "Run the diagnostic outcome fixture.";
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes('"toolCallId":"trace_command_failed"')) return finalText("diagnostic fixture complete");
        if (body.includes('"toolCallId":"trace_edit_failed"')) return toolCall("exit 7", {}, "trace_command_failed");
        return gatewayToolCall("edit_file", {
          path: "duplicate.txt",
          old_string: "same",
          new_string: "new",
        }, "trace_edit_failed");
      });

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          TMPDIR: root.root,
          FX_PERMISSION_MODE: "yolo",
          FX_TRACE: "0",
          FX_TRACE_LOG: undefined,
          FX_TRACE_STDERR: "0",
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText(rootPrompt);
      await activeSession.waitForText("diagnostic fixture complete", TIMEOUT);
      expect(readFileSync(fixturePath, "utf8")).toBe("same twice same\n");

      await activeSession.sendText("/trace");
      await activeSession.waitForText(
        process.platform === "darwin"
          ? "Clipboard copy failed"
          : "Trace saved at",
        TIMEOUT,
      );
      const report = readFileSync(latestTraceReportPath(root), "utf8");

      // Main's three steps.
      expect(gateway.requests).toHaveLength(3);
      expect(report).toContain(
        "last=2 succeeded=0 rejected=0 command_failed=1 tool_failed=1 runtime_failed=0",
      );
      const localCalls = report.split("## Tool Calls\n### Local\n")[1]?.split("### Web Search")[0];
      expect(localCalls).toBeDefined();
      expect(localCalls).toMatch(/name=shell outcome=command_failed duration=\d+ms source=parent\n/);
      expect(localCalls).toMatch(/name=edit_file outcome=tool_failed duration=\d+ms source=parent\n/);
      expect(report).toContain("name=edit_file outcome=tool_failed");
      expect(report).toContain("name=shell outcome=command_failed");
      expect(report).not.toContain("name=edit_file outcome=runtime_failed");
      expect(report).not.toContain("name=shell outcome=runtime_failed");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd()).toBe(true);
      await activeSession.kill();
      activeSession = null;
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI writes Gateway schema diagnostics to a trace after Gateway 400",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        new Response(
          JSON.stringify({
            error: {
              message: "Invalid input: expected string, received array",
              param: ["prompt", 0, "content"],
            },
          }),
          { status: 400, headers: { "content-type": "application/json" } },
        ),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      installClipboardFixture(root, "#!/bin/sh\nexit 1\n");
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          TMPDIR: root.root,
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Trigger the gateway schema diagnostic.");
      await activeSession.waitForText("HTTP 400", TIMEOUT);

      await activeSession.sendText("/trace");
      await activeSession.waitForText(
        process.platform === "darwin"
          ? "Clipboard copy failed"
          : "Trace saved at",
        TIMEOUT,
      );
      const reportPath = latestTraceReportPath(root);
      const report = readFileSync(reportPath, "utf8");

      expect(gateway.requests).toHaveLength(1);
      expect(report).toContain("## Problems");
      expect(report).toContain("## Network Calls");
      expect(report).toContain("status=400");
      expect(report).toContain('gateway_schema="path=prompt.0.content expected=string received=array"');
      expect(report).toContain("request_shape=");
      expect(report).toContain("prompt.0 role=system content=string");
      expect(report).toContain("role=user content=array");
      expect(report).not.toContain('"text":"Trigger the gateway schema diagnostic."');
      expect(statSync(reportPath).mode & 0o077).toBe(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd()).toBe(true);
      await activeSession.kill();
      activeSession = null;
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI creates a private Markdown trace without a feedback CTA",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([finalText(
        Array.from({ length: 80 }, (_, index) => `TRACE_RENDER_ROW_${index}\n`).join("") +
          "TRACE_RENDER_DONE",
      )]);
      const stderrPath = join(root.root, "trace-report-stderr.log");
      const clipboardPath = join(root.root, "trace-clipboard-path.txt");
      installClipboardFixture(
        root,
        '#!/bin/sh\nfor arg in "$@"; do last="$arg"; done\nprintf "%s" "$last" > "$FX_TRACE_CLIPBOARD_OUTPUT"\n',
      );
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          TMPDIR: root.root,
          FX_TRACE_CLIPBOARD_OUTPUT: clipboardPath,
          FX_TRACE: "0",
          FX_TRACE_LOG: undefined,
          FX_TRACE_STDERR: "0",
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Render the trace fixture.");
      await activeSession.waitForText("TRACE_RENDER_DONE", TIMEOUT);
      await activeSession.waitForStableComposer(TIMEOUT);
      await activeSession.resizeWindow(100, 32);
      await activeSession.waitForStableComposer(TIMEOUT);
      await activeSession.sendText("/trace");
      await activeSession.waitForText(
        process.platform === "darwin"
          ? "Trace copied to clipboard"
          : "Trace saved at",
        TIMEOUT,
      );

      const escapes = await activeSession.capturePaneEscapes();
      expect(escapes).not.toContain("Trace:");
      expect(escapes).not.toContain("Report issue");
      expect(escapes).not.toContain("fx.sh/feedback");
      expect(escapes).not.toContain("github.com");
      const reportPath = latestTraceReportPath(root);
      const report = readFileSync(reportPath, "utf8");
      expect(report).toContain("# fx trace");
      expect(report).toContain("## Summary");
      expect(report).toContain(root.workspace);
      expect(report).toContain("terminal_hosts: tmux=true");
      expect(report).toContain("projection: view=");
      const rendererEvents = report.split("## Recent Renderer Events\n")[1]?.split("## Transcript Timeline")[0];
      expect(rendererEvents).toBeDefined();
      expect(rendererEvents).toContain("kind=transition");
      expect(rendererEvents).toContain("kind=commit");
      expect(rendererEvents).toContain("kind=resize");
      expect(rendererEvents).not.toContain("TRACE_RENDER_ROW_");
      expect(rendererEvents).not.toContain("[truncated]");
      expect(existsSync(join(root.home, ".fx", "logs", "trace.log"))).toBe(false);
      expect(statSync(reportPath).mode & 0o077).toBe(0);
      if (process.platform === "darwin") {
        expect(readFileSync(clipboardPath, "utf8")).toBe(reportPath);
      } else {
        expect(existsSync(clipboardPath)).toBe(false);
      }
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd()).toBe(true);
      await activeSession.kill();
      activeSession = null;
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI feedback opens fx.sh without creating a trace or touching the clipboard",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([]);
      const stderrPath = join(root.root, "feedback-stderr.log");
      const openerPath = join(root.root, "feedback-opened-url.txt");
      const clipboardMarker = join(root.root, "feedback-clipboard-used.txt");
      installUrlOpenerFixture(
        root,
        '#!/bin/sh\nprintf "%s" "$1" > "$FX_FEEDBACK_OPEN_OUTPUT"\n',
      );
      installClipboardFixture(
        root,
        '#!/bin/sh\nprintf used > "$FX_FEEDBACK_CLIPBOARD_MARKER"\n',
      );
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          TMPDIR: root.root,
          FX_FEEDBACK_OPEN_OUTPUT: openerPath,
          FX_FEEDBACK_CLIPBOARD_MARKER: clipboardMarker,
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("/feedback");
      await activeSession.waitForText("Opened https://fx.sh/feedback.", TIMEOUT);

      expect(readFileSync(openerPath, "utf8")).toBe("https://fx.sh/feedback");
      expect(existsSync(clipboardMarker)).toBe(false);
      expect(
        readdirSync(root.root).filter((entry) => entry.startsWith("fx-trace-")),
      ).toHaveLength(0);
      const escapes = await activeSession.capturePaneEscapes();
      expect(escapes).not.toContain("Feedback:");
      expect(escapes).not.toContain("github.com");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd()).toBe(true);
      await activeSession.kill();
      activeSession = null;
    },
    TIMEOUT,
  );






  test.skipIf(!tmuxAvailable())(
    "TUI yolo returns every repeated user-profile command result to the model",
    async () => {
      const root = createIsolatedRoot();
      const callIds = Array.from({ length: 10 }, (_, index) => `command_${index + 1}`);
      const gateway = startFakeGateway([
        toolCalls("pwd", callIds),
        finalText("repetition batch complete"),
      ]);
      const tracePath = join(root.root, "trace.log");
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
          FX_PERMISSION_MODE: "yolo",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "core",
        }),
        stderrPath,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run pwd until you can answer.");
      const pane = await activeSession.waitForText("repetition batch complete", TIMEOUT);

      expect(pane).not.toContain(COMMAND_APPROVAL_PROMPT);
      expect(pane).not.toContain("Guarding repeated");
      expect(gateway.requests).toHaveLength(2);
      expectOrdinaryToolResults(gateway.requests[1].body, callIds);
      expect(gateway.requests[1].body).not.toContain("Agent stopped:");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );


  test(
    "default fx ask defaults missing permission mode to auto",
    async () => {
      const root = createIsolatedRoot();
      const marker = join(root.workspace, "ask-turn-default-auto.txt");
      const command = `printf ask-turn-auto > ${JSON.stringify(marker)}`;
      const gateway = startFakeGateway([
        toolCall(command),
        finalText("ask turn default auto complete"),
      ]);

      const result = await runFx(["ask", "Create the marker."], {
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
        }),
        timeoutMs: TIMEOUT,
      });

      expect(result.code).toBe(0);
      expect(result.stdout).toContain("ask turn default auto complete");
      expect(result.stderr).not.toContain("permission required");
      expect(existsSync(marker)).toBe(true);
      expect(gateway.requests).toHaveLength(2);
    },
    TIMEOUT,
  );

  test(
    "fx ask yolo returns repeated user-profile command results to the model",
    async () => {
      const root = createIsolatedRoot();
      const callIds = ["direct_1", "direct_2", "direct_3"];
      const gateway = startFakeGateway([
        toolCalls("pwd", callIds),
        finalText("direct repetition complete"),
      ]);

      const result = await runFx(["ask", "--yolo", "Run pwd until you can answer."], {
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
        }),
        timeoutMs: TIMEOUT,
      });

      expect(result.code).toBe(0);
      expect(result.stdout).toContain("direct repetition complete");
      expect(result.stderr).toContain("Running pwd");
      expect(gateway.requests).toHaveLength(2);
      expectOrdinaryToolResults(gateway.requests[1].body, callIds);
      expect(gateway.requests[1].body).not.toContain("Agent stopped:");
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );

  test(
    "fx ask yolo completes more than ten serial user-profile commands when unlimited",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        ...Array.from(
          { length: 11 },
          (_, index) => toolCall("pwd", {}, `direct_${index + 1}`),
        ),
        finalText("direct unlimited complete"),
      ]);

      const result = await runFx(["ask", "--yolo", "Run pwd until you can answer."], {
        cwd: root.workspace,
        env: gatewayEnv(root, gateway, {
          PATH: hostilePath(root),
        }),
        timeoutMs: TIMEOUT,
      });

      expect(result.code).toBe(0);
      expect(result.stdout).toContain("direct unlimited complete");
      expect(result.stderr).toContain("Running pwd");
      expect(gateway.requests).toHaveLength(12);
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "TUI completes a large terminal exec",
    async () => {
      const foregroundRoot = createIsolatedRoot();
      const foregroundMarker = "large-tui-foreground-marker";
      const foregroundCommand = largeEffectfulCommand(foregroundMarker);
      const foregroundGateway = startFakeGateway([
        toolCall(foregroundCommand),
        finalText("large TUI foreground complete"),
      ]);
      const foregroundStderr = join(foregroundRoot.root, "foreground-stderr.log");
      writeFileSync(foregroundStderr, "");

      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: foregroundRoot.workspace,
        env: gatewayEnv(foregroundRoot, foregroundGateway, {
          FX_PERMISSION_MODE: "ask",
        }),
        stderrPath: foregroundStderr,
        width: 120,
        height: 40,
      });
      await activeSession.waitForComposer(TIMEOUT);
      await activeSession.sendText("Run the large foreground fixture.");
      await activeSession.waitForText("large TUI foreground complete", TIMEOUT);

      const foregroundScrollback = await activeSession.captureFullScrollback();
      const foregroundRawAnsi = await activeSession.captureFullScrollbackEscapes();
      expect(foregroundScrollback).toContain("large TUI foreground complete");
      expect(foregroundScrollback).not.toContain("integer does not fit in destination type");
      expect(foregroundRawAnsi).toContain("…");
      expect(existsSync(join(foregroundRoot.workspace, foregroundMarker))).toBe(true);
      expect(foregroundGateway.requests).toHaveLength(2);
      expect(readFileSync(foregroundStderr, "utf8")).toBe("");

      await activeSession.sendText("/quit");
      expect(await activeSession.waitForSessionEnd()).toBe(true);
      await activeSession.kill();
      activeSession = null;
      await expectSavedShellRun(
        foregroundRoot,
        sessionIdFromHome(foregroundRoot),
        foregroundCommand,
      );
    },
    90_000,
  );

  test(
    "fx ask forwards agent identity to clean, user, and TTY commands",
    async () => {
      for (const options of [{ profile: "clean" }, { profile: "user" }, { tty: true }]) {
        const root = createIsolatedRoot();
        const tracePath = join(root.root, "trace.log");
        const gateway = startFakeGateway([
          toolCall(`printf 'agent=%s' "$AI_AGENT"`, options),
          finalText("agent environment complete"),
        ]);
        const result = await runFx(
          ["ask", "--yolo", "--quiet", "--json", "Report the agent environment."],
          {
            cwd: root.workspace,
            env: gatewayEnv(root, gateway, {
              AI_AGENT: "other-agent",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "core",
            }),
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(0);
        expect(result.stderr.toLowerCase()).not.toContain("error");
        JSON.parse(result.stdout.trim());
        const toolResult = JSON.parse(toolResultText(gateway.requests[1].body, "command_1"));
        expect(toolResult).toMatchObject({ state: "completed", exit_code: 0 });
        expect(toolResult.output_delta).toContain("agent=fx");
        if (options.profile === "user") {
          expect(readFileSync(tracePath, "utf8")).toContain("command runner snapshot generation=");
        }
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask yolo executes pwd through the default user profile with process-scoped replay",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([toolCall("pwd"), finalText("ask direct complete")]);
      const tracePath = join(root.root, "trace.log");
      const result = await runFx(
        ["ask", "--yolo", "--quiet", "--json", "--no-save", "Run pwd once."],
        {
          cwd: root.workspace,
          env: gatewayEnv(root, gateway, {
            PATH: hostilePath(root),
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "core",
          }),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(result.stderr).toContain("Running pwd");
      expect(result.stderr.toLowerCase()).not.toContain("error");
      expect(JSON.parse(toolResultText(gateway.requests[1].body, "command_1"))).toMatchObject({
        state: "completed",
        output_delta: `${root.workspace}\n`,
        exit_code: 0,
      });
      const json = JSON.parse(result.stdout.trim()) as any;
      expect(json.tool_calls).toHaveLength(1);
      expect(json.tool_calls[0].name).toBe("shell");
      expect(json.tool_calls[0].status).toBe("success");
      expect(json.tool_calls[0].command_result.command).toBe("pwd");
      expect(json.tool_calls[0].command_result.cwd).toBe(root.workspace);
      expect(json.tool_calls[0].command_result.output_file).toMatch(
        /^fx-command-replay-[a-f0-9-]+\.bin$/,
      );
      expectUserProfileTrace(tracePath);
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );











  test(
    "fx ask projects hostile ls filenames through the default user profile",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([toolCall("ls"), finalText("ask ls complete")]);
      const tracePath = join(root.root, "trace.log");
      const result = await runFx(
        ["ask", "--yolo", "--quiet", "--json", "--no-save", "List this directory."],
        {
          cwd: root.workspace,
          env: gatewayEnv(root, gateway, {
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "core",
          }),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(gateway.requests).toHaveLength(2);
      const encoded = toolResultText(gateway.requests[1].body, "command_1");
      expect(encoded).toContain("\\u001bname");
      expect(encoded).toContain("line\\nname");
      expect(encoded).not.toContain("\x1b");
      expect(encoded).not.toContain("\\x1b");
      expectUserProfileTrace(tracePath);
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );

  test(
    "fx ask preserves quoted shell metacharacters through the user profile",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        toolCall("printf '%s' '<'"),
        finalText("quoted direct complete"),
      ]);
      const tracePath = join(root.root, "trace.log");
      const result = await runFx(
        ["ask", "--yolo", "--quiet", "--json", "--no-save", "Print a literal less-than sign."],
        {
          cwd: root.workspace,
          env: gatewayEnv(root, gateway, {
            PATH: hostilePath(root),
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "core",
          }),
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(result.stderr).toContain("Running printf '%s' '<'");
      expect(gateway.requests).toHaveLength(2);
      expect(JSON.parse(toolResultText(gateway.requests[1].body, "command_1"))).toMatchObject({
        state: "completed",
        output_delta: "<",
        exit_code: 0,
      });
      expectUserProfileTrace(tracePath);
      expect(existsSync(root.profileMarker)).toBe(true);
      expectNoHostileExecutables(root);
      expectNoCommandArtifacts(root);
    },
    TIMEOUT,
  );



});
