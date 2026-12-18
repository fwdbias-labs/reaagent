-- @noindex
-- ReaAgent_GrooveNudge.lua
-- Headless MIDI timing nudger for REAPER.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local TOOL = "groove_nudge"
local paths = core.resolve_paths(TOOL)

local cfg = {
  strength = 0.60,
  max_shift_ms = 45.0,
  window_ms = 90.0,
  anchor_count = 0,
}

local manifest, load_err = core.load_manifest(paths)
if not manifest then
  local summary = "ERROR: " .. load_err
  core.write_receipt(paths, {
    tool = TOOL,
    ok = false,
    status = "failed",
    errors = { load_err },
    meta = cfg,
    summary = summary,
  })
  core.publish_status(TOOL, summary, paths, nil)
  return
end

local d = manifest.directives
local dl = manifest.directives_list
if d.STRENGTH then cfg.strength = core.clamp(tonumber(d.STRENGTH) or 0.60, 0.0, 1.0) end
if d.MAX_SHIFT_MS then cfg.max_shift_ms = core.clamp(tonumber(d.MAX_SHIFT_MS) or 45.0, 1.0, 200.0) end
if d.WINDOW_MS then cfg.window_ms = core.clamp(tonumber(d.WINDOW_MS) or 90.0, 5.0, 300.0) end

local target_keys = dl.TRACK or {}
local anchors = {}
local errors = {}

for _, row in ipairs(manifest.rows) do
  local num = tonumber((row.cols[1] or ""):match("^([%-+]?%d+%.?%d*)"))
  if core.is_finite(num) and num >= 0.0 then
    anchors[#anchors + 1] = num
  else
    errors[#errors + 1] = string.format("Line %d: Invalid anchor timestamp: %s", row.line, row.raw)
  end
end

table.sort(anchors)
cfg.anchor_count = #anchors

if #target_keys == 0 then
  errors[#errors + 1] = "No # TRACK=<name_or_guid> directives found in manifest"
end
if #anchors == 0 then
  errors[#errors + 1] = "No anchor timestamps found in manifest"
end

local track_index = core.build_track_index()
local resolved = {}
local seen_guids = {}
for _, key in ipairs(target_keys) do
  local info, err = core.resolve_track(key, track_index)
  if err then
    errors[#errors + 1] = err
  elseif not seen_guids[info.guid] then
    seen_guids[info.guid] = true
    resolved[#resolved + 1] = info
  end
end

if #errors > 0 then
  core.consume_manifest(paths)
  local summary = "Groove nudge pre-validation failed: " .. errors[1]
  core.write_receipt(paths, {
    tool = TOOL,
    ok = false,
    status = "failed",
    manifest_archive = paths.archive,
    errors = errors,
    meta = cfg,
    summary = summary,
  })
  core.publish_status(TOOL, summary, paths, d)
  return
end

local function nearest_anchor(sorted_anchors, t)
  local lo, hi = 1, #sorted_anchors
  if hi == 0 then return nil, 1e9 end
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if sorted_anchors[mid] < t then
      lo = mid + 1
    else
      hi = mid
    end
  end
  local best_a = sorted_anchors[lo]
  local best_d = math.abs(best_a - t)
  if lo > 1 then
    local prev_a = sorted_anchors[lo - 1]
    local prev_d = math.abs(prev_a - t)
    if prev_d < best_d then
      best_a = prev_a
      best_d = prev_d
    end
  end
  return best_a, best_d
end

local window_sec = cfg.window_ms / 1000.0
local max_shift_sec = cfg.max_shift_ms / 1000.0
local results = {}
local changes = {}

reaper.Undo_BeginBlock()

for _, info in ipairs(resolved) do
  local notes_total = 0
  local notes_nudged = 0
  local abs_shifts = {}
  local max_abs = 0.0

  local n_items = reaper.CountTrackMediaItems(info.tr)
  for m = 0, n_items - 1 do
    local item = reaper.GetTrackMediaItem(info.tr, m)
    local take = reaper.GetActiveTake(item)
    if take and reaper.TakeIsMIDI(take) then
      local _, n_notes = reaper.MIDI_CountEvts(take)
      notes_total = notes_total + n_notes
      for k = 0, n_notes - 1 do
        local ok_n, sel, muted, startppq, endppq, chan, pitch, vel = reaper.MIDI_GetNote(take, k)
        if ok_n then
          local t_start = reaper.MIDI_GetProjTimeFromPPQPos(take, startppq)
          local anchor, dist = nearest_anchor(anchors, t_start)
          if anchor and dist <= window_sec then
            local shift_sec = core.clamp((anchor - t_start) * cfg.strength, -max_shift_sec, max_shift_sec)
            local new_time = math.max(0.0, t_start + shift_sec)
            local abs_ms = math.abs(new_time - t_start) * 1000.0
            if abs_ms >= 0.25 then
              local new_start_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, new_time)
              local dur_ppq = endppq - startppq
              reaper.MIDI_SetNote(take, k, sel, muted, new_start_ppq, new_start_ppq + dur_ppq, chan, pitch, vel, true)
              notes_nudged = notes_nudged + 1
              abs_shifts[#abs_shifts + 1] = abs_ms
              if abs_ms > max_abs then max_abs = abs_ms end
            end
          end
        end
      end
      reaper.MIDI_Sort(take)
    end
  end

  local med_abs = 0.0
  if #abs_shifts > 0 then
    table.sort(abs_shifts)
    med_abs = abs_shifts[math.floor((#abs_shifts + 1) / 2)]
  end

  results[#results + 1] = core.object({
    track = info.name,
    guid = info.guid,
    notes_total = notes_total,
    notes_nudged = notes_nudged,
    median_abs_shift_ms = core.round(med_abs, 2),
    max_abs_shift_ms = core.round(max_abs, 2),
  })
  changes[#changes + 1] = string.format(
    "%s nudged %d/%d notes (median %.2f ms, max %.2f ms)",
    info.name, notes_nudged, notes_total, med_abs, max_abs
  )
end

core.consume_manifest(paths)
reaper.UpdateArrange()
reaper.Undo_EndBlock("ReaAgent: Groove Nudge MIDI", -1)

local summary = string.format("Groove nudge OK (%d tracks, %d anchors)", #results, cfg.anchor_count)
core.write_receipt(paths, {
  tool = TOOL,
  ok = true,
  status = "done",
  manifest_archive = paths.archive,
  errors = errors,
  results = results,
  changes = changes,
  meta = cfg,
  summary = summary,
})
core.publish_status(TOOL, summary, paths, d)
