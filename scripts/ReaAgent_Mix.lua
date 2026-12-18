-- @noindex
-- ReaAgent_Mix.lua
-- Applies declarative mix changes (VOL, PAN, MUTE, ADD_FX, ADD_FX_NEW, EQ, SEND)
-- from a TSV manifest in a single REAPER Undo block, then writes a JSON receipt
-- and appends a before/after summary to the ReaAgent activity log.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local TOOL = "mix"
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
  local msg = "No operations found in manifest"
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

-- Pre-validate all operations and track targets before modifying REAPER state.
local track_index = core.build_track_index()
local plan = {}
local errors = {}

for _, row in ipairs(manifest.rows) do
  local c = row.cols
  local op = (c[1] or ""):upper()
  local target = c[2] or ""
  local info, err = core.resolve_track(target, track_index)

  if err then
    errors[#errors + 1] = string.format("Line %d: %s", row.line, err)
  elseif op == "VOL" then
    local db = tonumber(c[3])
    if not core.is_finite(db) or db < -150.0 or db > 24.0 then
      errors[#errors + 1] = string.format("Line %d: Invalid VOL dB (-150..24): %s", row.line, tostring(c[3]))
    else
      plan[#plan + 1] = { op = op, info = info, db = db }
    end
  elseif op == "PAN" then
    local pan = tonumber(c[3])
    if not core.is_finite(pan) or pan < -1.0 or pan > 1.0 then
      errors[#errors + 1] = string.format("Line %d: Invalid PAN (-1..1): %s", row.line, tostring(c[3]))
    else
      plan[#plan + 1] = { op = op, info = info, pan = pan }
    end
  elseif op == "MUTE" then
    local m = tonumber(c[3])
    if m ~= 0 and m ~= 1 then
      errors[#errors + 1] = string.format("Line %d: Invalid MUTE (0|1): %s", row.line, tostring(c[3]))
    else
      plan[#plan + 1] = { op = op, info = info, mute = m }
    end
  elseif op == "ADD_FX" or op == "ADD_FX_NEW" then
    local fx_name = c[3] or ""
    if fx_name == "" then
      errors[#errors + 1] = string.format("Line %d: Missing FX_NAME for %s", row.line, op)
    else
      plan[#plan + 1] = { op = op, info = info, fx_name = fx_name }
    end
  elseif op == "EQ" then
    local inst = tonumber(c[3] or "-1")
    local band = tonumber(c[4])
    local freq = tonumber(c[5])
    local gain = tonumber(c[6])
    local bw = (c[7] and c[7] ~= "") and tonumber(c[7]) or nil
    if not core.is_finite(inst) or inst == 0 or math.floor(inst) ~= inst
      or not core.is_finite(band) or band < 1 or math.floor(band) ~= band
      or not core.is_finite(freq) or freq <= 0
      or not core.is_finite(gain) or gain < -60.0 or gain > 24.0
      or (c[7] and c[7] ~= "" and (not core.is_finite(bw) or bw <= 0)) then
      errors[#errors + 1] = string.format("Line %d: Invalid EQ line: %s", row.line, row.raw)
    else
      plan[#plan + 1] = { op = op, info = info, inst = inst, band = band, freq = freq, gain = gain, bw = bw }
    end
  elseif op == "SEND" then
    local dst_info, dst_err = core.resolve_track(c[3] or "", track_index)
    local db = tonumber(c[4])
    if dst_err then
      errors[#errors + 1] = string.format("Line %d: %s", row.line, dst_err)
    elseif info.guid == dst_info.guid then
      errors[#errors + 1] = string.format("Line %d: Cannot create self-send on track '%s'", row.line, info.name)
    elseif not core.is_finite(db) or db < -150.0 or db > 24.0 then
      errors[#errors + 1] = string.format("Line %d: Invalid SEND dB (-150..24): %s", row.line, tostring(c[4]))
    else
      plan[#plan + 1] = { op = op, info = info, dst_info = dst_info, db = db }
    end
  else
    errors[#errors + 1] = string.format("Line %d: Unknown op: %s", row.line, op)
  end
end

if #errors > 0 then
  core.consume_manifest(paths)
  local summary = string.format("Mix manifest pre-validation failed (%d error(s)): %s", #errors, errors[1])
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

local results = {}
local changes = {}

reaper.Undo_BeginBlock()

for _, step in ipairs(plan) do
  local info = step.info
  if step.op == "VOL" then
    local before_db = core.round(core.lin_to_db(reaper.GetMediaTrackInfo_Value(info.tr, "D_VOL")), 2)
    reaper.SetMediaTrackInfo_Value(info.tr, "D_VOL", core.db_to_lin(step.db))
    local _, cached_orig = reaper.GetSetMediaTrackInfo_String(info.tr, core.ORIG_VOL_EXT_KEY, "", false)
    local updated_anchor = false
    if cached_orig and cached_orig ~= "" then
      reaper.GetSetMediaTrackInfo_String(info.tr, core.ORIG_VOL_EXT_KEY, string.format("%.6f", step.db), true)
      updated_anchor = true
    end
    local after_db = core.round(step.db, 2)
    results[#results + 1] = core.object({
      op = "VOL",
      track = info.name,
      guid = info.guid,
      before_db = before_db,
      after_db = after_db,
      updated_vol_anchor = updated_anchor,
    })
    changes[#changes + 1] = string.format("%s VOL %.2f -> %.2f dB", info.name, before_db, after_db)

  elseif step.op == "PAN" then
    local before_pan = core.round(reaper.GetMediaTrackInfo_Value(info.tr, "D_PAN") or 0.0, 3)
    reaper.SetMediaTrackInfo_Value(info.tr, "D_PAN", step.pan)
    local after_pan = core.round(step.pan, 3)
    results[#results + 1] = core.object({
      op = "PAN",
      track = info.name,
      guid = info.guid,
      before_pan = before_pan,
      after_pan = after_pan,
    })
    changes[#changes + 1] = string.format("%s PAN %.3f -> %.3f", info.name, before_pan, after_pan)

  elseif step.op == "MUTE" then
    local before_mute = (reaper.GetMediaTrackInfo_Value(info.tr, "B_MUTE") or 0) ~= 0
    local after_mute = (step.mute == 1)
    reaper.SetMediaTrackInfo_Value(info.tr, "B_MUTE", step.mute)
    results[#results + 1] = core.object({
      op = "MUTE",
      track = info.name,
      guid = info.guid,
      before_muted = before_mute,
      after_muted = after_mute,
    })
    changes[#changes + 1] = string.format("%s MUTE %s -> %s", info.name, before_mute and "muted" or "unmuted", after_mute and "muted" or "unmuted")

  elseif step.op == "ADD_FX" or step.op == "ADD_FX_NEW" then
    local idx = -1
    local created = false
    if step.op == "ADD_FX" then
      idx = core.find_fx(info.tr, step.fx_name)
    end
    if idx < 0 then
      idx = reaper.TrackFX_AddByName(info.tr, step.fx_name, false, -1)
      created = (idx >= 0)
    end
    if idx < 0 then
      errors[#errors + 1] = "Failed to add FX '" .. step.fx_name .. "' on " .. info.name
    else
      local _, fn = reaper.TrackFX_GetFXName(info.tr, idx, "")
      results[#results + 1] = core.object({
        op = step.op,
        track = info.name,
        guid = info.guid,
        fx_index = idx,
        fx_name = fn,
        created = created,
      })
      changes[#changes + 1] = string.format("%s %s fx[%d]=%s (%s)", info.name, step.op, idx, fn, created and "added" or "existing")
    end

  elseif step.op == "EQ" then
    local fx_idx = core.find_fx_instance(info.tr, "ReaEQ", step.inst)
    if fx_idx < 0 then
      fx_idx = reaper.TrackFX_AddByName(info.tr, "VST: ReaEQ (Cockos)", false, -1)
    end
    if fx_idx < 0 then
      errors[#errors + 1] = "Failed to find/add ReaEQ on " .. info.name
    else
      local p_freq, p_gain, p_bw = core.find_reaeq_band_params(info.tr, fx_idx, step.band)
      if p_freq == nil or p_gain == nil then
        errors[#errors + 1] = string.format("ReaEQ band %d not available on %s (fx[%d])", step.band, info.name, fx_idx)
      else
        local _, fmt_f = core.set_param_target(info.tr, fx_idx, p_freq, step.freq)
        local _, fmt_g = core.set_param_target(info.tr, fx_idx, p_gain, step.gain)
        local rec = {
          op = "EQ",
          track = info.name,
          guid = info.guid,
          fx_index = fx_idx,
          band = step.band,
          freq = fmt_f,
          gain = fmt_g,
        }
        local detail = string.format("%s EQ band %d freq=%s gain=%s", info.name, step.band, fmt_f, fmt_g)
        if step.bw and p_bw ~= nil then
          local _, fmt_b = core.set_param_target(info.tr, fx_idx, p_bw, step.bw)
          rec.bw = fmt_b
          detail = detail .. " bw=" .. fmt_b
        end
        results[#results + 1] = core.object(rec)
        changes[#changes + 1] = detail
      end
    end

  elseif step.op == "SEND" then
    local dst = step.dst_info
    local n_sends = reaper.GetTrackNumSends(info.tr, 0)
    local send_idx = -1
    local created = false
    local before_db = nil
    for s = 0, n_sends - 1 do
      local dest = reaper.GetTrackSendInfo_Value(info.tr, 0, s, "P_DESTTRACK")
      if dest == dst.tr then
        send_idx = s
        before_db = core.round(core.lin_to_db(reaper.GetTrackSendInfo_Value(info.tr, 0, s, "D_VOL")), 2)
        break
      end
    end
    if send_idx < 0 then
      send_idx = reaper.CreateTrackSend(info.tr, dst.tr)
      created = (send_idx >= 0)
    end
    if send_idx < 0 then
      errors[#errors + 1] = "Failed to create send " .. info.name .. " -> " .. dst.name
    else
      reaper.SetTrackSendInfo_Value(info.tr, 0, send_idx, "D_VOL", core.db_to_lin(step.db))
      local after_db = core.round(step.db, 2)
      results[#results + 1] = core.object({
        op = "SEND",
        track = info.name,
        guid = info.guid,
        dest_track = dst.name,
        dest_guid = dst.guid,
        send_index = send_idx,
        created = created,
        before_db = before_db,
        after_db = after_db,
      })
      if created then
        changes[#changes + 1] = string.format("%s SEND -> %s created at %.2f dB", info.name, dst.name, after_db)
      else
        changes[#changes + 1] = string.format("%s SEND -> %s %.2f -> %.2f dB", info.name, dst.name, before_db, after_db)
      end
    end
  end
end

core.consume_manifest(paths)
reaper.UpdateArrange()
reaper.Undo_EndBlock("ReaAgent: Apply Mix Manifest", -1)

local all_ok = (#errors == 0)
local summary = all_ok
  and string.format("Mix manifest OK (%d ops)", #results)
  or string.format("Mix manifest FAILED (%d ops, %d error(s)): %s", #results, #errors, errors[1])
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
