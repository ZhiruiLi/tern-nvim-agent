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

local PREVIEW_CORNERS: { [string]: boolean } = { tl = true, tr = true, bl = true, br = true }
local PREVIEW_DIRS: { [string]: boolean } = { right = true, down = true, left = true, up = true }

-- The preview this window opened last, and the file it shows. Only that pane
-- is ever closed or focused again: the ids in a request come from a file any
-- local process can write.
local preview_pane: number? = nil
local preview_path: string? = nil
local preview_mode: string? = nil

local function containsPane(node: any, pane: number): boolean
	if type(node) ~= "table" then
		return false
	end
	if node.pane == pane then
		return true
	end
	return containsPane(node[1], pane) or containsPane(node[2], pane)
end

--- The split in a TabTree whose child holds `pane`, plus whether it is the
--- first (left/top) child. A split's ratio is the first child's share.
local function findSplit(node: any, pane: number): (number?, boolean)
	if type(node) ~= "table" or node.id == nil then
		return nil, false
	end
	local a, b = node[1], node[2]
	-- Prefer the deepest split holding the pane, not an outer split whose
	-- subtree happens to contain it.
	local id, first = findSplit(a, pane)
	if id ~= nil then
		return id, first
	end
	id, first = findSplit(b, pane)
	if id ~= nil then
		return id, first
	end
	if type(a) == "table" and type(b) == "table" then
		if containsPane(a, pane) then
			return node.id, true
		elseif containsPane(b, pane) then
			return node.id, false
		end
	end
	return nil, false
end

local function samePath(a: string?, b: string?): boolean
	if a == nil or b == nil then
		return false
	end
	return (a:gsub("\\", "/"):lower()) == (b:gsub("\\", "/"):lower())
end

-- A window listing does not always report `kind`, so the path it shows counts
-- as well.
local function isPreview(cx: WindowCx, pane: number?): boolean
	if pane == nil then
		return false
	end
	local info = cx.session:pane(pane)
	if info == nil then
		return false
	end
	if info.kind == "file" then
		return true
	end
	return samePath(info.path, preview_path)
end

local function closePreview(cx: WindowCx): boolean
	local pane = preview_pane
	preview_pane = nil
	preview_path = nil
	preview_mode = nil
	if not isPreview(cx, pane) then
		return false
	end
	local ok = pcall(cx.layout.close, cx.layout, pane :: number)
	return ok
end

--- Show `path` in the existing split preview instead of closing and reopening
--- the pane: focusing it and using `replace` keeps the split's direction and
--- ratio untouched. Returns the pane that now shows it, or nil to fall back.
local function replacePreview(cx: WindowCx, path: string, over: number?): (number?, string?)
	local pane = preview_pane
	if pane == nil then
		return nil, "no pane"
	end
	if preview_mode ~= "split" then
		return nil, "mode " .. tostring(preview_mode)
	end
	if not isPreview(cx, pane) then
		return nil, "not preview"
	end
	if preview_path == path then
		return pane, nil
	end

	local before: { [number]: boolean } = {}
	for _, info in cx.session:panes() do
		before[info.pane] = true
	end
	pcall(cx.layout.focus, cx.layout, pane)
	local opened, openErr = pcall(cx.open, cx, path, "replace" :: any, { focus = false })
	local created: number? = nil
	local still = cx.session:pane(pane)
	if still ~= nil and still.kind == "file" and not samePath(still.path, preview_path) then
		created = pane
	else
		for _, info in cx.session:panes() do
			if not before[info.pane] and (info.kind == "file" or samePath(info.path, path)) then
				created = info.pane
			end
		end
	end
	if not opened or created == nil then
		return nil, "open=" .. tostring(opened) .. " " .. tostring(openErr)
			.. " still=" .. tostring(still and still.kind) .. ":" .. tostring(still and still.path)
	end
	preview_pane = created
	preview_path = path
	if over ~= nil then
		pcall(cx.layout.focus, cx.layout, over)
	end
	return created, nil
end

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

	-- The preview is Tern's own file block for the picture, floated over the
	-- pane that asked for it: a float snaps to a corner of that pane and never
	-- dims the rest of the window, and `focus` stays false so the pane the
	-- person is typing in keeps the keyboard.
	--
	-- `cx:open` answers nothing, so the new block is found by comparing the
	-- window's panes before and after.
	if op == "preview" then
		local path = asString(request.path)
		if path == "" then
			return { ok = false, id = id, error = "preview requires a path" }
		end
		local over = asNumber(request.over) or asNumber(request.pane)
		if over == nil then
			return { ok = false, id = id, error = "preview requires a pane to float over" }
		end
		local corner = asString(request.corner)
		if corner == "" then
			corner = "br"
		elseif not PREVIEW_CORNERS[corner] then
			return { ok = false, id = id, error = "preview does not support corner " .. corner }
		end

		local size: { number }? = nil
		if type(request.size) == "table" then
			local w = asNumber(request.size[1])
			local h = asNumber(request.size[2])
			if w == nil or h == nil or w <= 0 or h <= 0 then
				return { ok = false, id = id, error = "preview size must be two positive numbers" }
			end
			size = { w, h }
		end

		local replaced = replacePreview(cx, path, over)
		if replaced ~= nil then
			return { ok = true, id = id, pane = replaced, path = path, dir = dir, ratio = ratio, replaced = true }
		end
		closePreview(cx)

		local before: { [number]: boolean } = {}
		for _, info in cx.session:panes() do
			before[info.pane] = true
		end

		local opened, openErr = pcall(cx.open, cx, path, "beside" :: any, { focus = false })
		if not opened then
			return { ok = false, id = id, error = tostring(openErr) }
		end

		local pane: number? = nil
		for _, info in cx.session:panes() do
			if not before[info.pane] and (info.kind == "file" or samePath(info.path, path)) then
				pane = info.pane
			end
		end
		if pane == nil then
			return { ok = false, id = id, error = "Tern opened no file block for " .. path }
		end

		local floated, floatErr = cx.layout:float(pane, over, corner, { focus = false, size = size })
		if not floated then
			-- Leaving it beside the pane would split the layout the person is
			-- working in, so a preview that cannot float goes away.
			pcall(cx.layout.close, cx.layout, pane)
			return { ok = false, id = id, error = floatErr or "could not float the preview" }
		end
		preview_pane = pane
		preview_path = path
		preview_mode = "float"
		return { ok = true, id = id, pane = pane, path = path, corner = corner }
	end

	-- Split preview: Tern's own file block for the picture or text, split off
	-- the asking pane on the chosen side at `ratio`. Native file blocks draw
	-- even while unfocused; plugin blocks render an empty still frame.
	if op == "preview_split" then
		local path = asString(request.path)
		if path == "" then
			return { ok = false, id = id, error = "preview_split requires a path" }
		end
		local over = asNumber(request.over) or asNumber(request.pane)
		if over == nil then
			return { ok = false, id = id, error = "preview_split requires a pane to split" }
		end
		local dir = asString(request.dir)
		if dir == "" then
			dir = "right"
		elseif not PREVIEW_DIRS[dir] then
			return { ok = false, id = id, error = "preview_split does not support dir " .. dir }
		end
		local ratio = asNumber(request.ratio) or 1 / 3
		if ratio <= 0 or ratio >= 1 then
			return { ok = false, id = id, error = "preview_split ratio must be between 0 and 1" }
		end

		closePreview(cx)

		local before: { [number]: boolean } = {}
		for _, info in cx.session:panes() do
			before[info.pane] = true
		end
		local opened, openErr = pcall(cx.open, cx, path, "beside" :: any, { focus = false })
		if not opened then
			return { ok = false, id = id, error = tostring(openErr) }
		end

		local pane: number? = nil
		for _, info in cx.session:panes() do
			if not before[info.pane] and (info.kind == "file" or samePath(info.path, path)) then
				pane = info.pane
			end
		end
		if pane == nil then
			return { ok = false, id = id, error = "Tern opened no file block for " .. path }
		end

		if dir ~= "right" then
			local moved, moveErr = pcall(cx.layout.move, cx.layout, pane, over, dir :: any)
			if not moved then
				pcall(cx.layout.close, cx.layout, pane)
				return { ok = false, id = id, error = tostring(moveErr) }
			end
		end

		local tab = cx.session:tab_of(pane)
		local layout = tab and cx.session:layout(tab)
		if tab and layout then
			local splitId, isFirst = findSplit(layout.root, pane)
			if splitId then
				-- A TabTree split's ratio is the first child's share.
				pcall(cx.layout.set_ratio, cx.layout, tab, splitId, if isFirst then ratio else 1 - ratio)
			end
		end
		pcall(cx.layout.focus, cx.layout, over)

		preview_pane = pane
		preview_path = path
		preview_mode = "split"
		return { ok = true, id = id, pane = pane, path = path, dir = dir, ratio = ratio }
	end

	if op == "close_preview" then
		local pane = asNumber(request.pane)
		if pane ~= nil and pane ~= preview_pane then
			return { ok = true, id = id, pane = pane, closed = false }
		end
		local closed = closePreview(cx)
		return { ok = true, id = id, pane = pane, closed = closed }
	end

	-- Focus a preview that is already open (Ctrl+Shift+W closes it).
	-- `focused = false` answers that there was nothing to focus, which the
	-- client reads as "open it again".
	if op == "focus_preview" then
		local pane = asNumber(request.pane) or preview_pane
		if pane == nil or pane ~= preview_pane then
			return { ok = true, id = id, pane = pane, focused = false }
		end
		if not isPreview(cx, pane) then
			preview_pane = nil
			preview_path = nil
			preview_mode = nil
			return { ok = true, id = id, pane = pane, focused = false }
		end
		local focused, focusErr = pcall(cx.layout.focus, cx.layout, pane)
		if not focused then
			return { ok = false, id = id, error = tostring(focusErr) }
		end
		return { ok = true, id = id, pane = pane, focused = true }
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

		local ok, result = pcall(function()
			return cx.agents:try_ask(target, text)
		end)
		if not ok then
			return { ok = false, id = id, error = tostring(result) }
		end
		local status = asString(result.status)
		if status == "busy" or status == "exited" then
			return { ok = false, id = id, status = status, error = "agent " .. status }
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
