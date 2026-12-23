import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";

// ISSUE-72 Phase B: experimental.codemode_engine selects the sandbox engine.
// The Lua engine runs a sync tools.call script end to end through the real
// binary; the default (js) engine still runs an async script unchanged.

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

test("the default engine still runs an async js script", async () => {
  const root = createRoot(null);
  const script =
    'const r = await tools.read_file({ path: "probe.txt" });\n' +
    'text(r);\n1;';
  let step = 0;
  const gateway = startDynamicFakeGateway((body: string) => {
    switch (step++) {
      case 0:
        return fakeGatewayToolCall("js-1", "codemode", { script });
      case 1: {
        const output = toolResultOutput(body, "js-1");
        expect(output).toContain("ENGINE-PROBE-BODY");
        return fakeGatewayFinalText("JS_ENGINE_DONE");
      }
      default:
        return new Response("unexpected request", { status: 500 });
    }
  });
  gateways.push(gateway);
  const result = await runFx(
    ["ask", "--quiet", "--json", "run the js engine test"],
    { cwd: root.workspace, env: gatewayEnv(root, gateway), timeoutMs: TIMEOUT },
  );
  expect(result.code, "stderr: " + result.stderr.slice(0, 400)).toBe(0);
  expect(result.stdout).toContain("JS_ENGINE_DONE");
}, 90000);
