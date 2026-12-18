-- @noindex
-- ReaAgent_Inspect.lua
-- Read-only REAPER project inspector for ReaAgent.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local TOOL = "inspect"
local paths = core.resolve_paths(TOOL, { use_manifest = false })

local function collect_fx(tr)
  local list = {}
  local n = reaper.TrackFX_GetCount(tr)
  for i = 0, n - 1 do
    local _, fn = reaper.TrackFX_GetFXName(tr, i, "")
    local enabled = true
    if reaper.TrackFX_GetEnabled then
      enabled = reaper.TrackFX_GetEnabled(tr, i)
    end
    list[#list + 1] = core.object({
      index = i,
      name = fn,
      enabled = enabled,
    })
  end
  return core.array(list)
end

local master = reaper.GetMasterTrack(0)
local master_fx = master and collect_fx(master) or core.array({})

local track_index = core.build_track_index()
local ptr_to_rec = {}
for _, rec in ipairs(track_index.all) do
  ptr_to_rec[rec.tr] = rec
end

local results = {}
for _, rec in ipairs(track_index.all) do
  local tr = rec.tr
  local vol_db = core.round(core.lin_to_db(reaper.GetMediaTrackInfo_Value(tr, "D_VOL")), 2)
  local pan = core.round(reaper.GetMediaTrackInfo_Value(tr, "D_PAN") or 0.0, 3)
  local muted = (reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") or 0) ~= 0
  local solo = (reaper.GetMediaTrackInfo_Value(tr, "I_SOLO") or 0) ~= 0
  local env = reaper.GetTrackEnvelopeByName(tr, "Volume")
  local ok_ext, orig_str = reaper.GetSetMediaTrackInfo_String(tr, core.ORIG_VOL_EXT_KEY, "", false)
  local orig_vol_db = (ok_ext and tonumber(orig_str)) and core.round(tonumber(orig_str), 2) or nil

  local sends = {}
  local n_sends = reaper.GetTrackNumSends(tr, 0)
  for s = 0, n_sends - 1 do
    local dest_ptr = reaper.GetTrackSendInfo_Value(tr, 0, s, "P_DESTTRACK")
    local dest_rec = ptr_to_rec[dest_ptr]
    local s_db = core.round(core.lin_to_db(reaper.GetTrackSendInfo_Value(tr, 0, s, "D_VOL")), 2)
    sends[#sends + 1] = core.object({
      index = s,
      dest_track = dest_rec and dest_rec.name or "",
      dest_guid = dest_rec and dest_rec.guid or "",
      gain_db = s_db,
    })
  end

  results[#results + 1] = core.object({
    index = rec.idx,
    name = rec.name,
    guid = rec.guid,
    vol_db = vol_db,
    pan = pan,
    muted = muted,
    solo = solo,
    has_vol_env = (env ~= nil),
    orig_vol_db = orig_vol_db,
    fx = collect_fx(tr),
    sends = core.array(sends),
  })
end

local bpm = reaper.Master_GetTempo and core.round(reaper.Master_GetTempo(), 2) or 0
local proj_len = reaper.GetProjectLength and core.round(reaper.GetProjectLength(0), 3) or 0

local summary = string.format("Inspect OK (%d tracks, %.2f BPM)", #results, bpm)
core.write_receipt(paths, {
  tool = TOOL,
  ok = true,
  status = "done",
  results = results,
  meta = {
    track_count = #results,
    bpm = bpm,
    project_length_sec = proj_len,
    master_fx = master_fx,
  },
  summary = summary,
}, { skip_activity_log = true })
core.publish_status(TOOL, summary, paths, nil)
