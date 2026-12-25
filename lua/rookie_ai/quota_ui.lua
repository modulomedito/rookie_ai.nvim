local M = {}

local quota = require("rookie_ai.quota")

local ns = vim.api.nvim_create_namespace("RookieAiQuotaUI")
local ui = {
    buf = nil,
    win = nil,
    ranges = {},
    listener = nil,
}

local function setup_highlights()
    local links = {
        RookieAiQuotaHeader = "Title",
        RookieAiQuotaSlot = "Identifier",
        RookieAiQuotaGroup = "Special",
        RookieAiQuotaLabel = "Normal",
        RookieAiQuotaOk = "DiagnosticOk",
        RookieAiQuotaWarn = "DiagnosticWarn",
        RookieAiQuotaDanger = "DiagnosticError",
        RookieAiQuotaMuted = "Comment",
        RookieAiQuotaValue = "Constant",
    }
    for group, target in pairs(links) do
        vim.api.nvim_set_hl(0, group, { link = target, default = true })
    end
end

local function pad_right(str, width)
    local w = vim.fn.strdisplaywidth(str)
    if w >= width then
        return str
    end
    return str .. string.rep(" ", width - w)
end

local function pct_hl(pct)
    if type(pct) ~= "number" then
        return "RookieAiQuotaMuted"
    elseif pct >= 50 then
        return "RookieAiQuotaOk"
    elseif pct >= 20 then
        return "RookieAiQuotaWarn"
    end
    return "RookieAiQuotaDanger"
end

local function render_bar(pct, width)
    local total = width or 20
    local clamped = math.max(0, math.min(100, math.floor((pct or 0) + 0.5)))
    local filled = math.floor(clamped * total / 100 + 0.5)
    return string.rep("█", filled) .. string.rep("░", total - filled)
end

local function push_line(lines, highlights, text, spans)
    local row = #lines
    table.insert(lines, text)
    if spans then
        for _, span in ipairs(spans) do
            table.insert(highlights, {
                row = row,
                col_start = span[1],
                col_end = span[2],
                hl = span[3],
            })
        end
    end
end

local function slot_tag(slots)
    if type(slots) ~= "table" or #slots == 0 then
        return "[custom]"
    end
    local parts = {}
    for _, idx in ipairs(slots) do
        table.insert(parts, "#" .. tostring(idx))
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

local function status_tag(result)
    if not result then
        return "pending", "RookieAiQuotaMuted"
    end
    local st = result.status
    if st == "loading" then
        return "loading...", "RookieAiQuotaMuted"
    elseif st == "ok" then
        return result.summary or "ok", "RookieAiQuotaOk"
    elseif st == "partial" then
        return "partial", "RookieAiQuotaWarn"
    elseif st == "manual" then
        return "manual", "RookieAiQuotaMuted"
    elseif st == "unavailable" then
        return "unavailable", "RookieAiQuotaWarn"
    end
    return "error", "RookieAiQuotaDanger"
end

local function render_content(width)
    local entries = quota.get_entries()
    local lines = {}
    local highlights = {}
    local ranges = {}

    local content_w = math.max(54, width - 4)

    if #entries == 0 then
        push_line(lines, highlights, "", {})
        push_line(lines, highlights, "  No subscription providers configured.", {
            { 2, 39, "RookieAiQuotaMuted" },
        })
        push_line(lines, highlights, "", {})
        return lines, highlights, ranges
    end

    push_line(lines, highlights, "", {})

    for idx, entry in ipairs(entries) do
        local res = quota.get_cached(entry.provider)
        local start_line = #lines + 1

        local tag = slot_tag(entry.slots)
        local title_text = "  " .. tag .. " " .. entry.label
        local source_text = res and res.source or ""
        local header_prefix = title_text
        local spans = {
            { 2, 2 + #tag, "RookieAiQuotaSlot" },
            { 2 + #tag + 1, #title_text, "RookieAiQuotaHeader" },
        }
        if source_text ~= "" and source_text ~= entry.label then
            local sep = " · "
            local s_start = #header_prefix
            header_prefix = header_prefix .. sep .. source_text
            table.insert(spans, { s_start, #header_prefix, "RookieAiQuotaMuted" })
        end

        local badge, badge_hl = status_tag(res)
        local left_w = vim.fn.strdisplaywidth(header_prefix)
        local badge_w = vim.fn.strdisplaywidth(badge)
        local gap = math.max(2, content_w - left_w - badge_w)
        local line = header_prefix .. string.rep(" ", gap) .. badge
        local badge_start = #header_prefix + gap
        table.insert(spans, { badge_start, badge_start + #badge, badge_hl })
        push_line(lines, highlights, line, spans)

        if not res or res.status == "loading" then
            local msg = "    Fetching quota..."
            push_line(lines, highlights, msg, { { 4, #msg, "RookieAiQuotaMuted" } })
        else
            if res.message and res.message ~= "" then
                local m_hl = (res.status == "error" or res.status == "unavailable")
                        and "RookieAiQuotaWarn"
                    or "RookieAiQuotaMuted"
                local msg_line = "    " .. res.message
                push_line(lines, highlights, msg_line, { { 4, #msg_line, m_hl } })
            end

            local last_group = nil
            for _, item in ipairs(res.items or {}) do
                if item.group and item.group ~= last_group then
                    last_group = item.group
                    local g_line = "    " .. item.group
                    push_line(lines, highlights, g_line, { { 4, #g_line, "RookieAiQuotaGroup" } })
                end

                local indent = item.group and "      " or "    "
                if type(item.remaining_pct) == "number" then
                    local label_w = item.group and 25 or 27
                    local label_padded = pad_right(item.label or "Limit", label_w)
                    local bar = render_bar(item.remaining_pct, 18)
                    local pct_text = string.format("%3d%%", item.remaining_pct)
                    local hl = pct_hl(item.remaining_pct)
                    local text = indent .. label_padded .. " " .. bar .. " " .. pct_text
                    local ispans = {
                        { #indent, #indent + #label_padded, "RookieAiQuotaLabel" },
                        {
                            #indent + #label_padded + 1,
                            #indent + #label_padded + 1 + #bar,
                            hl,
                        },
                        {
                            #indent + #label_padded + 1 + #bar + 1,
                            #indent + #label_padded + 1 + #bar + 1 + #pct_text,
                            hl,
                        },
                    }
                    if item.reset_text and item.reset_text ~= "" then
                        local suffix = "  " .. item.reset_text
                        local s_start = #text
                        text = text .. suffix
                        table.insert(ispans, { s_start, #text, "RookieAiQuotaMuted" })
                    elseif item.value_text and item.value_text ~= "" then
                        local suffix = "  " .. item.value_text
                        local s_start = #text
                        text = text .. suffix
                        table.insert(ispans, { s_start, #text, "RookieAiQuotaMuted" })
                    end
                    push_line(lines, highlights, text, ispans)
                else
                    local label_padded = pad_right(item.label or "Info", 16)
                    local val = item.value_text or "-"
                    local val_hl = item.status == "ok" and "RookieAiQuotaOk"
                        or item.status == "warn" and "RookieAiQuotaWarn"
                        or "RookieAiQuotaValue"
                    local text = indent .. label_padded .. " " .. val
                    local ispans = {
                        { #indent, #indent + #label_padded, "RookieAiQuotaLabel" },
                        { #indent + #label_padded + 1, #text, val_hl },
                    }
                    push_line(lines, highlights, text, ispans)
                    if item.detail and item.detail ~= "" then
                        local d_line = indent .. string.rep(" ", 17) .. item.detail
                        push_line(
                            lines,
                            highlights,
                            d_line,
                            { { #indent + 17, #d_line, "RookieAiQuotaMuted" } }
                        )
                    end
                end
            end

            local meta_parts = {}
            if res.fetched_at and res.status ~= "loading" then
                table.insert(meta_parts, "updated " .. os.date("%H:%M:%S", res.fetched_at))
            end
            if res.dashboard_url and res.dashboard_url ~= "" then
                table.insert(meta_parts, "[o] web")
            end
            if res.terminal_cmd and res.terminal_cmd ~= "" then
                table.insert(meta_parts, "[u] " .. res.terminal_cmd)
            end
            if #meta_parts > 0 then
                local meta_line = "    " .. table.concat(meta_parts, "  ·  ")
                push_line(lines, highlights, meta_line, { { 4, #meta_line, "RookieAiQuotaMuted" } })
            end
        end

        local end_line = #lines
        table.insert(ranges, {
            start_line = start_line,
            end_line = end_line,
            provider = entry.provider,
            slots = entry.slots,
        })

        if idx < #entries then
            push_line(lines, highlights, "", {})
        end
    end

    push_line(lines, highlights, "", {})
    return lines, highlights, ranges
end

local function compute_geometry(line_count)
    local width = math.min(84, math.max(58, math.floor(vim.o.columns * 0.72)))
    local max_h = math.max(10, math.floor(vim.o.lines * 0.8))
    local height = math.max(10, math.min(max_h, line_count))
    local col = math.max(0, math.floor((vim.o.columns - width) / 2))
    local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
    return width, height, row, col
end

local function update_window_size(line_count)
    if not ui.win or not vim.api.nvim_win_is_valid(ui.win) then
        return
    end
    local width, height, row, col = compute_geometry(line_count)
    pcall(vim.api.nvim_win_set_config, ui.win, {
        relative = "editor",
        width = width,
        height = height,
        row = row,
        col = col,
    })
end

local function render()
    if not ui.buf or not vim.api.nvim_buf_is_valid(ui.buf) then
        return
    end

    local win_width = math.min(84, math.max(58, math.floor(vim.o.columns * 0.72)))
    if ui.win and vim.api.nvim_win_is_valid(ui.win) then
        win_width = vim.api.nvim_win_get_width(ui.win)
    end

    local cursor_line = nil
    if ui.win and vim.api.nvim_win_is_valid(ui.win) then
        cursor_line = vim.api.nvim_win_get_cursor(ui.win)[1]
    end

    local lines, highlights, ranges = render_content(win_width)
    ui.ranges = ranges

    vim.bo[ui.buf].modifiable = true
    vim.api.nvim_buf_set_lines(ui.buf, 0, -1, false, lines)
    vim.bo[ui.buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(ui.buf, ns, 0, -1)
    for _, h in ipairs(highlights) do
        local line = lines[h.row + 1]
        if line then
            local cs = math.max(0, math.min(h.col_start, #line))
            local ce = math.max(cs, math.min(h.col_end, #line))
            if ce > cs then
                pcall(vim.api.nvim_buf_set_extmark, ui.buf, ns, h.row, cs, {
                    end_col = ce,
                    hl_group = h.hl,
                })
            end
        end
    end

    update_window_size(#lines)

    if cursor_line and ui.win and vim.api.nvim_win_is_valid(ui.win) then
        local clamped = math.max(1, math.min(cursor_line, #lines))
        pcall(vim.api.nvim_win_set_cursor, ui.win, { clamped, 0 })
    end
end

local function current_range()
    if not ui.win or not vim.api.nvim_win_is_valid(ui.win) then
        return nil
    end
    local line = vim.api.nvim_win_get_cursor(ui.win)[1]
    for _, range in ipairs(ui.ranges) do
        if line >= range.start_line and line <= range.end_line then
            return range
        end
    end
    return nil
end

local function jump_provider(delta)
    if not ui.win or not vim.api.nvim_win_is_valid(ui.win) or #ui.ranges == 0 then
        return
    end
    local cur_line = vim.api.nvim_win_get_cursor(ui.win)[1]
    local cur_idx = nil
    for i, r in ipairs(ui.ranges) do
        if cur_line >= r.start_line and cur_line <= r.end_line then
            cur_idx = i
            break
        end
    end
    local target_idx
    if not cur_idx then
        target_idx = delta > 0 and 1 or #ui.ranges
    else
        target_idx = ((cur_idx - 1 + delta) % #ui.ranges) + 1
    end
    pcall(vim.api.nvim_win_set_cursor, ui.win, { ui.ranges[target_idx].start_line, 0 })
end

local function focus_provider(provider_id)
    if not provider_id or not ui.win or not vim.api.nvim_win_is_valid(ui.win) then
        return
    end
    local target = provider_id:lower()
    for _, r in ipairs(ui.ranges) do
        if r.provider == target then
            pcall(vim.api.nvim_win_set_cursor, ui.win, { r.start_line, 0 })
            return
        end
    end
end

local function detach_listener()
    if ui.listener then
        quota.unsubscribe(ui.listener)
        ui.listener = nil
    end
end

function M.close()
    detach_listener()
    if ui.win and vim.api.nvim_win_is_valid(ui.win) then
        pcall(vim.api.nvim_win_close, ui.win, true)
    end
    ui.win = nil
end

local function open_dashboard()
    local range = current_range()
    if not range then
        vim.notify("Rookie AI: Move cursor onto a provider first", vim.log.levels.WARN)
        return
    end
    local res = quota.get_cached(range.provider)
    local url = res and res.dashboard_url
    if not url or url == "" then
        vim.notify(
            string.format("Rookie AI: No dashboard URL configured for '%s'", range.provider),
            vim.log.levels.WARN
        )
        return
    end
    if vim.ui and vim.ui.open then
        local ok, err = pcall(vim.ui.open, url)
        if not ok then
            vim.notify("Rookie AI: Failed to open URL: " .. tostring(err), vim.log.levels.ERROR)
        end
    else
        vim.notify("Rookie AI: Open in browser: " .. url, vim.log.levels.INFO)
    end
end

local function send_terminal_cmd()
    local range = current_range()
    if not range then
        vim.notify("Rookie AI: Move cursor onto a provider first", vim.log.levels.WARN)
        return
    end
    local res = quota.get_cached(range.provider)
    local cmd = res and res.terminal_cmd
    if not cmd or cmd == "" then
        vim.notify(
            string.format("Rookie AI: No terminal command configured for '%s'", range.provider),
            vim.log.levels.WARN
        )
        return
    end
    local provider = range.provider
    local slots = range.slots
    M.close()
    require("rookie_ai.commands").send_to_cli(provider, slots, cmd)
end

local function bind_keymaps(buf)
    local opts = { buffer = buf, silent = true, nowait = true }
    vim.keymap.set("n", "q", M.close, opts)
    vim.keymap.set("n", "<Esc>", M.close, opts)
    vim.keymap.set("n", "r", function()
        local range = current_range()
        if range then
            quota.fetch(range.provider, { force = true })
        else
            quota.refresh_all({ force = true })
        end
    end, opts)
    vim.keymap.set("n", "R", function()
        quota.refresh_all({ force = true })
    end, opts)
    vim.keymap.set("n", "o", open_dashboard, opts)
    vim.keymap.set("n", "u", send_terminal_cmd, opts)
    vim.keymap.set("n", "<Tab>", function()
        jump_provider(1)
    end, opts)
    vim.keymap.set("n", "<S-Tab>", function()
        jump_provider(-1)
    end, opts)
end

local function ensure_buffer()
    if ui.buf and vim.api.nvim_buf_is_valid(ui.buf) then
        return ui.buf
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].modifiable = false
    vim.bo[buf].filetype = "rookie_ai_quota"
    bind_keymaps(buf)

    vim.api.nvim_create_autocmd({ "BufWipeout", "WinClosed" }, {
        buffer = buf,
        callback = function(ev)
            if ev.event == "WinClosed" then
                local closed_win = tonumber(ev.match)
                if ui.win and closed_win == ui.win then
                    ui.win = nil
                    detach_listener()
                end
            else
                ui.buf = nil
                ui.win = nil
                detach_listener()
            end
        end,
    })

    ui.buf = buf
    return buf
end

function M.open(opts)
    opts = opts or {}
    setup_highlights()

    local buf = ensure_buffer()
    local width, height, row, col = compute_geometry(12)

    if ui.win and vim.api.nvim_win_is_valid(ui.win) then
        vim.api.nvim_set_current_win(ui.win)
    else
        ui.win = vim.api.nvim_open_win(buf, true, {
            relative = "editor",
            width = width,
            height = height,
            row = row,
            col = col,
            style = "minimal",
            border = "rounded",
            title = " Rookie AI · Subscription Quotas ",
            title_pos = "center",
            footer = " [r] refresh  [R] all  [o] web  [u] term  [q] close ",
            footer_pos = "center",
        })
        vim.wo[ui.win].wrap = false
        vim.wo[ui.win].cursorline = true
    end

    detach_listener()
    ui.listener = function()
        render()
    end
    quota.subscribe(ui.listener)

    render()

    if opts.provider and opts.provider ~= "" then
        local target = opts.provider:lower()
        focus_provider(target)
        quota.fetch(target, { force = true })
    else
        quota.refresh_all({ force = opts.force == true })
        if #ui.ranges > 0 then
            pcall(vim.api.nvim_win_set_cursor, ui.win, { ui.ranges[1].start_line, 0 })
        end
    end
end

function M.is_open()
    return ui.win ~= nil and vim.api.nvim_win_is_valid(ui.win)
end

return M
