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
| `<leader>af` | `n` | Send current file path (or NvimTree node) to active/existing terminal |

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
})
```

## Statusline

```lua
require("rookie_ai").statusline() -- e.g. " RK-AI:1(claude)" or ""
```
