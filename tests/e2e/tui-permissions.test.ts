import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText as finalText,
  fakeGatewaySse,
  fakeGatewayToolCall as toolCall,
  type FakeGatewayResponse,
  isVolatileTokenStatusRow,
  startFakeGateway as startGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const MAXIMUM_WRITE_TIMEOUT = 120_000;
const APPLY_QUESTION = "Apply this change?";

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
  external: string;
};

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
let activeSession: TmuxSession | null = null;

function startFakeGateway(responses: FakeGatewayResponse[]) {
  const gateway = startGateway(responses);
  gateways.push(gateway);
  return gateway;
}

afterEach(async () => {
  if (activeSession) {
    await activeSession.kill();
    activeSession = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createIsolatedRoot(): IsolatedRoot {
  const tempRoot = existsSync("/private/tmp") ? "/private/tmp" : tmpdir();
  const root = realpathSync(
    mkdtempSync(join(tempRoot, "fx-file-approval-e2e-")),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const external = join(root, "external");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(external, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "ask",
      permission: {},
    }),
  );
  roots.push(root);
  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
    external: realpathSync(external),
  };
}

function gatewayEnv(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  overrides: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-file-approval-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "ask",
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
    ...overrides,
  };
}

async function launch(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  size: { width?: number; height?: number } = {},
  envOverrides: Record<string, string | undefined> = {},
) {
  const stderrPath = join(root.root, "stderr.log");
  writeFileSync(stderrPath, "");
  activeSession = await TmuxSession.create({
    cmd: `${FX_BIN} --profile main`,
    cwd: root.workspace,
    env: gatewayEnv(root, gateway, envOverrides),
    stderrPath,
    width: size.width ?? 120,
    height: size.height ?? 40,
  });
  await activeSession.waitForComposer(TIMEOUT);
  return { session: activeSession, stderrPath };
}

function fileHash(path: string): string | null {
  if (!existsSync(path)) return null;
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

function expectCleanStderr(path: string) {
  expect(readFileSync(path, "utf8")).toBe("");
}

function expectDiffSentinelOnRail(text: string, sentinel: string) {
  const rows = text.split("\n").filter((row) => row.includes(sentinel));
  expect(rows.length).toBeGreaterThan(0);
  for (const row of rows) expect(row.startsWith("  │")).toBe(true);
}

function chunkedWriteToolCall(id: string, path: string, content: string) {
  const argumentsJson = JSON.stringify({ path, content });
  const chunkBytes = 32 * 1024;
  const deltas = Array.from(
    { length: Math.ceil(argumentsJson.length / chunkBytes) },
    (_, index) => ({
      type: "tool-input-delta",
      id,
      delta: argumentsJson.slice(index * chunkBytes, (index + 1) * chunkBytes),
    }),
  );
  return fakeGatewaySse([
    {
      type: "tool-input-start",
      id,
      toolName: "write_file",
    },
    ...deltas,
    {
      type: "tool-input-end",
      id,
    },
    {
      type: "tool-call",
      toolCallId: id,
      toolName: "write_file",
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

async function sendHexUntilPane(
  session: TmuxSession,
  hexBytes: readonly string[],
  matches: (pane: string) => boolean,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let latest = "";
  while (Date.now() < deadline) {
    await session.sendHexBytes(hexBytes);
    latest = await session.capturePane();
    if (matches(latest)) return latest;
  }
  throw new Error(`Timed out sending terminal input for the expected pane.\n${latest}`);
}

function normalizeVolatileStatusRows(grid: string[]): string[] {
  return grid.map((line) =>
    /^• Streaming \([^)]*\)$/.test(line) ||
      isVolatileTokenStatusRow(line)
      ? "<status>"
      : line
  );
}

test("volatile token status rows normalize before file transcript comparison", () => {
  expect(normalizeVolatileStatusRows(["  (↑10 ↓5)"])).toEqual(["<status>"]);
  expect(normalizeVolatileStatusRows(["  0s (↑10 ↓5)"])).toEqual(["<status>"]);
});

describe.skipIf(!tmuxAvailable())("tui: file permissions", () => {

  test(
    "diff counts are monochrome until a theme is explicitly selected",
    async () => {
      for (const selection of ["default", "pinned", "named"] as const) {
        const root = createIsolatedRoot();
        const target = join(root.workspace, "marker.txt");
        writeFileSync(target, "before\n");
        if (selection === "named") {
          mkdirSync(join(root.home, ".fx", "themes"), { recursive: true });
          writeFileSync(join(root.home, ".fx", "themes", "marker-dark.json"), JSON.stringify({
            name: "Marker Dark",
            type: "dark",
            colors: { diff_added_marker: "#30A46C", diff_removed_marker: "#E5484D" },
          }));
          writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({
            sandbox: "none",
            permission_mode: "ask",
            permission: {},
            theme: "marker-dark",
          }));
        }
        const gateway = startFakeGateway([
          toolCall(`${selection}_marker`, "edit_file", {
            path: "marker.txt",
            old_string: "before\n",
            new_string: "after\n",
          }),
          finalText(`${selection} marker complete`),
        ]);
        const { session, stderrPath } = await launch(root, gateway, {}, {
          FX_THEME: selection === "pinned" ? "dark" : undefined,
          NO_COLOR: undefined,
          COLORTERM: undefined,
          TERM_PROGRAM: "Apple_Terminal",
          COLORFGBG: "15;0",
        });

        await session.sendText("Edit the marker fixture.");
        await session.waitForText(`${selection} marker complete`, TIMEOUT);
        expect(readFileSync(target, "utf8")).toBe("after\n");
        const scrollback = await session.captureFullScrollbackEscapes();
        const row = scrollback.split("\n").find((line) =>
          line.includes("Edited marker.txt") && line.includes("+1") && line.includes("-1")
        );
        expect(row).toBeDefined();
        if (selection === "default") {
          expect(row).not.toContain("\x1b[38;5;71m");
          expect(row).not.toContain("\x1b[38;5;167m");
        } else {
          expect(row).toContain("\x1b[38;5;71m+1");
          expect(row).toContain("\x1b[38;5;167m-1");
        }
        expectCleanStderr(stderrPath);
        await session.kill();
        activeSession = null;
      }
    },
    90_000,
  );

  test(
    "keeps each expanded file diff matched to its Ctrl-O detail",
    async () => {
      const root = createIsolatedRoot();
      const firstLines = Array.from(
        { length: 120 },
        (_, index) => `CTRL_O_FIRST_${String(index + 1).padStart(3, "0")}`,
      );
      const secondLines = Array.from(
        { length: 60 },
        (_, index) => `CTRL_O_SECOND_${String(index + 1).padStart(3, "0")}`,
      );
      const gateway = startFakeGateway([
        toolCall("ctrl_o_first", "write_file", {
          path: "first.txt",
          content: `${firstLines.join("\n")}\n`,
        }),
        finalText("CTRL_O_FIRST_DONE"),
        toolCall("ctrl_o_second", "write_file", {
          path: "second.txt",
          content: `${secondLines.join("\n")}\n`,
        }),
        finalText("CTRL_O_SECOND_DONE"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      activeSession = await TmuxSession.create({
        cmd: `${FX_BIN} --profile main`,
        cwd: root.workspace,
        env: { ...gatewayEnv(root, gateway), FX_DEBUG_RECORD: "1" },
        stderrPath,
        width: 180,
        height: 40,
      });
      const session = activeSession;

      await session.waitForText("visual terminal capture:", TIMEOUT);
      const recording = (await session.capturePaneGrid()).join("\n");
      const tapePath = recording.match(
        /visual terminal capture:\s*(\S+\.fxtape)/,
      )?.[1];
      if (!tapePath) {
        throw new Error(`recording path was not printed:\n${recording}`);
      }
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Create the first Ctrl-O file fixture.");
      await session.waitForText("CTRL_O_FIRST_DONE", TIMEOUT);

      await session.sendText("Create the second Ctrl-O file fixture.");
      await session.waitForText("CTRL_O_SECOND_DONE", TIMEOUT);
      expect(readFileSync(join(root.workspace, "first.txt"), "utf8")).toBe(
        `${firstLines.join("\n")}\n`,
      );
      expect(readFileSync(join(root.workspace, "second.txt"), "utf8")).toBe(
        `${secondLines.join("\n")}\n`,
      );

      const compactGrid = await session.capturePaneGrid();
      const compactScrollback = await session.captureFullScrollback();
      expect(compactScrollback).toContain("Wrote first.txt +120");
      expect(compactScrollback).toContain("Wrote second.txt +60");
      expect(compactScrollback).not.toContain("CTRL_O_FIRST_060");

      await session.sendKeys("C-o");
      await session.waitForText("full detail · ctrl+o close", TIMEOUT);
      // Page to the tail of the second diff; the page count varies with
      // session and network record height at the top of the transcript.
      let fullSecond = await session.capturePane();
      for (let page = 0; page < 24 && !fullSecond.includes("CTRL_O_SECOND_060"); page += 1) {
        await session.sendHexBytes(["1b", "5b", "36", "7e"]);
        await Bun.sleep(50);
        fullSecond = await session.capturePane();
      }
      expect(fullSecond).toContain("CTRL_O_SECOND_060");
      expect(fullSecond).not.toContain("omitted");
      expect(fullSecond).not.toContain('"content":"CTRL_O_SECOND');
      let fullFirst = await session.capturePane();
      for (let page = 0; page < 20 && !fullFirst.includes("CTRL_O_FIRST_120"); page += 1) {
        await session.sendHexBytes(["1b", "5b", "35", "7e"]);
        await Bun.sleep(50);
        fullFirst = await session.capturePane();
      }
      expect(fullFirst).toContain("CTRL_O_FIRST_120");
      expect(fullFirst).not.toContain("omitted");
      expect(fullFirst).not.toContain('"content":"CTRL_O_FIRST');
      let fullHead = await session.capturePane();
      for (let page = 0; page < 20 && !fullHead.includes("CTRL_O_FIRST_001"); page += 1) {
        await session.sendHexBytes(["1b", "5b", "35", "7e"]);
        await Bun.sleep(50);
        fullHead = await session.capturePane();
      }
      await session.waitForText("CTRL_O_FIRST_001", TIMEOUT);

      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(normalizeVolatileStatusRows(
        await session.waitForStableGrid(compactGrid, normalizeVolatileStatusRows, TIMEOUT),
      )).toEqual(
        normalizeVolatileStatusRows(compactGrid),
      );
      expectCleanStderr(stderrPath);

      const replay = await runFx(["replay", tapePath, "--frames"], {
        cwd: root.workspace,
        env: { HOME: root.home },
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("CTRL_O_FIRST_001");
      expect(replay.stdout).toContain("CTRL_O_SECOND_060");
    },
    90_000,
  );

  test(
    "wraps file diff continuations inside their gutters",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "wrapped.txt");
      const oldLine = `const wrapped_value = "${"A".repeat(180)}OLD_WRAP_TAIL";\n`;
      const newLine = `const wrapped_value = "${"B".repeat(180)}NEW_WRAP_TAIL";\n`;
      writeFileSync(target, oldLine);
      const gateway = startFakeGateway([
        toolCall("wrap_diff", "edit_file", {
          path: "wrapped.txt",
          old_string: oldLine,
          new_string: newLine,
        }),
        finalText("WRAP_DIFF_COMPLETE"),
      ]);
      const tapePath = join(root.root, "diff-wrap.fxtape");
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 72, height: 40 },
        { FX_RECORD: tapePath },
      );

      await session.sendText("Replace the wrapped fixture value.");
      await session.waitForText("WRAP_DIFF_COMPLETE", TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe(newLine);

      const inline = await session.captureFullScrollback();
      expect(inline).not.toContain("OLD_WRAP_TAIL");
      expect(inline).not.toContain("NEW_WRAP_TAIL");

      await session.sendKeys("C-o");
      await session.waitForText("full detail · ctrl+o close", TIMEOUT);
      const full = await session.capturePane();
      expectDiffSentinelOnRail(full, "OLD_WRAP_TAIL");
      expectDiffSentinelOnRail(full, "NEW_WRAP_TAIL");

      await session.resizeWindow(56, 40, 500);
      await session.waitForText("OLD_WRAP_TAIL", TIMEOUT);
      const narrow = await session.capturePane();
      expectDiffSentinelOnRail(narrow, "OLD_WRAP_TAIL");
      expectDiffSentinelOnRail(narrow, "NEW_WRAP_TAIL");

      await session.resizeWindow(100, 40, 500);
      await session.waitForText("OLD_WRAP_TAIL", TIMEOUT);
      const wide = await session.capturePane();
      expectDiffSentinelOnRail(wide, "OLD_WRAP_TAIL");
      expectDiffSentinelOnRail(wide, "NEW_WRAP_TAIL");

      expect(session.isAlive()).toBe(true);
      expectCleanStderr(stderrPath);
      const replay = await runFx(["replay", tapePath, "--frames"], {
        cwd: root.workspace,
        env: { HOME: root.home },
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("NEW_WRAP_TAIL");
    },
    90_000,
  );

  test(
    "edit preflight failure shows the exact mismatch",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "preflight.txt");
      writeFileSync(target, "before\n");
      const gateway = startFakeGateway([
        toolCall("edit_preflight_failure", "edit_file", {
          path: "preflight.txt",
          old_string: "missing",
          new_string: "after",
        }),
        finalText("edit failure handled"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Attempt the requested edit once.");
      const settled = await session.waitForText(
        "edit failure handled",
        TIMEOUT,
      );
      const scrollback = await session.captureFullScrollback();

      expect(scrollback).toContain("old_string not found in file");
      expect(scrollback).not.toContain("preflight failed");
      expect(settled).not.toContain(APPLY_QUESTION);
      expect(readFileSync(target, "utf8")).toBe("before\n");
      expect(gateway.requests).toHaveLength(2);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "search preflight failure shows the target resolution reason",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        toolCall("grep_preflight_failure", "grep_files", {
          pattern: "upgrade",
          path: "missing-map/behavior-index",
        }),
        finalText("search failure handled"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Search the generated map once.");
      const settled = await session.waitForText(
        "search failure handled",
        TIMEOUT,
      );
      const scrollback = await session.captureFullScrollback();

      expect(scrollback).toContain(
        "Path not found: missing-map/behavior-index",
      );
      expect(scrollback).not.toContain("preflight failed");
      expect(settled).not.toContain(APPLY_QUESTION);
      expect(gateway.requests).toHaveLength(2);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "persistent session applies every write and edit turn",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "demo.txt");
      const turns: Array<{
        prompt: string;
        tool: "write_file" | "edit_file";
        input: Record<string, string>;
        expectedContent: string;
        noop?: true;
      }> = [
        {
          prompt: "Turn 1: create demo.txt.",
          tool: "write_file",
          input: { path: "demo.txt", content: "alpha\nbeta\n" },
          expectedContent: "alpha\nbeta\n",
        },
        {
          prompt: "Turn 2: write the same content again.",
          tool: "write_file",
          input: { path: "demo.txt", content: "alpha\nbeta\n" },
          expectedContent: "alpha\nbeta\n",
          noop: true,
        },
        {
          prompt: "Turn 3: change beta to gamma with write_file.",
          tool: "write_file",
          input: { path: "demo.txt", content: "alpha\ngamma\n" },
          expectedContent: "alpha\ngamma\n",
        },
        {
          prompt: "Turn 4: change gamma to delta with edit_file.",
          tool: "edit_file",
          input: { path: "demo.txt", old_string: "gamma", new_string: "delta" },
          expectedContent: "alpha\ndelta\n",
        },
      ];
      const responses = turns.flatMap((turn, index) => [
        toolCall(`turn_${index + 1}`, turn.tool, turn.input),
        finalText(`turn ${index + 1} complete`),
      ]);
      const gateway = startFakeGateway(responses);
      const { session, stderrPath } = await launch(root, gateway);

      for (const [index, turn] of turns.entries()) {
        const before = turn.noop ? statSync(target, { bigint: true }) : null;
        await session.sendText(turn.prompt);
        const settled = await session.waitForText(
          `turn ${index + 1} complete`,
          TIMEOUT,
        );
        expect(readFileSync(target, "utf8")).toBe(turn.expectedContent);
        if (before) {
          const after = statSync(target, { bigint: true });
          expect(after.ino).toBe(before.ino);
          expect(after.mtimeNs).toBe(before.mtimeNs);
          expect(gateway.requests[index * 2 + 1]!.body).toContain(
            "already contains the requested content",
          );
          expect(settled).toContain("No changes to demo.txt");
        }
      }

      expect(gateway.requests).toHaveLength(turns.length * 2);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "consolidated tool calls cross the Gateway transport buffer",
    async () => {
      const root = createIsolatedRoot();
      const controlTarget = join(root.workspace, "consolidated-control.txt");
      const largeTarget = join(root.workspace, "consolidated-large.txt");
      const gateway = startFakeGateway([
        toolCall("consolidated_control", "write_file", {
          path: "consolidated-control.txt",
          content: "x".repeat(192 * 1024),
        }),
        finalText("consolidated control complete"),
        toolCall("consolidated_large", "write_file", {
          path: "consolidated-large.txt",
          content: "x".repeat(300 * 1024),
        }),
        finalText("consolidated large complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the consolidated control fixture.");
      await session.waitForText("consolidated control complete", TIMEOUT);
      expect(statSync(controlTarget).size).toBe(192 * 1024);

      await session.sendText("Create the consolidated large fixture.");
      await session.waitForText("consolidated large complete", TIMEOUT);
      expect(statSync(largeTarget).size).toBe(300 * 1024);

      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "maximum-size chunked write commits exact bytes",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "maximum.txt");
      const content = "x".repeat(4 * 1024 * 1024);
      const expectedHash = createHash("sha256").update(content).digest("hex");
      const gateway = startFakeGateway([
        chunkedWriteToolCall("maximum_write", "maximum.txt", content),
        finalText("The maximum-size write completed successfully."),
        finalText("maximum write complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the maximum-size fixture.");
      await session.waitForText("maximum write complete", MAXIMUM_WRITE_TIMEOUT);

      expect(statSync(target).size).toBe(content.length);
      expect(fileHash(target)).toBe(expectedHash);
      expect(gateway.requests).toHaveLength(3);
      expectCleanStderr(stderrPath);
    },
    MAXIMUM_WRITE_TIMEOUT + 30_000,
  );

  test(
    "oversized chunked write fails before approval without touching disk",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "oversized.txt");
      const content = "x".repeat(4 * 1024 * 1024 + 1);
      const gateway = startFakeGateway([
        chunkedWriteToolCall("oversized_write", "oversized.txt", content),
        finalText("The oversized write was rejected before execution."),
        finalText("oversized write complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the oversized fixture.");
      const settled = await session.waitForText(
        "oversized write complete",
        60_000,
      );

      expect(settled).not.toContain(APPLY_QUESTION);
      expect(existsSync(target)).toBe(false);
      expect(gateway.requests).toHaveLength(3);
      expect(gateway.requests[1]!.body).toContain("[Tool result T1: write_file]");
      expect(gateway.requests[2]!.body).toContain("compacted_conversation");
      expectCleanStderr(stderrPath);
    },
    90_000,
  );

});
