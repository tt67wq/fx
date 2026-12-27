import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { fakeGatewayFinalText, fakeGatewayToolCall, startFakeGateway } from "../tests/e2e/tmux-helpers";

test("signed macOS variants preserve the image flow and native resource accounting", async () => {
  const root = process.env.FX_SIGNED_COMPARE_DIR;
  const probe = process.env.FX_SIGNED_RESOURCE_PROBE;
  if (!root || !probe) throw new Error("signed comparison paths are required");
  const fixture = join(import.meta.dirname, "../tests/e2e/fixtures/placeholder-logo.png");
  const model = "fixture/vision";
  const rows: Array<Record<string, number | string>> = [];
  writeFileSync(join(root, "memory-manifest.json"), JSON.stringify({
    fixture_sha256: new Bun.CryptoHasher("sha256").update(readFileSync(fixture)).digest("hex"),
    bun: Bun.version, model, samples_per_binary: 200, warmup_pairs: 3,
    boundary: "native fx PID after decoded image reaches provider, before final response",
    accounting: "proc_pid_rusage; excludes the Bun gateway",
    order: "alternating AB/BA with reversed equal-length lanes", timeout_ms: 20_000,
    claim_limit: "resource screen, not a heap-leak proof",
  }, null, 2));
  for (let round = -3; round < 200; round++) {
    for (const label of round % 2 === 0 ? ["control", "candidate"] : ["candidate", "control"]) {
      const dir = mkdtempSync(join(tmpdir(), "fx-signed-memory-"));
      const cohort = Math.abs(Math.floor(round / 2)) % 2;
      const lane = (label === "candidate" ? 1 : 0) ^ cohort;
      const binary = join(root, `cohort-${cohort}`, `lane-${lane}`, "fx");
      const profile = join(dir, "profile"), workspace = join(dir, "workspace");
      mkdirSync(join(profile, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(profile, ".fx/settings.json"), "{}");
      writeFileSync(join(workspace, "logo.png"), readFileSync(fixture));
      let childPid = 0;
      let sample: Record<string, number> | null = null;
      const gateway = startFakeGateway([
        fakeGatewayToolCall("vision_call", "vision", { paths: ["logo.png"], focus: "screenshot" }),
        () => {
          const measured = Bun.spawnSync([probe, String(childPid)], { stdout: "pipe", stderr: "pipe" });
          expect(measured.exitCode, measured.stderr.toString()).toBe(0);
          sample = JSON.parse(measured.stdout.toString());
          return fakeGatewayFinalText("Image result observed.");
        },
      ], { models: [{ id: model, type: "language", tags: ["tool-use", "vision", "file-input"] }] });
      try {
        const child = Bun.spawn([binary, "ask", "--json", "--auto", "--no-save", "Read the image with vision"], {
          cwd: workspace, stdin: "ignore", stdout: "pipe", stderr: "pipe",
          env: { PATH: process.env.PATH ?? "", TMPDIR: dir, LANG: "en_US.UTF-8", TZ: "UTC",
            HOME: profile, AI_GATEWAY_API_KEY: "fake-fixture-key", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
            FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_PERMISSION_MODE: "auto", FX_MODEL: model,
            FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl },
        });
        childPid = child.pid;
        const timer = setTimeout(() => child.kill("SIGKILL"), 20_000);
        let code: number, stdout: string, stderr: string;
        try {
          [code, stdout, stderr] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()]);
        } finally {
          clearTimeout(timer);
          if (child.exitCode === null) {
            child.kill("SIGKILL");
            await child.exited;
          }
        }
        expect(code!, stderr! || stdout!).toBe(0);
        expect(JSON.parse(stdout!).output).toContain("Image result observed.");
        const parts = JSON.parse(gateway.requests.at(-1)!.body).prompt.flatMap((message: any) => message.content ?? []);
        const result = parts.find((part: any) => part.type === "tool-result" && part.toolCallId === "vision_call");
        expect(result.output.value.some((part: any) => part.type === "image-data" && part.mediaType === "image/png")).toBe(true);
        expect(sample).not.toBeNull();
        if (round >= 0) rows.push({ label, round, ...sample! });
        writeFileSync(join(root, "memory-results.json"), JSON.stringify(rows, null, 2));
      } finally { gateway.stop(); rmSync(dir, { recursive: true, force: true }); }
    }
  }
  expect(rows).toHaveLength(400);
}, 180_000);
