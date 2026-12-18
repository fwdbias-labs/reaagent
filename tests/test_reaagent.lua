-- @noindex
-- test_reaagent.lua
-- Zero-dependency Lua 5.3/5.4 test suite for ReaAgent core and all action scripts.
-- Run from repo root: lua tests/test_reaagent.lua

local mock = dofile("tests/mock_reaper.lua")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", msg or "assert_eq", tostring(expected), tostring(actual)), 2)
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "assert_true failed", 2)
  end
end

local function assert_near(actual, expected, eps, msg)
  if math.abs(actual - expected) > (eps or 1e-3) then
    error(string.format("%s: expected %.4f +/- %.4f, got %.4f", msg or "assert_near", expected, eps or 1e-3, actual), 2)
  end
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(path, content)
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local created_dirs = {}
local function make_temp_dir(name)
  local dir = "/tmp/reaagent_test_" .. name .. "_" .. tostring(os.time())
  os.execute('rm -rf "' .. dir .. '" && mkdir -p "' .. dir .. '"')
  created_dirs[#created_dirs + 1] = dir
  return dir
end

local function run_test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.write("  [PASS] " .. name .. "\n")
  else
    failed = failed + 1
    io.write("  [FAIL] " .. name .. "\n    " .. tostring(err) .. "\n")
  end
end

-- ---------------------------------------------------------------------------
-- 1. Core library tests
-- ---------------------------------------------------------------------------
run_test("core: json_encode arrays vs objects and escaping", function()
  local core = dofile("scripts/lib/reaagent_core.lua")
  assert_eq(core.json_encode(core.array({})), "[]", "empty array")
  assert_eq(core.json_encode(core.object({})), "{}", "empty object")
  assert_eq(core.json_encode(core.object({ b = 1, a = "hi\n\"you\"" })), '{"a":"hi\\n\\"you\\"","b":1}', "sorted keys + escape")
end)

run_test("core: strict track resolution rejects indices and duplicates", function()
  local r, st = mock.new_env()
  _G.reaper = r
  st:add_track({ name = "Lead Vox", guid = "{VOX-1}" })
  st:add_track({ name = "Dup", guid = "{DUP-1}" })
  st:add_track({ name = "Dup", guid = "{DUP-2}" })
  local core = dofile("scripts/lib/reaagent_core.lua")

  local rec, err = core.resolve_track("Lead Vox")
  assert_eq(err, nil, "exact name lookup")
  assert_eq(rec.guid, "{VOX-1}", "guid match")

  local rec2, err2 = core.resolve_track("{DUP-2}")
  assert_eq(err2, nil, "guid disambiguates duplicate")
  assert_eq(rec2.idx, 2, "dup2 idx")

  local _, err3 = core.resolve_track("0")
  assert_true(err3 and err3:find("raw index", 1, true), "rejects numeric index")

  local _, err4 = core.resolve_track("Dup")
  assert_true(err4 and err4:find("Ambiguous", 1, true), "rejects duplicate name")
end)

-- ---------------------------------------------------------------------------
-- 2. ReaAgent_Mix.lua tests
-- ---------------------------------------------------------------------------
run_test("mix: applies VOL/PAN/MUTE/ADD_FX/EQ/SEND in 1 undo block + activity log", function()
  local dir = make_temp_dir("mix_ok")
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)

  local vox = st:add_track({ name = "Lead Vox", vol_db = -6.0, pan = 0.0, p_ext = { ["P_EXT:REAAGENT_ORIG_VOL_DB"] = "-6.000000" } })
  local rev = st:add_track({ name = "Vocal Reverb", vol_db = 0.0 })

  write_file(dir .. "/reaagent_mix_manifest.tsv", table.concat({
    "# EXTSTATE_SECTION=custom_mcp_ext",
    "VOL\tLead Vox\t-2.0",
    "PAN\tLead Vox\t-0.25",
    "MUTE\tLead Vox\t1",
    "ADD_FX\tLead Vox\tVST: ReaEQ (Cockos)",
    "ADD_FX\tLead Vox\tReaEQ",
    "EQ\tLead Vox\t-1\t1\t120\t-3.0\t0.7",
    "SEND\tLead Vox\tVocal Reverb\t-12.0",
  }, "\n") .. "\n")

  dofile("scripts/ReaAgent_Mix.lua")

  assert_eq(#st.undo_blocks, 1, "single undo block")
  assert_near(vox.vol, 10 ^ (-2.0 / 20.0), 1e-4, "vol updated")
  assert_eq(vox.p_ext["P_EXT:REAAGENT_ORIG_VOL_DB"], "-2.000000", "vol anchor synced")
  assert_near(vox.pan, -0.25, 1e-4, "pan updated")
  assert_eq(vox.mute, 1, "mute updated")
  assert_eq(#vox.fx, 1, "ADD_FX idempotent")
  assert_eq(#vox.sends, 1, "send created")
  assert_eq(vox.sends[1].dest, rev, "send target")
  assert_eq(r.GetExtState("custom_mcp_ext", "last_result"), "Mix manifest OK (7 ops)", "opt-in extstate mirror")

  local receipt = read_file(dir .. "/reaagent_mix_receipt.json")
  assert_true(receipt and receipt:find('"ok": true', 1, true), "receipt ok")
  assert_true(receipt:find('"before_db": -6', 1, true), "before_db recorded")
  assert_true(receipt:find('"after_db": -2', 1, true), "after_db recorded")

  local log = read_file(dir .. "/reaagent_activity.jsonl")
  assert_true(log and log:find("Lead Vox VOL -6.00 -> -2.00 dB", 1, true), "activity log recorded diff")
  assert_eq(read_file(dir .. "/reaagent_mix_manifest.tsv"), nil, "manifest consumed")
end)

run_test("mix: fail-closed pre-validation leaves REAPER untouched", function()
  local dir = make_temp_dir("mix_fail")
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)
  local vox = st:add_track({ name = "Lead Vox", vol_db = -6.0 })

  write_file(dir .. "/reaagent_mix_manifest.tsv", "VOL\tLead Vox\t-1.0\nVOL\t0\t-3.0\n")
  dofile("scripts/ReaAgent_Mix.lua")

  assert_eq(#st.undo_blocks, 0, "no undo block created on validation error")
  assert_near(vox.vol, 10 ^ (-6.0 / 20.0), 1e-4, "track untouched")
  local receipt = read_file(dir .. "/reaagent_mix_receipt.json")
  assert_true(receipt and receipt:find('"ok": false', 1, true), "receipt failed")
end)

-- ---------------------------------------------------------------------------
-- 3. ReaAgent_VolEnv.lua tests
-- ---------------------------------------------------------------------------
run_test("volenv: idempotent REL mode preserves original fader across reruns", function()
  local dir = make_temp_dir("volenv")
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)
  local gtr = st:add_track({ name = "Guitars", vol_db = -5.5, selected = true })
  local bass = st:add_track({ name = "Bass", vol_db = -3.0, selected = false })

  local manifest_body = "Guitars\t0.0\t0.0\tREL\nGuitars\t10.0\t2.0\tREL\n"
  write_file(dir .. "/reaagent_volenv_manifest.tsv", manifest_body)
  dofile("scripts/ReaAgent_VolEnv.lua")

  assert_eq(gtr.selected, true, "selection restored (gtr)")
  assert_eq(bass.selected, false, "selection restored (bass)")
  assert_near(gtr.vol, 1.0, 1e-4, "D_VOL normalized to 0 dB")
  assert_eq(#gtr.vol_env.points, 2, "2 points written")
  local first_run_p1 = gtr.vol_env.points[1].value
  local first_run_p2 = gtr.vol_env.points[2].value

  -- Run exact same manifest a second time; points must be bit-identical
  write_file(dir .. "/reaagent_volenv_manifest.tsv", manifest_body)
  dofile("scripts/ReaAgent_VolEnv.lua")

  assert_near(gtr.vol_env.points[1].value, first_run_p1, 1e-6, "idempotent point 1")
  assert_near(gtr.vol_env.points[2].value, first_run_p2, 1e-6, "idempotent point 2")
end)

-- ---------------------------------------------------------------------------
-- 4. ReaAgent_Master.lua tests
-- ---------------------------------------------------------------------------
run_test("master: inserts ReaEQ before ReaLimit and applies ISP margin", function()
  local dir = make_temp_dir("master")
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)
  st:add_master_fx("Reference Meter", true)
  st:add_master_fx("VST: ReaLimit (Cockos)", true)

  write_file(dir .. "/reaagent_master_manifest.tsv", table.concat({
    "BYPASS_FX\tReference Meter\t1",
    "EQ\t1\t40\t-1.5\t0.7",
    "LIMIT\t-2.0\t-1.0\t1",
  }, "\n") .. "\n")

  dofile("scripts/ReaAgent_Master.lua")

  assert_eq(st.master.fx[1].enabled, false, "meter bypassed")
  assert_true(st.master.fx[2].name:find("ReaEQ", 1, true), "ReaEQ inserted before ReaLimit")
  assert_true(st.master.fx[3].name:find("ReaLimit", 1, true), "ReaLimit stays last")
  local receipt = read_file(dir .. "/reaagent_master_receipt.json")
  assert_true(receipt and receipt:find("-1.50 dB", 1, true), "ISP margin applied to ceiling (-1.0 - 0.5)")
  assert_true(receipt:find("isp_margin(-0.50dB)", 1, true), "ISP margin documented in receipt")
end)

-- ---------------------------------------------------------------------------
-- 5. ReaAgent_Export.lua tests
-- ---------------------------------------------------------------------------
run_test("export: deferred batch renders files, restores solos, guards overwrites", function()
  local dir = make_temp_dir("export")
  local out_dir = dir .. "/out"
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)
  local vox = st:add_track({ name = "Lead Vox", solo = 1 })
  local bass = st:add_track({ name = "Bass", solo = 0 })

  write_file(dir .. "/reaagent_export_manifest.tsv", table.concat({
    "# SAVE_BEFORE_EXPORT=1",
    "# ALLOW_OVERWRITE=0",
    "# DEFER_THRESHOLD=1",
    "MASTER\t-\t" .. out_dir .. "/master.wav",
    "STEM\tLead Vox\t" .. out_dir .. "/vox.wav",
    "STEM\tBass\t" .. out_dir .. "/bass.wav",
  }, "\n") .. "\n")

  dofile("scripts/ReaAgent_Export.lua")
  local running_receipt = read_file(dir .. "/reaagent_export_receipt.json")
  assert_true(running_receipt and running_receipt:find('"status": "running"', 1, true), "queued via defer")
  assert_eq(st.saved_count, 1, "saved before export")

  st:run_deferred()

  local done_receipt = read_file(dir .. "/reaagent_export_receipt.json")
  assert_true(done_receipt and done_receipt:find('"status": "done"', 1, true), "completed")
  assert_eq(vox.solo, 1, "original solo restored on vox")
  assert_eq(bass.solo, 0, "original solo restored on bass")
  assert_eq(st.project_info.RENDER_FILE, "/tmp/orig", "render settings restored")
  assert_eq(st.project_info.RENDER_FORMAT, "mp3l", "render format restored")
  assert_eq(st.project_info.RENDER_FORMAT2, "flac", "render format2 restored")

  -- Re-running without ALLOW_OVERWRITE=1 must fail pre-validation
  write_file(dir .. "/reaagent_export_manifest.tsv", "MASTER\t-\t" .. out_dir .. "/master.wav\n")
  dofile("scripts/ReaAgent_Export.lua")
  local blocked = read_file(dir .. "/reaagent_export_receipt.json")
  assert_true(blocked and blocked:find("Refusing to overwrite", 1, true), "overwrite guard triggered")

  -- Duplicate output path in same manifest must fail pre-validation
  write_file(dir .. "/reaagent_export_manifest.tsv",
    "MASTER\t-\t" .. out_dir .. "/dup.wav\nSTEM\tBass\t" .. out_dir .. "/dup.wav\n")
  dofile("scripts/ReaAgent_Export.lua")
  local dup_err = read_file(dir .. "/reaagent_export_receipt.json")
  assert_true(dup_err and dup_err:find("Duplicate output path", 1, true), "duplicate path rejected")
end)

-- ---------------------------------------------------------------------------
-- 6. ReaAgent_GrooveNudge.lua tests
-- ---------------------------------------------------------------------------
run_test("groove_nudge: pulls in-window MIDI notes toward anchors and clamps shift", function()
  local dir = make_temp_dir("groove")
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)

  local take = {
    is_midi = true,
    notes = {
      -- 0.960s -> anchor 1.000s (delta +40ms, strength 0.5 => +20ms -> 0.980s)
      { sel = false, muted = false, startppq = 0.960 * 960, endppq = 1.060 * 960, chan = 0, pitch = 36, vel = 100 },
      -- 2.500s -> outside 90ms window from all anchors -> untouched
      { sel = false, muted = false, startppq = 2.500 * 960, endppq = 2.600 * 960, chan = 0, pitch = 36, vel = 100 },
    },
  }
  st:add_track({ name = "Drums", items = { { take = take } } })

  write_file(dir .. "/reaagent_groove_nudge_manifest.tsv", table.concat({
    "# TRACK=Drums",
    "# STRENGTH=0.50",
    "# MAX_SHIFT_MS=45.0",
    "# WINDOW_MS=90.0",
    "1.000",
    "2.000",
  }, "\n") .. "\n")

  dofile("scripts/ReaAgent_GrooveNudge.lua")

  assert_near(take.notes[1].startppq / 960.0, 0.980, 1e-4, "note 1 nudged by +20ms")
  assert_near(take.notes[2].startppq / 960.0, 2.500, 1e-4, "note 2 untouched")
  local receipt = read_file(dir .. "/reaagent_groove_nudge_receipt.json")
  assert_true(receipt and receipt:find('"notes_nudged": 1', 1, true), "receipt reports 1 nudged note")
end)

-- ---------------------------------------------------------------------------
-- 7. ReaAgent_Inspect.lua & ReaAgent_ActivityLog.lua tests
-- ---------------------------------------------------------------------------
run_test("inspect + activity_log: inspect stays read-only and activity viewer formats log", function()
  local dir = make_temp_dir("inspect_log")
  local r, st = mock.new_env({ project_name = "DemoMix.rpp", bpm = 128.0 })
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)
  st:add_track({ name = "Kick", vol_db = -4.0, fx = { "VST: ReaEQ (Cockos)" } })
  st:add_master_fx("VST: ReaLimit (Cockos)", true)

  dofile("scripts/ReaAgent_Inspect.lua")
  local inspect_json = read_file(dir .. "/reaagent_inspect_receipt.json")
  assert_true(inspect_json and inspect_json:find('"bpm": 128', 1, true), "bpm captured")
  assert_true(inspect_json:find('"name": "Kick"', 1, true), "track captured")
  assert_eq(read_file(dir .. "/reaagent_activity.jsonl"), nil, "inspect does not clutter activity log")

  -- Perform a mix edit, then view activity log
  write_file(dir .. "/reaagent_mix_manifest.tsv", "VOL\tKick\t-2.5\n")
  dofile("scripts/ReaAgent_Mix.lua")
  dofile("scripts/ReaAgent_ActivityLog.lua")

  local console_out = table.concat(st.console, "")
  assert_true(console_out:find("DemoMix.rpp", 1, true), "console shows project name")
  assert_true(console_out:find("Kick VOL -4.00 -> -2.50 dB", 1, true), "console shows before/after diff")
end)

-- ---------------------------------------------------------------------------
-- 8. Adversarial regression tests
-- ---------------------------------------------------------------------------
run_test("adversarial: inspect preserves manifest_path, mix rejects inf/self-send, master handles LIMIT->EQ->LIMIT", function()
  local dir = make_temp_dir("adv")
  local r, st = mock.new_env()
  _G.reaper = r
  r.SetExtState("ReaAgent", "work_dir", dir)
  r.SetExtState("ReaAgent", "manifest_path", "/custom/override.tsv")
  st:add_track({ name = "Bass", vol_db = -3.0 })

  -- Inspect must NOT wipe manifest_path
  dofile("scripts/ReaAgent_Inspect.lua")
  assert_eq(r.GetExtState("ReaAgent", "manifest_path"), "/custom/override.tsv", "inspect preserves manifest_path")
  r.SetExtState("ReaAgent", "manifest_path", "")

  -- Mix must reject inf VOL and self-send
  write_file(dir .. "/reaagent_mix_manifest.tsv", "VOL\tBass\tinf\nSEND\tBass\tBass\t-6.0\n")
  dofile("scripts/ReaAgent_Mix.lua")
  local mix_r = read_file(dir .. "/reaagent_mix_receipt.json")
  assert_true(mix_r and mix_r:find('"ok": false', 1, true), "rejects inf and self-send")
  assert_true(mix_r:find("self-send", 1, true), "self-send error reported")

  -- Master LIMIT followed by EQ followed by LIMIT must not use stale lim_idx
  write_file(dir .. "/reaagent_master_manifest.tsv", "LIMIT\t-3.0\t-1.0\t0\nEQ\t1\t50\t-1.0\nLIMIT\t-2.0\t-0.5\t0\n")
  dofile("scripts/ReaAgent_Master.lua")
  local master_r = read_file(dir .. "/reaagent_master_receipt.json")
  assert_true(master_r and master_r:find('"ok": true', 1, true), "LIMIT->EQ->LIMIT succeeds")
  assert_true(master_r:find('"-0.50 dB"', 1, true), "second LIMIT updated ReaLimit after EQ insert")
end)

for _, d in ipairs(created_dirs) do
  os.execute('rm -rf "' .. d .. '"')
end

io.write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
