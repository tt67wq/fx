import { afterEach, describe, expect, test } from "bun:test";
import {
  copyFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

// ISSUE-79: the codemode detail (Ctrl+O full transcript) renders pi-style
// sections: the highlighted script, one line per nested call with its
// outcome symbol and bounded arguments preview, then the completion
// summary with the measured wall clock and the output preview. The
// collapsed one-line activity summary stays unchanged. The resume batch
// is deferred by ruling: a resumed detail shows the script and result
// body, never fabricated nested lines or wall time.

const TIMEOUT = 30_000;
const SKIP = !tmuxAvailable();
const FULL_FOOTER = "full detail · ctrl+o close";

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
let session: TmuxSession | null = null;

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

type Root = { root: string; home: string; workspace: string; stderrPath: string };

function createRoot(label: string): Root {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-codemode-display-${label}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  roots.push(root);
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    stderrPath: join(root, "stderr.log"),
  };
}

function writeSettings(root: Root, theme?: string): void {
  writeFileSync(
    join(root.home, ".fx", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "auto",
      ...(theme ? { theme } : {}),
    }) + "\n",
  );
}

// The user's paper themes live in ~/.fx/themes; copy them into the
// isolated home so the fixture does not depend on profile state.
function installPaperTheme(root: Root, name: "fx-paper-light" | "fx-paper-dark"): boolean {
  const source = join(homedir(), ".fx", "themes", `${name}.json`);
  try {
    mkdirSync(join(root.home, ".fx", "themes"), { recursive: true });
    copyFileSync(source, join(root.home, ".fx", "themes", `${name}.json`));
    return true;
  } catch {
    return false;
  }
}

function gatewayEnv(root: Root, gateway: ReturnType<typeof startDynamicFakeGateway>) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-codemode-display-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
  };
}

// One ok nested read and one failed nested command, then a text() body.
const PROBE_SCRIPT =
  'local ok = tools.call("read_file", {path = "probe.txt"})\n' +
  'local bad = tools.call("run_command", {command = "exit 3"})\n' +
  'text("DISPLAY_OUTPUT_BODY")\n' +
  "return 1";

const FINAL_TEXT = "CODEMODE_DISPLAY_DONE";

function displayGateway() {
  let step = 0;
  const gateway = startDynamicFakeGateway(() => {
    switch (step++) {
      case 0:
        return fakeGatewayToolCall("display-1", "codemode", { script: PROBE_SCRIPT });
      default:
        return fakeGatewayFinalText(FINAL_TEXT);
    }
  });
  gateways.push(gateway);
  return gateway;
}

async function openFullDetail(session: TmuxSession): Promise<string> {
  await session.sendKeys("C-o");
  await session.waitForText(FULL_FOOTER, TIMEOUT);
  // Page up so the codemode block is on screen even after the final answer.
  let pane = await session.capturePane();
  for (let page = 0; page < 8 && !pane.includes("tools.call("); page += 1) {
    await session.sendKeys("PPage");
    pane = await session.capturePane();
  }
  return pane;
}

describe.skipIf(SKIP)("tui: codemode display", () => {
  test(
    "Ctrl+O detail uses the generic layout while the compact card stays inline",
    async () => {
      const root = createRoot("live");
      writeSettings(root);
      writeFileSync(join(root.workspace, "probe.txt"), "probe contents\n");
      const gateway = displayGateway();
      session = await TmuxSession.create({
        cwd: root.workspace,
        env: gatewayEnv(root, gateway),
        width: 110,
        height: 40,
        stderrPath: root.stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the display probe.");
      await session.waitForText(FINAL_TEXT, TIMEOUT);

      // The compact transcript shows the inline card, not the retired
      // pi-style detail sections.
      const compact = await session.captureFullScrollback();
      expect(compact).toContain("╭─ codemode ─");
      expect(compact).not.toContain("Script completed");
      expect(compact).not.toContain("Wall time");

      // Ctrl+O uses the generic tool detail: the script argument row and
      // the full result body with its model-visible nested summary head.
      const pane = await openFullDetail(session);
      expect(pane).toContain("tools.call(");
      expect(pane).toContain("probe.txt");
      expect(pane).toContain("Nested tool calls (not undone):");
      expect(pane).toContain("- read_file: ok (");
      expect(pane).toContain("DISPLAY_OUTPUT_BODY");
      // The retired dedicated sections never render.
      expect(pane).not.toContain("Script completed");
      expect(pane).not.toContain("Wall time");

      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "compact transcript renders the codemode call as the inline card",
    async () => {
      const root = createRoot("card");
      writeSettings(root);
      writeFileSync(join(root.workspace, "probe.txt"), "probe contents\n");
      const gateway = displayGateway();
      session = await TmuxSession.create({
        cwd: root.workspace,
        env: gatewayEnv(root, gateway),
        width: 110,
        height: 40,
        stderrPath: root.stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the display probe.");
      await session.waitForText(FINAL_TEXT, TIMEOUT);

      const compact = await session.captureFullScrollback();
      // The card replaces the generic "1 tool call" summary row: the script
      // preview, one line per nested call, the output preview and the
      // wall-clock footer all sit in the compact transcript.
      expect(compact).toContain("╭─ codemode ─");
      expect(compact).not.toContain("1 tool call");
      expect(compact).toContain('local ok = tools.call("read_file", {path = "probe.txt"})');
      expect(compact).toContain('local bad = tools.call("run_command", {command = "exit 3"})');
      expect(compact).toContain('text("DISPLAY_OUTPUT_BODY")');
      expect(compact).toContain("return 1");
      expect(compact).toMatch(/│ ✓ read_file \{"path":"probe\.txt"\} \d+ms/);
      expect(compact).toMatch(/│ ✗ run_command \{"action":"run","command":"exit 3"\} \d+ms/);
      expect(compact).toContain("│ DISPLAY_OUTPUT_BODY");
      expect(compact).toMatch(/╰─+ Took \d+ms ─/);
      // The outcome symbols keep their colors (green ✓, red ✗).
      const escapes = await session.capturePaneEscapes();
      expect(escapes).toMatch(/\x1b\[38;(?:5;\d+|2;\d+;\d+;\d+)m[^\x1b]*✓/);
      expect(escapes).toMatch(/\x1b\[38;(?:5;\d+|2;\d+;\d+;\d+)m[^\x1b]*✗/);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "two codemode calls in one step render two cards, never the group summary",
    async () => {
      const root = createRoot("pair");
      writeSettings(root);
      writeFileSync(join(root.workspace, "probe.txt"), "probe contents\n");
      let step = 0;
      const gateway = startDynamicFakeGateway(() => {
        switch (step++) {
          case 0:
            return fakeGatewaySse([
              { type: "tool-call", toolCallId: "pair-1", toolName: "codemode", input: { script: PROBE_SCRIPT } },
              { type: "tool-call", toolCallId: "pair-2", toolName: "codemode", input: { script: PROBE_SCRIPT } },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          default:
            return fakeGatewayFinalText(FINAL_TEXT);
        }
      });
      gateways.push(gateway);
      session = await TmuxSession.create({
        cwd: root.workspace,
        env: gatewayEnv(root, gateway),
        width: 110,
        height: 40,
        stderrPath: root.stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the display probe.");
      await session.waitForText(FINAL_TEXT, TIMEOUT);

      // Both calls share the step's presentation group. Each renders its
      // own card; the generic N-tool-call header never appears.
      const compact = await session.captureFullScrollback();
      const cards = compact.split("╭─ codemode ─").length - 1;
      expect(cards).toBe(2);
      expect(compact).not.toContain("2 tool calls");
      expect(compact).not.toContain("tool calls ·");
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "resume shows the script and result body without fabricated nested lines",
    async () => {
      const root = createRoot("resume");
      writeSettings(root);
      writeFileSync(join(root.workspace, "probe.txt"), "probe contents\n");
      const gateway = displayGateway();
      const env = gatewayEnv(root, gateway);
      session = await TmuxSession.create({
        cwd: root.workspace,
        env,
        width: 110,
        height: 40,
        stderrPath: root.stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the display probe.");
      await session.waitForText(FINAL_TEXT, TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      await session.kill();

      const resumedStderr = join(root.root, "resumed-stderr.log");
      session = await TmuxSession.create({
        cmd: `${JSON.stringify(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env,
        width: 110,
        height: 40,
        stderrPath: resumedStderr,
      });
      await session.waitForText(FINAL_TEXT, TIMEOUT);
      await session.sendKeys("C-o");
      await session.waitForText(FULL_FOOTER, TIMEOUT);
      let pane = await session.capturePane();
      for (let page = 0; page < 8 && !pane.includes("tools.call("); page += 1) {
        await session.sendKeys("PPage");
        pane = await session.capturePane();
      }
      // Ruling: the resume batch is deferred. The script section and the
      // result body replay; nested lines and wall time must not appear.
      expect(pane).toContain("tools.call(");
      expect(pane).toContain("DISPLAY_OUTPUT_BODY");
      expect(pane).not.toContain("✓ read_file");
      expect(pane).not.toContain("Wall time");
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  for (const theme of ["fx-paper-light", "fx-paper-dark"] as const) {
    test(
      `${theme} renders the generic codemode detail with the theme palette`,
      async () => {
        const root = createRoot(theme);
        if (!installPaperTheme(root, theme)) {
          // The paper themes are user-profile files; without them the
          // builtin variant of the same light/dark class still proves the
          // palette path.
          writeSettings(root, theme === "fx-paper-light" ? "light" : "dark");
        } else {
          writeSettings(root, theme);
        }
        writeFileSync(join(root.workspace, "probe.txt"), "probe contents\n");
        const gateway = displayGateway();
        session = await TmuxSession.create({
          cwd: root.workspace,
          env: gatewayEnv(root, gateway),
          width: 110,
          height: 40,
          stderrPath: root.stderrPath,
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Run the display probe.");
        await session.waitForText(FINAL_TEXT, TIMEOUT);
        const pane = await openFullDetail(session);
        expect(pane).toContain("tools.call(");
        expect(pane).toContain("Nested tool calls (not undone):");
        expect(pane).toContain("DISPLAY_OUTPUT_BODY");
        expect(pane).not.toContain("Script completed");
        const escapes = await session.capturePaneEscapes();
        expect(escapes).toMatch(/\x1b\[38;(?:5;\d+|2;\d+;\d+;\d+)m/);
        expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      },
      TIMEOUT * 2,
    );
  }
});
