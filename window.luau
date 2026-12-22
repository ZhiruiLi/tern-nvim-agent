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
