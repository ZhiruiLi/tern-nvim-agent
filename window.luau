--!strict
-- Window-half bridge for the tern-nvim-agent Neovim client.
--
-- Neovim writes JSON requests under <plugin data>/bridge/requests/<id>.json;
-- this window half answers them in <plugin data>/bridge/responses/<id>.json.
-- The file bridge keeps the integration self-contained: Tern does not expose
-- a built-in CLI action for asking an agent block, while the window plugin API
-- does (cx.agents). Polling reads only small files on the UI thread.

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

local function normalizeDir(path: string): string
	local normalized = string.gsub(path, "\\", "/")
	normalized = string.gsub(normalized, "/+$", "")
	if tern.runtime.os == "windows" then
		normalized = string.lower(normalized)
	end
	return normalized
end

local function responsePath(id: string): string
	return RESPONSE_DIR .. "/" .. id .. ".json"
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

local function listAgents(cx: WindowCx, selfPane: number, requestId: string): { [string]: any }
	local paneById: { [number]: PaneInfo } = {}
	for _, pane in cx.session:panes() do
		paneById[pane.pane] = pane
	end
	local tabSession: { [number]: number } = {}
	for _, tab in cx.session:tabs() do
		tabSession[tab.id] = tab.session
	end

	local myTab = cx.session:tab_of(selfPane)
	local mySession: number? = nil
	if myTab ~= nil then
		mySession = tabSession[myTab]
	end
	local selfInfo = paneById[selfPane]
	local selfCwd = if selfInfo ~= nil then asString(selfInfo.cwd) else ""

	local rows: { any } = {}
	for _, agent in cx.agents:list() do
		local info = paneById[agent.pane]
		local tab: number? = nil
		if info ~= nil then
			tab = info.tab
		end
		if tab == nil then
			tab = cx.session:tab_of(agent.pane)
		end
		local session: number? = nil
		if tab ~= nil then
			session = tabSession[tab]
		end
		local cwd = asString(agent.cwd)
		local sameCwd = false
		if cwd ~= "" and selfCwd ~= "" and normalizeDir(cwd) == normalizeDir(selfCwd) then
			sameCwd = true
		end
		table.insert(rows, {
			pane = agent.pane,
			command = asString(agent.command),
			model = asString(agent.model),
			cwd = cwd,
			state = asString(agent.state),
			last_message = asString(agent.last_message),
			delivery_error = asString(agent.delivery_error),
			title = if info ~= nil then asString(info.title) else "",
			tab = tab or 0,
			session = session or 0,
			same_tab = tab ~= nil and tab == myTab,
			same_session = session ~= nil and session == mySession,
			same_cwd = sameCwd,
			focused = info ~= nil and info.focused == true,
			kind = if info ~= nil then asString(info.kind) else "",
		})
	end

	return {
		ok = true,
		id = requestId,
		agents = tern.json.array(rows),
		self = {
			pane = selfPane,
			tab = myTab or 0,
			session = mySession or 0,
			cwd = selfCwd,
		},
	}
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

	if op == "list" then
		local selfPane = asNumber(request.pane)
		if selfPane == nil then
			return { ok = false, id = id, error = "list requires a numeric pane" }
		end
		return listAgents(cx, selfPane, id)
	end

	if op == "ask" then
		local selfPane = asNumber(request.pane)
		local target = asNumber(request.target)
		local text = request.text
		if selfPane == nil then
			return { ok = false, id = id, error = "ask requires a numeric pane" }
		end
		if target == nil then
			return { ok = false, id = id, error = "ask requires a numeric target pane" }
		end
		if type(text) ~= "string" or text == "" then
			return { ok = false, id = id, error = "ask requires non-empty text" }
		end

		local targetPane: number = target
		local known = false
		for _, agent in cx.agents:list() do
			if agent.pane == targetPane then
				known = true
				break
			end
		end
		if not known then
			return { ok = false, id = id, error = "no agent in pane " .. tostring(targetPane) }
		end

		local ok, err = pcall(function()
			cx.agents:ask(targetPane, text)
		end)
		if not ok then
			return { ok = false, id = id, error = tostring(err) }
		end
		return { ok = true, id = id, pane = targetPane }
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
		return handleRequest(cx, decoded)
	end)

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
