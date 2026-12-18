# ReaAgent

> **Standalone, MCP-agnostic companion scripts for REAPER - Shared As-Is (MIT License)**
> A small set of generalized REAPER ReaScripts I developed with agentic programming tools for my own studio and shared as-is, with no assumption of support. Take them, fork them, and run with them.
>
> GitHub Issues are disabled by default. Share remixes, workflow ideas, or show-and-tell in **Discussions**.

## Why ReaAgent Exists (and is it an MCP?)

If you're experimenting with connecting AI agents to your DAW, you've probably used an MCP (Model Context Protocol) server to do it. REAPER MCP servers are useful for exploration, but they have some limitations that are common to MCP implementations that limit their usefulness for mixing assistance:

- **Track index shifts:** Inserting or reordering a track makes 0-based track indices target the wrong track.
- **Normalized parameter guesswork:** Guessing `0.0..1.0` values for EQ frequency, gain, or limiter ceiling is fragile across plugins.
- **Clobbered faders:** Activating a volume envelope resets `D_VOL` to `0 dB` and wipes out pre-automation bus balances on repeated runs.
- **Modal dialogs and timeouts:** Batch renders trigger overwrite prompts or stall MCP heartbeats on large stem exports.
- **Lack of an audit trail:** After letting an agent adjust a mix, it's hard to see what actually changed.

Instead of forking an upstream REAPER MCP and taking on a maintenance treadmill, I split out a tiny, MCP-agnostic layer inside REAPER. Any MCP server, CLI script, or shell command can write a plain manifest, trigger one REAPER Action, and read back a structured JSON receipt.

## What This Lets an Agent Do (and What It Can't Do)

### What it can do reliably
- **Inspect your session:** Read BPM, Master FX, and every track's exact name, `{GUID}`, fader dB, pan, mute, solo, FX chain, and sends without guessing track indices.
- **Make clean mix passes:** Adjust volumes, pans, mutes, sends, and stock ReaEQ bands across multiple tracks in a single Undo block.
- **Write repeatable volume rides:** Automate section lifts or dips (for example, pushing a vocal up +1.5 dB in the chorus) while preserving your original pre-automation fader levels.
- **Configure a basic Master chain:** Bypass reference or metering plugins, set Master ReaEQ bands, and dial in ReaLimit threshold and ceiling.
- **Batch export master and stems:** Render a full mix plus soloed stems without overwrite popups, then restore your solo states and render settings automatically.
- **Tighten MIDI timing:** Nudge MIDI notes on target tracks toward measured onset or bar timestamps.
- **Show its work:** Every change writes a JSON receipt and appends a before/after diff to `reaagent_activity.jsonl`, which you can inspect right inside REAPER with `ReaAgent_ActivityLog.lua`.

### What you shouldn't expect it to do
- **Listen to your mix on its own:** ReaAgent only controls REAPER. Unless you pair it with separate audio analysis or bounce-listening tools, an agent can't hear whether a vocal is harsh or a bass is muddy.
- **Drive complex third-party plugin UIs:** Exact parameter control targets stock Cockos ReaEQ and ReaLimit (plus adding or bypassing other plugins by name). It's not built for deep patch design inside third-party synths or multi-page channel strips.
- **Do detailed audio editing:** It doesn't comp vocal takes, edit breaths, crossfade audio items, or do phase-aligned multitrack drum editing.
- **Replace your ears or taste:** I use it to offload repetitive setup, structured balance passes, automation rides, and stem exports - and I always keep a single `Cmd+Z` / `Ctrl+Z` ready if I don't like a pass.

## Included Scripts

| Action Script | Purpose |
| :--- | :--- |
| `ReaAgent_Inspect.lua` | Read-only project snapshot (BPM, Master FX, every track's GUID, name, fader dB, pan, mute, solo, FX, sends). |
| `ReaAgent_Mix.lua` | Declarative `VOL`, `PAN`, `MUTE`, `ADD_FX`, `ADD_FX_NEW`, `EQ`, and `SEND` in one Undo block. |
| `ReaAgent_VolEnv.lua` | Idempotent `REL` or `ABS` volume envelopes using a `P_EXT` fader anchor and `ScaleToEnvelopeMode`. |
| `ReaAgent_Master.lua` | Idempotent Master bus `BYPASS_FX`, `EQ` (ReaEQ), and `LIMIT` (ReaLimit with ISP margin). |
| `ReaAgent_Export.lua` | Solo-restoring `MASTER` and `STEM` batch renderer with overwrite guard and `reaper.defer()` for larger batches. |
| `ReaAgent_GrooveNudge.lua` | Pulls MIDI notes on target tracks toward measured onset or bar anchor timestamps. |
| `ReaAgent_ActivityLog.lua` | Opens REAPER's console and prints the recent timestamped before/after changelog from `reaagent_activity.jsonl`. |

All scripts share one helper module: `scripts/lib/reaagent_core.lua`.

## Quickstart

### Install via ReaPack (recommended)

1. Install [ReaPack](https://reapack.com/) in REAPER.
2. Open **Extensions -> ReaPack -> Import repositories...** and paste this repository's `index.xml` URL.
3. Open **Extensions -> ReaPack -> Browse packages...**, search for `ReaAgent`, and install.

### Manual Install

Copy the contents of `scripts/` (preserving `lib/reaagent_core.lua`) into your REAPER `Scripts/ReaAgent/` directory, then load the `ReaAgent_*.lua` files in REAPER's Action List.

## Basic Loop (Works With Any MCP or Plain CLI)

1. Trigger `ReaAgent_Inspect.lua` and read `reaagent_inspect_receipt.json` to get exact track names and `{GUID}` values.
2. Write a TSV manifest (for example `reaagent_mix_manifest.tsv` in your temp directory or `REAAGENT_DIR`).
3. Trigger `ReaAgent_Mix.lua` via any REAPER MCP, CLI bridge, or REAPER Action.
4. Read `reaagent_mix_receipt.json` to verify `"ok": true` and inspect every applied before/after value.
5. In REAPER, run `ReaAgent_ActivityLog.lua` anytime to review what changed across your session, or press Undo once to roll back an entire manifest.

See [SPEC.md](SPEC.md) for the manifest syntax, path resolution rules, receipt JSON schema, and ExtState options, and check [examples/](examples/) for ready-to-use manifests.

## Copy-Paste Prompt for Your Agent

Once ReaAgent is installed in REAPER, you can paste a prompt like this into your agentic programming tool (replace the last line with whatever you want done in your open project):

```text
I've got ReaAgent installed in REAPER. Use ReaAgent's manifest-and-receipt workflow instead of making raw per-parameter REAPER calls:

1. Run the REAPER action `ReaAgent_Inspect.lua` first and read `reaagent_inspect_receipt.json` (in `REAAGENT_DIR` or the system temp directory) to get exact track names, `{GUID}` values, current faders, FX, and sends.
2. Never address tracks by numeric index. Always use exact Track Names or `{GUID}` values.
3. For mix changes (`VOL`, `PAN`, `MUTE`, `ADD_FX`, `EQ`, `SEND`), volume envelopes, Master chain tweaks, MIDI groove nudges, or stem exports, write the appropriate TSV manifest following ReaAgent's `SPEC.md`, trigger the matching `ReaAgent_*.lua` action, and read its `*_receipt.json` file.
4. Confirm `"ok": true` in the receipt before reporting success. If `"ok": false`, read the `"errors"` array and fix the manifest.
5. In your reply, summarize the exact before/after changes from the receipt in plain language.

Task: Inspect my open REAPER session and propose a clean starting balance for the tracks (don't apply changes until I approve your plan).
```

## Running Tests

The test suite runs against an in-memory mock REAPER API in standard Lua 5.3/5.4 with zero external dependencies:

```bash
lua tests/test_reaagent.lua
```

## License

[MIT](LICENSE)
