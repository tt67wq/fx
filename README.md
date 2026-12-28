# fx

fx is a terminal coding agent. It reads your workspace, plans, edits files, runs commands, and verifies its own work.

This is a fork of [vercel-labs/fx](https://github.com/vercel-labs/fx). It makes a Lua 5.4 codemode sandbox the only model-facing tool shape, adds opt-in ghost-text suggestions for your next prompt, live thinking display, and a few session controls (an absolute compaction cap, a model-side context status line, and a reply-language switch), and drops the embedding surfaces the upstream carries for external hosts. fx here runs as a terminal application only, always with full access: the permission reviewers, approval prompts, and mode switching are removed, and the old flags stay accepted as no-ops.

## Codemode

One tool that runs Lua 5.4 scripts in a PUC Lua sandbox, so several steps land in a single model call instead of one tool call per turn:

* `local r = tools.call("read_file", { path = "..." })` calls a built-in tool synchronously with a Lua table argument. Results are Lua tables or plain strings (`run_command` returns a table with `output` and `exit_code`; `read_file` returns text). With the derived surface off (the default), the sandbox sees four tools: `glob_files`, `grep_files`, `read_file`, and `run_command`; everything else is invisible. With `experimental.codemode_derived_surface` on (profile-only, default off), it also sees `write_file`, `edit_file`, `web_fetch`, `ask_user_question`, and `vision`, plus the `run_script` primitive below; `run_command` maps to the registered `shell` tool.
* `run_script` runs shell or python through an fx-picked interpreter: python code lands in an fx temp file run via the fixed `python3 <path>` argv shape, shell code runs as the command line. An optional workspace `file` is exposed to the script as `CTX_FILE`. Model text never becomes an interpreter option token; unknown fields are rejected before admission.
* `tools.list()` returns each tool's name, description, and full parameter schema, injected from the built-in tool specs at startup. On the derived surface the listing is budgeted by `context_limits.codemode_catalog_bytes` (16KiB default): the four core tools always stay listed, then mutation tools, then the rest, and a triggered budget drops later entries with an omitted list and a hint. `searchTools(query)` searches the full surface by name, parameter, and description (optional `{ limit = N }`, default 8); `describeTool(name)` returns one full schema and suggests close names when the name is unknown. An unknown name in `tools.call` raises the same did-you-mean message, and an argument rejection names the field it wanted and the fields that arrived.
* Script output has a 1MiB capture cap; past it, text and console keep the head and tail with an omitted byte count, and the full captured output is stored and readable with `read_tool_result`. A failure body carries the same capture markers. `-- @options: {"timeout_ms": N, "max_output_tokens": N}` as the first non-empty line declares a bigger budget (timeout 1000..300000 ms; output cap of 4 bytes per token, clamped to the 1MiB capture cap).
* A script runs on a default 30 second wall-clock budget; a nested `run_command` gets min(requested, remaining script budget), counted from its own start. On timeout the failure names the elapsed wall, the effective budget and its source (default or @options), and the `-- @options` fix.
* You can finish with `return <value>` or emit text with `text(...)` / `print(...)`. Lua strings wrapping code should use `[==[...]==]` (bare `[[...]]` closes at the first `]]`). A script that only wraps one tool call is slower than calling the tool directly.

In interactive TUI sessions, codemode is the default and only model-facing tool shape: fx offers the model just `codemode` and appends guidance to drive every action through scripts (equivalent to the built-in `codemode-only` profile). The legacy `experimental.codemode` setting is still parsed for compatibility but ignored. The script-facing tool surface is controlled by `experimental.codemode_derived_surface` (default off gives `read_file`, `glob_files`, `grep_files`, and `run_command`; turn it on to include `write_file`, `edit_file`, and the other derived tools):

```json
{
  "experimental": {
    "codemode_derived_surface": true
  }
}
```

Passing `--profile` explicitly applies the chosen profile instead of the default `codemode-only` one. Non-interactive `fx ask` keeps its existing advertised tool set.

Ctrl+O opens the full transcript, where each codemode call shows its script with Lua highlighting, one line per nested tool call with its arguments and duration, the script outcome with wall time, and an output preview. Calls made before a resume omit the nested lines and wall time rather than fabricating them.

## Editing the draft in your editor

`/editor` opens the current composer draft in an external editor (`$VISUAL`, then `$EDITOR`, then vi). Append `/editor` to a non-empty draft and submit: the token is stripped, the draft opens in the editor, and saving refills the composer without sending. Ctrl+_ undoes the refill. A bare `/editor` on an empty composer edits a new draft. A nonzero editor exit keeps the draft unchanged, and the temporary file is deleted on return.

## Next-prompt suggestions (opt-in)

After a turn finishes normally, fx can ask a small model for your likely next prompt and show it as dim ghost text in the empty composer. Press Tab or Right Arrow to insert the suggestion without sending it; Esc dismisses it, and typing hides it. Tab keeps its existing meanings first: menus, completions, and inline completion all win over accepting a suggestion.

The feature is off until you pick a model, and the model ID uses the same bare form as `FX_MODEL` (no provider prefix):

```bash
fx config set prompt_suggestions.model <model-id>
fx config unset prompt_suggestions.model   # turn it off
```

The request sends only a fixed instruction plus the tail of the last assistant message (at most 8000 bytes), never tool results or file contents, and allows 64 output tokens within a 20 second budget. Pick a cheap non-reasoning model: a reasoning model can spend the whole budget thinking and produce no visible suggestion. When the model answers NONE, the budget runs out, or the request fails, fx stays silent; `FX_TRACE=1 FX_TRACE_SCOPES=session` logs each outcome as a `prompt_suggestion` event in `~/.fx/logs/trace.log`.

## Session controls

Two profile settings and one automatic behavior added in this fork:

* `auto_compact_tokens` caps where automatic compaction starts, regardless of the model's window size: `fx config set auto_compact_tokens 300000` or `FX_AUTO_COMPACT_TOKENS`. fx compacts at the lower of this cap and the percentage-based point, so long sessions on large-window models compact earlier. Values below 50000 are refused; 0 keeps the percentage-based behavior.
* `response_language` controls the reply-language guard. With the default on, fx asks the model to answer in the language of your prompt and retries once when a reply comes back in a different language; a second mismatch fails the turn. `fx config set response_language false` accepts replies in any language.
* Once a turn's input reaches a quarter of the compaction point, the turn's first model request carries one `[fx] context N / M tokens (P%)` status line built from the same calibration the footer reads, so the model sees the context pressure you see. The line is never saved into history and never replays into later turns; below the threshold or after a model change the turn stays silent. This behavior has no switch.

`fx session slim <id>` copies the latest compaction of a long session into a smaller new session, keeping the original intact.

## Differences from upstream

Removed in this fork:

* The ACP embedding layer (`src/acp/`) and all JS host surfaces (`src/core/hosts/`): no editor or application embedding, no `fx acp` runner.
* WebAssembly and Node N-API entry points (`wasm_core_main`, `wasm_term_main`, `napi_*`).
* ChatGPT and Grok subscription sign-in, the startup sign-in onboarding, and the `fx login` / `/login` commands. A credential-free launch enters the TUI and points at settings.json or `/provider`. API-key providers still work.
* Permission enforcement: reviewers, approval prompts, and mode switching. fx always runs with full access; `--permission-mode`, `--ask`, `--auto`, and `--full-access` stay accepted as compatibility no-ops.
* Checkpoint and journal session recovery.
* MCP support: no MCP engine, host, `fx mcp` commands, model tools, or configuration.
* The fast and ultrafast service tiers, the rtk output filter, and the QuickJS codemode engine (Lua is the only engine).
* `ask`, `pr`, and `issue` are hidden from top-level help; `fx ask` still runs.

Everything else carries over: the agent loop, sessions, skills, the workspace indexer, subagents, and compaction.

## Build

You need [Zig 0.17.0](https://ziglang.org/download/) or newer:

```bash
git clone https://github.com/tt67wq/fx.git
cd fx
zig build
./zig-out/bin/fx
```

Always run the freshly built `./zig-out/bin/fx` from this checkout. A bare `fx` may be an older copy on your `PATH`.

`zig build test` runs the unit tests, which sit next to the code they cover. The end-to-end tests in [`tests/e2e/`](tests/e2e) drive the built binary through tmux and need [Bun](https://bun.sh); on macOS, set `FX_SOUND=0` when running them.

## Usage

Run `fx` for the interactive terminal, or `fx ask "topic"` for a one-shot answer that prints its result to stdout and exits nonzero on failure. `fx status --json` reports configuration and runtime information, `fx doctor --json` runs local health checks, and `fx --help` lists every command and flag.

## Source layout

```text
fx/
├── src/
│   ├── main.zig     entry point that wires everything together
│   ├── core/        agent loop, sessions, config, skills
│   ├── builtins/    built-in tool specs, providers, system prompt, hooks
│   ├── tools/       built-in tools, including the codemode sandbox
│   ├── ui/          terminal rendering and input
│   ├── gateway/     model provider transport
├── tests/           end-to-end tests, evals, fuzz targets, and TLA+ models
└── benchmarks/      startup, memory, and latency benchmarks
```

## Contributing

Read [AGENTS.md](AGENTS.md) for repository rules and [CONTRIBUTING.md](CONTRIBUTING.md) for verification, CI, and pull request expectations before opening a pull request.

## License

[Apache-2.0](LICENSE). Third-party licenses and attributions are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Credits

Based on [vercel-labs/fx](https://github.com/vercel-labs/fx) by Vercel. Interface sounds by [cuelume](https://github.com/Danilaa1/cuelume).
