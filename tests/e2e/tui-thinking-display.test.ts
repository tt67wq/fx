// ISSUE-55: the `show_thinking` preference streams the model's thinking as a
// dim transcript block while it arrives. These tests drive a fake gateway that
// emits reasoning deltas and check the four product promises: off (the default)
// renders nothing, on grows one dim block, Ctrl+O shows it in the full
// transcript, and a resumed session never shows it because thinking is not
// saved. Every assertion reads the pane or the saved log, not live state.
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { onlySessionId, savedText } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
// A marker that only the reasoning stream carries, so its presence or absence
// in the transcript is unambiguous. The answer carries its own marker.
const REASONING_MARKER = "PONDER_THE_FIXTURE_ALPHA";
const REASONING_TAIL = "weigh the options carefully";
const ANSWER_MARKER = "ANSWER_IS_FORTY_TWO";
const PROMPT = "Think about the fixture, then answer.";

type Shell = {
  session: TmuxSession;
  gateway: ReturnType<typeof startDynamicFakeGateway>;
  root: string;
  home: string;
  workspace: string;
  stderrPath: string;
};

let shell: Shell | null = null;
const roots: string[] = [];

afterEach(async () => {
  if (shell) {
    await shell.session.kill();
    shell.gateway.stop();
    shell = null;
  }
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

// One completion that thinks first, then answers. The reasoning arrives as two
// deltas so the replaceable block grows across ticks rather than landing whole.
function thinkingResponse() {
  return fakeGatewaySse([
    { type: "reasoning-start", id: "reasoning_1" },
    { type: "reasoning-delta", id: "reasoning_1", delta: `${REASONING_MARKER} ` },
    { type: "reasoning-delta", id: "reasoning_1", delta: REASONING_TAIL },
    { type: "reasoning-end", id: "reasoning_1" },
    { type: "text-delta", id: "answer_1", delta: ANSWER_MARKER },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: { inputTokens: { total: 10 }, outputTokens: { total: 5 } },
    },
  ]);
}

// A signature-only provider: reasoning opens and closes with an encrypted
// payload but never streams a text delta. The display hook only receives text
// deltas, so nothing may render even with show_thinking on.
function signatureOnlyResponse() {
  return fakeGatewaySse([
    { type: "reasoning-start", id: "reasoning_1" },
    {
      type: "reasoning-end",
      id: "reasoning_1",
      providerMetadata: { openai: { reasoningEncryptedContent: "CIPHERTEXT_SIGNATURE_ONLY" } },
    },
    { type: "text-delta", id: "answer_1", delta: ANSWER_MARKER },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: { inputTokens: { total: 10 }, outputTokens: { total: 5 } },
    },
  ]);
}

function gatewayEnv(home: string, gateway: ReturnType<typeof startDynamicFakeGateway>) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "effort-menu-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_PERMISSION_MODE: "auto",
    NO_COLOR: "1",
  };
}

async function launch(
  settings: Record<string, unknown>,
  respond: () => Response = thinkingResponse,
): Promise<Shell> {
  const root = mkdtempSync(join(tmpdir(), "fx-thinking-display-"));
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
  const gateway = startDynamicFakeGateway(() => respond());
  const stderrPath = join(root, "stderr.log");
  const session = await TmuxSession.create({
    cwd: workspace,
    stderrPath,
    isolated: true,
    width: 100,
    height: 30,
    env: gatewayEnv(home, gateway),
  });
  shell = { session, gateway, root, home, workspace, stderrPath };
  await session.waitForComposer(15_000);
  return shell;
}

async function runTurn(current: Shell): Promise<void> {
  await current.session.sendText(PROMPT);
  await current.session.waitForText(ANSWER_MARKER, TIMEOUT);
  // Let the pacer settle the final frame before reading the transcript.
  await current.session.waitForComposer(TIMEOUT);
}

function countOccurrences(haystack: string, needle: string): number {
  return haystack.split(needle).length - 1;
}

test.skipIf(!tmuxAvailable())("show_thinking off (default) renders no reasoning", async () => {
  const current = await launch({});
  await runTurn(current);
  const scrollback = await current.session.captureFullScrollback();
  expect(scrollback).toContain(ANSWER_MARKER);
  expect(scrollback).not.toContain(REASONING_MARKER);
  expect(scrollback).not.toContain(REASONING_TAIL);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("show_thinking on grows one dim reasoning block", async () => {
  const current = await launch({ show_thinking: true });
  await runTurn(current);
  const scrollback = await current.session.captureFullScrollback();
  expect(scrollback).toContain(ANSWER_MARKER);
  expect(scrollback).toContain(REASONING_MARKER);
  expect(scrollback).toContain(REASONING_TAIL);
  // One replaceable entry: the marker is not duplicated across ticks.
  expect(countOccurrences(scrollback, REASONING_MARKER)).toBe(1);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("show_thinking on shows reasoning in the Ctrl+O full transcript", async () => {
  const current = await launch({ show_thinking: true });
  await runTurn(current);
  current.session.sendKeysImmediate(["C-o"]);
  await current.session.waitForText("ctrl+o close", TIMEOUT);
  const full = await current.session.capturePane();
  expect(full).toContain(REASONING_MARKER);
  expect(full).toContain(ANSWER_MARKER);
  await current.session.sendKeys("Escape");
  await current.session.waitForComposer(TIMEOUT);
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT * 2);

test.skipIf(!tmuxAvailable())("a resumed session never shows thinking because it is not saved", async () => {
  const current = await launch({ show_thinking: true });
  await runTurn(current);
  const sessionId = onlySessionId(current.home);
  // The answer is saved as a turn. The thinking block is display-only: it is
  // not stored as a transcript entry. (Reasoning may still ride the pre-existing
  // provider_replay parts for model replay; that is not the display block.)
  const saved = savedText(current.home, sessionId);
  expect(saved).toContain(ANSWER_MARKER);

  await current.session.kill();
  current.gateway.stop();
  shell = null;

  const resumedGateway = startDynamicFakeGateway(() => thinkingResponse());
  const resumedStderr = join(current.root, "resumed-stderr.log");
  const resumed = await TmuxSession.create({
    cmd: `${JSON.stringify(FX_BIN)} --resume ${sessionId}`,
    cwd: current.workspace,
    stderrPath: resumedStderr,
    isolated: true,
    width: 100,
    height: 30,
    env: gatewayEnv(current.home, resumedGateway),
  });
  shell = {
    session: resumed,
    gateway: resumedGateway,
    root: current.root,
    home: current.home,
    workspace: current.workspace,
    stderrPath: resumedStderr,
  };
  await resumed.waitForComposer(15_000);
  const scrollback = await resumed.captureFullScrollback();
  expect(scrollback).toContain(ANSWER_MARKER);
  expect(scrollback).not.toContain(REASONING_MARKER);
  expect(scrollback).not.toContain(REASONING_TAIL);
  expect(readFileSync(resumedStderr, "utf8")).toBe("");
}, TIMEOUT * 3);

test.skipIf(!tmuxAvailable())("a signature-only provider renders no thinking even with show_thinking on", async () => {
  const current = await launch({ show_thinking: true }, signatureOnlyResponse);
  await runTurn(current);
  const scrollback = await current.session.captureFullScrollback();
  expect(scrollback).toContain(ANSWER_MARKER);
  // No text delta ever reached the display hook, so no thinking block exists.
  expect(scrollback).not.toContain(REASONING_MARKER);
  expect(scrollback).not.toContain("CIPHERTEXT_SIGNATURE_ONLY");
  expect(readFileSync(current.stderrPath, "utf8")).toBe("");
}, TIMEOUT * 2);