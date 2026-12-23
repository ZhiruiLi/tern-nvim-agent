--!strict
-- Window-half bridge for the tern-nvim-agent Neovim client.
--
-- Neovim writes JSON requests under <plugin data>/bridge/requests/<id>.json;
-- this window half answers them in <plugin data>/bridge/responses/<id>.json.
-- The file bridge keeps asking self-contained: Tern's CLI lists agents
-- (`tern agents --json`) but has no CLI action for cx.agents:ask.
-- Polling reads only small files on the UI thread.

local PLUGIN_ID = "tern-nvim-agent"
local VERSION = "0.1.0"
local BRIDGE_DIR = tern.plugin.data .. "/bridge"
local REQUEST_DIR = BRIDGE_DIR .. "/requests"
local RESPONSE_DIR = BRIDGE_DIR .. "/responses"
local POLL_MS = 50
local MAX_REQUESTS_PER_TICK = 8
local MAX_REQUEST_BYTES = 4 * 1024 * 1024
local ID_PATTERN = "^[%w%-_]+$"

local function asString(value: any): string
	if type(value) == "string" then
		return value
	end
	return ""
end

local function asNumber(value: any): number?
	if type(value) == "number" and value == value then
		return value
	end
	if type(value) == "string" then
		return tonumber(value)
	end
	return nil
end

local function responsePath(id: string): string
	return RESPONSE_DIR .. "/" .. id .. ".json"
end

-- Tern's state directory, derived rather than hardcoded so the plugin works on
-- every platform Tern runs on. tern.plugin.data is <state>/plugin-data/<id>,
-- and TERN_CONFIG_DIR collapses config and state into one directory.
local function stateRoot(): string
	local override = tern.getenv("TERN_CONFIG_DIR")
	if override ~= nil and override ~= "" then
		return override
	end
	local root, count = string.gsub(tern.plugin.data, "[\\/]plugin%-data[\\/][^\\/]+$", "")
	if count == 1 then
		return root
	end
	return tern.plugin.data
end

local function sessionsPath(agent: string): string
	return stateRoot() .. "/acp/sessions/" .. agent .. ".json"
end

-- An ACP agent name has to be a plain file name: it goes into a path.
local function isSafeName(value: string): boolean
	return value ~= "" and string.match(value, "^[%w][%w%._%-]*$") ~= nil
end

-- `tern acp <agent> ...` -> "<agent>"; nil for anything else.
local function acpAgentName(command: string): string?
	local words = {}
	for word in string.gmatch(command, "%S+") do
		words[#words + 1] = word
	end
	if #words < 3 or words[1] ~= "tern" or words[2] ~= "acp" then
		return nil
	end
	if not isSafeName(words[3]) then
		return nil
	end
	return words[3]
end

local function agentBlockFor(cx: WindowCx, pane: number): AgentBlock?
	local ok, list = pcall(function()
		return cx.agents:list()
	end)
	if not ok or type(list) ~= "table" then
		return nil
	end
	for _, block in list do
		if block.pane == pane then
			return block
		end
	end
	return nil
end

local function listSessions(agent: string): ({ [string]: any }?, string?)
	local path = sessionsPath(agent)
	local ok, text = pcall(tern.fs.read, path, MAX_REQUEST_BYTES)
	if not ok then
		-- A new agent has no session list yet; that is not an error.
		return {}, nil
	end
	local decodedOk, decoded = pcall(tern.json.decode, text)
	if not decodedOk or type(decoded) ~= "table" then
		return nil, "could not read the session list for " .. agent
	end
	local rows = {}
	for _, row in ipairs(decoded.sessions or {}) do
		if type(row) == "table" and type(row.id) == "string" then
			rows[#rows + 1] = {
				id = row.id,
				title = type(row.title) == "string" and row.title or nil,
				cwd = type(row.cwd) == "string" and row.cwd or "",
				updated_at = type(row.updatedAt) == "string" and row.updatedAt or "",
			}
		end
	end
	return rows, nil
end

local function writeResponse(id: string, payload: { [string]: any })
	if not string.match(id, ID_PATTERN) then
		error("bad request id: " .. tostring(id), 0)
	end
	tern.fs.write(responsePath(id), tern.json.encode(payload))
end

local function errorResponse(id: string, message: string)
	writeResponse(id, { ok = false, id = id, error = message })
end

local function handleRequest(cx: WindowCx, request: { [string]: any }): { [string]: any }
	local id = asString(request.id)
	local op = asString(request.op)

	if op == "ping" then
		return {
			ok = true,
			id = id,
			plugin = PLUGIN_ID,
			version = VERSION,
		}
	end

	if op == "sessions" then
		local pane = asNumber(request.pane)
		if pane == nil then
			return { ok = false, id = id, error = "sessions requires a numeric pane" }
		end
		local block = agentBlockFor(cx, pane)
		if block == nil then
			return { ok = false, id = id, error = "no agent runs in pane " .. tostring(pane) }
		end
		local agent = acpAgentName(asString(block.command))
		if agent == nil then
			return { ok = false, id = id, error = "pane " .. tostring(pane) .. " does not run a tern acp chat" }
		end
		local rows, err = listSessions(agent)
		if rows == nil then
			return { ok = false, id = id, error = err or "unknown error" }
		end
		return { ok = true, id = id, agent = agent, sessions = rows }
	end

	if op == "switch" then
		local pane = asNumber(request.pane)
		local session = asString(request.session)
		if pane == nil then
			return { ok = false, id = id, error = "switch requires a numeric pane" }
		end
		if not string.match(session, "^[%w%-]+$") then
			return { ok = false, id = id, error = "switch requires a session id" }
		end

		local block = agentBlockFor(cx, pane)
		if block == nil then
			return { ok = false, id = id, error = "no agent runs in pane " .. tostring(pane) }
		end
		-- cx.layout:close has no confirmation guard, so refuse to end a pane
		-- that is mid-turn or waiting on the user.
		if block.state == "working" or block.state == "waiting_input" then
			return { ok = false, id = id, status = block.state, error = "agent " .. block.state }
		end
		local command = asString(block.command)
		if acpAgentName(command) == nil then
			return { ok = false, id = id, error = "pane " .. tostring(pane) .. " does not run a tern acp chat" }
		end

		local ok, newPane = pcall(function()
			return cx.layout:split(pane, "right", {
				cwd = block.cwd,
				command = command .. " --resume " .. session,
			})
		end)
		if not ok then
			return { ok = false, id = id, error = tostring(newPane) }
		end
		if type(newPane) ~= "number" then
			return { ok = false, id = id, error = "could not open the session" }
		end

		local closed, closeErr = pcall(cx.layout.close, cx.layout, pane)
		if not closed then
			tern.log.warn("tern-nvim-agent: switched but could not close pane " .. tostring(pane) .. ": " .. tostring(closeErr))
		end
		return { ok = true, id = id, pane = newPane, closed = closed }
	end

	if op == "ask" then
		local target = asNumber(request.target)
		local text = request.text
		if target == nil then
			return { ok = false, id = id, error = "ask requires a numeric target pane" }
		end
		if type(text) ~= "string" or text == "" then
			return { ok = false, id = id, error = "ask requires non-empty text" }
		end

		local status = "accepted"
		local ok, result = pcall(function()
			if type(cx.agents.try_ask) == "function" then
				return cx.agents:try_ask(target, text)
			end
			cx.agents:ask(target, text)
			return nil
		end)
		if not ok then
			return { ok = false, id = id, error = tostring(result) }
		end
		if type(result) == "table" then
			status = asString(result.status)
			if status == "busy" or status == "exited" then
				return { ok = false, id = id, status = status, error = "agent " .. status }
			end
		end
		return { ok = true, id = id, pane = target, status = status }
	end

	return { ok = false, id = id, error = "unknown op: " .. op }
end

local function cleanupDir(dir: string)
	local ok, names = pcall(tern.fs.list, dir)
	if not ok then
		return
	end
	for _, name in names do
		pcall(tern.fs.remove, dir .. "/" .. name)
	end
end

local function processFile(cx: WindowCx, name: string)
	if string.sub(name, -5) ~= ".json" then
		return
	end
	local fallbackId = string.gsub(name, "%.json$", "")
	if not string.match(fallbackId, ID_PATTERN) then
		return
	end

	local path = REQUEST_DIR .. "/" .. name
	local requestId = fallbackId
	local mine = true
	local ok, result = pcall(function()
		local text = tern.fs.read(path, MAX_REQUEST_BYTES)
		local decoded = tern.json.decode(text)
		if type(decoded) ~= "table" then
			error("request must be a JSON object", 0)
		end
		local id = asString(decoded.id)
		if id == "" then
			id = fallbackId
		end
		requestId = id
		decoded.id = id
		-- Every window shares one plugin data directory, so a request that names
		-- another window is left in place for that window to answer.
		local target = asString(decoded.window)
		if target ~= "" and target ~= cx:window_key() then
			mine = false
			return nil
		end
		return handleRequest(cx, decoded)
	end)
	if not mine then
		return
	end
	if not ok then
		local writeOk, writeErr = pcall(errorResponse, requestId, tostring(result))
		if not writeOk then
			tern.log.warn("tern-nvim-agent: could not write error response: " .. tostring(writeErr))
		end
	else
		local writeOk, writeErr = pcall(writeResponse, requestId, result)
		if not writeOk then
			tern.log.warn("tern-nvim-agent: could not write response: " .. tostring(writeErr))
		end
	end

	local removed, removeErr = pcall(tern.fs.remove, path)
	if not removed then
		tern.log.warn("tern-nvim-agent: could not remove request: " .. tostring(removeErr))
	end
end

local function drain(cx: WindowCx)
	local ok, err = pcall(function()
		local names = tern.fs.list(REQUEST_DIR)
		local handled = 0
		for _, name in names do
			if handled >= MAX_REQUESTS_PER_TICK then
				break
			end
			if string.sub(name, -5) == ".json" then
				handled += 1
				processFile(cx, name)
			end
		end
	end)
	if not ok then
		tern.log.warn("tern-nvim-agent: bridge drain failed: " .. tostring(err))
	end
end

local tick: (cx: WindowCx?) -> ()

tick = function(cx: WindowCx?)
	if cx ~= nil then
		drain(cx)
	end
	tern.timer(POLL_MS, tick)
end

-- Event-driven trigger for the Neovim client: `tern ctl plugins run
-- plugin.tern-nvim-agent.dispatch` reaches the window even when its timer
-- callbacks are idle, so the client never depends on the polling timer alone.
tern.command({
	id = "dispatch",
	title = "Dispatch Tern nvim agent requests",
	description = "Internal: process queued Neovim bridge requests",
	group = "Tern Nvim Agent",
	available = function(_cx)
		return false
	end,
	run = function(cx)
		drain(cx)
	end,
})

tern.fs.mkdir(REQUEST_DIR)
tern.fs.mkdir(RESPONSE_DIR)
cleanupDir(REQUEST_DIR)
cleanupDir(RESPONSE_DIR)
tern.timer(POLL_MS, tick)
tern.log.info("tern-nvim-agent bridge ready at " .. BRIDGE_DIR)
