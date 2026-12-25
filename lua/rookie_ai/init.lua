local M = {}

function M.setup(opts)
    -- Initialize state persistence, commands, and keymaps
    require("rookie_ai.state").setup(opts)
    require("rookie_ai.commands").setup()
    require("rookie_ai.keymaps").setup()
end

--- Statusline component: returns the current AI terminal number (1-4) and CLI,
--- or an empty string when no terminal is active.
---@return string
function M.statusline()
    local commands = require("rookie_ai.commands")
    local index = commands.get_current_index()
    if not index then
        return ""
    end
    local cli = commands.get_current_cli()
    if cli and cli ~= "" then
        return string.format(" RK-AI:%d(%s)", index, cli)
    end
    return string.format(" RK-AI:%d", index)
end

return M
