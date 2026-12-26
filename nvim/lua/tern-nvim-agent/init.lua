--- Send text from Neovim to Tern agents in the same tab.
---
--- This is the Neovim half of tern-nvim-agent. It needs the Tern window
--- plugin from this repository (plugin.toml + window.luau) to be linked or
--- installed in Tern. Tern injects TERN_PANE into every pane it starts.
--- Agent listing uses `tern agents --json` / `tern inspect --json`; only
--- asking an agent uses the file bridge, because Tern has no CLI for
--- cx.agents:ask.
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
  -- How K previews a picture or text file:
  --   mode = "split" (default): split `ratio` of this Neovim's pane on `dir`
  --     ("auto" picks right when the pane is wider than tall, else down),
  --     opened as a Tern file block and closed with Ctrl+Shift+W.
  --   mode = "float": a small picture-in-picture in `corner` ("auto" picks the
  --     corner nearest the cursor) at `size`, closed with Ctrl+Shift+W.
  -- `mode` and `dir` may also be functions returning the choice.
  preview = {
    mode = "split",
    dir = "auto",
    ratio = 1 / 3,
    aspect = 2.0, -- fallback cell height / width ratio when Tern's CLI is unavailable
    corner = "auto",
    size = { 0.2, 0.2 },
  },
}

local sequence = 0

local function obj(value)
  return type(value) == "table" and value or {}
end

local function str(value)
  return type(value) == "string" and value or ""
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

--- Locate the Tern CLI. Tern sets TERN_EXE in every pane's environment.
local function tern_executable()
  local env_exe = vim.env.TERN_EXE
  if env_exe and env_exe ~= "" and vim.fn.executable(env_exe) == 1 then
    return env_exe
  end
  local resolved = vim.fn.exepath("tern")
  if resolved ~= "" and vim.fn.executable(resolved) == 1 then
    return resolved
  end
  return nil
end

--- Run `tern ...` and return its stdout, or nil + error message.
local function tern_cli(args, timeout_ms)
  local exe = tern_executable()
  if not exe then
    return nil, "没有找到 tern 可执行文件（TERN_EXE 未设置且 PATH 里没有 tern）"
  end
  local ok, job = pcall(vim.system, vim.list_extend({ exe }, args), { text = true })
  if not ok then
    return nil, "调用 tern 失败: " .. tostring(job)
  end
  local result = job:wait(timeout_ms or M.config.timeout_ms)
  if result.code ~= 0 then
    local err = vim.trim(result.stderr ~= "" and result.stderr or result.stdout)
    return nil, err ~= "" and err or ("tern " .. table.concat(args, " ") .. " 退出码 " .. tostring(result.code))
  end
  return result.stdout
end

---@param path string
---@return string
local function normalize_dir(path)
  local normalized = (tostring(path or ""):gsub("\\", "/")):gsub("/+$", "")
  if vim.fn.has("win32") == 1 then
    return normalized:lower()
  end
  return normalized
end

--- Tern pauses window-half timers while the window is idle, so the bridge
--- poller in window.luau may not run on its own. Run the plugin's dispatch
--- action through `tern ctl`, which reaches the window as a normal command
--- event and drains the queue without changing focus.
local function wake_window(pane)
  local tern_exe = tern_executable()
  if not tern_exe then
    return
  end
  local socket = vim.env.TERN_PANE_SOCKET
  local argv
  if socket and socket ~= "" then
    argv = {
      tern_exe,
      "ctl",
      "plugins",
      "run",
      "plugin.tern-nvim-agent.dispatch",
    }
  else
    -- Without a daemon relay endpoint (for example a headless test that only
    -- sets TERN_PANE), a redraw through `tern focus` is the fallback wake.
    argv = { tern_exe, "focus", tostring(pane) }
  end
  pcall(vim.fn.jobstart, argv, {
    stdout_buffered = false,
    stderr_buffered = false,
  })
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
  -- Every window shares one plugin data directory; naming the window lets the
  -- window halves leave each other's requests alone.
  local window_key = vim.env.TERN_WINDOW_KEY
  if window_key and window_key ~= "" then
    body.window = window_key
  end

  local envelope = vim.json.encode(body)
  local wrote, write_err = write_atomic(request_path, envelope)
  if not wrote then
    return nil, "写入 Tern 请求失败: " .. tostring(write_err)
  end

  wake_window(pane)
  local deadline = vim.uv.now() + (timeout_ms or M.config.timeout_ms)
  local next_wake = vim.uv.now() + 400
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
    if not response and vim.uv.now() >= next_wake then
      wake_window(pane)
      next_wake = vim.uv.now() + 400
    end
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

--- File links on one line: Markdown `[text](path)` / `![alt](path)` and Org
--- `[[path]]` / `[[path][desc]]`. Returns `{ target, first, last }` per link,
--- in order.
---@param line string
---@return { target: string, first: number, last: number }[]
local function image_links(line)
  local links = {}
  local function add(first, last, target)
    target = vim.trim(target)
    -- Markdown allows `<path>` and a trailing title: ![alt](path "title").
    target = target:match("^<(.*)>$") or target
    target = target:match("^(%S+)%s+[\"'].*[\"']$") or target
    -- Org writes file links as [[file:path]].
    target = target:gsub("^file:", "")
    if target ~= "" then
      links[#links + 1] = { target = target, first = first, last = last }
    end
  end

  local index = 1
  while true do
    local first, last, target = line:find("!?%[[^%]]*%]%(([^)]*)%)", index)
    if not first then
      break
    end
    add(first, last, target)
    index = last + 1
  end

  index = 1
  while true do
    local first, last, target = line:find("%[%[([^%]]+)%]", index)
    if not first then
      break
    end
    add(first, last, target)
    index = last + 1
  end

  return links
end

--- Absolute path of a link target written in `bufnr`, or nil + error.
---@param target string
---@param bufnr number
---@return string?, string?
local function resolve_target(target, bufnr)
  if target:match("^%a[%w+.-]*://") then
    return nil, nil
  end
  local path = target
  if path:sub(1, 1) == "~" then
    path = vim.fn.expand(path)
  end
  if not path:match("^%a:[/\\]") and not path:match("^[/\\]") then
    local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr))
    if not dir or dir == "" then
      dir = vim.uv.cwd()
    end
    path = vim.fs.joinpath(dir, path)
  end
  path = vim.fs.normalize(path)
  if not vim.uv.fs_stat(path) then
    return nil, "文件不存在：" .. path
  end
  return path, nil
end

--- The preview this Neovim opened last, so a new one replaces it and a second
--- request for the same picture focuses it instead of opening it again.
local preview_pane = nil
local preview_path = nil
local preview_mode = nil
local preview_temp = nil -- thumbnail file generated for an oversized image

-- Tern only decodes raster images up to 4096 px a side; bigger ones show blank.
local MAX_IMAGE_SIDE = 4096
local THUMB_SIDE = 1600

local function be16(bytes, pos)
  local a, b = string.byte(bytes, pos, pos + 1)
  return a * 256 + b
end

local function be32(bytes, pos)
  local a, b, c, d = string.byte(bytes, pos, pos + 3)
  return a * 16777216 + b * 65536 + c * 256 + d
end

local function le16(bytes, pos)
  local a, b = string.byte(bytes, pos, pos + 1)
  return a + b * 256
end

--- Pixel size of a PNG, JPEG or GIF from its header, or nil.
local function image_size(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local head = file:read(65536)
  file:close()
  if not head then
    return nil
  end
  if #head >= 24 and head:sub(1, 8) == "\137PNG\r\n\26\n" and head:sub(13, 16) == "IHDR" then
    return be32(head, 17), be32(head, 21)
  end
  if #head >= 10 and head:sub(1, 3) == "GIF" then
    return le16(head, 7), le16(head, 9)
  end
  if #head >= 4 and string.byte(head, 1) == 0xFF and string.byte(head, 2) == 0xD8 then
    local pos = 3
    while pos + 9 < #head and pos < 65536 do
      if string.byte(head, pos) ~= 0xFF then
        pos = pos + 1
      else
        while string.byte(head, pos) == 0xFF do
          pos = pos + 1
        end
        local marker = string.byte(head, pos)
        pos = pos + 1
        if marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
          -- standalone marker
        elseif pos + 2 > #head then
          break
        else
          local len = be16(head, pos)
          if marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
            if pos + 7 <= #head then
              return be16(head, pos + 5), be16(head, pos + 3)
            end
            break
          end
          pos = pos + len
        end
      end
    end
  end
  return nil
end

--- Write a thumbnail for an oversized image, returning its path or nil.
local function scale_image(path)
  local dst = vim.fn.tempname() .. ".png"
  local argv
  if vim.fn.has("win32") == 1 then
    local function quote(p)
      return "'" .. p:gsub("'", "''") .. "'"
    end
    local script = "Add-Type -AssemblyName System.Drawing; "
      .. "$i=[System.Drawing.Image]::FromFile(" .. quote(path) .. "); "
      .. "$s=[Math]::Min(1.0," .. tostring(THUMB_SIDE) .. "/[double][Math]::Max($i.Width,$i.Height)); "
      .. "$w=[Math]::Max(1,[int]($i.Width*$s)); $h=[Math]::Max(1,[int]($i.Height*$s)); "
      .. "$b=New-Object System.Drawing.Bitmap $w,$h; $g=[System.Drawing.Graphics]::FromImage($b); "
      .. "$g.DrawImage($i,0,0,$w,$h); $b.Save(" .. quote(dst) .. ",[System.Drawing.Imaging.ImageFormat]::Png); "
      .. "$g.Dispose(); $b.Dispose(); $i.Dispose()"
    argv = { "powershell", "-NoProfile", "-NonInteractive", "-Command", script }
  elseif vim.fn.has("mac") == 1 then
    argv = { "sips", "-Z", tostring(THUMB_SIDE), path, "--out", dst }
  else
    argv = { "magick", path, "-resize", THUMB_SIDE .. "x" .. THUMB_SIDE .. ">", dst }
  end
  local job = vim.fn.jobstart(argv, { stdout_buffered = true })
  if job <= 0 then
    return nil
  end
  local status = vim.fn.jobwait({ job }, 15000)[1]
  if status ~= 0 then
    if status == -1 then
      vim.fn.jobstop(job)
    end
    return nil
  end
  return vim.uv.fs_stat(dst) and dst or nil
end

--- The corner of this window nearest the cursor. A Tern float can only sit in
--- a corner of the pane it floats over, so this is as close to the link as it
--- gets.
---@return string
local function nearest_corner()
  local ok_row, row = pcall(vim.fn.winline)
  local ok_col, col = pcall(vim.fn.wincol)
  if not ok_row or not ok_col then
    return "br"
  end
  local height = vim.api.nvim_win_get_height(0)
  local width = vim.api.nvim_win_get_width(0)
  local top = row <= height / 2
  local left = col <= width / 2
  return (top and "t" or "b") .. (left and "l" or "r")
end

--- Pixel size of this Neovim's Tern pane, read from `tern inspect --json`.
--- Returns width, height, or nil when the CLI cannot be reached.
---@return number?, number?
local function pane_dimensions()
  local exe = str(vim.env.TERN_EXE)
  local pane = M.pane()
  if exe == "" or pane == nil then
    return nil
  end
  local stdout = {}
  local job = vim.fn.jobstart({ exe, "inspect", "--json" }, {
    stdout_buffered = true,
    on_stdout = function(_, lines)
      vim.list_extend(stdout, lines)
    end,
  })
  if job <= 0 then
    return nil
  end
  vim.wait(1000, function()
    return vim.fn.jobwait({ job }, 0)[1] ~= -1
  end, 20)
  if vim.fn.jobwait({ job }, 0)[1] == -1 then
    vim.fn.jobstop(job)
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(stdout, "\n"), { luanil = { object = true, array = true } })
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  for _, info in ipairs(decoded.panes or {}) do
    if info.pane == pane and type(info.width) == "number" and type(info.height) == "number" then
      return info.width, info.height
    end
  end
  return nil
end

--- Side of this Neovim's pane to split for a preview. `"auto"` compares the
--- pane's real pixel width and height (from Tern), picking the larger dimension:
--- right for a wide pane, down for a tall one. Falls back to estimated cells
--- when Tern's CLI is not available.
---@return string
local function split_dir()
  local defaults = obj(M.config.preview)
  local dir = defaults.dir
  if type(dir) == "function" then
    dir = dir()
  end
  if dir ~= nil and dir ~= "auto" then
    return dir
  end
  local width, height = pane_dimensions()
  if width == nil then
    width = vim.api.nvim_win_get_width(0)
    height = vim.api.nvim_win_get_height(0) * (tonumber(defaults.aspect) or 2.0)
  end
  return width > height and "right" or "down"
end

--- Ask Tern to preview `path` in a split pane or a float over this Neovim's
--- pane. Any preview this Neovim opened before is closed first, so there is
--- one at most. `opts.mode` is "split" or "float" (defaults to
--- `M.config.preview.mode`); split takes `opts.dir` ("right", "down", "left",
--- "up" or "auto") and `opts.ratio`, float takes `opts.corner` and `opts.size`.
--- Returns the preview's pane id, or nil + error.
---@param path string
---@param opts? { mode?: string | fun(): string, dir?: string | fun(): string, ratio?: number, corner?: string, size?: { number } }
---@return number?, string?
function M.preview(path, opts)
  path = str(path)
  if path == "" then
    return nil, "缺少预览路径"
  end
  if preview_temp ~= nil then
    pcall(vim.fn.delete, preview_temp)
    preview_temp = nil
  end

  local send_path = path
  local w, h = image_size(path)
  if w and h and math.max(w, h) > MAX_IMAGE_SIDE then
    local thumb = scale_image(path)
    if not thumb then
      return nil, ("图片 %dx%d 超过 Tern %dpx 上限，缩略图生成失败"):format(w, h, MAX_IMAGE_SIDE)
    end
    preview_temp = thumb
    send_path = thumb
  end

  local defaults = obj(M.config.preview)
  local options = obj(opts)
  local mode = options.mode or defaults.mode or "split"
  if type(mode) == "function" then
    mode = mode()
  end
  -- Same mode: the window half replaces the file in the existing pane. Only a
  -- switch between split and float closes the old pane first.
  if preview_pane ~= nil and preview_mode ~= mode then
    pcall(M.close_preview, preview_pane)
  end

  local op, body
  if mode == "split" then
    local dir = options.dir
    if type(dir) == "function" then
      dir = dir()
    end
    if dir == nil or dir == "auto" then
      dir = split_dir()
    end
    op = "preview_split"
    body = {
      path = send_path,
      dir = dir,
      ratio = options.ratio or defaults.ratio or (1 / 3),
    }
  elseif mode == "float" then
    local corner = options.corner or defaults.corner
    if corner == nil or corner == "auto" then
      corner = nearest_corner()
    end
    op = "preview"
    body = {
      path = send_path,
      corner = corner,
      size = options.size or defaults.size,
    }
  else
    return nil, "未知的预览方式：" .. tostring(mode)
  end

  local response, err = request(op, body)
  if not response then
    if preview_temp ~= nil then
      pcall(vim.fn.delete, preview_temp)
      preview_temp = nil
    end
    return nil, err
  end
  preview_pane = tonumber(response.pane)
  preview_path = path
  preview_mode = mode
  return preview_pane
end

--- Close a preview pane (default: the one this Neovim opened last). Tern only
--- closes the preview this window opened last, never another pane.
--- Returns true, or false + error.
---@param pane? number
---@return boolean, string?
function M.close_preview(pane)
  pane = tonumber(pane) or preview_pane
  if pane == nil then
    return true
  end
  if preview_pane == pane then
    preview_pane = nil
    preview_path = nil
    preview_mode = nil
  end
  local response, err = request("close_preview", { pane = pane })
  if not response then
    return false, err
  end
  return true
end

--- Give the keyboard to a preview (default: the one this Neovim opened last):
--- Ctrl+Shift+W closes it. Returns false when there is nothing to focus,
--- for example because it was closed by hand.
---@param pane? number
---@return boolean, string?
function M.focus_preview(pane)
  pane = tonumber(pane) or preview_pane
  if pane == nil then
    return false, "没有打开的预览"
  end
  local response, err = request("focus_preview", { pane = pane })
  if not response then
    return false, err
  end
  if response.focused ~= true then
    if preview_pane == pane then
      preview_pane = nil
      preview_path = nil
      preview_mode = nil
    end
    return false, "预览已经关闭"
  end
  return true
end

--- Absolute path of the image link on the cursor's line: the link under the
--- cursor when there is one, else the first on the line. Silent: nothing is
--- notified, so callers that run on every cursor move can use it.
---@return string?, string?
function M.image_path_under_cursor()
  local bufnr = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local line = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1] or ""
  local links = image_links(line)
  if #links == 0 then
    return nil, "当前行没有图片链接"
  end

  local column = cursor[2] + 1
  local chosen = links[1]
  for _, link in ipairs(links) do
    if column >= link.first and column <= link.last then
      chosen = link
      break
    end
  end
  return resolve_target(chosen.target, bufnr)
end

--- Preview the image link on the cursor's line in Tern.
--- Returns the preview's pane id, or nil + error.
---@param opts? { corner?: string, size?: { number } }
---@return number?, string?
function M.preview_under_cursor(opts)
  local path, resolve_err = M.image_path_under_cursor()
  if not path then
    local message = resolve_err or "无法解析图片路径"
    notify(vim.log.levels.ERROR, message)
    return nil, message
  end
  local pane, err = M.preview(path, opts)
  if not pane then
    notify(vim.log.levels.ERROR, ("预览失败：%s"):format(err or "未知错误"))
    return nil, err
  end
  return pane
end

--- Preview the link on the cursor's line, or hand the keyboard to the preview
--- already showing it: asking twice for the same file focuses it
--- (Ctrl+Shift+W closes it), asking for another one replaces it. Silent, so a caller can fall back to something else when the
--- line has no link. Returns the preview's pane id, or nil + error.
---@param opts? { mode?: string | fun(): string, dir?: string | fun(): string, ratio?: number, corner?: string, size?: { number } }
---@return number?, string?
function M.preview_or_focus_under_cursor(opts)
  local path, resolve_err = M.image_path_under_cursor()
  if not path then
    return nil, resolve_err
  end
  if preview_pane ~= nil and preview_path == path then
    local focused = M.focus_preview(preview_pane)
    if focused then
      return preview_pane
    end
  end
  return M.preview(path, opts)
end

--- Find the current pane's tab, session and cwd from `tern inspect --json`.
---@param pane number
---@return { tab: number, session: number, cwd: string }, string?
local function pane_info(pane)
  local stdout, err = tern_cli({ "inspect", "--json" })
  if not stdout then
    return { tab = 0, session = 0, cwd = "" }, err
  end
  local ok, data = pcall(vim.json.decode, stdout)
  if not ok or type(data) ~= "table" then
    return { tab = 0, session = 0, cwd = "" }, "解析 tern inspect 输出失败"
  end
  for _, session in ipairs(obj(data.sessions)) do
    for _, tab in ipairs(obj(session.tabs)) do
      for _, block in ipairs(obj(tab.blocks)) do
        if tonumber(block.id) == pane then
          return {
            tab = tonumber(tab.id) or 0,
            session = tonumber(session.id) or 0,
            cwd = str(block.cwd),
          }
        end
      end
    end
  end
  return { tab = 0, session = 0, cwd = "" }
end

--- List agents in this Tern window via `tern agents --json`.
--- filter may be a function(agent) -> boolean or a field table, e.g. { same_tab = true }.
--- Returns a list sorted by same tab/session/focus, or nil + error.
function M.agents(filter)
  if not M.pane() then
    return nil, "当前不在 Tern 窗格内（未设置 TERN_PANE）"
  end
  local stdout, err = tern_cli({ "agents", "--json" })
  if not stdout then
    return nil, err
  end
  local ok, agents = pcall(vim.json.decode, stdout)
  if not ok or type(agents) ~= "table" then
    return nil, "解析 tern agents 输出失败: " .. tostring(agents)
  end
  local self_info = pane_info(M.pane())
  local self_cwd = normalize_dir(self_info.cwd)
  local result = {}
  for _, item in ipairs(agents) do
    local agent = obj(item)
    local command = str(agent.command)
    if command == "" then
      command = str(agent.agent_command)
    end
    local state = str(agent.state)
    local cwd = str(agent.cwd)
    local tab = tonumber(agent.tab) or 0
    local session = tonumber(agent.session) or 0
    local row = {
      pane = tonumber(agent.pane) or 0,
      address = tostring(agent.pane or ""),
      command = command,
      model = str(agent.model),
      cwd = cwd,
      state = state,
      status = state,
      last_message = str(agent.last_message),
      delivery_error = str(agent.delivery_error),
      title = str(agent.title),
      tab = tab,
      session = session,
      same_tab = self_info.tab ~= 0 and tab == self_info.tab,
      same_session = self_info.session ~= 0 and session == self_info.session,
      same_cwd = self_cwd ~= "" and normalize_dir(cwd) == self_cwd,
      focused = agent.focused == true,
      kind = str(agent.kind),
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

--- CodeBuddy stores sessions under ~/.codebuddy/projects/<encoded-cwd>/<id>.jsonl.
---@param cwd string
---@return string
local function encode_project_dir(cwd)
  local normalized = (vim.fs.normalize(cwd):gsub("/+$", ""))
  return (normalized:gsub("[/\\:]+", "-")):lower()
end

---@param cwd string
---@return string?
local function codebuddy_project_dir(cwd)
  local projects = vim.fs.joinpath(vim.fn.expand("~"), ".codebuddy", "projects")
  local target = encode_project_dir(cwd)
  local handle = vim.uv.fs_scandir(projects)
  if not handle then
    return nil
  end
  while true do
    local name, typ = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if (typ == "directory" or typ == nil) and name:lower() == target then
      local dir = vim.fs.joinpath(projects, name)
      local stat = vim.uv.fs_stat(dir)
      if stat and stat.type == "directory" then
        return dir
      end
    end
  end
  return nil
end

---@param dir string
---@return { path: string, mtime: number }[]
local function session_files(dir)
  local files = {}
  local handle = vim.uv.fs_scandir(dir)
  if not handle then
    return files
  end
  while true do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:match("%.jsonl$") then
      local path = vim.fs.joinpath(dir, name)
      local stat = vim.uv.fs_stat(path)
      if stat and stat.type == "file" then
        files[#files + 1] = {
          path = path,
          mtime = (stat.mtime and stat.mtime.sec or 0) * 1000 + math.floor((stat.mtime and stat.mtime.nsec or 0) / 1e6),
        }
      end
    end
  end
  table.sort(files, function(a, b)
    if a.mtime ~= b.mtime then
      return a.mtime > b.mtime
    end
    return a.path < b.path
  end)
  return files
end

---@param path string
---@return string?
local function read_text(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local text = file:read("*a")
  file:close()
  return text
end

--- The last `max_bytes` of a file, dropping a leading partial line.
---@param path string
---@param max_bytes number
---@return string?
local function read_tail(path, max_bytes)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local size = file:seek("end")
  local start = math.max(0, size - max_bytes)
  file:seek("set", start)
  local text = file:read("*a") or ""
  file:close()
  if start > 0 then
    local newline = text:find("\n", 1, true)
    text = newline and text:sub(newline + 1) or ""
  end
  return text
end

--- Plain text of one transcript entry, or "" when it carries none.
---@param entry table
---@return string
local function message_text(entry)
  local content = entry.content
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return ""
  end
  local parts = {}
  for _, part in ipairs(content) do
    if type(part) == "table" then
      local kind = str(part.type)
      if kind == "input_text" or kind == "output_text" or kind == "text" then
        local text = str(part.text)
        if text ~= "" then
          parts[#parts + 1] = text
        end
      end
    end
  end
  return table.concat(parts, "\n")
end

--- The last few messages of a saved session, for pickers that preview them.
--- Reads only the tail of the transcript, so a long session stays cheap.
--- Returns a list of { role, text }, or nil + error.
---@param session { id: string, cwd: string }
---@param opts? { count?: number, max_bytes?: number }
function M.session_preview(session, opts)
  opts = opts or {}
  local id = str(obj(session).id)
  local cwd = str(obj(session).cwd)
  if id == "" then
    return nil, "缺少 session id"
  end
  local dir = codebuddy_project_dir(cwd)
  if not dir then
    return nil, "找不到这个工作区的会话记录"
  end
  local path = vim.fs.joinpath(dir, id .. ".jsonl")
  local tail = read_tail(path, opts.max_bytes or 512 * 1024)
  if tail == nil then
    return nil, "找不到这个 session 的记录"
  end

  local messages = {}
  for line in tail:gmatch("[^\r\n]+") do
    local ok, entry = pcall(vim.json.decode, line)
    if ok and type(entry) == "table" and entry.type == "message" then
      local role = str(entry.role)
      if role == "user" or role == "assistant" then
        local text = message_text(entry)
        if text ~= "" then
          messages[#messages + 1] = { role = role, text = text }
        end
      end
    end
  end

  local count = tonumber(opts.count) or 6
  if #messages > count then
    local kept = {}
    for index = #messages - count + 1, #messages do
      kept[#kept + 1] = messages[index]
    end
    messages = kept
  end
  return messages, nil
end

--- Tool call ids from the agent transcript, used to find its session JSONL
--- when the project directory holds sessions from several chats.
---@param pane? number
---@return string[]
local function transcript_call_ids(pane)
  if not pane then
    return {}
  end
  local stdout = tern_cli({ "agents", "transcript", tostring(pane), "--last", "200", "--json" })
  if not stdout then
    return {}
  end
  local ok, messages = pcall(vim.json.decode, stdout)
  if not ok or type(messages) ~= "table" then
    return {}
  end
  local ids = {}
  for _, message in ipairs(messages) do
    for _, tool in ipairs(obj(obj(message).tools)) do
      local id = str(tool.key):match("^tool:(.+)$")
      if id then
        ids[#ids + 1] = id
      end
    end
  end
  return ids
end

---@param files { path: string, mtime: number }[]
---@param pane? number
---@return string?
local function choose_session_file(files, pane)
  if #files == 0 then
    return nil
  end
  if #files > 1 then
    local ids = transcript_call_ids(pane)
    if #ids > 0 then
      for i = 1, math.min(#files, 20) do
        local text = read_text(files[i].path)
        if text then
          for _, id in ipairs(ids) do
            if text:find('"callId":"' .. id .. '"', 1, true) then
              return files[i].path
            end
          end
        end
      end
    end
  end
  return files[1].path
end

---@param lines string[]
---@return string
local function lines_text(lines)
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

---@param path string
---@return string[]
local function read_lines(path)
  local file = io.open(path, "rb")
  if not file then
    return {}
  end
  local text = file:read("*a")
  file:close()
  if text == "" then
    return {}
  end
  local lines = {}
  local start = 1
  while true do
    local pos = text:find("\n", start, true)
    if not pos then
      break
    end
    lines[#lines + 1] = text:sub(start, pos - 1):gsub("\r$", "")
    start = pos + 1
  end
  if start <= #text then
    lines[#lines + 1] = text:sub(start):gsub("\r$", "")
  end
  return lines
end

--- Unified diff from the AI baseline snapshot to the current file on disk.
--- Returns "" when identical; nil + err when the file has no AI file-history.
---@param path string
---@return string? diff, string? err
function M.file_diff(path)
  local info = M.file_history_for_path(path)
  if not info then
    return nil, "没有找到 AI 修改前快照"
  end
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return nil, "文件不存在：" .. path
  end
  local baseline = lines_text(info.baseline or {})
  local current = lines_text(read_lines(path))
  if baseline == current then
    return ""
  end
  local body = vim.diff(baseline, current, { result_type = "unified", ctxlen = 3 })
  return ("--- %s (AI 修改前)\n+++ %s (当前)\n"):format(path, path) .. body
end

--- Read the tail of a JSONL session file and return its last file-history-snapshot record.
---@param session_file string
---@param max_bytes? number
---@return table?
local function last_snapshot(session_file, max_bytes)
  local stat = vim.uv.fs_stat(session_file)
  if not stat or stat.type ~= "file" then
    return nil
  end
  local size = stat.size or 0
  local limit = max_bytes or (512 * 1024)
  local function scan(chunk)
    local best = nil
    for line in (chunk .. "\n"):gmatch("(.-)\n") do
      line = line:gsub("\r$", "")
      if line:find('"type":"file-history-snapshot"', 1, true) then
        local ok, record = pcall(vim.json.decode, line)
        if ok and type(record) == "table" and record.type == "file-history-snapshot" then
          best = record
        end
      end
    end
    return best
  end

  local file = io.open(session_file, "rb")
  if not file then
    return nil
  end
  local start = math.max(0, size - limit)
  if start > 0 then
    file:seek("set", start)
    local chunk = file:read("*a")
    if start > 0 then
      local nl = chunk:find("\n", 1, true)
      chunk = nl and chunk:sub(nl + 1) or ""
    end
    local best = scan(chunk)
    if best then
      file:close()
      return best
    end
  end
  file:seek("set", 0)
  local chunk = file:read("*a")
  file:close()
  return scan(chunk)
end

---@class TernFileHistoryEntry
---@field path string
---@field baseline_path? string
---@field session string
---@field session_file string
---@field cwd string
---@field existed_at_track boolean
---@field backup string

---@return { at: number, entries: TernFileHistoryEntry[] }
local function recent_file_history()
  local now = vim.uv.now()
  local cached = M._recent_history
  if cached and now - cached.at < 10000 then
    return cached
  end
  local projects = vim.fs.joinpath(vim.fn.expand("~"), ".codebuddy", "projects")
  local candidates = {}
  local dirs = vim.uv.fs_scandir(projects)
  if dirs then
    while true do
      local dir_name, dir_type = vim.uv.fs_scandir_next(dirs)
      if not dir_name then
        break
      end
      if dir_type == "directory" or dir_type == nil then
        local project_dir = vim.fs.joinpath(projects, dir_name)
        local files = vim.uv.fs_scandir(project_dir)
        if files then
          while true do
            local name = vim.uv.fs_scandir_next(files)
            if not name then
              break
            end
            if name:match("%.jsonl$") then
              local path = vim.fs.joinpath(project_dir, name)
              local stat = vim.uv.fs_stat(path)
              if stat and stat.type == "file" and (stat.size or 0) > 0 then
                candidates[#candidates + 1] = {
                  path = path,
                  session = name:gsub("%.jsonl$", ""),
                  mtime = (stat.mtime and stat.mtime.sec or 0) * 1000
                    + math.floor((stat.mtime and stat.mtime.nsec or 0) / 1e6),
                }
              end
            end
          end
        end
      end
    end
  end
  table.sort(candidates, function(a, b)
    return a.mtime > b.mtime
  end)

  local entries = {}
  for i = 1, math.min(#candidates, 8) do
    local candidate = candidates[i]
    local snapshot = last_snapshot(candidate.path)
    if snapshot and type(snapshot.snapshot) == "table" then
      local cwd = str(snapshot.cwd)
      local tracked = obj(snapshot.snapshot.trackedFileBackups)
      local history_dir = vim.fs.joinpath(vim.fn.expand("~"), ".codebuddy", "file-history", candidate.session)
      for key, info in pairs(tracked) do
        local data = obj(info)
        local backup = str(data.backupFileName)
        if backup ~= "" and cwd ~= "" then
          local path = key
          if not path:match("^%a:[/\\]") and not path:match("^[/\\]") then
            path = vim.fs.joinpath(cwd, path)
          end
          path = vim.fs.normalize(path)
          local existed = data.existedAtTrack ~= false
          local baseline_file = nil
          if existed then
            baseline_file = vim.fs.joinpath(history_dir, (backup:gsub("@v%d+$", "@v1")))
            if not vim.uv.fs_stat(baseline_file) then
              baseline_file = nil
            end
          end
          if not existed or baseline_file then
            entries[#entries + 1] = {
              path = path,
              baseline_path = baseline_file,
              session = candidate.session,
              session_file = candidate.path,
              cwd = cwd,
              existed_at_track = existed,
              backup = backup,
            }
          end
        end
      end
    end
  end
  M._recent_history = { at = now, entries = entries }
  return M._recent_history
end

--- Latest file-history entry for `path` among recent CodeBuddy sessions.
--- Returns the pre-AI baseline lines (empty for a new file) and session metadata.
---@param path string
---@return { path: string, baseline: string[], session: string, session_file: string, cwd: string, existed_at_track: boolean, backup: string }?
function M.file_history_for_path(path)
  local target = normalize_dir(vim.fs.normalize(path))
  local index = recent_file_history()
  for _, entry in ipairs(index.entries) do
    if normalize_dir(entry.path) == target then
      local baseline = entry.baseline_path and read_lines(entry.baseline_path) or {}
      return {
        path = entry.path,
        baseline = baseline,
        session = entry.session,
        session_file = entry.session_file,
        cwd = entry.cwd,
        existed_at_track = entry.existed_at_track,
        backup = entry.backup,
      }
    end
  end
  return nil
end

--- Extract the exact path a CodeBuddy edit tool call targeted.
---@param name string
---@param arguments any
---@return string?
local function edited_path(name, arguments)
  if not ({
    edit = true,
    write = true,
    multiedit = true,
    notebookedit = true,
    edit_file = true,
    write_file = true,
    create_file = true,
    replace_in_file = true,
  })[name:lower()] then
    return nil
  end
  if type(arguments) == "string" then
    local ok, decoded = pcall(vim.json.decode, arguments)
    if not ok then
      return nil
    end
    arguments = decoded
  end
  if type(arguments) ~= "table" then
    return nil
  end
  local path = str(arguments.file_path)
  if path == "" then
    path = str(arguments.path)
  end
  if path == "" then
    return nil
  end
  return path
end

--- Files changed by an agent through CodeBuddy's edit tools, newest edit first.
--- Reads CodeBuddy's session JSONL for the agent's cwd; the session is matched
--- by transcript call ids when the project has several sessions.
---@param agent TernAgent|number
---@return { path: string, count: number, last_at: number }[]? entries, string? err, string? session_file
function M.changed_files(agent)
  local pane, cwd
  if type(agent) == "table" then
    pane = tonumber(agent.pane)
    cwd = str(agent.cwd)
  else
    pane = tonumber(agent)
  end
  if not cwd or cwd == "" then
    local list, err = M.agents()
    if not list then
      return nil, err
    end
    if not pane then
      return nil, "缺少目标 agent 的 pane id"
    end
    local found
    for _, item in ipairs(list) do
      if item.pane == pane then
        found = item
        break
      end
    end
    if not found then
      return nil, "找不到目标 agent"
    end
    cwd = found.cwd
  end
  if cwd == "" then
    return nil, "agent 没有工作目录"
  end
  local dir = codebuddy_project_dir(cwd)
  if not dir then
    return nil, "没有找到 CodeBuddy 会话目录：" .. cwd
  end
  local session = choose_session_file(session_files(dir), pane)
  if not session then
    return nil, "没有找到 CodeBuddy 会话文件：" .. dir
  end
  local text = read_text(session)
  if not text then
    return nil, "读取 CodeBuddy 会话文件失败：" .. session
  end

  local changed = {}
  local entries = {}
  for line in text:gmatch("[^\r\n]+") do
    local ok, record = pcall(vim.json.decode, line)
    if ok and type(record) == "table" and record.type == "function_call" then
      local path = edited_path(str(record.name), record.arguments)
      if path then
        if not path:match("^%a:[/\\]") and not path:match("^[/\\]") then
          path = vim.fs.joinpath(cwd, path)
        end
        path = vim.fs.normalize(path)
        local key = normalize_dir(path)
        local entry = changed[key]
        if not entry then
          entry = { path = path, count = 0, last_at = 0 }
          changed[key] = entry
          entries[#entries + 1] = entry
        end
        entry.count = entry.count + 1
        local ts = tonumber(record.timestamp)
        if ts and ts > entry.last_at then
          entry.last_at = ts
        end
      end
    end
  end
  table.sort(entries, function(a, b)
    if a.last_at ~= b.last_at then
      return a.last_at > b.last_at
    end
    return normalize_dir(a.path) < normalize_dir(b.path)
  end)
  return entries, nil, session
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

--- List the saved sessions of the agent running in `agent` (an agent table or
--- a pane id). Tern's CLI can only show them in a real pane, so the window
--- half reads the agent's session list for us.
--- Returns a list of { id, title, cwd, updated_at }, or nil + error.
function M.sessions(agent)
  local target = type(agent) == "table" and agent.pane or agent
  target = tonumber(target)
  if not target then
    return nil, "缺少目标 agent 的 pane id"
  end
  local response, err = request("sessions", { pane = target })
  if not response then
    return nil, err
  end
  return obj(response.sessions), nil, str(response.agent)
end

--- Reopen a saved session next to `agent`'s pane and close the old pane.
--- Returns the new pane id, or nil + error.
function M.switch_session(agent, session_id)
  local target = type(agent) == "table" and agent.pane or agent
  target = tonumber(target)
  if not target then
    return nil, "缺少目标 agent 的 pane id"
  end
  session_id = str(session_id)
  if session_id == "" then
    return nil, "缺少 session id"
  end
  local response, err = request("switch", { pane = target, session = session_id })
  if not response then
    return nil, err
  end
  return tonumber(response.pane), nil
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

--- Reload a clean buffer whose file changed on disk; report conflicts for dirty ones.
--- Returns "clean", "reloaded", "conflict", or "none".
local function sync_buffer_with_disk(bufnr)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return "none"
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or not vim.uv.fs_stat(name) then
    return "none"
  end

  if not vim.bo[bufnr].modified then
    local read_ok, disk_lines = pcall(vim.fn.readfile, name)
    if not read_ok or type(disk_lines) ~= "table" then
      return "none"
    end
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    if #disk_lines == #buf_lines then
      local same = true
      for i = 1, #disk_lines do
        if disk_lines[i] ~= buf_lines[i] then
          same = false
          break
        end
      end
      if same then
        return "clean"
      end
    end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, disk_lines)
    vim.bo[bufnr].modified = false
    return "reloaded"
  end

  local prev_autoread = vim.o.autoread
  if not prev_autoread then
    vim.o.autoread = true
  end
  local _, output = pcall(vim.fn.execute, "silent checktime " .. bufnr)
  if not prev_autoread then
    vim.o.autoread = prev_autoread
  end
  local text = type(output) == "string" and output or ""
  if text:match("W12") or text:find("has changed", 1, true) or text:find("has been changed", 1, true) then
    return "conflict"
  end
  return "clean"
end

local function save_buffer(bufnr)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "buffer 已失效"
  end
  if not vim.bo[bufnr].modified then
    return true
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return false, "buffer 没有文件名"
  end
  local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("silent write!")
  end)
  if not ok then
    return false, tostring(err)
  end
  return true
end

local function find_sent_range(lines, sent_lines, preferred_first)
  if not sent_lines or #sent_lines == 0 then
    return nil
  end
  local total = #lines
  local count = #sent_lines
  local function matches(start)
    if start < 1 or start + count - 1 > total then
      return false
    end
    for i = 1, count do
      if lines[start + i - 1] ~= sent_lines[i] then
        return false
      end
    end
    return true
  end
  if matches(preferred_first) then
    return preferred_first, preferred_first + count - 1
  end
  local best_start = nil
  local best_distance = nil
  for start = 1, total - count + 1 do
    if matches(start) then
      local distance = math.abs(start - preferred_first)
      if best_distance == nil or distance < best_distance then
        best_start = start
        best_distance = distance
      end
    end
  end
  if best_start then
    return best_start, best_start + count - 1
  end
  return nil
end

--- The buffer range this send covers, with the buffer's changedtick and text.
--- Mirrors the Herdr integration so sent paragraphs can be fenced in Markdown.
local function sent_region(first, last)
  local bufnr = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(bufnr, math.max(first - 1, 0), last, false)
  return {
    bufnr = bufnr,
    tick = vim.b[bufnr].changedtick,
    first = first,
    last = last,
    lines = lines,
    sent_at = os.date("%Y-%m-%d %H:%M:%S"),
  }
end

--- Mark a sent span in a Markdown buffer with ~~~ fences (timestamp on top).
function mark_sent(region)
  local bufnr = region.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].filetype ~= "markdown" then
    return
  end
  local sync = sync_buffer_with_disk(bufnr)
  if sync == "conflict" then
    notify(vim.log.levels.WARN, "文件已被其他进程修改且当前 buffer 有未保存改动，未标记已发送内容")
    return
  end
  local reloaded = sync == "reloaded"
  if not reloaded and vim.b[bufnr].changedtick ~= region.tick then
    notify(vim.log.levels.WARN, "发送期间 buffer 被改过，没有标记已发送的范围")
    return
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local first, last = region.first, region.last
  if reloaded and region.lines and #region.lines > 0 then
    local found_first, found_last = find_sent_range(lines, region.lines, region.first)
    if not found_first then
      notify(vim.log.levels.WARN, "文件已被其他进程修改，未找到已发送内容，没有标记")
      return
    end
    first, last = found_first, found_last
  end
  if first < 1 or last > #lines or first > last then
    notify(vim.log.levels.WARN, "发送范围超出当前文件，没有标记已发送内容")
    return
  end
  local before = lines[first - 1]
  if before and before:match("^~~~") and lines[last + 1] == "~~~" then
    return
  end
  vim.api.nvim_buf_set_lines(bufnr, first - 1, first - 1, false, { ("~~~(%s)"):format(region.sent_at) })
  vim.api.nvim_buf_set_lines(bufnr, last + 1, last + 1, false, { "~~~" })
  if vim.api.nvim_buf_get_name(bufnr) ~= "" then
    local saved, save_err = save_buffer(bufnr)
    if not saved then
      notify(vim.log.levels.WARN, ("已标记已发送内容，但自动保存失败：%s"):format(tostring(save_err)))
    end
  end
end

--- Resolve a target agent like send() does (tab → session → all) and pass it to
--- on_select: directly when the current tab holds one agent, else via picker.
---@param prompt? string
---@param on_select fun(agent: TernAgent)
function M.select_agent(prompt, on_select)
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
    on_select(list[1])
    return
  end
  vim.ui.select(list, {
    prompt = prompt or ("选择 Tern agent（%s）"):format(SCOPES[scope] or scope),
    format_item = M.display,
  }, function(agent)
    if agent then
      on_select(agent)
    end
  end)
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
  M.select_agent(nil, function(agent)
    deliver(agent, text, region)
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

local function notify_wrap_saved_failure(err)
  notify(vim.log.levels.WARN, ("已包裹内容，但自动保存失败：%s"):format(tostring(err)))
end

local function wrap_range(first, last)
  local bufnr = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  if first > last then
    first, last = last, first
  end
  if first < 1 or last > #lines or first > last then
    notify(vim.log.levels.WARN, "没有可以包裹的内容")
    return
  end
  local selected = vim.api.nvim_buf_get_lines(bufnr, first - 1, last, false)
  if table.concat(selected, ""):match("^%s*$") then
    notify(vim.log.levels.WARN, "没有可以包裹的内容")
    return
  end
  local before = lines[first - 1]
  if before and before:match("^~~~") and lines[last + 1] == "~~~" then
    return
  end
  local stamp = os.date("%Y-%m-%d %H:%M:%S")
  vim.api.nvim_buf_set_lines(bufnr, first - 1, first - 1, false, { ("~~~(%s)"):format(stamp) })
  vim.api.nvim_buf_set_lines(bufnr, last + 1, last + 1, false, { "~~~" })
  if vim.api.nvim_buf_get_name(bufnr) ~= "" then
    local saved, save_err = save_buffer(bufnr)
    if not saved then
      notify_wrap_saved_failure(save_err)
    end
  end
end

local function with_synced_buffer(fn)
  local bufnr = vim.api.nvim_get_current_buf()
  if vim.bo[bufnr].filetype ~= "markdown" then
    notify(vim.log.levels.WARN, "只有 markdown buffer 支持 ~~~ 包裹")
    return
  end
  local sync = sync_buffer_with_disk(bufnr)
  if sync == "conflict" then
    notify(vim.log.levels.WARN, "文件已被其他进程修改且当前 buffer 有未保存改动，未包裹")
    return
  end
  fn()
end

--- Manually wrap a line range with ~~~ fences (date stamp on top) and save, without sending.
function M.wrap_range(first, last)
  with_synced_buffer(function()
    wrap_range(first, last)
  end)
end

function M.wrap_paragraph()
  with_synced_buffer(function()
    local _, first, last = object_text("ip")
    wrap_range(first, last)
  end)
end

function M.wrap_line()
  with_synced_buffer(function()
    local line = vim.api.nvim_win_get_cursor(0)[1]
    wrap_range(line, line)
  end)
end

function M.wrap_buffer()
  with_synced_buffer(function()
    wrap_range(1, vim.api.nvim_buf_line_count(0))
  end)
end

function M.wrap_selection()
  with_synced_buffer(function()
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    wrap_range(first, last)
  end)
end

return M
