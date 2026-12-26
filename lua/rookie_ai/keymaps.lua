local M = {}

local toggle_commands = {
    ["1"] = "RkAiTermToggleA",
    ["2"] = "RkAiTermToggleB",
    ["3"] = "RkAiTermToggleC",
    ["4"] = "RkAiTermToggleD",
}

function M.setup()
    for label, cmd in pairs(toggle_commands) do
        vim.keymap.set(
            "n",
            "<leader>t" .. label,
            "<cmd>" .. cmd .. "<CR>",
            { desc = "Toggle Rookie AI Terminal '" .. label .. "'" }
        )

        vim.keymap.set(
            { "n", "v" },
            "<leader>a" .. label,
            ":RkAiAddLines " .. label .. "<CR>",
            { desc = "Add line(s) to Rookie AI Terminal '" .. label .. "'" }
        )

        vim.keymap.set(
            "n",
            "<leader><leader>a" .. label,
            "<cmd>RkAiAddFile " .. label .. "<CR>",
            { desc = "Add file path to Rookie AI Terminal '" .. label .. "'" }
        )
    end

    local quota_cfg = require("rookie_ai.quota").get_config()
    if quota_cfg.enabled and quota_cfg.keymap and quota_cfg.keymap ~= "" then
        vim.keymap.set(
            "n",
            quota_cfg.keymap,
            "<cmd>RkAiQuota<CR>",
            { desc = "Show AI subscription remaining quota" }
        )
    end
end

return M
