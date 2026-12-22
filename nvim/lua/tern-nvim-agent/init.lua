--- Send text from Neovim to Tern agents in the same tab.
---
--- This is the Neovim half of tern-nvim-agent. It needs the Tern window
--- plugin from this repository (plugin.toml + window.luau) to be linked or
--- installed in Tern. Tern injects TERN_PANE into every pane it starts; the
--- plugin answers list/ask requests over a small file bridge in its data
--- directory because Tern has no external CLI for cx.agents:ask.
---
--- Typical keymaps:
---   <leader>hp  send paragraph
---   <leader>hl  send line
---   <leader>hb  send buffer
---   <leader>hv  send visual selection
--- and they map to require("tern-nvim-agent").send_paragraph() etc.

local M = {}

local TITLE = "tern"
local SCOPES = { tab = "当前 tab", session = "当前 session", all = "全部" }

M.config = {
  timeout_ms = 3000,
  poll_ms = 20,
  data_dir = nil, -- override the Tern plugin data dir (tests or unusual setups)
}

local sequence = 0

local function obj(value)
  return type(value) == "table" and value or {}
end

local function notify(level, message)
  vim.notify(message, level, { title = TITLE })
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
end

--- Current Tern pane id, or nil when Neovim is not running inside a Tern pane.
function M.pane()
  local pane = tonumber(vim.env.TERN_PANE or "")
  if pane and pane > 0 then
    return pane
  end
  return nil
end

function M.available()
  return M.pane() ~= nil
end

--- Directory where the Tern plugin keeps its bridge files.
--- Matches <state>/plugin-data/tern-nvim-agent from Tern's package docs.
local function data_dir()
  if M.config.data_dir and M.config.data_dir ~= "" then
    return M.config.data_dir
  end
  local override = vim.env.TERN_NVIM_AGENT_DATA_DIR
  if override and override ~= "" then
    return override
  end
  local config_dir = vim.env.TERN_CONFIG_DIR
  if config_dir and config_dir ~= "" then
    return vim.fs.joinpath(config_dir, "plugin-data", "tern-nvim-agent")
  end
  if vim.fn.has("win32") == 1 then
    local base = vim.env.LOCALAPPDATA
    if not base or base == "" then
      base = vim.fs.joinpath(vim.env.USERPROFILE or vim.fn.expand("~"), "AppData", "Local")
    end
    return vim.fs.joinpath(base, "Tern", "plugin-data", "tern-nvim-agent")
  elseif vim.fn.has("mac") == 1 then
    return vim.fs.joinpath(vim.env.HOME or vim.fn.expand("~"), "Library", "Application Support", "Tern", "plugin-data", "tern-nvim-agent")
  end
  local state = vim.env.XDG_STATE_HOME
  if not state or state == "" then
    state = vim.fs.joinpath(vim.env.HOME or vim.fn.expand("~"), ".local", "state")
  end
  return vim.fs.joinpath(state, "tern", "plugin-data", "tern-nvim-agent")
end

local function bridge_dirs()
  local bridge = vim.fs.joinpath(data_dir(), "bridge")
  local requests = vim.fs.joinpath(bridge, "requests")
  local responses = vim.fs.joinpath(bridge, "responses")
  vim.fn.mkdir(requests, "p")
  vim.fn.mkdir(responses, "p")
  return requests, responses
end

local function next_request_id()
  sequence = sequence + 1
  local nanos = vim.uv.hrtime() % 1000000000
  return string.format("%d-%d-%d", vim.fn.getpid(), sequence, nanos)
end

local function write_atomic(path, body)
  local tmp = path .. ".tmp"
  local file, err = io.open(tmp, "wb")
  if not file then
    return nil, err
  end
  file:write(body)
  file:close()
  local ok, rename_err = vim.uv.fs_rename(tmp, path)
  if not ok then
    pcall(vim.uv.fs_unlink, tmp)
    return nil, rename_err
  end
  return true
end

--- Send one op to the Tern plugin and wait for its response.
--- Returns the decoded response table, or nil + error message.
local function request(op, payload, timeout_ms)
  local pane = M.pane()
  if not pane then
    return nil, "当前不在 Tern 窗格内（未设置 TERN_PANE）"
  end
  local ok_dirs, requests, responses = pcall(bridge_dirs)
  if not ok_dirs then
    return nil, "无法创建 Tern 插件桥接目录: " .. tostring(requests)
  end

  local id = next_request_id()
  local request_path = vim.fs.joinpath(requests, id .. ".json")
  local response_path = vim.fs.joinpath(responses, id .. ".json")

  local body = vim.deepcopy(obj(payload))
  body.id = id
  body.op = op
  if body.pane == nil then
    body.pane = pane
  end

  local envelope = vim.json.encode(body)
  local wrote, write_err = write_atomic(request_path, envelope)
  if not wrote then
    return nil, "写入 Tern 请求失败: " .. tostring(write_err)
  end

  local deadline = vim.uv.now() + (timeout_ms or M.config.timeout_ms)
  local response = nil
  local parse_err = nil
  while vim.uv.now() <= deadline do
    local stat = vim.uv.fs_stat(response_path)
    if stat then
      local file = io.open(response_path, "rb")
      if file then
        local text = file:read("*a")
        file:close()
        local decoded_ok, decoded = pcall(vim.json.decode, text)
        if decoded_ok and type(decoded) == "table" then
          response = decoded
          break
        end
        parse_err = "Tern 插件响应格式错误: " .. tostring(decoded)
      end
    end
    vim.wait(M.config.poll_ms, function()
      return vim.uv.fs_stat(response_path) ~= nil
    end, 5)
  end

  pcall(vim.uv.fs_unlink, response_path)
  if not response then
    pcall(vim.uv.fs_unlink, request_path)
    if parse_err then
      return nil, parse_err
    end
    return nil, "等待 Tern 插件响应超时（确认已执行 tern plugin link/install 并加载 tern-nvim-agent）"
  end
  if response.ok ~= true then
    return nil, tostring(response.error or "Tern 插件返回未知错误")
  end
  return response
end

--- Basic bridge health check.
function M.ping(timeout_ms)
  local response, err = request("ping", {}, timeout_ms)
  if not response then
    return nil, err
  end
  return response
end

--- List agents in this Tern window.
--- filter may be a function(agent) -> boolean or a field table, e.g. { same_tab = true }.
--- Returns a list sorted by same tab/session/focus, or nil + error.
function M.agents(filter)
  local response, err = request("list", {})
  if not response then
    return nil, err
  end
  local result = {}
  for _, item in ipairs(obj(response.agents)) do
    local agent = obj(item)
    local row = {
      pane = tonumber(agent.pane) or 0,
      address = tostring(agent.pane or ""),
      command = type(agent.command) == "string" and agent.command or "",
      model = type(agent.model) == "string" and agent.model or "",
      cwd = type(agent.cwd) == "string" and agent.cwd or "",
      state = type(agent.state) == "string" and agent.state or "",
      status = type(agent.state) == "string" and agent.state or "",
      last_message = type(agent.last_message) == "string" and agent.last_message or "",
      delivery_error = type(agent.delivery_error) == "string" and agent.delivery_error or "",
      title = type(agent.title) == "string" and agent.title or "",
      tab = tonumber(agent.tab) or 0,
      session = tonumber(agent.session) or 0,
      same_tab = agent.same_tab == true,
      same_session = agent.same_session == true,
      same_cwd = agent.same_cwd == true,
      focused = agent.focused == true,
      kind = type(agent.kind) == "string" and agent.kind or "",
    }
    local include = true
    if type(filter) == "function" then
      include = filter(row) and true or false
    elseif type(filter) == "table" then
      for key, value in pairs(filter) do
        if row[key] ~= value then
          include = false
          break
        end
      end
    end
    if include then
      result[#result + 1] = row
    end
  end
  table.sort(result, function(a, b)
    if a.same_tab ~= b.same_tab then
      return a.same_tab
    end
    if a.same_session ~= b.same_session then
      return a.same_session
    end
    if a.focused ~= b.focused then
      return a.focused
    end
    return a.pane < b.pane
  end)
  return result
end

--- Format an agent for pickers and notifications.
function M.display(agent)
  local where = vim.fn.fnamemodify(agent.cwd ~= "" and agent.cwd or agent.title, ":t")
  local name = agent.command ~= "" and agent.command or (agent.model ~= "" and agent.model or "agent")
  return ("%s · %s · %s · %s"):format(name, agent.state, where, agent.address)
end

--- Ask one agent (agent table or pane id) to take text as a prompt.
--- Returns true, or false + error.
function M.ask(agent, text)
  local target = type(agent) == "table" and agent.pane or agent
  target = tonumber(target)
  if not target then
    return false, "缺少目标 agent 的 pane id"
  end
  text = tostring(text or ""):gsub("\r\n", "\n"):gsub("%s+$", "")
  if text == "" then
    return false, "没有可发送的内容"
  end
  local response, err = request("ask", { target = target, text = text })
  if not response then
    return false, err
  end
  return true
end

--- Resolve targets using the same scope order as the Herdr integration:
--- current tab, then current session, then every agent in this Tern window.
--- Returns list, scope, or nil, nil, err.
local function targets()
  local list, err = M.agents({ same_tab = true })
  if not list then
    return nil, nil, err
  end
  if #list > 0 then
    return list, "tab"
  end
  list, err = M.agents({ same_session = true })
  if not list then
    return nil, nil, err
  end
  if #list > 0 then
    return list, "session"
  end
  list, err = M.agents()
  if not list then
    return nil, nil, err
  end
  return list, "all"
end

local mark_sent

local function deliver(agent, text, region)
  if agent.state == "working" then
    notify(vim.log.levels.WARN, ("%s 正在工作，仍然发送"):format(M.display(agent)))
  end
  local ok, err = M.ask(agent, text)
  if not ok then
    notify(vim.log.levels.ERROR, ("发送失败：%s"):format(err or "未知错误"))
    return
  end
  notify(vim.log.levels.INFO, ("已发送给 %s"):format(M.display(agent)))
  if region then
    mark_sent(region)
  end
end

--- The buffer range this send covers, with the buffer's changedtick.
--- Mirrors the Herdr integration so sent paragraphs can be fenced in Markdown.
local function sent_region(first, last)
  local bufnr = vim.api.nvim_get_current_buf()
  return {
    bufnr = bufnr,
    tick = vim.b[bufnr].changedtick,
    first = first,
    last = last,
    sent_at = os.date("%Y-%m-%d %H:%M:%S"),
  }
end

--- Mark a sent span in a Markdown buffer with ~~~ fences (timestamp on top).
function mark_sent(region)
  local bufnr = region.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].filetype ~= "markdown" then
    return
  end
  if vim.b[bufnr].changedtick ~= region.tick then
    notify(vim.log.levels.WARN, "发送期间 buffer 被改过，没有标记已发送的范围")
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local before = lines[region.first - 1]
  if before and before:match("^~~~") and lines[region.last + 1] == "~~~" then
    return
  end
  vim.api.nvim_buf_set_lines(bufnr, region.first - 1, region.first - 1, false, { ("~~~(%s)"):format(region.sent_at) })
  vim.api.nvim_buf_set_lines(bufnr, region.last + 1, region.last + 1, false, { "~~~" })
end

--- Send text: the only agent in the current tab goes directly; otherwise pick.
---@param text string
---@param region? table
function M.send(text, region)
  text = (text or ""):gsub("\r\n", "\n"):gsub("%s+$", "")
  if text == "" then
    notify(vim.log.levels.WARN, "没有可发送的内容")
    return
  end
  local list, scope, err = targets()
  if not list then
    notify(vim.log.levels.ERROR, err or "读取 Tern agent 列表失败")
    return
  end
  if #list == 0 then
    notify(vim.log.levels.WARN, "没有找到 Tern agent（请确认同窗口已打开 agent 块）")
    return
  end
  if scope == "tab" and #list == 1 then
    deliver(list[1], text, region)
    return
  end
  vim.ui.select(list, {
    prompt = ("发送给 Tern agent（%s）"):format(SCOPES[scope] or scope),
    format_item = M.display,
  }, function(agent)
    if agent then
      deliver(agent, text, region)
    end
  end)
end

local function object_text(motion)
  local cursor = vim.api.nvim_win_get_cursor(0)
  vim.cmd("noau normal! v" .. motion)
  vim.cmd("noau normal! " .. vim.api.nvim_replace_termcodes("<Esc>", true, false, true))
  local region = vim.fn.getregion(vim.fn.getpos("'<"), vim.fn.getpos("'>"), { type = vim.fn.visualmode() })
  local first, last = vim.fn.line("'<"), vim.fn.line("'>")
  vim.api.nvim_win_set_cursor(0, cursor)
  return table.concat(region, "\n"), first, last
end

function M.send_buffer()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  M.send(table.concat(lines, "\n"), sent_region(1, #lines))
end

function M.send_object(motion)
  local text, first, last = object_text(motion)
  M.send(text, sent_region(first, last))
end

function M.send_paragraph()
  M.send_object("ip")
end

function M.send_line()
  local line = vim.api.nvim_win_get_cursor(0)[1]
  M.send(vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1] or "", sent_region(line, line))
end

function M.send_selection()
  local region = vim.fn.getregion(vim.fn.getpos("'<"), vim.fn.getpos("'>"), { type = vim.fn.visualmode() })
  local first, last = vim.fn.line("'<"), vim.fn.line("'>")
  M.send(table.concat(region, "\n"), sent_region(first, last))
end

return M
