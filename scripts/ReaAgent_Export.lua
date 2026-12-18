-- @noindex
-- ReaAgent_Export.lua
-- Headless Master and Solo-Stem WAV batch renderer for REAPER.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local TOOL = "export"
local paths = core.resolve_paths(TOOL)

if reaper.GetExtState and reaper.GetExtState(core.EXTSTATE_SECTION, "export_running") == "1" then
  local msg = "Batch export already running; wait for status=done before starting another batch"
  core.publish_status(TOOL, "ERROR: " .. msg, paths, nil)
  return
end

local manifest, load_err = core.load_manifest(paths)
if not manifest then
  local summary = "ERROR: " .. load_err
  core.write_receipt(paths, {
    tool = TOOL,
    ok = false,
    status = "failed",
    errors = { load_err },
    summary = summary,
  })
  core.publish_status(TOOL, summary, paths, nil)
  return
end

local d = manifest.directives
local save_before_export = (d.SAVE_BEFORE_EXPORT ~= "0")
local allow_overwrite = (d.ALLOW_OVERWRITE == "1")
local defer_threshold = tonumber(d.DEFER_THRESHOLD) or 3

local jobs = {}
local errors = {}

for _, row in ipairs(manifest.rows) do
  local c = row.cols
  local kind = (c[1] or ""):upper()
  local target = c[2] or ""
  local out_path = c[3] or ""
  if (kind ~= "MASTER" and kind ~= "STEM") or out_path == "" then
    errors[#errors + 1] = string.format("Line %d: Malformed manifest line: %s", row.line, row.raw)
  else
    jobs[#jobs + 1] = { kind = kind, target = target, out_path = out_path, line = row.line }
  end
end

if #jobs == 0 then
  errors[#errors + 1] = "No MASTER or STEM jobs found in manifest"
end

-- Pre-validate all tracks, WAV extension, duplicates, and overwrite safety before touching REAPER state.
local track_index = core.build_track_index()
local resolved_jobs = {}
local seen_paths = {}

for _, j in ipairs(jobs) do
  local norm_path = j.out_path:lower()
  if not norm_path:match("%.wav$") then
    errors[#errors + 1] = string.format("Line %d: Export output path must end with .wav: %s", j.line, j.out_path)
  elseif seen_paths[norm_path] then
    errors[#errors + 1] = string.format("Line %d: Duplicate output path in manifest: %s", j.line, j.out_path)
  else
    seen_paths[norm_path] = true
  end
  if not allow_overwrite and core.file_size(j.out_path) ~= nil then
    errors[#errors + 1] = "Refusing to overwrite existing file (set # ALLOW_OVERWRITE=1 to override): " .. j.out_path
  end
  if j.kind == "STEM" then
    local tr_info, err = core.resolve_track(j.target, track_index)
    if err then
      errors[#errors + 1] = string.format("Line %d: %s", j.line, err)
    else
      resolved_jobs[#resolved_jobs + 1] = {
        kind = "STEM",
        track = tr_info.name,
        guid = tr_info.guid,
        tr = tr_info.tr,
        out_path = j.out_path,
      }
    end
  else
    resolved_jobs[#resolved_jobs + 1] = {
      kind = "MASTER",
      track = "MASTER",
      guid = "",
      tr = nil,
      out_path = j.out_path,
    }
  end
end

if #errors > 0 then
  core.consume_manifest(paths)
  local summary = "Batch export pre-validation failed: " .. errors[1]
  core.write_receipt(paths, {
    tool = TOOL,
    ok = false,
    status = "failed",
    manifest_archive = paths.archive,
    errors = errors,
    meta = { completed = 0, total = #jobs, saved_before_export = false },
    summary = summary,
  })
  core.publish_status(TOOL, summary, paths, d)
  return
end

-- Consume manifest immediately once validated so deferred runs cannot delete newer manifests.
core.consume_manifest(paths)

-- Bring all media online before rendering.
reaper.Main_OnCommand(40101, 0)

-- Snapshot and clear all track solos.
local orig_solos = {}
for _, rec in ipairs(track_index.all) do
  local s = reaper.GetMediaTrackInfo_Value(rec.tr, "I_SOLO")
  orig_solos[rec.tr] = s
  if s ~= 0 then
    reaper.SetMediaTrackInfo_Value(rec.tr, "I_SOLO", 0)
  end
end

-- Save original render settings (including format) so they are restored after the batch.
local _, orig_render_file = reaper.GetSetProjectInfo_String(0, "RENDER_FILE", "", false)
local _, orig_render_pat = reaper.GetSetProjectInfo_String(0, "RENDER_PATTERN", "", false)
local _, orig_render_fmt = reaper.GetSetProjectInfo_String(0, "RENDER_FORMAT", "", false)
local _, orig_render_fmt2 = reaper.GetSetProjectInfo_String(0, "RENDER_FORMAT2", "", false)
local orig_render_settings = reaper.GetSetProjectInfo(0, "RENDER_SETTINGS", 0, false)
local orig_render_bounds = reaper.GetSetProjectInfo(0, "RENDER_BOUNDSFLAG", 0, false)
local orig_render_addproj = reaper.GetSetProjectInfo(0, "RENDER_ADDTOPROJ", 0, false)

local function is_wav_format(fmt)
  if type(fmt) ~= "string" or fmt == "" then return false end
  -- REAPER stores WAV format as literal "evaw" or base64 starting with "ZXZhdw"
  return fmt:sub(1, 4) == "evaw" or fmt:sub(1, 6) == "ZXZhdw"
end

local did_save = false
if save_before_export then
  reaper.Main_SaveProject(0, false)
  did_save = true
end

local results = {}
local changes = {}

local function render_to_wav(out_path)
  local dir, stem = core.split_dir_stem(out_path)
  core.ensure_dir(dir)
  if allow_overwrite and core.file_size(out_path) ~= nil then
    os.remove(out_path)
  end
  reaper.GetSetProjectInfo_String(0, "RENDER_FILE", dir, true)
  reaper.GetSetProjectInfo_String(0, "RENDER_PATTERN", stem, true)
  if not is_wav_format(orig_render_fmt) then
    reaper.GetSetProjectInfo_String(0, "RENDER_FORMAT", "evaw", true)
  end
  reaper.GetSetProjectInfo_String(0, "RENDER_FORMAT2", "", true)
  reaper.GetSetProjectInfo(0, "RENDER_SETTINGS", 0, true)   -- 0 = Master mix
  reaper.GetSetProjectInfo(0, "RENDER_BOUNDSFLAG", 1, true) -- 1 = Entire project
  reaper.GetSetProjectInfo(0, "RENDER_ADDTOPROJ", 0, true)  -- 0 = Do not add to project
  reaper.Main_OnCommand(42230, 0)                           -- Render with auto-close dialog
  local sz = core.file_size(out_path)
  return (sz ~= nil and sz > 44), (sz or 0)
end

local function finish_batch()
  reaper.GetSetProjectInfo_String(0, "RENDER_FILE", orig_render_file, true)
  reaper.GetSetProjectInfo_String(0, "RENDER_PATTERN", orig_render_pat, true)
  reaper.GetSetProjectInfo_String(0, "RENDER_FORMAT", orig_render_fmt, true)
  reaper.GetSetProjectInfo_String(0, "RENDER_FORMAT2", orig_render_fmt2, true)
  reaper.GetSetProjectInfo(0, "RENDER_SETTINGS", orig_render_settings, true)
  reaper.GetSetProjectInfo(0, "RENDER_BOUNDSFLAG", orig_render_bounds, true)
  reaper.GetSetProjectInfo(0, "RENDER_ADDTOPROJ", orig_render_addproj, true)
  for _, rec in ipairs(track_index.all) do
    reaper.SetMediaTrackInfo_Value(rec.tr, "I_SOLO", orig_solos[rec.tr] or 0)
  end
  if reaper.SetExtState then
    reaper.SetExtState(core.EXTSTATE_SECTION, "export_running", "", false)
  end

  local all_ok = (#errors == 0)
  local ok_count = 0
  for _, r in ipairs(results) do
    if r.ok then ok_count = ok_count + 1 end
  end
  local summary = string.format("Batch export %s (%d/%d files)", all_ok and "OK" or "FAILED", ok_count, #resolved_jobs)
  core.write_receipt(paths, {
    tool = TOOL,
    ok = all_ok,
    status = all_ok and "done" or "failed",
    manifest_archive = paths.archive,
    errors = errors,
    results = results,
    changes = changes,
    meta = {
      completed = #results,
      total = #resolved_jobs,
      saved_before_export = did_save,
    },
    summary = summary,
  })
  core.publish_status(TOOL, summary, paths, d)
end

local function run_one_job(i)
  local job = resolved_jobs[i]
  if job.kind == "STEM" then
    reaper.SetMediaTrackInfo_Value(job.tr, "I_SOLO", 1)
  end
  local ok_wav, bytes = render_to_wav(job.out_path)
  if job.kind == "STEM" then
    reaper.SetMediaTrackInfo_Value(job.tr, "I_SOLO", 0)
  end
  if not ok_wav then
    errors[#errors + 1] = "Render failed or produced empty WAV for " .. job.track .. ": " .. job.out_path
  end
  results[#results + 1] = core.object({
    kind = job.kind,
    track = job.track,
    guid = job.guid,
    path = job.out_path,
    bytes = bytes,
    ok = ok_wav,
  })
  changes[#changes + 1] = string.format("%s %s -> %s (%d bytes)", job.kind, job.track, job.out_path, bytes)
end

if #resolved_jobs <= defer_threshold then
  for i = 1, #resolved_jobs do
    run_one_job(i)
  end
  finish_batch()
else
  if reaper.SetExtState then
    reaper.SetExtState(core.EXTSTATE_SECTION, "export_running", "1", false)
  end
  local next_idx = 1
  local queued_summary = string.format("Batch export QUEUED (%d files via defer; poll %s for status=done)", #resolved_jobs, paths.receipt)
  core.write_receipt(paths, {
    tool = TOOL,
    ok = true,
    status = "running",
    manifest_archive = paths.archive,
    errors = errors,
    results = results,
    meta = {
      completed = 0,
      total = #resolved_jobs,
      saved_before_export = did_save,
    },
    summary = queued_summary,
  }, { skip_activity_log = true })
  core.publish_status(TOOL, queued_summary, paths, d)

  local function step_defer()
    if next_idx <= #resolved_jobs then
      run_one_job(next_idx)
      next_idx = next_idx + 1
      core.write_receipt(paths, {
        tool = TOOL,
        ok = (#errors == 0),
        status = "running",
        manifest_archive = paths.archive,
        errors = errors,
        results = results,
        meta = {
          completed = #results,
          total = #resolved_jobs,
          saved_before_export = did_save,
        },
      }, { skip_activity_log = true })
      reaper.defer(step_defer)
    else
      finish_batch()
    end
  end
  reaper.defer(step_defer)
end
