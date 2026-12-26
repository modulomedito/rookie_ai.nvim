local M = {}

local state = require("rookie_ai.state")

local terminals = {}
local current_label = nil

local label_by_index = { "a", "b", "c", "d" }
local plugin_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")

local function resolve_label(arg)
    if not arg or arg == "" then
        return nil
    end
    if arg:match("^[1-4]$") then
        return label_by_index[tonumber(arg)]
    end
    return nil
end

local function build_term_launch(label, cli)
    local shell_name = vim.fn.fnamemodify(vim.o.shell, ":t"):lower()
    local is_ps = shell_name == "pwsh"
        or shell_name == "pwsh.exe"
        or shell_name == "powershell"
        or shell_name == "powershell.exe"
    local is_unix = vim.fn.has("win32") == 0 and vim.fn.has("win64") == 0

    local env = {
        ROOKIE_AI_SLOT = label or "",
        ROOKIE_AI_CLI = cli or "",
        ROOKIE_AI_KNOWN_CLIS = table.concat(state.get_known_clis(), ","),
        ROOKIE_AI_STATE_FILE = state.get_state_file(),
    }

    if is_ps then
        local ps1 = vim.fs.normalize(plugin_root .. "/scripts/bootstrap.ps1")
        if vim.fn.filereadable(ps1) == 1 then
            return {
                vim.o.shell,
                "-NoLogo",
                "-ExecutionPolicy",
                "Bypass",
                "-NoExit",
                "-File",
                ps1,
            }, env
        end
    elseif is_unix and (shell_name == "bash" or shell_name == "zsh") then
        local sh = vim.fs.normalize(plugin_root .. "/scripts/bootstrap.sh")
        if vim.fn.filereadable(sh) == 1 then
            return { "sh", sh }, env
        end
    end

    return nil, nil
end

local function open_term_in_current_win(bufnr, label)
    if bufnr then
        vim.api.nvim_win_set_buf(0, bufnr)
        return
    end

    local cli = label and state.get_slot_cli(label) or ""
    local cmd, env = build_term_launch(label, cli)
    if cmd then
        vim.cmd("enew")
        local chan = vim.fn.jobstart(cmd, { term = true, env = env })
        if chan and chan > 0 then
            return
        end
    end

    vim.cmd("term")
    if cli ~= "" then
        local chan = vim.bo.channel
        if chan and chan ~= 0 then
            vim.api.nvim_chan_send(chan, cli .. "\r")
        end
    end
end

local function open_term_on_right(bufnr)
    vim.cmd("botright vs")
    open_term_in_current_win(bufnr)
end

--- Focus the terminal window for a given bufnr, opening a split if needed,
--- then send text and enter Insert mode.
local function focus_and_send(bufnr, text)
    local win_found = false
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_buf(win) == bufnr then
            vim.api.nvim_set_current_win(win)
            win_found = true
            break
        end
    end

    if not win_found then
        open_term_on_right(bufnr)
    end

    local chan = vim.bo[bufnr].channel
    if chan and chan ~= 0 then
        vim.api.nvim_chan_send(chan, text)
        vim.cmd("startinsert")
    else
        vim.notify("Rookie AI: Terminal channel not found", vim.log.levels.ERROR)
    end
end

local function validate_terminal(label)
    local bufnr = terminals[label]
    if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
        terminals[label] = nil
        return nil
    end
    local chan = vim.bo[bufnr].channel
    if not chan or chan == 0 or vim.fn.jobwait({ chan }, 0)[1] ~= -1 then
        terminals[label] = nil
        return nil
    end
    return bufnr
end

local function is_terminal_buf(bufnr)
    return vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].buftype == "terminal"
end

--- Find any terminal buffer, including ones that were not opened via the
--- A/B/C/D labels (e.g. a plain `:terminal` the user started themselves).
local function find_any_terminal()
    local current = vim.api.nvim_get_current_buf()
    if is_terminal_buf(current) then
        return current
    end

    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local bufnr = vim.api.nvim_win_get_buf(win)
        if is_terminal_buf(bufnr) then
            return bufnr
        end
    end

    local best, best_used = nil, -1
    for _, info in ipairs(vim.fn.getbufinfo()) do
        if is_terminal_buf(info.bufnr) and info.lastused > best_used then
            best, best_used = info.bufnr, info.lastused
        end
    end
    return best
end

--- Resolve the terminal to send text to: an explicitly requested label when
--- given, otherwise the selected labeled terminal when still open, otherwise
--- any existing terminal buffer.
--- Returns the bufnr, or nil plus a warning message.
local function resolve_terminal(label)
    if label then
        local bufnr = validate_terminal(label)
        if bufnr then
            return bufnr
        end
        return nil,
            "Rookie AI: Terminal '"
                .. label
                .. "' is closed. Please toggle it again."
    end

    if current_label then
        local bufnr = validate_terminal(current_label)
        if bufnr then
            return bufnr
        end
    end

    local bufnr = find_any_terminal()
    if bufnr then
        return bufnr
    end

    if current_label then
        return nil,
            "Rookie AI: Terminal '"
                .. current_label
                .. "' is closed. Please toggle it again."
    end
    return nil,
        "Rookie AI: No terminal found. Toggle one with <leader>t1..t4 first."
end

function M.get_current_index()
    if not current_label or not validate_terminal(current_label) then
        return nil
    end
    return current_label:byte() - string.byte("a") + 1
end

function M.get_current_cli()
    if not current_label or not validate_terminal(current_label) then
        return nil
    end
    return state.get_display_cli(state.get_slot_cli_cached(current_label))
end

function M.set_cli(opts)
    local parts = opts.fargs or {}
    if #parts < 2 then
        vim.notify("Usage: :RkAiSetCli <1-4|a-d> <cli...|default>", vim.log.levels.WARN)
        return
    end

    local label = state.normalize_slot(parts[1])
    if not label then
        vim.notify("Rookie AI: Slot must be one of 1-4 or a-d", vim.log.levels.WARN)
        return
    end

    local cli = table.concat(parts, " ", 2)
    local lower = cli:lower()
    if lower == "default" or lower == "clear" or lower == "reset" then
        cli = ""
    end

    local ok, err = state.set_slot_cli(label, cli)
    if not ok then
        vim.notify("Rookie AI: " .. (err or "failed to save CLI"), vim.log.levels.ERROR)
        return
    end

    local effective = state.get_slot_cli_cached(label)
    local index = label:byte() - string.byte("a") + 1
    if effective ~= "" then
        vim.notify(
            string.format("Rookie AI: Slot %d set to '%s'", index, effective),
            vim.log.levels.INFO
        )
    else
        vim.notify(string.format("Rookie AI: Slot %d cleared", index), vim.log.levels.INFO)
    end
end

function M.toggle_term(opts)
    local label = opts.args
    if not label or label == "" or not label:match("^[abcd]$") then
        vim.notify(
            "Rookie AI: Label must be one of: a, b, c, d",
            vim.log.levels.WARN
        )
        return
    end

    local bufnr = validate_terminal(label)
    if bufnr then
        -- Terminal exists, find or re-open its window
        local win_found = false
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            if vim.api.nvim_win_get_buf(win) == bufnr then
                vim.api.nvim_set_current_win(win)
                win_found = true
                break
            end
        end

        if not win_found then
            open_term_in_current_win(bufnr)
        end
    else
        -- Create a new terminal
        open_term_in_current_win(nil, label)
        terminals[label] = vim.api.nvim_get_current_buf()
    end

    current_label = label
end

--- Resolve the path to add: in NvimTree, the file under the cursor;
--- elsewhere, the current buffer's relative path.
local function resolve_path()
    if vim.bo.filetype == "NvimTree" then
        local ok, api = pcall(require, "nvim-tree.api")
        if ok then
            local node = api.tree.get_node_under_cursor()
            if node and node.absolute_path then
                return vim.fn.fnamemodify(node.absolute_path, ":.")
            end
        end
        return ""
    end
    return vim.fn.expand("%:.")
end

function M.add_file(opts)
    -- 1. Get relative path
    local rel_path = resolve_path()
    if rel_path == "" then
        vim.notify("Rookie AI: Buffer has no name", vim.log.levels.WARN)
        return
    end

    -- 2. Resolve the target terminal (explicit label, else labeled/any terminal)
    local label = resolve_label(opts and opts.args)
    local bufnr, err = resolve_terminal(label)
    if not bufnr then
        vim.notify(err, vim.log.levels.WARN)
        return
    end

    -- 3. Compose and send
    local quote = string.format("@%s ", rel_path)
    focus_and_send(bufnr, quote)
end

function M.add_lines(opts)
    -- NvimTree has no line range to add; reference the file under the cursor
    if vim.bo.filetype == "NvimTree" then
        return M.add_file(opts)
    end

    -- 1. Save current buffer if modified
    if vim.bo.modified then
        vim.cmd("silent! write")
    end

    -- 2. Get relative path
    local rel_path = vim.fn.expand("%:.")
    if rel_path == "" then
        vim.notify("Rookie AI: Buffer has no name", vim.log.levels.WARN)
        return
    end

    -- 3. Resolve the target terminal (explicit label, else labeled/any terminal)
    local label = resolve_label(opts.args)
    local bufnr, err = resolve_terminal(label)
    if not bufnr then
        vim.notify(err, vim.log.levels.WARN)
        return
    end

    -- 4. Get line range
    local line_start = opts.line1
    local line_end = opts.line2

    -- 5. Compose format
    local range_str
    if line_start == line_end then
        range_str = string.format(":%d", line_start)
    else
        range_str = string.format(":%d-%d", line_start, line_end)
    end
    local quote = string.format("@%s %s ", rel_path, range_str)

    focus_and_send(bufnr, quote)
end

function M.send_to_cli(cli_name, slots, text)
    if type(text) ~= "string" or text == "" then
        return false
    end

    local target_cli = type(cli_name) == "string" and cli_name:lower() or nil
    local bufnr = nil

    if type(slots) == "table" then
        for _, idx in ipairs(slots) do
            local label = label_by_index[idx]
            if label then
                bufnr = validate_terminal(label)
                if bufnr then
                    break
                end
            end
        end
    end

    if not bufnr and target_cli and target_cli ~= "" then
        for _, label in ipairs(label_by_index) do
            local candidate = validate_terminal(label)
            if candidate then
                local slot_cli = state.get_display_cli(state.get_slot_cli_cached(label))
                if slot_cli and slot_cli:lower() == target_cli then
                    bufnr = candidate
                    break
                end
            end
        end
    end

    if not bufnr then
        local name = cli_name or "AI"
        if type(slots) == "table" and slots[1] then
            vim.notify(
                string.format(
                    "Rookie AI: No open terminal for '%s'. Press <leader>t%d first.",
                    name,
                    slots[1]
                ),
                vim.log.levels.WARN
            )
        else
            vim.notify(
                string.format("Rookie AI: No open terminal for '%s'.", name),
                vim.log.levels.WARN
            )
        end
        return false
    end

    local payload = text:sub(-1) == "\r" and text or (text .. "\r")
    focus_and_send(bufnr, payload)
    return true
end

function M.setup()
    local labels = { "a", "b", "c", "d" }

    for _, label in ipairs(labels) do
        vim.api.nvim_create_user_command(
            "RkAiTermToggle" .. label:upper(),
            function(opts)
                -- Re-package args to match the old command interface
                M.toggle_term({ args = label })
            end,
            { desc = "Toggle Rookie AI Terminal '" .. label .. "'" }
        )
    end

    vim.api.nvim_create_user_command("RkAiAddFile", function(opts)
        M.add_file(opts)
    end, {
        nargs = "?",
        desc = "Add current file relative path to AI terminal 1-4 (defaults to last toggled)",
    })

    vim.api.nvim_create_user_command("RkAiAddLines", function(opts)
        M.add_lines(opts)
    end, {
        range = true,
        nargs = "?",
        desc = "Add selected lines to AI terminal 1-4 (defaults to last toggled)",
    })

    vim.api.nvim_create_user_command("RkAiSetCli", function(opts)
        M.set_cli(opts)
    end, {
        nargs = "+",
        desc = "Set remembered CLI for AI terminal slot 1-4 (or 'default' to reset)",
    })

    vim.api.nvim_create_user_command("RkAiQuota", function(opts)
        require("rookie_ai.quota_ui").open({
            force = opts.bang,
            provider = opts.args ~= "" and opts.args or nil,
        })
    end, {
        bang = true,
        nargs = "?",
        desc = "Show AI subscription remaining quota (! to force refresh)",
    })
end

return M
