-- @noindex
-- reaagent_core.lua
-- Shared helpers, strict track resolution, formatted-parameter binary search,
-- cross-platform manifest/receipt paths, JSON serialization, and activity logging
-- for ReaAgent scripts.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local M = {}

M.SCHEMA_VERSION = 1
M.EXTSTATE_SECTION = "ReaAgent"
M.ORIG_VOL_EXT_KEY = "P_EXT:REAAGENT_ORIG_VOL_DB"

local ARRAY_MT = { __reaagent_json = "array" }
local OBJECT_MT = { __reaagent_json = "object" }

function M.array(t)
  return setmetatable(t or {}, ARRAY_MT)
end

function M.object(t)
  return setmetatable(t or {}, OBJECT_MT)
end

function M.trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

function M.is_finite(x)
  return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
end

function M.db_to_lin(db)
  if db <= -150.0 then return 0.0 end
  return 10.0 ^ (db / 20.0)
end

function M.lin_to_db(lin)
  if not lin or lin <= 1e-9 then return -150.0 end
  return 20.0 * math.log(lin, 10)
end

function M.round(x, decimals)
  local mult = 10 ^ (decimals or 2)
  if x >= 0 then
    return math.floor(x * mult + 0.5) / mult
  else
    return math.ceil(x * mult - 0.5) / mult
  end
end

function M.file_size(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local sz = f:seek("end")
  f:close()
  return sz
end

function M.split_dir_stem(path)
  local dir, base = path:match("^(.*)[/\\]([^/\\]+)$")
  if not dir then
    dir = "."
    base = path
  end
  local stem = base:gsub("%.[Ww][Aa][Vv]$", "")
  return dir, stem
end

function M.ensure_dir(dir)
  if dir and dir ~= "" and dir ~= "." and reaper and reaper.RecursiveCreateDirectory then
    reaper.RecursiveCreateDirectory(dir, 0)
  end
end

-- ---------------------------------------------------------------------------
-- JSON serialization (deterministic key order, explicit array/object markers)
-- ---------------------------------------------------------------------------

function M.json_escape(s)
  s = tostring(s or "")
  s = s:gsub("\\", "\\\\")
       :gsub('"', '\\"')
       :gsub("\b", "\\b")
       :gsub("\f", "\\f")
       :gsub("\n", "\\n")
       :gsub("\r", "\\r")
       :gsub("\t", "\\t")
       :gsub("[%z\1-\31]", function(c)
         return string.format("\\u%04x", string.byte(c))
       end)
  return '"' .. s .. '"'
end

local function is_array(t)
  local mt = getmetatable(t)
  if mt == ARRAY_MT then return true end
  if mt == OBJECT_MT then return false end
  local count = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    count = count + 1
  end
  return count > 0 and count == #t
end

local function encode_value(val, indent, depth)
  local vt = type(val)
  if val == nil then
    return "null"
  elseif vt == "boolean" then
    return val and "true" or "false"
  elseif vt == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      return "null"
    end
    if math.floor(val) == val and math.abs(val) < 1e15 then
      return string.format("%d", val)
    end
    return tostring(val)
  elseif vt == "string" then
    return M.json_escape(val)
  elseif vt == "table" then
    local pad = indent and string.rep(" ", (depth + 1) * indent) or ""
    local close_pad = indent and string.rep(" ", depth * indent) or ""
    local nl = indent and "\n" or ""
    local sep = indent and ",\n" or ","
    local colon = indent and ": " or ":"

    if is_array(val) then
      if #val == 0 then return "[]" end
      local parts = {}
      for i = 1, #val do
        parts[i] = pad .. encode_value(val[i], indent, depth + 1)
      end
      return "[" .. nl .. table.concat(parts, sep) .. nl .. close_pad .. "]"
    else
      local keys = {}
      for k, _ in pairs(val) do
        if type(k) == "string" then
          keys[#keys + 1] = k
        end
      end
      if #keys == 0 then return "{}" end
      table.sort(keys)
      local parts = {}
      for i = 1, #keys do
        local k = keys[i]
        parts[i] = pad .. M.json_escape(k) .. colon .. encode_value(val[k], indent, depth + 1)
      end
      return "{" .. nl .. table.concat(parts, sep) .. nl .. close_pad .. "}"
    end
  end
  return "null"
end

function M.json_encode(val, indent)
  return encode_value(val, indent, 0)
end

-- ---------------------------------------------------------------------------
-- Cross-platform work dir, manifest, archive, receipt, and activity log paths
-- ---------------------------------------------------------------------------

local function path_sep()
  if package and package.config then
    local s = package.config:sub(1, 1)
    if s == "\\" or s == "/" then return s end
  end
  return "/"
end

local function strip_trailing_sep(p)
  if not p or p == "" then return p end
  if p == "/" or p:match("^[A-Za-z]:[\\/]?$") then return p end
  return (p:gsub("[/\\]+$", ""))
end

function M.get_work_dir()
  local ext_dir = ""
  if reaper and reaper.GetExtState then
    ext_dir = M.trim(reaper.GetExtState(M.EXTSTATE_SECTION, "work_dir"))
  end
  local fallback = (path_sep() == "\\") and (os.getenv("USERPROFILE") or ".") or "/tmp"
  local dir = ext_dir ~= "" and ext_dir
    or os.getenv("REAAGENT_DIR")
    or os.getenv("TMPDIR")
    or os.getenv("TEMP")
    or os.getenv("TMP")
    or fallback
  dir = strip_trailing_sep(M.trim(dir))
  if dir == "" then dir = fallback end
  return dir
end

function M.resolve_paths(tool_name, opts)
  opts = opts or {}
  local sep = path_sep()
  local work_dir = M.get_work_dir()
  M.ensure_dir(work_dir)

  local override = ""
  if opts.use_manifest ~= false and reaper and reaper.GetExtState then
    override = M.trim(reaper.GetExtState(M.EXTSTATE_SECTION, "manifest_path"))
    if override ~= "" then
      reaper.SetExtState(M.EXTSTATE_SECTION, "manifest_path", "", false)
    end
  end

  local manifest = override ~= "" and override
    or (work_dir .. sep .. "reaagent_" .. tool_name .. "_manifest.tsv")

  return {
    work_dir = work_dir,
    manifest = manifest,
    archive = work_dir .. sep .. "reaagent_" .. tool_name .. "_last_manifest.tsv",
    receipt = work_dir .. sep .. "reaagent_" .. tool_name .. "_receipt.json",
    activity_log = work_dir .. sep .. "reaagent_activity.jsonl",
  }
end

-- ---------------------------------------------------------------------------
-- Manifest loader & directive parser
-- ---------------------------------------------------------------------------

function M.load_manifest(paths)
  local f = io.open(paths.manifest, "r")
  if not f then
    return nil, "Missing manifest: " .. paths.manifest
  end
  local raw = f:read("*a")
  f:close()

  local af = io.open(paths.archive, "w")
  if af then
    af:write(raw)
    af:close()
  end

  local directives = {}
  local directives_list = {}
  local rows = {}
  local line_num = 0

  for raw_line in (raw .. "\n"):gmatch("(.-)\r?\n") do
    line_num = line_num + 1
    local t = M.trim(raw_line)
    if t ~= "" then
      if t:sub(1, 1) == "#" then
        local k, v = t:match("^#%s*([A-Za-z0-9_]+)%s*=%s*(.-)%s*$")
        if k and v then
          local ku = k:upper()
          directives[ku] = v
          if not directives_list[ku] then
            directives_list[ku] = {}
          end
          directives_list[ku][#directives_list[ku] + 1] = v
        end
      else
        local cols = {}
        for part in (t .. "\t"):gmatch("(.-)\t") do
          cols[#cols + 1] = M.trim(part)
        end
        rows[#rows + 1] = { cols = cols, line = line_num, raw = t }
      end
    end
  end

  return {
    raw = raw,
    rows = rows,
    directives = directives,
    directives_list = directives_list,
  }, nil
end

function M.consume_manifest(paths)
  if paths and paths.manifest then
    os.remove(paths.manifest)
  end
end

-- ---------------------------------------------------------------------------
-- Project metadata, receipt writer, activity log, and ExtState bridge
-- ---------------------------------------------------------------------------

function M.get_project_name()
  if not reaper then return "" end
  if reaper.GetProjectName then
    local name = reaper.GetProjectName(0, "")
    if type(name) == "string" and name ~= "" then return name end
  end
  if reaper.EnumProjects then
    local _, ppath = reaper.EnumProjects(-1, "")
    if type(ppath) == "string" and ppath ~= "" then
      local base = ppath:match("([^/\\]+)$")
      return base or ppath
    end
  end
  return "(unsaved)"
end

function M.write_receipt(paths, payload, opts)
  opts = opts or {}
  local ts = os.date("!%Y-%m-%dT%H:%M:%SZ")
  local project = M.get_project_name()
  local ok_bool = (payload.ok == true)
  local status = payload.status or (ok_bool and "done" or "failed")

  local doc = M.object({
    schema_version = M.SCHEMA_VERSION,
    tool = payload.tool or "unknown",
    ok = ok_bool,
    status = status,
    ts = ts,
    project = project,
    manifest_archive = payload.manifest_archive or "",
    errors = M.array(payload.errors or {}),
    results = M.array(payload.results or {}),
    meta = M.object(payload.meta or {}),
  })

  local rf = io.open(paths.receipt, "w")
  if rf then
    rf:write(M.json_encode(doc, 2) .. "\n")
    rf:close()
  end

  if not opts.skip_activity_log and paths.activity_log then
    local entry = M.object({
      ts = ts,
      tool = doc.tool,
      project = project,
      ok = ok_bool,
      status = status,
      summary = payload.summary or "",
      changes = M.array(payload.changes or {}),
      errors = M.array(payload.errors or {}),
      receipt = paths.receipt,
    })
    local lf = io.open(paths.activity_log, "a")
    if lf then
      lf:write(M.json_encode(entry, nil) .. "\n")
      lf:close()
    end
  end

  return doc
end

function M.publish_status(tool, summary, paths, directives)
  if not reaper or not reaper.SetExtState then return end
  reaper.SetExtState(M.EXTSTATE_SECTION, "last_tool", tostring(tool or ""), false)
  reaper.SetExtState(M.EXTSTATE_SECTION, "last_result", tostring(summary or ""), false)
  if paths and paths.receipt then
    reaper.SetExtState(M.EXTSTATE_SECTION, "last_receipt", paths.receipt, false)
  end

  local compat_section = ""
  if directives and directives.EXTSTATE_SECTION and directives.EXTSTATE_SECTION ~= "" then
    compat_section = M.trim(directives.EXTSTATE_SECTION)
  elseif reaper.GetExtState then
    compat_section = M.trim(reaper.GetExtState(M.EXTSTATE_SECTION, "compat_extstate_section"))
  end
  if compat_section ~= "" and compat_section ~= M.EXTSTATE_SECTION then
    reaper.SetExtState(compat_section, "last_result", tostring(summary or ""), false)
  end

  local show_console = (directives and directives.SHOW_CONSOLE == "1")
    or (reaper.GetExtState and reaper.GetExtState(M.EXTSTATE_SECTION, "console_log") == "1")
  if show_console and reaper.ShowConsoleMsg then
    reaper.ShowConsoleMsg(string.format("[ReaAgent:%s] %s\n", tostring(tool or ""), tostring(summary or "")))
  end
end

-- ---------------------------------------------------------------------------
-- Strict Track Resolution (rejects raw indices and ambiguous duplicate names)
-- ---------------------------------------------------------------------------

function M.build_track_index()
  local by_guid = {}
  local by_name = {}
  local all = {}
  local n = reaper.CountTracks(0)
  for i = 0, n - 1 do
    local tr = reaper.GetTrack(0, i)
    local guid = reaper.GetTrackGUID(tr) or ""
    local _, raw_name = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    local name = M.trim(raw_name or "")
    local rec = { tr = tr, idx = i, name = name, guid = guid }
    all[#all + 1] = rec
    if guid ~= "" then
      by_guid[guid] = rec
    end
    if not by_name[name] then
      by_name[name] = {}
    end
    by_name[name][#by_name[name] + 1] = rec
  end
  return { by_guid = by_guid, by_name = by_name, all = all }
end

function M.resolve_track(key, index)
  key = M.trim(key)
  if key == "" or key:match("^%d+$") then
    return nil, "Track target must be exact Track Name or {GUID}, not raw index: " .. key
  end
  local idx = index or M.build_track_index()
  if key:match("^%{.+%}$") then
    local rec = idx.by_guid[key]
    if not rec then
      return nil, "Track GUID not found: " .. key
    end
    return rec, nil
  end
  local matches = idx.by_name[key]
  if not matches or #matches == 0 then
    return nil, "Track not found: " .. key
  end
  if #matches > 1 then
    return nil, string.format("Ambiguous duplicate track name: %s (%d matches) - use GUID", key, #matches)
  end
  return matches[1], nil
end

-- ---------------------------------------------------------------------------
-- FX lookup & 28-step formatted parameter binary search
-- ---------------------------------------------------------------------------

function M.parse_number(fmt)
  local low = (fmt or ""):lower()
  if low:find("-inf", 1, true) then return -120.0 end
  if low:find("+inf", 1, true) or low == "inf" then return 120.0 end
  local num = (fmt or ""):match("([%-+]?%d+%.?%d*)")
  local v = tonumber(num)
  if not v or not M.is_finite(v) then return nil end
  if low:find("khz", 1, true) then
    return v * 1000.0
  end
  return v
end

function M.set_param_target(tr, fx, p, target_val)
  local orig_norm = reaper.TrackFX_GetParamNormalized and reaper.TrackFX_GetParamNormalized(tr, fx, p) or nil

  reaper.TrackFX_SetParamNormalized(tr, fx, p, 0.0)
  local _, f0 = reaper.TrackFX_GetFormattedParamValue(tr, fx, p, "")
  local v0 = M.parse_number(f0)

  reaper.TrackFX_SetParamNormalized(tr, fx, p, 1.0)
  local _, f1 = reaper.TrackFX_GetFormattedParamValue(tr, fx, p, "")
  local v1 = M.parse_number(f1)

  if not v0 or not v1 then
    if orig_norm ~= nil then
      reaper.TrackFX_SetParamNormalized(tr, fx, p, orig_norm)
    end
    local _, cur_fmt = reaper.TrackFX_GetFormattedParamValue(tr, fx, p, "")
    return nil, cur_fmt
  end

  local best = 0.0
  local best_err = math.abs(v0 - target_val)
  local err1 = math.abs(v1 - target_val)
  if err1 < best_err then
    best = 1.0
    best_err = err1
  end

  if best_err > 0 then
    local lo, hi = 0.0, 1.0
    local asc = (v1 >= v0)
    for _ = 1, 28 do
      local mid = 0.5 * (lo + hi)
      reaper.TrackFX_SetParamNormalized(tr, fx, p, mid)
      local _, fm = reaper.TrackFX_GetFormattedParamValue(tr, fx, p, "")
      local vm = M.parse_number(fm)
      if not vm then break end
      local diff = math.abs(vm - target_val)
      if diff < best_err then
        best_err = diff
        best = mid
      end
      if diff == 0 then break end
      if asc then
        if vm < target_val then lo = mid else hi = mid end
      else
        if vm > target_val then lo = mid else hi = mid end
      end
    end
  end

  reaper.TrackFX_SetParamNormalized(tr, fx, p, best)
  local _, final_fmt = reaper.TrackFX_GetFormattedParamValue(tr, fx, p, "")
  return best, final_fmt
end

function M.find_reaeq_band_params(tr, fx, band)
  local n = reaper.TrackFX_GetNumParams(tr, fx)
  local p_freq, p_gain, p_bw
  local idx_str = tostring(band)
  for p = 0, n - 1 do
    local _, pname = reaper.TrackFX_GetParamName(tr, fx, p, "")
    local low = (pname or ""):lower()
    if low:match("^freq[^%d]*" .. idx_str .. "$") or low:match("band%s*" .. idx_str .. ".*freq") or low:match("^" .. idx_str .. "[^%d].*freq") then
      p_freq = p
    elseif low:match("^gain[^%d]*" .. idx_str .. "$") or low:match("band%s*" .. idx_str .. ".*gain") or low:match("^" .. idx_str .. "[^%d].*gain") then
      p_gain = p
    elseif low:match("^bw[^%d]*" .. idx_str .. "$") or low:match("band%s*" .. idx_str .. ".*bw") or low:match("^" .. idx_str .. "[^%d].*bw") then
      p_bw = p
    end
  end
  if p_freq ~= nil and p_gain ~= nil then
    return p_freq, p_gain, p_bw
  end
  -- Fallback: check standard 3-param-per-band stride only if param names actually confirm freq/gain
  local base = (band - 1) * 3
  if base + 2 < n then
    local _, nf = reaper.TrackFX_GetParamName(tr, fx, base, "")
    local _, ng = reaper.TrackFX_GetParamName(tr, fx, base + 1, "")
    if (nf or ""):lower():find("freq", 1, true) and (ng or ""):lower():find("gain", 1, true) then
      return base, base + 1, base + 2
    end
  end
  return nil, nil, nil
end

function M.find_fx(tr, substr)
  local n = reaper.TrackFX_GetCount(tr)
  for i = 0, n - 1 do
    local _, fn = reaper.TrackFX_GetFXName(tr, i, "")
    if fn:find(substr, 1, true) then
      return i, fn
    end
  end
  return -1, ""
end

function M.find_fx_instance(tr, substr, inst)
  local hits = {}
  local n = reaper.TrackFX_GetCount(tr)
  for i = 0, n - 1 do
    local _, fn = reaper.TrackFX_GetFXName(tr, i, "")
    if fn:find(substr, 1, true) then
      hits[#hits + 1] = i
    end
  end
  if #hits == 0 then return -1 end
  if inst < 0 then
    local pos = #hits + 1 + inst
    return hits[pos] or hits[#hits]
  end
  return hits[inst] or -1
end

return M
