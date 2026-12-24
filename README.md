# tern-nvim-agent

English | [简体中文](README.zh-CN.md)

Send text from Neovim to the agent in the same Tern tab (split).

Requires **Tern 1.0.3 or newer** — the window half calls `cx.agents:try_ask`,
which older builds do not have.

The repository has two halves:

- **Tern window plugin** (repository root, `plugin.toml` + `window.luau`): uses
  Tern's `cx.agents:list()` to find agents and `cx.agents:try_ask` to deliver
  prompts.
- **Neovim client** (`nvim/lua/tern-nvim-agent/init.lua`): when Neovim runs
  inside a Tern pane, calls the plugin APIs through a small file bridge in the
  plugin data directory. It lists agents through Tern's CLI, sends prompts with
  an "if the current tab has a single agent send directly, otherwise pick" flow,
  and reads CodeBuddy session history for changed files and AI diff snapshots.

## Do I need the Tern SDK?

No. The Tern SDK (`stencil-hq/tern-sdk`) is mainly a collection of official
example plugins and the `tern.d.luau` type definitions; the plugin does not need
it at runtime. This plugin only relies on the `tern` global API shipped with
Tern (`cx.agents`, `cx.session`, `tern.fs`, `tern.timer`, `tern.json`).

To type-check against your installed Tern build, generate the declarations:

```sh
tern plugin types .
# Then reference the generated tern.d.luau in your editor / luau-lsp
```

## Install the Tern plugin

Install from GitHub (the repository root is the plugin package):

```sh
tern plugin install github.com/ZhiruiLi/tern-nvim-agent
```

For local development, clone to `C:\projects\tern-nvim-agent` (any directory
works) and link it; Tern reloads the plugin when files are saved:

```sh
git clone https://github.com/ZhiruiLi/tern-nvim-agent.git C:/projects/tern-nvim-agent
tern plugin link C:/projects/tern-nvim-agent
tern plugin list   # should show tern-nvim-agent ... ready
```

Uninstall / unlink:

```sh
tern plugin unlink tern-nvim-agent
# or an installed copy: tern plugin remove tern-nvim-agent
```

## Install the Neovim client

Add the repository's `nvim` directory to Neovim's `runtimepath` (or copy
`lua/tern-nvim-agent` into your config directory):

```lua
vim.opt.runtimepath:append("C:/projects/tern-nvim-agent/nvim")
local tern = require("tern-nvim-agent")

vim.keymap.set("n", "<leader>hp", tern.send_paragraph, { desc = "Send paragraph to Tern agent" })
vim.keymap.set("n", "<leader>hl", tern.send_line, { desc = "Send line to Tern agent" })
vim.keymap.set("n", "<leader>hb", tern.send_buffer, { desc = "Send buffer to Tern agent" })
vim.keymap.set("v", "<leader>hv", tern.send_selection, { desc = "Send selection to Tern agent" })
```

Target selection order:

1. If the current tab has a single agent, send directly (with a `working` state
   notice);
2. If the current tab has multiple agents, choose with `vim.ui.select`;
3. If the current tab has no agent, widen to the current session, then the
   whole Tern window.

After a successful send, if the current buffer is Markdown, the sent lines are
wrapped with `~~~(time)` / `~~~` so sent content is easy to distinguish.

### Lua API

```lua
local tern = require("tern-nvim-agent")

tern.available()                      -- whether inside a Tern pane (TERN_PANE is set)
tern.ping()                           -- test that the plugin bridge is reachable
tern.agents()                         -- list agents in this window (or filter with { same_tab = true } / a function)
tern.agents({ same_tab = true })
tern.display(agent)                   -- display text used in pickers and notifications
tern.ask(agent_or_pane, "prompt")     -- send directly to an agent; returns ok, err
tern.changed_files(agent)             -- files changed by edit tools as { path, count, last_at }
tern.file_history_for_path(path)      -- pre-AI baseline snapshot from recent CodeBuddy sessions
tern.file_diff(path)                  -- unified diff from the AI baseline to the current file on disk
tern.select_agent(prompt, on_select)  -- pick an agent with the tab → session → all strategy
tern.send("text")                     -- select an agent (tab → session → all) and send
tern.send_paragraph() / send_line() / send_buffer() / send_selection()
tern.setup({ timeout_ms = 3000, poll_ms = 20, data_dir = nil })
```

Fields of each record returned by `agents()`:

| Field | Meaning |
| --- | --- |
| `pane` / `address` | pane id of the agent |
| `command` / `model` | agent command and model (empty string when unknown) |
| `cwd` | working directory |
| `state` / `status` | `idle` / `working` / `waiting_input` / `exited` |
| `last_message` | last assistant message (when provided by Tern) |
| `title` / `tab` / `session` | pane title, tab id and session id |
| `same_tab` / `same_session` / `same_cwd` | whether it shares the tab / session / directory with the current Neovim pane |
| `focused` | whether it is the focused pane |
| `kind` | pane kind (`"agent"` for an agent block) |

## How it works

Agent listing uses the Tern 1.0.2+ CLI directly: `tern agents --json` returns
agent rows equivalent to `cx.agents:list()`, and `tern inspect --json` maps
`TERN_PANE` to the current pane's tab / session / cwd to compute `same_tab` /
`same_session` / `same_cwd`. The CLI path comes from `TERN_EXE` (set by Tern in
every pane), falling back to `tern` on `PATH`.

Tern has no external-process CLI for `cx.agents:ask`, so only prompt delivery
uses the JSON file bridge under the plugin data directory:

```text
<state>/plugin-data/tern-nvim-agent/bridge/
  requests/<id>.json   # written by Neovim (temp file + rename, atomic)
  responses/<id>.json  # written by the Tern window plugin; Neovim deletes it after reading
```

Request / response format:

```json
// Request (Neovim -> Tern)
{"id":"123-2-789","op":"ask","pane":17,"target":8589934600,"text":"hello"}

// Response (Tern -> Neovim)
{"ok":true,"id":"123-2-789","pane":8589934600,"status":"accepted"}
{"ok":false,"id":"...","status":"busy","error":"agent busy"}
```

- The Tern window plugin polls `requests/` every 50ms, handles each request,
  writes the response and removes the request; reloading the plugin cleans up
  leftover files.
- `ask` uses `cx.agents:try_ask`, returning `accepted` / `queued` / `busy` /
  `exited`; `busy` / `exited` are reported as failures to Neovim.
- Data directory resolution follows Tern's docs: Windows
  `%LOCALAPPDATA%\Tern\plugin-data\tern-nvim-agent`; macOS
  `~/Library/Application Support/Tern/plugin-data/tern-nvim-agent`; Linux
  `$XDG_STATE_HOME/tern/plugin-data/tern-nvim-agent` (default
  `~/.local/state/tern`); with `TERN_CONFIG_DIR` set it is
  `plugin-data/tern-nvim-agent` under that directory. Override with
  `TERN_NVIM_AGENT_DATA_DIR` or `tern.setup({ data_dir = ... })`.

## Limitations

- Only Tern's **agent blocks** (omp, ACP chat, etc.) and omp in shells Tern
  recognizes as agents are listed. TUI agents running in ordinary terminal
  blocks are not reported by `agents()` unless Tern itself treats them as
  agents.
- `changed_files()` reads CodeBuddy session records under
  `~/.codebuddy/projects/<encoded-cwd>/<session>.jsonl` and matches the session
  by transcript tool call ids; it only covers files changed through edit tools
  such as Edit / Write / MultiEdit / NotebookEdit, not files written by Bash /
  PowerShell commands.
- `file_history_for_path()` reads the last `file-history-snapshot` record of
  the 8 most recent non-empty CodeBuddy session JSONL files and uses the `@v1`
  snapshot under `~/.codebuddy/file-history/<session>/` as the pre-AI baseline;
  files without a snapshot record return nil.
- Tern has no workspace concept yet, so scopes follow `tab → session → all`;
  directory affinity is exposed through `same_cwd` and is not used by the
  default strategy.
- The file bridge is protected only by per-user data directory permissions; any
  local process running as the same user can write requests there. Use it only
  in a trusted personal environment.

## Development

```sh
tern plugin link C:/projects/tern-nvim-agent
tern plugin list
```

Saving `window.luau` reloads the window plugin. The Neovim side can be tested
headlessly (`TERN_PANE` should be the actual pane id inside Tern):

```sh
TERN_PANE=17 nvim --headless -u NONE --cmd "set rtp+=C:/projects/tern-nvim-agent/nvim" \
  -c "lua print(vim.inspect(require('tern-nvim-agent').agents()))" -c "qa!"
```

## License

MIT
