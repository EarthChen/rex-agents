-- rex-agents: prints every agent on this server and every remote host that
-- answers, as a JSON list, the ones waiting on you first. The agents_waiting
-- action runs it with "rex do": only scripts the CLI runs can reach other hosts.

local DIR = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/")
local scan = dofile(DIR .. "/scan.lua")

-- Same order as the panel: what needs you goes to the top.
local ORDER = { blocked = 0, error = 1, done = 2, working = 3, idle = 4 }

local rows, panels = {}, {}

local function collect(api, server)
  scan.scan(api, server, rows, panels)
end

collect(rex, nil)
for _, label in ipairs(rex.servers()) do
  local ok, err = pcall(collect, rex.server(label), label)
  if not ok then io.stderr:write("rex-agents: " .. label .. ": " .. tostring(err) .. "\n") end
end

table.sort(rows, function(a, b)
  local oa, ob = ORDER[a.state] or 9, ORDER[b.state] or 9
  if oa ~= ob then return oa < ob end
  if (a.server or "") ~= (b.server or "") then return (a.server or "") < (b.server or "") end
  return (a.session or "") < (b.session or "")
end)

io.write(rex.json.encode(rows))
