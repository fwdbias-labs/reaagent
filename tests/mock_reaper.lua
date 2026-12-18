-- @noindex
-- mock_reaper.lua
-- In-memory REAPER API stub for testing ReaAgent scripts under plain Lua 5.3/5.4.

local M = {}

local function db_to_lin(db)
  if db <= -150.0 then return 0.0 end
  return 10.0 ^ (db / 20.0)
end

function M.new_env(opts)
  opts = opts or {}
  local state = {
    project_name = opts.project_name or "TestSong.rpp",
    bpm = opts.bpm or 120.0,
    project_length = opts.project_length or 180.0,
    tracks = {},
    master = {
      name = "MASTER",
      guid = "{MASTER}",
      fx = {},
    },
    extstate = {},
    project_info = {
      RENDER_FILE = "/tmp/orig",
      RENDER_PATTERN = "orig_stem",
      RENDER_FORMAT = "mp3l",
      RENDER_FORMAT2 = "flac",
      RENDER_SETTINGS = 3,
      RENDER_BOUNDSFLAG = 0,
      RENDER_ADDTOPROJ = 1,
    },
    undo_blocks = {},
    open_undo = false,
    commands = {},
    saved_count = 0,
    deferred = {},
    console = {},
  }

  local function make_fx(name)
    local fx = {
      name = name,
      enabled = true,
      params = {},
    }
    if name:find("ReaEQ", 1, true) then
      for b = 0, 3 do
        local base = b * 3
        fx.params[base] = { name = "Freq-" .. (b + 1), norm = 0.5, min = 20.0, max = 20000.0, unit = "Hz", log = true }
        fx.params[base + 1] = { name = "Gain-" .. (b + 1), norm = 0.5, min = -24.0, max = 24.0, unit = "dB" }
        fx.params[base + 2] = { name = "BW-" .. (b + 1), norm = 0.25, min = 0.01, max = 4.0, unit = "oct" }
      end
    elseif name:find("ReaLimit", 1, true) then
      fx.params[0] = { name = "Threshold", norm = 1.0, min = -24.0, max = 0.0, unit = "dB" }
      fx.params[1] = { name = "Ceiling", norm = 1.0, min = -24.0, max = 0.0, unit = "dB" }
    else
      fx.params[0] = { name = "Mix", norm = 1.0, min = 0.0, max = 100.0, unit = "%" }
    end
    return fx
  end

  local function format_param(p)
    local val
    if p.log then
      val = p.min * ((p.max / p.min) ^ p.norm)
    else
      val = p.min + (p.max - p.min) * p.norm
    end
    if p.unit == "Hz" then
      if val >= 1000.0 then
        return string.format("%.2f kHz", val / 1000.0)
      end
      return string.format("%.1f Hz", val)
    elseif p.unit == "dB" then
      return string.format("%.2f dB", val)
    elseif p.unit == "oct" then
      return string.format("%.2f oct", val)
    end
    return string.format("%.2f %s", val, p.unit or "")
  end

  function state:add_track(spec)
    local tr = {
      name = spec.name or ("Track " .. (#self.tracks + 1)),
      guid = spec.guid or string.format("{00000000-0000-0000-0000-%012d}", #self.tracks + 1),
      vol = spec.vol_db and db_to_lin(spec.vol_db) or (spec.vol or 1.0),
      pan = spec.pan or 0.0,
      mute = spec.mute or 0,
      solo = spec.solo or 0,
      selected = spec.selected or false,
      p_ext = spec.p_ext or {},
      fx = {},
      sends = {},
      vol_env = spec.vol_env or nil,
      items = spec.items or {},
    }
    if spec.fx then
      for _, fname in ipairs(spec.fx) do
        tr.fx[#tr.fx + 1] = make_fx(fname)
      end
    end
    self.tracks[#self.tracks + 1] = tr
    return tr
  end

  function state:add_master_fx(name, enabled)
    local fx = make_fx(name)
    if enabled ~= nil then fx.enabled = enabled end
    self.master.fx[#self.master.fx + 1] = fx
    return fx
  end

  function state:run_deferred()
    local guard = 0
    while #self.deferred > 0 and guard < 100 do
      guard = guard + 1
      local fn = table.remove(self.deferred, 1)
      fn()
    end
  end

  local r = {}

  function r.GetProjectName() return state.project_name end
  function r.EnumProjects() return 0, "/projects/" .. state.project_name end
  function r.Master_GetTempo() return state.bpm end
  function r.GetProjectLength() return state.project_length end
  function r.GetMasterTrack() return state.master end
  function r.CountTracks() return #state.tracks end
  function r.GetTrack(_, i) return state.tracks[i + 1] end
  function r.GetTrackGUID(tr) return tr.guid end
  function r.GetTrackName(tr) return true, tr.name end
  function r.IsTrackSelected(tr) return tr.selected == true end
  function r.SetTrackSelected(tr, sel) tr.selected = (sel == true) end
  function r.SetOnlyTrackSelected(tr)
    for _, t in ipairs(state.tracks) do t.selected = (t == tr) end
  end

  function r.GetSetMediaTrackInfo_String(tr, key, val, set)
    if key == "P_NAME" then
      if set then tr.name = val end
      return true, tr.name
    elseif key:sub(1, 6) == "P_EXT:" then
      if set then
        tr.p_ext[key] = val
        return true, val
      end
      local cur = tr.p_ext[key]
      return (cur ~= nil), cur or ""
    end
    return false, ""
  end

  function r.GetMediaTrackInfo_Value(tr, key)
    if key == "D_VOL" then return tr.vol
    elseif key == "D_PAN" then return tr.pan
    elseif key == "B_MUTE" then return tr.mute
    elseif key == "I_SOLO" then return tr.solo
    end
    return 0
  end

  function r.SetMediaTrackInfo_Value(tr, key, val)
    if key == "D_VOL" then tr.vol = val
    elseif key == "D_PAN" then tr.pan = val
    elseif key == "B_MUTE" then tr.mute = val
    elseif key == "I_SOLO" then tr.solo = val
    end
  end

  -- FX API
  function r.TrackFX_GetCount(tr) return #tr.fx end
  function r.TrackFX_GetFXName(tr, idx)
    local fx = tr.fx[idx + 1]
    return (fx ~= nil), fx and fx.name or ""
  end
  function r.TrackFX_GetEnabled(tr, idx)
    local fx = tr.fx[idx + 1]
    return fx and fx.enabled or false
  end
  function r.TrackFX_SetEnabled(tr, idx, en)
    local fx = tr.fx[idx + 1]
    if fx then fx.enabled = (en == true) end
  end
  function r.TrackFX_AddByName(tr, name, _, instantiate)
    local fx = make_fx(name)
    if instantiate and instantiate <= -1000 then
      local pos = (-instantiate - 1000) + 1
      table.insert(tr.fx, pos, fx)
      return pos - 1
    end
    tr.fx[#tr.fx + 1] = fx
    return #tr.fx - 1
  end
  function r.TrackFX_GetNumParams(tr, idx)
    local fx = tr.fx[idx + 1]
    if not fx then return 0 end
    local count = 0
    for _ in pairs(fx.params) do count = count + 1 end
    return count
  end
  function r.TrackFX_GetParamName(tr, idx, p)
    local fx = tr.fx[idx + 1]
    local pr = fx and fx.params[p]
    return (pr ~= nil), pr and pr.name or ""
  end
  function r.TrackFX_GetParamNormalized(tr, idx, p)
    local fx = tr.fx[idx + 1]
    local pr = fx and fx.params[p]
    return pr and pr.norm or 0.0
  end
  function r.TrackFX_SetParamNormalized(tr, idx, p, norm)
    local fx = tr.fx[idx + 1]
    local pr = fx and fx.params[p]
    if pr then pr.norm = norm end
  end
  function r.TrackFX_GetFormattedParamValue(tr, idx, p)
    local fx = tr.fx[idx + 1]
    local pr = fx and fx.params[p]
    if not pr then return false, "" end
    return true, format_param(pr)
  end

  -- Sends API
  function r.GetTrackNumSends(tr) return #tr.sends end
  function r.CreateTrackSend(src, dst)
    src.sends[#src.sends + 1] = { dest = dst, vol = 1.0 }
    return #src.sends - 1
  end
  function r.GetTrackSendInfo_Value(tr, _, idx, key)
    local s = tr.sends[idx + 1]
    if not s then return nil end
    if key == "P_DESTTRACK" then return s.dest
    elseif key == "D_VOL" then return s.vol
    end
    return 0
  end
  function r.SetTrackSendInfo_Value(tr, _, idx, key, val)
    local s = tr.sends[idx + 1]
    if s and key == "D_VOL" then s.vol = val end
  end

  -- Volume Envelope API
  function r.GetTrackEnvelopeByName(tr, name)
    if name == "Volume" then return tr.vol_env end
    return nil
  end
  function r.GetEnvelopeStateChunk(env) return true, env.chunk end
  function r.SetEnvelopeStateChunk(env, chunk) env.chunk = chunk; return true end
  function r.GetEnvelopeScalingMode(env) return env.scaling_mode or 1 end
  function r.ScaleToEnvelopeMode(mode, val)
    if mode == 1 then return val * 716.21785031263 end
    return val
  end
  function r.DeleteEnvelopePointRange(env) env.points = {} end
  function r.InsertEnvelopePoint(env, t, val)
    env.points[#env.points + 1] = { time = t, value = val }
  end
  function r.Envelope_SortPoints(env)
    table.sort(env.points, function(a, b) return a.time < b.time end)
  end

  -- MIDI API (1 second = 960 PPQ for simple deterministic tests)
  function r.CountTrackMediaItems(tr) return #tr.items end
  function r.GetTrackMediaItem(tr, idx) return tr.items[idx + 1] end
  function r.GetActiveTake(item) return item.take end
  function r.TakeIsMIDI(take) return take.is_midi == true end
  function r.MIDI_CountEvts(take) return true, #take.notes, 0, 0 end
  function r.MIDI_GetNote(take, idx)
    local n = take.notes[idx + 1]
    if not n then return false end
    return true, n.sel, n.muted, n.startppq, n.endppq, n.chan, n.pitch, n.vel
  end
  function r.MIDI_SetNote(take, idx, sel, muted, sp, ep, chan, pitch, vel)
    local n = take.notes[idx + 1]
    if n then
      n.sel, n.muted, n.startppq, n.endppq, n.chan, n.pitch, n.vel = sel, muted, sp, ep, chan, pitch, vel
    end
  end
  function r.MIDI_GetProjTimeFromPPQPos(_, ppq) return ppq / 960.0 end
  function r.MIDI_GetPPQPosFromProjTime(_, t) return t * 960.0 end
  function r.MIDI_Sort(take)
    table.sort(take.notes, function(a, b) return a.startppq < b.startppq end)
  end

  -- Project info, commands, render, undo, extstate, defer, console
  function r.GetSetProjectInfo_String(_, key, val, set)
    if set then state.project_info[key] = val end
    return true, state.project_info[key] or ""
  end
  function r.GetSetProjectInfo(_, key, val, set)
    if set then state.project_info[key] = val end
    return state.project_info[key] or 0
  end
  function r.RecursiveCreateDirectory(dir)
    os.execute(string.format('mkdir -p "%s"', dir))
    return 1
  end
  function r.Main_SaveProject() state.saved_count = state.saved_count + 1 end
  function r.Main_OnCommand(cmd)
    state.commands[#state.commands + 1] = cmd
    if cmd == 40406 then
      for _, tr in ipairs(state.tracks) do
        if tr.selected and not tr.vol_env then
          tr.vol_env = {
            scaling_mode = 1,
            chunk = "<VOLENV2\nACT 1 -1\n>",
            points = {},
          }
          -- Simulate REAPER resetting D_VOL to 0 dB when activating volume envelope
          tr.vol = 1.0
        end
      end
    elseif cmd == 42230 then
      local dir = state.project_info.RENDER_FILE
      local stem = state.project_info.RENDER_PATTERN
      local out = dir .. "/" .. stem .. ".wav"
      local f = io.open(out, "wb")
      if f then
        f:write(string.rep("0", 128))
        f:close()
      end
    end
  end

  function r.Undo_BeginBlock() state.open_undo = true end
  function r.Undo_EndBlock(label)
    state.undo_blocks[#state.undo_blocks + 1] = label
    state.open_undo = false
  end
  function r.UpdateArrange() end

  function r.GetExtState(sec, key)
    return (state.extstate[sec] and state.extstate[sec][key]) or ""
  end
  function r.SetExtState(sec, key, val)
    if not state.extstate[sec] then state.extstate[sec] = {} end
    state.extstate[sec][key] = tostring(val or "")
  end

  function r.defer(fn) state.deferred[#state.deferred + 1] = fn end
  function r.ClearConsole() state.console = {} end
  function r.ShowConsoleMsg(msg) state.console[#state.console + 1] = tostring(msg) end

  return r, state
end

return M
