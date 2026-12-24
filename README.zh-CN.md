# tern-nvim-agent

[English](README.md) | 简体中文

从 Neovim 向 Tern 同一标签页（分屏）里的 agent 发送文本。

需要 **Tern 1.0.3 或更新版本**——窗口半边会调用 `cx.agents:try_ask`，旧版本没有这个 API。

仓库包含两半：

- **Tern 窗口插件**（仓库根目录，`plugin.toml` + `window.luau`）：用 Tern 的 `cx.agents:list()` 识别 agent，用 `cx.agents:try_ask` 投递 prompt。
- **Neovim 客户端**（`nvim/lua/tern-nvim-agent/init.lua`）：在 Tern 窗格内运行 Neovim 时，通过插件数据目录里的文件桥接调用上述 API。它通过 Tern CLI 列出 agent，以“当前 tab 唯一 agent 直接发，否则选择”的方式发送 prompt，并从 CodeBuddy 会话记录读取修改文件列表和 AI diff 快照。

## 需要 Tern SDK 吗？

不需要。Tern SDK（`stencil-hq/tern-sdk`）主要是官方示例插件和 Luau 类型定义 `tern.d.luau` 的集合；插件运行时不需要它。本插件只依赖 Tern 自带的 `tern` 全局 API（`cx.agents`、`cx.session`、`tern.fs`、`tern.timer`、`tern.json`）。

需要类型检查时可以生成本机 Tern 对应的类型声明：

```sh
tern plugin types .
# 然后在编辑器 / luau-lsp 中引用生成的 tern.d.luau
```

## 安装 Tern 插件

从 GitHub 安装（仓库根目录就是插件包）：

```sh
tern plugin install github.com/ZhiruiLi/tern-nvim-agent
```

本地开发时克隆到 `C:\projects\tern-nvim-agent`（任意位置都可以）并链接，Tern 会在文件保存后自动重载：

```sh
git clone https://github.com/ZhiruiLi/tern-nvim-agent.git C:/projects/tern-nvim-agent
tern plugin link C:/projects/tern-nvim-agent
tern plugin list   # 应看到 tern-nvim-agent ... 就绪
```

卸载/取消链接：

```sh
tern plugin unlink tern-nvim-agent
# 或已安装副本：tern plugin remove tern-nvim-agent
```

## 安装 Neovim 客户端

把仓库里的 `nvim` 目录加入 Neovim 的 `runtimepath`（或把其中的 `lua/tern-nvim-agent` 复制到你的配置目录）：

```lua
vim.opt.runtimepath:append("C:/projects/tern-nvim-agent/nvim")
local tern = require("tern-nvim-agent")

vim.keymap.set("n", "<leader>hp", tern.send_paragraph, { desc = "Send paragraph to Tern agent" })
vim.keymap.set("n", "<leader>hl", tern.send_line, { desc = "Send line to Tern agent" })
vim.keymap.set("n", "<leader>hb", tern.send_buffer, { desc = "Send buffer to Tern agent" })
vim.keymap.set("v", "<leader>hv", tern.send_selection, { desc = "Send selection to Tern agent" })
```

发送范围选择顺序：

1. 当前 tab 只有一个 agent 时直接发送（含 `working` 状态提示）；
2. 当前 tab 有多个 agent 时用 `vim.ui.select` 选择；
3. 当前 tab 没有 agent 时依次放宽到当前 session、整个 Tern 窗口。

发送成功后，如果当前 buffer 是 Markdown，会用 `~~~(时间)` / `~~~` 把发出去的几行围起来，方便区分已发送内容。

### Lua API

```lua
local tern = require("tern-nvim-agent")

tern.available()                      -- 是否在 Tern 窗格内（有 TERN_PANE）
tern.ping()                           -- 测试插件桥接是否可用
tern.agents()                         -- 列出本窗口 agent（或传 { same_tab = true } / 函数过滤）
tern.agents({ same_tab = true })
tern.display(agent)                   -- 选择器/通知里使用的展示文本
tern.ask(agent_or_pane, "prompt")     -- 直接发给指定 agent，返回 ok, err
tern.changed_files(agent)             -- 该 agent 通过编辑工具改过的文件 {path, count, last_at}
tern.file_history_for_path(path)      -- 最近 CodeBuddy 会话中该文件的 AI 前 baseline 快照
tern.file_diff(path)                  -- AI baseline 到当前磁盘文件的 unified diff
tern.select_agent(prompt, on_select)  -- 按 tab → session → 全部策略选择一个 agent
tern.send("text")                     -- 按 tab → session → 全部策略选择并发送
tern.send_paragraph() / send_line() / send_buffer() / send_selection()
tern.setup({ timeout_ms = 3000, poll_ms = 20, data_dir = nil })
```

`agents()` 返回的每条记录：

| 字段 | 含义 |
| --- | --- |
| `pane` / `address` | agent 所在 pane id |
| `command` / `model` | agent 命令与模型（未知为空串） |
| `cwd` | 工作目录 |
| `state` / `status` | `idle` / `working` / `waiting_input` / `exited` |
| `last_message` | 最后一条助手消息（Tern 提供时） |
| `title` / `tab` / `session` | 所在 pane 标题、tab id、session id |
| `same_tab` / `same_session` / `same_cwd` | 是否与当前 Neovim 的 pane 同 tab / 同 session / 同目录 |
| `focused` | 是否当前聚焦 pane |
| `kind` | pane kind（agent block 为 `"agent"`） |

## 工作原理

列出 agent 直接用 Tern 1.0.2+ 的 CLI：`tern agents --json` 返回与 `cx.agents:list()` 一致的 agent 行，再用 `tern inspect --json` 按 `TERN_PANE` 找到当前 pane 的 tab / session / cwd，算出 `same_tab` / `same_session` / `same_cwd`。CLI 路径取 `TERN_EXE`（Tern 在每个 pane 注入），找不到时退回 PATH 里的 `tern`。

Tern 没有面向外部进程的 `cx.agents:ask` CLI，所以只有投递 prompt 走插件数据目录里的 JSON 文件桥接：

```text
<state>/plugin-data/tern-nvim-agent/bridge/
  requests/<id>.json   # Neovim 写入（临时文件 + rename 原子落盘）
  responses/<id>.json  # Tern 窗口插件写入，Neovim 读完删除
```

请求/响应格式：

```json
// 请求（Neovim → Tern）
{"id":"123-2-789","op":"ask","pane":17,"target":8589934600,"text":"hello"}

// 响应（Tern → Neovim）
{"ok":true,"id":"123-2-789","pane":8589934600,"status":"accepted"}
{"ok":false,"id":"...","status":"busy","error":"agent busy"}
```

- Tern 窗口插件每 50ms 轮询 `requests/`，逐个处理并写响应、删除请求；插件重载时清理残留文件。
- `ask` 使用 `cx.agents:try_ask` 返回 `accepted` / `queued` / `busy` / `exited`；`busy` / `exited` 会作为失败回传 Neovim。
- 路径解析规则与 Tern 文档一致：Windows `%LOCALAPPDATA%\Tern\plugin-data\tern-nvim-agent`；macOS `~/Library/Application Support/Tern/plugin-data/tern-nvim-agent`；Linux `$XDG_STATE_HOME/tern/plugin-data/tern-nvim-agent`（默认 `~/.local/state/tern`）；设置 `TERN_CONFIG_DIR` 时为其目录下的 `plugin-data/tern-nvim-agent`。可用 `TERN_NVIM_AGENT_DATA_DIR` 或 `tern.setup({ data_dir = ... })` 覆盖。

## 限制

- 只识别 Tern 的 **agent block**（omp、ACP chat 等）以及 Tern 按 agent 识别的 shell 中 omp；普通 terminal block 里运行的 TUI agent 如果未被 Tern 视为 agent，就不在 `agents()` 列表里。
- `changed_files()` 读取 CodeBuddy 存在 `~/.codebuddy/projects/<编码后的 cwd>/<session>.jsonl` 里的会话记录，按 transcript 的 tool call id 匹配会话；只覆盖 Edit / Write / MultiEdit / NotebookEdit 等编辑工具改过的文件，Bash / PowerShell 命令中写入的文件不在其中。
- `file_history_for_path()` 读取最近 8 个有内容的 CodeBuddy 会话 JSONL 里最后一个 `file-history-snapshot` 记录，再用 `~/.codebuddy/file-history/<session>/` 下的 `@v1` 快照作为 AI 修改前基线；没有快照记录的文件返回 nil。
- Tern 目前没有 workspace 概念，所以范围使用 `tab → session → 全部`；同目录信息通过 `same_cwd` 提供，默认策略不单独使用它。
- 文件桥接按每用户数据目录权限隔离；任何能以当前用户身份运行的本地进程都能向该目录写请求，请只在个人可信环境使用。

## 开发

```sh
tern plugin link C:/projects/tern-nvim-agent
tern plugin list
```

修改 `window.luau` 保存后 Tern 会重载窗口插件；Neovim 侧可直接用 headless 测试桥接（`TERN_PANE` 为 Tern 窗格内实际的 pane id）：

```sh
TERN_PANE=17 nvim --headless -u NONE --cmd "set rtp+=C:/projects/tern-nvim-agent/nvim" \
  -c "lua print(vim.inspect(require('tern-nvim-agent').agents()))" -c "qa!"
```

## License

MIT
