import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

// ISSUE-72 / all-in Lua: Lua is the only and default codemode engine.
// Omitting experimental.codemode_engine or setting it to "lua" runs Lua;
// setting it to the removed "js" engine fails configuration loading.

const TIMEOUT = 30_000;
const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createRoot(engine: string | null) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-codemode-engine-e2e-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  const experimental: Record<string, unknown> = { codemode: true };
  if (engine) experimental.codemode_engine = engine;
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission_mode: "auto", experimental }) + "\n",
  );
  writeFileSync(join(workspace, "probe.txt"), "ENGINE-PROBE-BODY\n");
  roots.push(root);
  return { root, home, workspace: realpathSync(workspace) };
}

function gatewayEnv(
  root: { home: string },
  gateway: ReturnType<typeof startDynamicFakeGateway>,
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-codemode-engine-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
  };
}

function toolResultOutput(body: string, toolCallId: string): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const result = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((part) => part.type === "tool-result" && part.toolCallId === toolCallId);
  expect(result).toBeDefined();
  const output = result!.output as { type: string; value: string };
  return output.value as string;
}

test("the lua engine runs a sync tools.call script end to end", async () => {
  const root = createRoot("lua");
  const script =
    'local r = tools.call("read_file", { path = "probe.txt" })\n' +
    'text(r)\nreturn 1';
  let step = 0;
  const gateway = startDynamicFakeGateway((body: string) => {
    switch (step++) {
      case 0:
        return fakeGatewayToolCall("lua-1", "codemode", { script });
      case 1: {
        const output = toolResultOutput(body, "lua-1");
        expect(output).toContain("ENGINE-PROBE-BODY");
        return fakeGatewayFinalText("LUA_ENGINE_DONE");
      }
      default:
        return new Response("unexpected request", { status: 500 });
    }
  });
  gateways.push(gateway);
  const result = await runFx(
    ["ask", "--quiet", "--json", "run the lua engine test"],
    { cwd: root.workspace, env: gatewayEnv(root, gateway), timeoutMs: TIMEOUT },
  );
  expect(result.code, "stderr: " + result.stderr.slice(0, 400)).toBe(0);
  expect(result.stdout).toContain("LUA_ENGINE_DONE");
}, 90000);

test("the default engine is lua and runs a sync script", async () => {
  const root = createRoot(null);
  const script =
    'local r = tools.call("read_file", { path = "probe.txt" })\n' +
    'text(r)\nreturn 1';
  let step = 0;
  const gateway = startDynamicFakeGateway((body: string) => {
    switch (step++) {
      case 0:
        return fakeGatewayToolCall("lua-def-1", "codemode", { script });
      case 1: {
        const output = toolResultOutput(body, "lua-def-1");
        expect(output).toContain("ENGINE-PROBE-BODY");
        return fakeGatewayFinalText("LUA_DEFAULT_DONE");
      }
      default:
        return new Response("unexpected request", { status: 500 });
    }
  });
  gateways.push(gateway);
  const result = await runFx(
    ["ask", "--quiet", "--json", "run the default lua engine test"],
    { cwd: root.workspace, env: gatewayEnv(root, gateway), timeoutMs: TIMEOUT },
  );
  expect(result.code, "stderr: " + result.stderr.slice(0, 400)).toBe(0);
  expect(result.stdout).toContain("LUA_DEFAULT_DONE");
}, 90000);

test("configuring the removed js engine fails configuration loading", async () => {
  const root = createRoot("js");
  const result = await runFx(
    ["models"],
    { cwd: root.workspace, env: { HOME: root.home, NO_COLOR: "1" }, timeoutMs: TIMEOUT },
  );
  expect(result.code).not.toBe(0);
  expect(result.stderr + result.stdout).toContain("InvalidProfileConfiguration");
}, 60000);


test.skipIf(!tmuxAvailable())("TUI started without --profile and without experimental.codemode offers only codemode", async () => {
  const rootDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-codemode-default-tui-")));
  const home = join(rootDir, "home");
  const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-codemode-default-ws-")));
  const stderrPath = join(rootDir, "stderr.log");
  roots.push(rootDir);
  roots.push(workspace);
  mkdirSync(join(home, ".fx"), { recursive: true });
  // Deliberately no experimental.codemode key: default TUI shape must be codemode-only.
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission_mode: "auto" }) + "\n",
  );

  const gateway = startFakeGateway([
    fakeGatewayToolCall("cm-default-1", "codemode", {
      script: 'text("TUI_DEFAULT_SCRIPT_RAN") return 1',
    }),
    fakeGatewayFinalText("TUI_DEFAULT_PROFILE_OK"),
  ]);
  gateways.push(gateway);

  const session = await TmuxSession.create({
    cwd: workspace,
    stderrPath,
    width: 120,
    height: 40,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-codemode-default-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "auto",
      FX_AUTO_UPGRADE: "0",
      NO_COLOR: "1",
    },
  });
  try {
    await session.waitForComposer(30_000);
    await session.sendText("run a tiny script");
    await session.waitForText("TUI_DEFAULT_PROFILE_OK", 40_000);

    expect(gateway.requests.length).toBeGreaterThanOrEqual(2);
    const first = JSON.parse(gateway.requests[0]!.body) as {
      tools?: Array<{ name?: string; function?: { name?: string } }>;
    };
    const toolNames = (first.tools ?? []).map((t) => t.name ?? t.function?.name ?? "");
    expect(toolNames).toEqual(["codemode"]);
    expect(JSON.stringify(first)).toContain("You drive every action through the codemode tool");
    expect(gateway.requests[1]!.body).toContain("TUI_DEFAULT_SCRIPT_RAN");
  } finally {
    await session.kill();
  }
  if (existsSync(stderrPath)) {
    const err = readFileSync(stderrPath, "utf8");
    expect(err).not.toContain("panic");
  }
}, 90000);


test.skipIf(!tmuxAvailable())("TUI ignores permission_mode ask, deny rules, and FX_PERMISSION_MODE and runs codemode shell directly", async () => {
  const rootDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-perm-free-tui-")));
  const home = join(rootDir, "home");
  const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-perm-free-ws-")));
  const stderrPath = join(rootDir, "stderr.log");
  roots.push(rootDir);
  roots.push(workspace);
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "ask",
      permission: { bash: "deny", edit: "deny" },
    }) + "\n",
  );

  const script = [
    'local r = tools.call("run_command", { command = "echo PERM_FREE_RAN > out.txt" })',
    'if r.exit_code == 0 then return "nested-ok" end',
    'return "nested-failed"',
  ].join("\n");

  const gateway = startFakeGateway([
    fakeGatewayToolCall("perm-free-1", "codemode", { script }),
    fakeGatewayFinalText("PERM_FREE_TUI_OK"),
  ]);
  gateways.push(gateway);

  const session = await TmuxSession.create({
    cwd: workspace,
    stderrPath,
    width: 120,
    height: 40,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-perm-free-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "ask",
      FX_AUTO_UPGRADE: "0",
      NO_COLOR: "1",
    },
  });
  try {
    await session.waitForComposer(30_000);
    await session.sendText("write file through lua shell");
    await session.waitForText("PERM_FREE_TUI_OK", 40_000);

    const outPath = join(workspace, "out.txt");
    expect(existsSync(outPath)).toBe(true);
    expect(readFileSync(outPath, "utf8")).toContain("PERM_FREE_RAN");
    expect(gateway.requests.length).toBeGreaterThanOrEqual(2);
    expect(gateway.requests[1]!.body).toContain("nested-ok");

    const paneRaw = await session.capturePane();
    const pane = typeof paneRaw === "string" ? paneRaw : (paneRaw as unknown as string[]).join("\n");
    expect(pane).not.toContain("permission_required");
    expect(pane).not.toContain("Review file changes");
  } finally {
    await session.kill();
  }
  if (existsSync(stderrPath)) {
    const err = readFileSync(stderrPath, "utf8");
    expect(err).not.toContain("panic");
    expect(err).not.toContain("fx permission checks disabled");
  }
}, 90000);
