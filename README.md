# rookie_ai.nvim

Multi-subscription AI CLI terminal slots inside Neovim with automatic CLI persistence.

## Installation

Use lazy.nvim to install this plugin.

```lua
require("lazy").setup({
    {
        "modulomedito/rookie_ai.nvim",
        config = function()
            require("rookie_ai").setup()
        end,
    },
})
```

## Keymaps

| Keymap | Mode | Action |
| --- | --- | --- |
| `<leader>t1`..`<leader>t4` | `n` | Open/switch AI terminal slot 1-4 in the current window (no split) |
| `<leader>a1`..`<leader>a4` | `n`, `v` | Send current line / selection to AI terminal slot 1-4 |
| `<leader><leader>a1`..`<leader><leader>a4` | `n` | Send current file path (or NvimTree node) to AI terminal slot 1-4 |
| `<leader>aq` | `n` | Open subscription remaining quota panel (`:RkAiQuota`) |

## Default Slots & Persistence

Default CLI per slot:

- Slot `1`: `agy`
- Slot `2`: `opencode`
- Slot `3`: `codebuddy`
- Slot `4`: `claude`

Each slot remembers its last-used CLI in `vim.fn.stdpath("state") .. "/rookie_ai.json"`.

- On Windows (PowerShell `pwsh`/`powershell`), after exiting a CLI with `/exit`, the shell stays
  alive. If you run another recognized AI CLI (`agy`, `opencode`, `codebuddy`, `claude`, `codex`,
  `dsh`, `gemini`, `aider`, `amp`, `pi`), that slot automatically updates its persisted CLI and
  refreshes the statusline.
- If you exit without launching another CLI, the previously remembered CLI is preserved.
- You can also set or reset a slot manually with `:RkAiSetCli <1-4> <cli...|default>`.

## Subscription Quota

View remaining subscription quotas asynchronously across active slots (`1`-`4`) and any custom providers:

- `:RkAiQuota` (or `<leader>aq`): Open the floating quota summary panel (uses TTL cache when fresh).
- `:RkAiQuota!`: Force-refresh all providers.
- `:RkAiQuota <provider>`: Open the panel focused on `<provider>` and force-refresh it.

Floating panel keys:

| Key | Action |
| --- | --- |
| `r` | Force-refresh provider under cursor (or all if outside a section) |
| `R` | Force-refresh all providers |
| `o` | Open provider web dashboard in browser (`vim.ui.open`) |
| `u` | Close panel and send provider CLI command (e.g. `/usage`, `/cost`) to its open terminal |
| `<Tab>` / `<S-Tab>` | Jump to next / previous provider |
| `q` / `<Esc>` | Close panel |

Built-in providers:

- `agy`: runs `agy usage --json` (shows 5-hour and weekly remaining % per model group).
- `opencode`: queries OpenCode Go usage using `OPENCODE_API_KEY`, `opencode auth export opencode`, or `~/.local/share/opencode/auth.json`; falls back to `opencode stats --days 0 --json` if Go quota is unavailable.
- `claude`:
  - When `ANTHROPIC_BASE_URL` points to `deepseek.com` (from env or `~/.claude/settings.json`), queries DeepSeek `/user/balance`.
  - When using Anthropic directly (or unset `ANTHROPIC_BASE_URL`), queries Anthropic OAuth usage using `CLAUDE_CODE_OAUTH_TOKEN`, `~/.claude/.credentials.json`, or macOS Keychain.
  - Other custom `ANTHROPIC_BASE_URL` values show manual guidance unless overridden via `quota.providers.claude`.
- `codebuddy`: queries remaining credits via `POST <base>/billing/meter/get-user-resource-summary` using `CODEBUDDY_AUTH_TOKEN`, `CODEBUDDY_API_KEY`, or the local auth store (`CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info`; override with `CODEBUDDY_AUTH_STORE` / `CODEBUDDY_USAGE_API_BASE` or `quota.providers.codebuddy`). Falls back to manual mode with the detected local model and quick actions (`o` web console, `u` send `/cost`) when no token is found.

Credentials are kept in memory and passed to `curl` via stdin (`-K -`) so tokens do not appear in process command-line arguments.

## Configuration

All options are optional:

```lua
require("rookie_ai").setup({
    default_clis = {
        ["1"] = "agy",
        ["2"] = "opencode",
        ["3"] = "codebuddy",
        ["4"] = "claude",
    },
    known_clis = {
        "agy",
        "opencode",
        "codebuddy",
        "claude",
        "codex",
        "dsh",
        "gemini",
        "aider",
        "amp",
        "pi",
    },
    state_file = vim.fn.stdpath("state") .. "/rookie_ai.json",
    quota = {
        enabled = true,
        keymap = "<leader>aq", -- set false to disable
        statusline = "all", -- "all" | true (persistent), "active" (current slot only), or false
        statusline_auto_fetch = true,
        statusline_show_loading = true,
        statusline_labels = {}, -- override defaults: agy="AG", opencode="OC", codebuddy="WB", claude="DS"/"CL"
        refresh_interval = 300, -- seconds for background refresh (0 or false to disable repeat)
        cache_ttl = 300,
        error_ttl = 30,
        timeout_ms = 15000,
        order = nil, -- e.g. { "agy", "opencode", "claude", "codebuddy" }
        providers = {
            -- Example custom CLI provider:
            -- mytool = {
            --     label = "MyTool",
            --     cmd = { "mytool", "quota", "--json" },
            --     dashboard_url = "https://example.com/usage",
            --     parse = function(stdout, ctx)
            --         local data = vim.json.decode(stdout)
            --         return {
            --             status = "ok",
            --             summary = string.format("%d%%", data.remaining_pct),
            --             items = {
            --                 { label = "Monthly", remaining_pct = data.remaining_pct },
            --             },
            --         }
            --     end,
            -- },
            -- Example async fetch provider:
            -- codebuddy = {
            --     fetch = function(ctx, done)
            --         ctx.http_get("https://example.com/quota", { Authorization = "Bearer ..." }, {}, function(resp)
            --             done({ status = resp.ok and "ok" or "error", summary = "80%", items = {} })
            --         end)
            --     end,
            -- },
        },
    },
})
```

## Statusline

```lua
-- Persistent statusline component (automatically escapes `%` as `%%` for 'statusline'):
require("rookie_ai").statusline()
-- No active terminal: " RKAI [AG|5H58%%|W65%%] [OC|5H95%%|W84%%] [WB|961] [DS|¥146.30]" (or " RKAI [...]" while loading)
-- Active terminal #1: " RKAI-1 (AG|5H58%%|W65%%) [OC|5H95%%|W84%%] [WB|961] [DS|¥146.30]"
-- Active terminal #3: " RKAI-3 (WB|961) [AG|5H58%%|W65%%] [OC|5H95%%|W84%%] [DS|¥146.30]"
-- Active terminal #4 (DeepSeek): " RKAI-4 (DS|¥146.30) [AG|5H58%%|W65%%] [OC|5H95%%|W84%%] [WB|961]"
-- Active terminal #4 (Anthropic OAuth): " RKAI-4 (CL|5H88%%|W55%%) [AG|5H58%%|W65%%] [OC|5H95%%|W84%%] [WB|961]"

-- Standalone quota-only component:
require("rookie_ai").quota_statusline() -- e.g. "[AG|5H58%%|W65%%] [OC|5H95%%|W84%%] [WB|961] [DS|¥146.30]"
require("rookie_ai").quota_statusline({ escape = false }) -- raw text without `%%` escaping
```
