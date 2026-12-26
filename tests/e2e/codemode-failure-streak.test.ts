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

// ISSUE-65 (N1/N4): identical nested run_script failures inside codemode
// must stop the tool loop after three steps even though the execution argv
// embeds a fresh random temp dir every call (python script body, shell
// CTX_FILE copy). The streak identity is the logical script, so the guard
// sees the repetition the argv hides. The gateway keeps serving the same
// codemode call; without the guard the run would burn all eight steps.

const TIMEOUT = 60_000;
const NOTICE = "Repeated identical shell failures";

type IsolatedRoot = { root: string; home: string; workspace: string };

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createIsolatedRoot(): IsolatedRoot {
  const root = realpathSync(
    mkdtempSync(join(tmpdir(), "fx-codemode-failure-streak-e2e-")),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "full-access",
      experimental: { codemode: true, codemode_derived_surface: true, codemode_engine: "lua" },
      max_agent_steps: 8,
    }) + "\n",
  );
  roots.push(root);
  return { root, home, workspace: realpathSync(workspace) };
}

function gatewayEnv(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startDynamicFakeGateway>,
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-codemode-failure-streak-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "full-access",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
}

// Serves the same codemode script for the first seven completion requests
// and a final text after that, counting the tool-bearing requests. A run
// that the guard stops never reaches the final text.
function startLoopGateway(script: string) {
  let steps = 0;
  const gateway = startDynamicFakeGateway((body: string) => {
    const request = JSON.parse(body) as { tools?: unknown[] };
    if (!request.tools) return fakeGatewayFinalText("ok");
    steps += 1;
    if (steps <= 7) {
      return fakeGatewayToolCall("loop-" + steps, "codemode", { script });
    }
    return fakeGatewayFinalText("LOOP_BUDGET_BURNED");
  });
  gateways.push(gateway);
  return { gateway, steps: () => steps };
}

async function expectThreeStepStop(
  script: string,
  workspaceFiles: Record<string, string> = {},
) {
  const root = createIsolatedRoot();
  for (const [name, content] of Object.entries(workspaceFiles)) {
    writeFileSync(join(root.workspace, name), content);
  }
  const loop = startLoopGateway(script);
  const result = await runFx(
    ["ask", "--quiet", "--no-save", "run the failure streak probe"],
    {
      cwd: root.workspace,
      env: gatewayEnv(root, loop.gateway),
      timeoutMs: TIMEOUT,
    },
  );
  expect(result.timedOut).toBe(false);
  expect(result.code, "stderr: " + result.stderr.slice(0, 400)).toBe(1);
  expect(result.stderr).toContain(NOTICE);
  expect(result.stdout).not.toContain("LOOP_BUDGET_BURNED");
  // Three identical failures trip the guard; the loop must not keep going.
  expect(loop.steps()).toBe(3);
}

test("identical python run_script failures stop after three steps", async () => {
  const args = JSON.stringify({
    language: "python",
    code: "import sys; sys.exit(2)",
  });
  const script =
    'local r = tools.call("run_script", ' + JSON.stringify(args) + ')\nreturn r';
  await expectThreeStepStop(script);
}, 90000);

test("identical shell+file run_script failures stop after three steps", async () => {
  const args = JSON.stringify({
    language: "shell",
    code: "exit 2",
    file: "data.txt",
  });
  const script =
    'local r = tools.call("run_script", ' + JSON.stringify(args) + ')\nreturn r';
  await expectThreeStepStop(script, { "data.txt": "ctx-e2e-bytes" });
}, 90000);

test("successes past the mixed ledger capacity do not hide the failure", async () => {
  // N4: 40 successful nested calls overflow the 32-slot mixed ledger; the
  // failing python call lands past it and must still reach the streak.
  const args = JSON.stringify({
    language: "python",
    code: "import sys; sys.exit(2)",
  });
  const script =
    'for i = 1, 40 do tools.call("glob_files", {pattern = "*.md"}) end ' +
    'local r = tools.call("run_script", ' + JSON.stringify(args) + ')\nreturn r';
  await expectThreeStepStop(script);
}, 90000);
