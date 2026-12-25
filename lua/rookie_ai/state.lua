local M = {}

local label_by_index = { "a", "b", "c", "d" }
local valid_labels = { a = true, b = true, c = true, d = true }

local default_clis = {
    a = "agy",
    b = "opencode",
    c = "codebuddy",
    d = "claude",
}

local default_known_clis = {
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
}

local config = {
    default_clis = vim.deepcopy(default_clis),
    known_clis = vim.deepcopy(default_known_clis),
    state_file = nil,
}

local saved_slots = {}
local watch_handle = nil
local watch_timer = nil
local watch_group = vim.api.nvim_create_augroup("RookieAiStateWatch", { clear = true })

local function is_windows()
    return vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
end

local function normalize_slot(key)
    if type(key) == "number" and key >= 1 and key <= 4 then
        return label_by_index[key]
    end
    if type(key) ~= "string" then
        return nil
    end
    local lower = key:lower()
    if lower:match("^[1-4]$") then
        return label_by_index[tonumber(lower)]
    end
    if valid_labels[lower] then
        return lower
    end
    return nil
end

local function extract_cli_name(cli)
    if type(cli) ~= "string" then
        return ""
    end
    local first = cli:match("^%s*(%S+)")
    if not first then
        return ""
    end
    local base = vim.fn.fnamemodify(first, ":t"):lower()
    base = base:gsub("%.exe$", "")
    base = base:gsub("%.cmd$", "")
    base = base:gsub("%.bat$", "")
    base = base:gsub("%.ps1$", "")
    return base
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function build_known_clis(user_known, clis)
    local seen = {}
    local list = {}

    local function add(name)
        local clean = extract_cli_name(name)
        if clean ~= "" and not seen[clean] then
            seen[clean] = true
            table.insert(list, clean)
        end
    end

    for _, name in ipairs(user_known or default_known_clis) do
        add(name)
    end
    for _, cli in pairs(clis) do
        add(cli)
    end

    return list
end

local function default_state_file()
    return vim.fs.normalize(vim.fn.stdpath("state") .. "/rookie_ai.json")
end

function M.get_state_file()
    return config.state_file or default_state_file()
end

function M.get_known_clis()
    return vim.deepcopy(config.known_clis)
end

function M.normalize_slot(key)
    return normalize_slot(key)
end

function M.get_display_cli(cli)
    if type(cli) ~= "string" then
        return nil
    end
    local name = extract_cli_name(cli)
    if name == "" then
        return nil
    end
    return name
end

function M.reload()
    local file = M.get_state_file()
    local fh = io.open(file, "r")
    if not fh then
        saved_slots = {}
        return saved_slots
    end

    local raw = fh:read("*a")
    fh:close()
    if not raw or raw == "" then
        saved_slots = {}
        return saved_slots
    end

    -- Strip UTF-8 BOM if present.
    raw = raw:gsub("^\239\187\191", "")

    local ok, decoded = pcall(vim.json.decode, raw)
    if not ok or type(decoded) ~= "table" or type(decoded.slots) ~= "table" then
        return saved_slots
    end

    local next_slots = {}
    for k, v in pairs(decoded.slots) do
        local label = normalize_slot(k)
        if label and type(v) == "string" then
            local clean = trim(v)
            if clean ~= "" then
                next_slots[label] = clean
            end
        end
    end
    saved_slots = next_slots
    return saved_slots
end

function M.get_slot_cli_cached(label)
    local slot = normalize_slot(label)
    if not slot then
        return ""
    end
    return saved_slots[slot] or config.default_clis[slot] or ""
end

function M.get_slot_cli(label, opts)
    if not (opts and opts.cached) then
        M.reload()
    end
    return M.get_slot_cli_cached(label)
end

function M.get_slot_entries(opts)
    if not (opts and opts.cached) then
        M.reload()
    end
    local entries = {}
    for index, label in ipairs(label_by_index) do
        local raw_cli = M.get_slot_cli_cached(label)
        table.insert(entries, {
            index = index,
            label = label,
            raw_cli = raw_cli,
            cli = M.get_display_cli(raw_cli),
        })
    end
    return entries
end

local function write_state_file(slots)
    local file = M.get_state_file()
    local dir = vim.fn.fnamemodify(file, ":h")
    if dir ~= "" and vim.fn.isdirectory(dir) == 0 then
        vim.fn.mkdir(dir, "p")
    end

    local payload_slots = next(slots) and slots or vim.empty_dict()
    local ok, encoded = pcall(vim.json.encode, { slots = payload_slots })
    if not ok then
        return false, "Failed to encode state JSON"
    end

    local tmp = file .. ".nvim.tmp"
    local fh = io.open(tmp, "w")
    if not fh then
        local direct = io.open(file, "w")
        if not direct then
            return false, "Failed to open state file for writing"
        end
        direct:write(encoded)
        direct:close()
        return true
    end

    fh:write(encoded)
    fh:close()

    local renamed = vim.uv.fs_rename(tmp, file)
    if not renamed then
        os.remove(file)
        renamed = vim.uv.fs_rename(tmp, file)
    end
    if not renamed then
        os.remove(tmp)
        local direct = io.open(file, "w")
        if not direct then
            return false, "Failed to write state file"
        end
        direct:write(encoded)
        direct:close()
    end

    return true
end

function M.set_slot_cli(label, cli)
    local slot = normalize_slot(label)
    if not slot then
        return false, "Invalid slot"
    end

    M.reload()
    local clean = trim(cli)
    if clean == "" then
        saved_slots[slot] = nil
    else
        saved_slots[slot] = clean
    end

    local ok, err = write_state_file(saved_slots)
    if not ok then
        return false, err
    end

    vim.cmd.redrawstatus()
    return true
end

function M.stop_watch()
    if watch_timer then
        watch_timer:stop()
        if not watch_timer:is_closing() then
            watch_timer:close()
        end
        watch_timer = nil
    end

    if watch_handle then
        watch_handle:stop()
        if not watch_handle:is_closing() then
            watch_handle:close()
        end
        watch_handle = nil
    end
end

local function schedule_reload()
    if watch_timer then
        watch_timer:stop()
    else
        watch_timer = vim.uv.new_timer()
    end
    if not watch_timer then
        return
    end

    watch_timer:start(
        30,
        0,
        vim.schedule_wrap(function()
            M.reload()
            vim.cmd.redrawstatus()
        end)
    )
end

function M.start_watch()
    M.stop_watch()

    local file = M.get_state_file()
    local dir = vim.fn.fnamemodify(file, ":h")
    local target_name = vim.fn.fnamemodify(file, ":t")
    if dir == "" or target_name == "" then
        return
    end

    if vim.fn.isdirectory(dir) == 0 then
        vim.fn.mkdir(dir, "p")
    end

    local handle = vim.uv.new_fs_event()
    if not handle then
        return
    end

    local target_cmp = is_windows() and target_name:lower() or target_name
    local started = handle:start(dir, {}, function(err, filename)
        if err or not filename then
            return
        end
        local changed_name = vim.fn.fnamemodify(filename, ":t")
        local changed_cmp = is_windows() and changed_name:lower() or changed_name
        if changed_cmp == target_cmp then
            schedule_reload()
        end
    end)

    if started then
        watch_handle = handle
    elseif not handle:is_closing() then
        handle:close()
    end

    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = watch_group,
        callback = function()
            M.stop_watch()
        end,
    })
end

function M.setup(opts)
    opts = opts or {}

    local merged_defaults = vim.deepcopy(default_clis)
    if type(opts.default_clis) == "table" then
        for k, v in pairs(opts.default_clis) do
            local label = normalize_slot(k)
            if label and type(v) == "string" then
                merged_defaults[label] = trim(v)
            end
        end
    end

    config.default_clis = merged_defaults
    config.known_clis = build_known_clis(opts.known_clis, merged_defaults)
    if type(opts.state_file) == "string" and trim(opts.state_file) ~= "" then
        config.state_file = vim.fs.normalize(opts.state_file)
    else
        config.state_file = nil
    end

    M.reload()
    M.start_watch()
end

return M
