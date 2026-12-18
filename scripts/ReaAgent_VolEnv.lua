-- @noindex
-- ReaAgent_VolEnv.lua
-- Idempotent, Name/GUID-addressed volume envelope writer for REAPER.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local TOOL = "volenv"
local paths = core.resolve_paths(TOOL)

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

if #manifest.rows == 0 then
  local msg = "No envelope points found in manifest"
  core.consume_manifest(paths)
  core.write_receipt(paths, {
    tool = TOOL,
    ok = false,
    status = "failed",
    manifest_archive = paths.archive,
    errors = { msg },
    summary = "ERROR: " .. msg,
  })
  core.publish_status(TOOL, "ERROR: " .. msg, paths, manifest.directives)
  return
end

-- Pre-validate all rows and track lookups before touching REAPER state.
local track_index = core.build_track_index()
local order = {}
local by_key = {}
local mode_by_key = {}
local resolved_by_key = {}
local errors = {}

for _, row in ipairs(manifest.rows) do
  local c = row.cols
  local key = c[1] or ""
  local t_val = tonumber(c[2])
  local db_val = tonumber(c[3])
  local mode_flag = (c[4] and c[4] ~= "") and c[4]:upper() or "REL"

  if key == "" or not core.is_finite(t_val) or t_val < 0 or not core.is_finite(db_val) then
    errors[#errors + 1] = string.format("Line %d: Malformed manifest line (time must be >= 0, values finite): %s", row.line, row.raw)
  elseif mode_flag ~= "REL" and mode_flag ~= "ABS" then
    errors[#errors + 1] = string.format("Line %d: Invalid mode '%s' for track '%s' (expected REL or ABS)", row.line, mode_flag, key)
  else
    if not by_key[key] then
      local info, err = core.resolve_track(key, track_index)
      if err then
        errors[#errors + 1] = string.format("Line %d: %s", row.line, err)
      else
        by_key[key] = {}
        order[#order + 1] = key
        mode_by_key[key] = mode_flag
        resolved_by_key[key] = info
      end
    elseif mode_by_key[key] ~= mode_flag then
      errors[#errors + 1] = string.format("Line %d: Mixed REL/ABS modes on track '%s'", row.line, key)
    end
    if by_key[key] then
      by_key[key][#by_key[key] + 1] = { t_val, db_val }
    end
  end
end

if #errors > 0 then
  core.consume_manifest(paths)
  local summary = string.format("VolEnv pre-validation failed (%d error(s)): %s", #errors, errors[1])
  core.write_receipt(paths, {
    tool = TOOL,
    ok = false,
    status = "failed",
    manifest_archive = paths.archive,
    errors = errors,
    summary = summary,
  })
  core.publish_status(TOOL, summary, paths, manifest.directives)
  return
end

-- Save current track selection so action 40406 never leaves selection altered.
local saved_sel = {}
for _, rec in ipairs(track_index.all) do
  if reaper.IsTrackSelected(rec.tr) then
    saved_sel[#saved_sel + 1] = rec.tr
  end
end

local results = {}
local changes = {}

reaper.Undo_BeginBlock()

for _, key in ipairs(order) do
  local info = resolved_by_key[key]
  local tr = info.tr
  local mode = mode_by_key[key]

  local ok_ext, stored_str = reaper.GetSetMediaTrackInfo_String(tr, core.ORIG_VOL_EXT_KEY, "", false)
  local orig_vol_db = tonumber(stored_str)
  local env = reaper.GetTrackEnvelopeByName(tr, "Volume")

  if not ok_ext or orig_vol_db == nil then
    local cur_d_vol = reaper.GetMediaTrackInfo_Value(tr, "D_VOL") or 1.0
    if cur_d_vol <= 1e-9 then
      orig_vol_db = -60.0
    else
      orig_vol_db = core.lin_to_db(cur_d_vol)
    end
    reaper.GetSetMediaTrackInfo_String(tr, core.ORIG_VOL_EXT_KEY, string.format("%.6f", orig_vol_db), true)
  end

  if not env then
    reaper.SetOnlyTrackSelected(tr)
    reaper.Main_OnCommand(40406, 0)
    env = reaper.GetTrackEnvelopeByName(tr, "Volume")
  end

  if not env then
    errors[#errors + 1] = "Failed to obtain Volume envelope for track '" .. info.name .. "'"
  else
    local act_val = 1
    if reaper.GetEnvelopeStateChunk and reaper.SetEnvelopeStateChunk then
      local ok_ch, chunk = reaper.GetEnvelopeStateChunk(env, "", false)
      if ok_ch and chunk then
        local updated, nrep = chunk:gsub("\nACT 0", "\nACT 1")
        if nrep > 0 then
          reaper.SetEnvelopeStateChunk(env, updated, true)
        end
        local m_act = (nrep > 0 and updated or chunk):match("\nACT (%d+)")
        if m_act then act_val = tonumber(m_act) or 1 end
      end
    end

    local cur_after = reaper.GetMediaTrackInfo_Value(tr, "D_VOL") or 1.0
    if math.abs(cur_after - 1.0) > 1e-4 then
      reaper.SetMediaTrackInfo_Value(tr, "D_VOL", 1.0)
      cur_after = 1.0
    end
    local d_vol_after_db = core.round(core.lin_to_db(cur_after), 3)

    local base_db = (mode == "REL") and orig_vol_db or 0.0
    reaper.DeleteEnvelopePointRange(env, -1, 1e9)
    local scaling_mode = reaper.GetEnvelopeScalingMode(env)
    local pts = by_key[key]
    local min_db, max_db = 1e9, -1e9

    for _, pt in ipairs(pts) do
      local target_db = core.clamp(pt[2] + base_db, -60.0, 12.0)
      if target_db < min_db then min_db = target_db end
      if target_db > max_db then max_db = target_db end
      local lin = core.db_to_lin(target_db)
      local val = (scaling_mode ~= 0) and reaper.ScaleToEnvelopeMode(scaling_mode, lin) or lin
      reaper.InsertEnvelopePoint(env, pt[1], val, 0, 0, false, true)
    end
    reaper.Envelope_SortPoints(env)

    results[#results + 1] = core.object({
      key = key,
      track = info.name,
      guid = info.guid,
      mode = mode,
      orig_vol_db = core.round(orig_vol_db, 3),
      d_vol_after_db = d_vol_after_db,
      scaling_mode = scaling_mode,
      act = act_val,
      n_points = #pts,
      min_db = core.round(min_db, 2),
      max_db = core.round(max_db, 2),
    })
    changes[#changes + 1] = string.format(
      "%s VolEnv (%s, %d pts, %.2f..%.2f dB, anchor=%.2f dB)",
      info.name, mode, #pts, min_db, max_db, orig_vol_db
    )
  end
end

-- Restore exact prior track selection.
for _, rec in ipairs(track_index.all) do
  reaper.SetTrackSelected(rec.tr, false)
end
for _, tr in ipairs(saved_sel) do
  reaper.SetTrackSelected(tr, true)
end

core.consume_manifest(paths)
reaper.UpdateArrange()
reaper.Undo_EndBlock("ReaAgent: Apply Scaled Volume Envelopes", -1)

local all_ok = (#errors == 0)
local summary = string.format("VolEnv %s (%d tracks)", all_ok and "OK" or "FAILED", #results)
core.write_receipt(paths, {
  tool = TOOL,
  ok = all_ok,
  status = all_ok and "done" or "failed",
  manifest_archive = paths.archive,
  errors = errors,
  results = results,
  changes = changes,
  summary = summary,
})
core.publish_status(TOOL, summary, paths, manifest.directives)
