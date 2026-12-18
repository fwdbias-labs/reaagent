-- @noindex
-- ReaAgent_ActivityLog.lua
-- Displays the most recent ReaAgent actions and before/after changes from
-- reaagent_activity.jsonl in REAPER's ReaScript console.
--
-- Shared as-is under the MIT License (FWDBIAS Labs).

local script_dir = (debug.getinfo(1, "S").source:match("@?(.*)[/\\]") or ".")
local core = dofile(script_dir .. "/lib/reaagent_core.lua")

local MAX_ENTRIES = 20
local paths = core.resolve_paths("activity", { use_manifest = false })

local function unescape_json_str(s)
  s = s:gsub("\\u(%x%x%x%x)", function(hex)
    local cp = tonumber(hex, 16)
    if cp and cp < 128 then return string.char(cp) end
    return "?"
  end)
  return (s:gsub("\\(.)", function(c)
    if c == "n" then return "\n"
    elseif c == "r" then return "\r"
    elseif c == "t" then return "\t"
    elseif c == "b" then return "\b"
    elseif c == "f" then return "\f"
    else return c end
  end))
end

local function extract_string(line, key)
  local needle = '"' .. key .. '":"'
  local s = line:find(needle, 1, true)
  if not s then return "" end
  local i = s + #needle
  local out = {}
  while i <= #line do
    local ch = line:sub(i, i)
    if ch == "\\" and i < #line then
      out[#out + 1] = line:sub(i, i + 1)
      i = i + 2
    elseif ch == '"' then
      break
    else
      out[#out + 1] = ch
      i = i + 1
    end
  end
  return unescape_json_str(table.concat(out))
end

local function extract_bool(line, key)
  local needle = '"' .. key .. '":'
  local s = line:find(needle, 1, true)
  if not s then return false end
  return line:sub(s + #needle, s + #needle + 3) == "true"
end

local function extract_string_array(line, key)
  local needle = '"' .. key .. '":['
  local s = line:find(needle, 1, true)
  if not s then return {} end
  local i = s + #needle
  local items = {}
  while i <= #line do
    local ch = line:sub(i, i)
    if ch == "]" then
      break
    elseif ch == '"' then
      i = i + 1
      local buf = {}
      while i <= #line do
        local c2 = line:sub(i, i)
        if c2 == "\\" and i < #line then
          buf[#buf + 1] = line:sub(i, i + 1)
          i = i + 2
        elseif c2 == '"' then
          i = i + 1
          break
        else
          buf[#buf + 1] = c2
          i = i + 1
        end
      end
      items[#items + 1] = unescape_json_str(table.concat(buf))
    else
      i = i + 1
    end
  end
  return items
end

if reaper.ClearConsole then reaper.ClearConsole() end

local f = io.open(paths.activity_log, "r")
if not f then
  reaper.ShowConsoleMsg("ReaAgent Activity Log: no entries yet (" .. paths.activity_log .. ")\n")
  return
end

local lines = {}
for line in f:lines() do
  local t = core.trim(line)
  if t ~= "" then
    lines[#lines + 1] = t
  end
end
f:close()

if #lines == 0 then
  reaper.ShowConsoleMsg("ReaAgent Activity Log: empty (" .. paths.activity_log .. ")\n")
  return
end

local start_idx = math.max(1, #lines - MAX_ENTRIES + 1)
reaper.ShowConsoleMsg(string.format("=== ReaAgent Activity Log (showing %d of %d) ===\n", #lines - start_idx + 1, #lines))
reaper.ShowConsoleMsg("File: " .. paths.activity_log .. "\n\n")

for i = start_idx, #lines do
  local raw = lines[i]
  local ts = extract_string(raw, "ts")
  local tool = extract_string(raw, "tool")
  local project = extract_string(raw, "project")
  local ok = extract_bool(raw, "ok")
  local summary = extract_string(raw, "summary")
  local changes = extract_string_array(raw, "changes")
  local errs = extract_string_array(raw, "errors")

  reaper.ShowConsoleMsg(string.format("[%s] %s | %s | %s - %s\n", ts, project, tool, ok and "OK" or "FAILED", summary))
  for _, c in ipairs(changes) do
    reaper.ShowConsoleMsg("  - " .. c .. "\n")
  end
  for _, e in ipairs(errs) do
    reaper.ShowConsoleMsg("  ! " .. e .. "\n")
  end
end
