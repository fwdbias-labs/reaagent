-- @noindex
-- ReaAgent_Master.lua
-- Idempotent Master bus configurator for REAPER (BYPASS_FX, EQ, LIMIT).
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local TOOL = "master"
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

-- Pre-validate all rows before modifying Master bus.
local plan = {}
local errors = {}

for _, row in ipairs(manifest.rows) do
  local c = row.cols
  local op = (c[1] or ""):upper()
  if op == "BYPASS_FX" then
    local sub = c[2] or ""
    local flag = tonumber(c[3] or "1")
    if sub == "" or (flag ~= 0 and flag ~= 1) then
      errors[#errors + 1] = string.format("Line %d: Invalid BYPASS_FX line: %s", row.line, row.raw)
    else
      plan[#plan + 1] = { op = op, substr = sub, bypass = (flag == 1) }
    end
  elseif op == "EQ" then
    local band = tonumber(c[2])
    local freq = tonumber(c[3])
    local gain = tonumber(c[4])
    local bw = (c[5] and c[5] ~= "") and tonumber(c[5]) or nil
    if not core.is_finite(band) or band < 1 or math.floor(band) ~= band
      or not core.is_finite(freq) or freq <= 0
      or not core.is_finite(gain) or gain < -60.0 or gain > 24.0
      or (c[5] and c[5] ~= "" and (not core.is_finite(bw) or bw <= 0)) then
      errors[#errors + 1] = string.format("Line %d: Invalid EQ line: %s", row.line, row.raw)
    else
      plan[#plan + 1] = { op = op, band = band, freq = freq, gain = gain, bw = bw }
    end
  elseif op == "LIMIT" then
    local thresh = tonumber(c[2])
    local ceil = tonumber(c[3])
    local tp = tonumber(c[4] or "1")
    if not core.is_finite(thresh) or thresh < -60.0 or thresh > 0.0
      or not core.is_finite(ceil) or ceil < -60.0 or ceil > 0.0
      or (tp ~= 0 and tp ~= 1) then
      errors[#errors + 1] = string.format("Line %d: Invalid LIMIT line: %s", row.line, row.raw)
    else
      plan[#plan + 1] = { op = op, thresh = thresh, ceil = ceil, true_peak = (tp == 1) }
    end
  else
    errors[#errors + 1] = string.format("Line %d: Unknown op: %s", row.line, op)
  end
end

if #errors > 0 then
  core.consume_manifest(paths)
  local summary = string.format("Master chain pre-validation failed (%d error(s)): %s", #errors, errors[1])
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
local master = reaper.GetMasterTrack(0)

for _, step in ipairs(plan) do
  if step.op == "BYPASS_FX" then
    local idx, fn = core.find_fx(master, step.substr)
    if idx >= 0 then
      local before_enabled = reaper.TrackFX_GetEnabled and reaper.TrackFX_GetEnabled(master, idx) or nil
      local after_enabled = not step.bypass
      reaper.TrackFX_SetEnabled(master, idx, after_enabled)
      results[#results + 1] = core.object({
        op = "BYPASS_FX",
        fx = fn,
        before_enabled = before_enabled,
        after_enabled = after_enabled,
        status = step.bypass and "bypassed" or "enabled",
      })
      changes[#changes + 1] = string.format("Master %s %s", fn, step.bypass and "bypassed" or "enabled")
    else
      results[#results + 1] = core.object({
        op = "BYPASS_FX",
        fx = step.substr,
        status = "not_present_skipped",
      })
    end

  elseif step.op == "EQ" then
    local eq_idx = core.find_fx(master, "ReaEQ")
    if eq_idx < 0 then
      local cur_lim = core.find_fx(master, "ReaLimit")
      if cur_lim >= 0 then
        eq_idx = reaper.TrackFX_AddByName(master, "VST: ReaEQ (Cockos)", false, -1000 - cur_lim)
      else
        eq_idx = reaper.TrackFX_AddByName(master, "VST: ReaEQ (Cockos)", false, -1)
      end
    end
    if eq_idx < 0 then
      errors[#errors + 1] = "Failed to add VST: ReaEQ (Cockos) to Master"
    else
      reaper.TrackFX_SetEnabled(master, eq_idx, true)
      local p_freq, p_gain, p_bw = core.find_reaeq_band_params(master, eq_idx, step.band)
      if p_freq == nil or p_gain == nil then
        errors[#errors + 1] = string.format("Master ReaEQ band %d not available (fx[%d])", step.band, eq_idx)
      else
        local _, fmt_f = core.set_param_target(master, eq_idx, p_freq, step.freq)
        local _, fmt_g = core.set_param_target(master, eq_idx, p_gain, step.gain)
        local rec = {
          op = "EQ",
          fx = "VST: ReaEQ (Cockos)",
          band = step.band,
          freq = fmt_f,
          gain = fmt_g,
        }
        local detail = string.format("Master EQ band %d freq=%s gain=%s", step.band, fmt_f, fmt_g)
        if step.bw and p_bw ~= nil then
          local _, fmt_b = core.set_param_target(master, eq_idx, p_bw, step.bw)
          rec.bw = fmt_b
          detail = detail .. " bw=" .. fmt_b
        end
        results[#results + 1] = core.object(rec)
        changes[#changes + 1] = detail
      end
    end

  elseif step.op == "LIMIT" then
    local lim_idx = core.find_fx(master, "ReaLimit")
    if lim_idx < 0 then
      lim_idx = reaper.TrackFX_AddByName(master, "VST: ReaLimit (Cockos)", false, -1)
    end
    if lim_idx < 0 then
      errors[#errors + 1] = "Failed to add VST: ReaLimit (Cockos) to Master"
    else
      reaper.TrackFX_SetEnabled(master, lim_idx, true)
      local n_params = reaper.TrackFX_GetNumParams(master, lim_idx)
      local has_tp_param = false
      for p = 0, n_params - 1 do
        local _, pname = reaper.TrackFX_GetParamName(master, lim_idx, p, "")
        local low = pname:lower()
        if low:find("true peak", 1, true) or low:find("true_peak", 1, true) then
          has_tp_param = true
          break
        end
      end
      local effective_ceil = (step.true_peak and not has_tp_param) and (step.ceil - 0.50) or step.ceil
      local r_th, r_ce = "", ""
      local r_tp = (step.true_peak and not has_tp_param) and "isp_margin(-0.50dB)" or "off"
      for p = 0, n_params - 1 do
        local _, pname = reaper.TrackFX_GetParamName(master, lim_idx, p, "")
        local low = pname:lower()
        if low:find("thresh", 1, true) then
          _, r_th = core.set_param_target(master, lim_idx, p, step.thresh)
        elseif low:find("ceil", 1, true) then
          _, r_ce = core.set_param_target(master, lim_idx, p, effective_ceil)
        elseif low:find("true peak", 1, true) or low:find("true_peak", 1, true) then
          reaper.TrackFX_SetParamNormalized(master, lim_idx, p, step.true_peak and 1.0 or 0.0)
          _, r_tp = reaper.TrackFX_GetFormattedParamValue(master, lim_idx, p, "")
        end
      end
      results[#results + 1] = core.object({
        op = "LIMIT",
        fx = "VST: ReaLimit (Cockos)",
        threshold = r_th,
        ceiling = r_ce,
        true_peak = r_tp,
      })
      changes[#changes + 1] = string.format("Master ReaLimit thresh=%s ceil=%s tp=%s", r_th, r_ce, r_tp)
    end
  end
end

core.consume_manifest(paths)
reaper.UpdateArrange()
reaper.Undo_EndBlock("ReaAgent: Master Chain", -1)

local all_ok = (#errors == 0)
local summary = all_ok
  and string.format("Master chain OK (%d ops)", #results)
  or string.format("Master chain FAILED (%d ops, %d error(s)): %s", #results, #errors, errors[1])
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
