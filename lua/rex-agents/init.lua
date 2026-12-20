-- rex-agents: a herdr-style agent list for Rex.
--
-- Adds three actions:
--   agents_panel    Toggle an "agents" pane on the left or right of every tab,
--                   one row per coding agent across all sessions and remote hosts.
--   agents_waiting  Go to an agent that's waiting on you: straight there when
--                   there's one, otherwise a small floating switcher.
--   remote_session  Open a new session on a remote host (rex hosts) and go there.
--
-- Agents show up when they report their status with the program status
-- protocol (OSC 7501), as Claude Code and Codex do.
--
-- Actions can't reach other hosts themselves (rex.servers() is empty in
-- init.lua), so the parts that do run through the rex CLI.

local M = {}

-- This file is <root>/lua/rex-agents/init.lua; everything else is found from <root>.
local ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/lua/rex%-agents/init%.lua$")
local PANEL_BIN = ROOT .. "/bin/rex-agents"
local COLLECTOR = ROOT .. "/lua/rex-agents/collect.lua"
local WAITING = ROOT .. "/lua/rex-agents/waiting.lua"

local PANEL_LABEL = "agents"
local ORBIT_LABEL = "agents-orbit"
local PICKER_LABEL = "agents-waiting"
local SHELL = "com.superlogical.terminal.shell"

local function exists(path)
  local f = path and io.open(path, "r")
  if f then f:close() return true end
  return false
end

-- Actions run inside the Rex server, whose PATH may not include rex, so look
-- for the binary where Rex installs it.
local function find_rex(configured)
  local home = os.getenv("HOME") or ""
  local bin_dir = os.getenv("REX_BIN_DIR")
  local candidates = {
    configured or false, -- false, not nil, so ipairs doesn't stop here
    bin_dir and (bin_dir .. "/rex") or false,
    home .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
    "/usr/bin/rex", "/usr/local/bin/rex", "/opt/homebrew/bin/rex",
  }
  for _, path in ipairs(candidates) do
    if path and exists(path) then return path end
  end
  return "rex"
end

-- Runs the rex CLI, raising its error message if it fails.
local function run_rex(opts, argv)
  local cmd = { find_rex(opts.rex_bin) }
  for _, a in ipairs(argv) do cmd[#cmd + 1] = a end
  local r, err = rex.exec(cmd, { timeout = 20 })
  if not r then error(err, 0) end
  if not r.ok then error((r.stderr ~= "" and r.stderr or r.stdout):gsub("%s+$", ""), 0) end
  return r.stdout
end

local function rex_json(opts, argv)
  return rex.json.decode(run_rex(opts, argv))
end

-- The command for the rex-orbit pane: opts.orbit is the path to a clone of
-- rex-orbit, run with node, or a full command.
local function orbit_command(opts)
  local orbit = opts.orbit
  if type(orbit) == "table" then return orbit end
  if type(orbit) ~= "string" then return nil end
  local node = opts.node_bin
  if not node then
    for _, path in ipairs({ "/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node" }) do
      if exists(path) then node = path break end
    end
  end
  return { node or "node", orbit .. "/bin/rex-orbit.mjs", "--fps", tostring(opts.orbit_fps or 12),
           "--theme", opts.orbit_theme or "dark" }
end

local function has_session(list, session_id)
  for _, s in ipairs(list and list.sessions or {}) do
    if s.session_id == session_id then return true end
  end
  return false
end

-- The remote host an action was started from, or nil for this machine. A key
-- pressed while the app shows a remote host's session runs the action here,
-- but its rex.call and rex.session calls go to that host. So find the host by
-- the session, through the CLI, which always starts on this machine.
local function remote_host(opts, ctx)
  local session_id = ctx and ctx.session_id
  if not session_id or has_session(rex_json(opts, { "ls", "--json" }), session_id) then return nil end
  for _, h in ipairs(rex_json(opts, { "hosts", "list", "--json" }).hosts or {}) do
    local label = h.host.label
    local ok, list = pcall(rex_json, opts, { "-S", label, "ls", "--json" })
    if ok and has_session(list, session_id) then return label end
  end
  return type(ctx.server) == "string" and ctx.server ~= "" and ctx.server or nil
end

-- The tab an action was started in, and its session, or nil when the action
-- runs without one (rex do agents_panel from the CLI).
local function current_tab(opts, ctx)
  local sid = ctx and ctx.session_id
  if not sid then return nil end
  local view = rex_json(opts, { "session", "inspect", sid, "--json" })
  local windows = view.windows or {}
  for _, w in ipairs(windows) do
    if ctx.window_id and w.window_id == ctx.window_id then return sid, w end
    for _, layer in ipairs(w.layers or {}) do
      for _, b in ipairs(layer.blocks or {}) do
        if b.block_id == ctx.block_id then return sid, w end
      end
    end
  end
  for _, w in ipairs(windows) do
    if w.window_id == view.active_window_id then return sid, w end
  end
  return sid, nil
end

-- The name an agent row shows: the agent's conversation name from its
-- terminal title (Claude's /rename sets it), falling back to the Rex session
-- name. Same rule as bin/rex-agents.
local function agent_name(row)
  local title = (row.title or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local head, rest = title:match("^(%S+) (.+)$")
  if rest and head and not head:find("%w") then title = rest end
  local slug = title:lower():gsub(" ", "-")
  if title == "" or slug == row.app or slug == "claude-code" or slug == "codex"
     or slug == "opencode" or slug == "pi" then
    return row.session or ""
  end
  return title
end

local WAITING_LABEL = { permission = "needs approval", question = "has a question", auth = "needs a login" }

-- Rex's picker icon set has no status glyphs (document, folder, branch,
-- terminal, code, server, database, package, globe, link, person, tag, clock,
-- star, gear, plus), so the state goes in the row's detail text instead.
local STATE_LABEL = { blocked = "waiting", error = "failed", done = "done", working = "working", idle = "idle" }


local function waiting_reason(row)
  local reason = WAITING_LABEL[row.kind] or "needs input"
  if row.msg and row.msg ~= "" then reason = reason .. ": " .. row.msg end
  return reason
end

-- Focus the agent's pane, on its host when it's a remote one, and switch the
-- app to its session. Through the CLI, which reaches either machine whichever
-- session the action was started from.
local function jump_to(opts, a)
  local argv = a.server and { "-S", a.server } or {}
  for _, v in ipairs({ "focus", "-s", a.session_id, a.block_id }) do argv[#argv + 1] = v end
  run_rex(opts, argv)
  rex.client.queue("session.select", { session_id = a.session_id, window_id = a.window_id })
end

-- Rex lists at most this many items.
local MAX_ITEMS = 2000

-- Ask in the command palette. Returns the picked item's id, nil when the
-- person didn't answer, or nil, true when Rex can't ask and the float should.
-- Never call it inside pcall: Rex can only pause an action outside one.
local function ask(prompt)
  local answer, why, detail = rex.ui.pick(prompt)
  if answer ~= nil then return answer end
  if why == "cancelled" or why == "timeout" then return nil end
  if why == "unsupported" or why == "no_client" then return nil, true end
  if why == "busy" then error("Rex is already asking something", 0) end
  error("Rex couldn't ask: " .. tostring(detail or why), 0)
end

-- Starts a collector, which adds a panel to every tab without one, or only to
-- the tab named by extra (session=<id>, window=<id>).
local function start_collector(opts, columns, side, repository_rows, extra)
  local rex_bin = find_rex(opts.rex_bin)
  local argv = { rex_bin, "do", "--all", COLLECTOR, "panel=" .. PANEL_BIN, "columns=" .. columns,
                 "side=" .. side, "repos=" .. (repository_rows and "1" or "0"), "rex=" .. rex_bin }
  local orbit = orbit_command(opts)
  if orbit then
    argv[#argv + 1] = "orbit=" .. rex.json.encode(orbit)
    argv[#argv + 1] = "orbit_height=" .. (opts.orbit_height or 0.3)
  end
  for _, a in ipairs(extra or {}) do argv[#argv + 1] = a end
  local _, err = rex.exec.start(argv, { detach = true, stdout = false, stderr = false })
  if err ~= nil then error(err, 0) end
end

function M.setup(opts)
  opts = opts or {}
  local columns = opts.panel_columns or 29
  local side = opts.side or "right"
  if side ~= "left" and side ~= "right" then
    error("rex-agents: side must be \"left\" or \"right\"", 0)
  end
  local repository_rows = opts.repository_rows ~= false
  local picker = opts.picker or "native"
  if picker ~= "native" and picker ~= "float" then
    error("rex-agents: picker must be \"native\" or \"float\"", 0)
  end

  rex.action{
    name        = "agents_panel",
    title       = "Toggle Agents Panel",
    description = "Show or hide the agent list in the current tab, or in every tab from the CLI.",
    run         = function(ctx, args)
      -- On a remote host's session, toggle that host's own panels, which
      -- need rex-agents installed there.
      local host = remote_host(opts, ctx)
      if host then
        local ok, err = pcall(run_rex, opts, { "-S", host, "do", "agents_panel" })
        if not ok then
          error(host .. ": " .. tostring(err) .. " (is rex-agents installed there? See the README's Remote hosts.)", 0)
        end
        return
      end

      -- In a tab: toggle that tab's own panel, so other tabs keep theirs.
      local sid, win = current_tab(opts, ctx)
      if sid and win then
        local panels = {}
        for _, layer in ipairs(win.layers or {}) do
          for _, b in ipairs(layer.blocks or {}) do
            if b.label == PANEL_LABEL or b.label == ORBIT_LABEL then
              panels[#panels + 1] = b.block_id
            end
          end
        end
        if #panels > 0 then
          -- The collector exits on its own once the last panel is gone.
          for _, bid in ipairs(panels) do pcall(run_rex, opts, { "block", "close", "-s", sid, bid }) end
          return
        end
        start_collector(opts, columns, side, repository_rows,
                        { "session=" .. sid, "window=" .. win.window_id })
        return
      end

      -- No tab (rex do agents_panel): toggle every tab. Through the CLI, since
      -- an action sees only the layouts of sessions it's attached to.
      local panels = {}
      for _, s in ipairs(rex_json(opts, { "ls", "--json" }).sessions or {}) do
        local view = rex_json(opts, { "session", "inspect", s.session_id, "--json" })
        for _, w in ipairs(view.windows or {}) do
          for _, layer in ipairs(w.layers or {}) do
            for _, b in ipairs(layer.blocks or {}) do
              if b.label == PANEL_LABEL or b.label == ORBIT_LABEL then
                panels[#panels + 1] = { session_id = s.session_id, block_id = b.block_id }
              end
            end
          end
        end
      end

      if #panels > 0 then
        for _, p in ipairs(panels) do pcall(run_rex, opts, { "block", "close", "-s", p.session_id, p.block_id }) end
        return
      end

      start_collector(opts, columns, side, repository_rows)
    end,
  }

  rex.action{
    name        = "agents_waiting",
    title       = "Go to Agent",
    description = "Jump to the agent waiting on you, or pick any agent.",
    run         = function(ctx, args)
      -- Like agents_panel, a second press closes what the first one opened.
      local pickers = {}
      for _, s in ipairs(rex_json(opts, { "ls", "--json" }).sessions or {}) do
        local view = rex_json(opts, { "session", "inspect", s.session_id, "--json" })
        for _, w in ipairs(view.windows or {}) do
          for _, layer in ipairs(w.layers or {}) do
            for _, b in ipairs(layer.blocks or {}) do
              if b.label == PICKER_LABEL then
                pickers[#pickers + 1] = { session_id = s.session_id, layer_id = layer.layer_id }
              end
            end
          end
        end
      end
      if #pickers > 0 then
        for _, p in ipairs(pickers) do
          local payload = rex.json.encode({ session_id = p.session_id, layer_id = p.layer_id })
          pcall(run_rex, opts, { "api", "call", "-s", p.session_id, "session.close_layer", payload })
        end
        return
      end

      local agents = rex_json(opts, { "do", WAITING })

      -- The switcher is a pane on this machine, so on a remote host's session
      -- it can't be shown: go to the first agent instead.
      local remote = remote_host(opts, ctx)
      if remote and #agents == 0 then return end
      if #agents == 1 or remote then
        jump_to(opts, agents[1])
        return
      end

      -- The native picker lists in Rex's command palette, and falls back to
      -- the float when Rex can't ask there (see README's Picker section).
      if picker == "native" and rex.ui and rex.ui.pick then
        local items, by_id = {}, {}
        for _, a in ipairs(agents) do
          if #items >= MAX_ITEMS then break end
          by_id[a.block_id] = a
          local parts = { a.app or "" }
          if a.state == "blocked" then parts[#parts + 1] = waiting_reason(a) end
          if a.server then parts[#parts + 1] = "⇄ " .. a.server end
          items[#items + 1] = {
            id       = a.block_id,
            title    = agent_name(a),
            subtitle = table.concat(parts, " · "),
            detail   = STATE_LABEL[a.state] or a.state or "",
            icon     = "terminal",
          }
        end
        local answer, fallback = ask{
          title       = "Go to Agent",
          placeholder = "Pick an agent to focus",
          items       = items,
        }
        if not fallback then
          local a = answer and by_id[answer]
          if a then jump_to(opts, a) end
          return
        end
      end

      local _, err = rex.session.new_layer{
        bounds = { 0.3, 0.2, 0.4, math.min(0.15 + 0.07 * #agents, 0.6) },
        focus  = true,
        layout = {
          block = {
            flavor  = SHELL,
            label   = PICKER_LABEL,
            options = { command = { PANEL_BIN, "--pick", rex.json.encode(agents) } },
          },
        },
      }
      if err ~= nil then error(err, 0) end
    end,
  }

  rex.action{
    name        = "remote_session",
    title       = "New Session on Remote Host",
    description = "Open a new session on a remote host and go there.",
    args        = { host = "string?", label = "string?", command = "array?" },
    run         = function(ctx, args)
      args = args or {}
      local host = args.host or opts.remote_host
      if not host then
        local hosts = rex_json(opts, { "hosts", "list", "--json" }).hosts or {}
        host = hosts[1] and hosts[1].host.label
      end
      if not host then error("no remote hosts; add one with: rex hosts add", 0) end
      local argv = { "-S", host, "new", "--json" }
      if args.label then argv[#argv + 1] = args.label end
      if args.command then
        argv[#argv + 1] = "--"
        for _, a in ipairs(args.command) do argv[#argv + 1] = a end
      end
      local session = rex_json(opts, argv)
      -- The app is connected to every host, so it can show the new session.
      rex.client.queue("session.select", { session_id = session.session_id })
      return session
    end,
  }

  if opts.panel_key then rex.bind(opts.panel_key, "agents_panel") end
  if opts.waiting_key then rex.bind(opts.waiting_key, "agents_waiting") end
  if opts.remote_key then rex.bind(opts.remote_key, "remote_session") end
end

return M
