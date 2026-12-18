# ReaAgent Contract Specification (v1)

This document defines the file paths, manifest syntax, receipt JSON schema, safety invariants, and ExtState hooks shared by all ReaAgent scripts.

## 1. Work Directory & File Paths

Each script resolves its working directory in this order:

1. REAPER ExtState: section `"ReaAgent"`, key `"work_dir"`
2. Environment variable: `REAAGENT_DIR`
3. Platform temp directory: `TMPDIR`, `TEMP`, `TMP`, falling back to `/tmp`

Default filenames for tool `<tool>` (`mix`, `volenv`, `master`, `export`, `groove_nudge`, `inspect`, `activity`):

- Manifest input: `<work_dir>/reaagent_<tool>_manifest.tsv`
- Archived manifest: `<work_dir>/reaagent_<tool>_last_manifest.tsv`
- Receipt output: `<work_dir>/reaagent_<tool>_receipt.json`
- Append-only activity log: `<work_dir>/reaagent_activity.jsonl`

### Per-Run Manifest Path Override

To avoid collisions between concurrent callers, set REAPER ExtState `"ReaAgent"` / `"manifest_path"` to an absolute path before triggering a script. The script reads and clears that ExtState key immediately on startup.

## 2. Manifest Format

Manifests are UTF-8 TSV files (`\n` or `\r\n`):

- Blank lines and plain `# ...` comments are ignored. (If a track name starts with `#`, address it by its `{GUID}`.)
- Header directives use `# KEY=VALUE` syntax (case-insensitive key).
- Operation rows are tab-separated columns.
- Before execution, the raw manifest is copied to `reaagent_<tool>_last_manifest.tsv`. After validation or execution, the active manifest file is removed so stale manifests can't accidentally re-run.

### Common Optional Directives

- `# EXTSTATE_SECTION=<name>` - Opt-in mirror of the short status string to `<name>` / `last_result` (useful if an MCP server reads a specific ExtState section). You can also set this persistently via ExtState `"ReaAgent"` / `"compat_extstate_section"`.
- `# SHOW_CONSOLE=1` - Echo a 1-line summary to REAPER's ReaScript console (can also be enabled persistently via ExtState `"ReaAgent"` / `"console_log"` = `"1"`).

### Tool Manifest Schemas

#### `mix` (`ReaAgent_Mix.lua`)
```text
VOL         <TAB> TrackNameOrGUID <TAB> DB
PAN         <TAB> TrackNameOrGUID <TAB> PAN(-1.0..1.0)
MUTE        <TAB> TrackNameOrGUID <TAB> 0|1
ADD_FX      <TAB> TrackNameOrGUID <TAB> FX_NAME
ADD_FX_NEW  <TAB> TrackNameOrGUID <TAB> FX_NAME
EQ          <TAB> TrackNameOrGUID <TAB> INSTANCE(1=first,-1=last) <TAB> BAND(1..4) <TAB> FREQ_HZ <TAB> GAIN_DB [<TAB> BW_OCT]
SEND        <TAB> SrcTrackOrGUID  <TAB> DstTrackOrGUID <TAB> GAIN_DB
```

- `ADD_FX` is idempotent (reuses existing FX matching substring); `ADD_FX_NEW` always appends a new instance.
- `VOL` updates `P_EXT:REAAGENT_ORIG_VOL_DB` automatically if a volume envelope anchor already exists on that track.
- `EQ` sets ReaEQ parameters via 28-step binary search against formatted readback.

#### `volenv` (`ReaAgent_VolEnv.lua`)
```text
TrackNameOrGUID <TAB> TIME_SEC <TAB> GAIN_DB [<TAB> REL|ABS]
```

- Default mode is `REL`. On first run for a track, the script stores the track's pre-automation `D_VOL` (in dB) in `P_EXT:REAAGENT_ORIG_VOL_DB`, activates the Volume envelope, normalizes `D_VOL` to `0 dB`, and writes `orig_vol_db + GAIN_DB` clamped to `[-60.0, +12.0]` dB.
- Envelope points are always scaled through `ScaleToEnvelopeMode`.

#### `master` (`ReaAgent_Master.lua`)
```text
BYPASS_FX <TAB> FX_SUBSTRING <TAB> 1|0
EQ        <TAB> BAND(1..4) <TAB> FREQ_HZ <TAB> GAIN_DB [<TAB> BW_OCT]
LIMIT     <TAB> THRESH_DB <TAB> CEIL_DB [<TAB> TRUE_PEAK(0|1)]
```

- If `ReaLimit` already exists on Master and `ReaEQ` doesn't, `ReaEQ` is inserted immediately before `ReaLimit`.
- When `TRUE_PEAK=1` and `ReaLimit` exposes no native true-peak parameter, an automatic `-0.50 dB` inter-sample peak margin is applied to the ceiling.

#### `export` (`ReaAgent_Export.lua`)
```text
# SAVE_BEFORE_EXPORT=1
# ALLOW_OVERWRITE=0
# DEFER_THRESHOLD=3
MASTER <TAB> -               <TAB> /abs/path/to/master.wav
STEM   <TAB> TrackNameOrGUID <TAB> /abs/path/to/stem.wav
```

- Refuses to overwrite existing files unless `# ALLOW_OVERWRITE=1`.
- Batches larger than `DEFER_THRESHOLD` run one render per `reaper.defer()` tick, updating the receipt with `"status": "running"` until final `"status": "done"` or `"failed"`.
- Restores all track solos and project render settings on completion.

#### `groove_nudge` (`ReaAgent_GrooveNudge.lua`)
```text
# TRACK=Bass
# TRACK=Drums
# STRENGTH=0.60
# MAX_SHIFT_MS=45.0
# WINDOW_MS=90.0
0.500
1.002
1.501
```

- Multiple `# TRACK=...` directives are supported. Non-comment rows are anchor timestamps in seconds.

#### `inspect` (`ReaAgent_Inspect.lua`)
- Requires no manifest. Reads project and track state and writes `reaagent_inspect_receipt.json`.

## 3. Receipt JSON Schema

Every script writes a deterministic JSON object with the same top-level envelope:

```json
{
  "schema_version": 1,
  "tool": "mix",
  "ok": true,
  "status": "done",
  "ts": "2026-12-18T23:00:00Z",
  "project": "MySong.rpp",
  "manifest_archive": "/tmp/reaagent_mix_last_manifest.tsv",
  "errors": [],
  "results": [
    {
      "after_db": -2,
      "before_db": -5.5,
      "guid": "{11111111-1111-1111-1111-111111111111}",
      "op": "VOL",
      "track": "Lead Vox",
      "updated_vol_anchor": false
    }
  ],
  "meta": {}
}
```

- `status`: `"done"`, `"running"` (deferred `export`), or `"failed"`.

## 4. Activity Log (`reaagent_activity.jsonl`)

Every completed mutating or export action appends one compact JSON line to `<work_dir>/reaagent_activity.jsonl`:

```json
{"changes":["Lead Vox VOL -5.50 -> -2.00 dB"],"errors":[],"ok":true,"project":"MySong.rpp","receipt":"/tmp/reaagent_mix_receipt.json","status":"done","summary":"Mix manifest OK (1 ops)","tool":"mix","ts":"2026-12-18T23:00:00Z"}
```

Run `ReaAgent_ActivityLog.lua` inside REAPER to view the last 20 entries in the ReaScript console. Read-only `inspect` runs and intermediate `"running"` export ticks don't clutter the activity log.

## 5. Safety & Rollback Invariants

1. **No raw track indices:** Every track target must be a `{GUID}` or exact Track Name. Numeric strings (`0`, `1`, `2`) and ambiguous duplicate track names fail pre-validation.
2. **Fail-closed pre-validation:** All rows, directives, numeric bounds, overwrite checks, and track lookups are validated before `Undo_BeginBlock()`. On validation failure, REAPER state is untouched and no Undo block is created.
3. **Single Undo block:** All mutations from one manifest live in one `Undo_BeginBlock()` / `Undo_EndBlock("ReaAgent: ...", -1)` block.
4. **ExtState bridge:** Every run writes `"ReaAgent"` / `"last_tool"`, `"last_result"`, and `"last_receipt"`. Mirroring to another ExtState section is strictly opt-in.
