local M = {}

function M.setup(opts)
    -- Initialize state persistence, quota tracker, commands, and keymaps
    require("rookie_ai.state").setup(opts)
    require("rookie_ai.quota").setup(opts and opts.quota)
    require("rookie_ai.commands").setup()
    require("rookie_ai.keymaps").setup()
end

function M.show_quota(opts)
    return require("rookie_ai.quota_ui").open(opts)
end

function M.refresh_quota(opts, cb)
    return require("rookie_ai.quota").refresh_all(opts, cb)
end

local function escape_statusline(s)
    return (s:gsub("%%", "%%%%"))
end

function M.quota_statusline(opts)
    return require("rookie_ai.quota").format_quota_statusline(opts)
end

--- Statusline component: persistently displays cached subscription quotas
--- alongside the active AI terminal slot (1-4) and CLI when open.
--- Escapes `%` as `%%` so Neovim evaluates the statusline safely.
---@return string
function M.statusline()
    local commands = require("rookie_ai.commands")
    local quota = require("rookie_ai.quota")
    local mode = quota.get_statusline_mode()
    local index = commands.get_current_index()
    if not index then
        if mode == "all" then
            local q = quota.format_quota_statusline({ escape = true })
            if q ~= "" then
                return " RkAi[" .. q .. "]"
            end
        end
        return ""
    end

    local cli = commands.get_current_cli()
    local active_str
    if cli and cli ~= "" then
        local cli_label = quota.get_statusline_label(cli)
        if mode ~= false then
            local summary = quota.get_statusline_summary(cli)
            if summary and summary ~= "" then
                active_str =
                    string.format(" RkAi:%d(%s=%s)", index, cli_label, escape_statusline(summary))
            elseif quota.is_statusline_loading(cli) then
                active_str = string.format(" RkAi:%d(%s=..)", index, cli_label)
            else
                active_str = string.format(" RkAi:%d(%s)", index, cli_label)
            end
        else
            active_str = string.format(" RkAi:%d(%s)", index, cli_label)
        end
    else
        active_str = string.format(" RkAi:%d", index)
    end

    if mode == "all" then
        local others = quota.format_quota_statusline({ exclude_cli = cli, escape = true })
        if others ~= "" then
            return active_str .. " [" .. others .. "]"
        end
    end

    return active_str
end

return M
