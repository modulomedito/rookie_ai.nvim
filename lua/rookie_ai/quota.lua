local M = {}

local state = require("rookie_ai.state")

local defaults = {
    enabled = true,
    keymap = "<leader>aq",
    statusline = "all",
    statusline_auto_fetch = true,
    statusline_show_loading = true,
    statusline_labels = {},
    refresh_interval = 300,
    cache_ttl = 300,
    error_ttl = 30,
    timeout_ms = 15000,
    order = nil,
    providers = {},
}

local HTTP_STATUS_MARKER = "__ROOKIE_HTTP_STATUS__:"

local default_short_labels = {
    agy = "AG",
    opencode = "OC",
    codebuddy = "WB",
}
local claude_detected_short_label = "CL"

local config = vim.deepcopy(defaults)
local cache = {}
local in_flight = {}
local listeners = {}
local refresh_timer = nil
local timer_group = vim.api.nvim_create_augroup("RookieAiQuotaTimer", { clear = true })

local function is_windows()
    return vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function non_empty(s)
    local t = trim(s)
    if t == "" then
        return nil
    end
    return t
end

local function home_dir()
    return non_empty(vim.env.USERPROFILE) or non_empty(vim.env.HOME) or vim.fn.expand("~")
end

local function strip_bom(raw)
    if type(raw) ~= "string" then
        return ""
    end
    return (raw:gsub("^\239\187\191", ""))
end

local function read_json_file(path)
    if not path or path == "" then
        return nil
    end
    local fh = io.open(path, "r")
    if not fh then
        return nil
    end
    local raw = fh:read("*a")
    fh:close()
    raw = strip_bom(raw)
    if trim(raw) == "" then
        return nil
    end
    local ok, decoded = pcall(vim.json.decode, raw)
    if not ok or type(decoded) ~= "table" then
        return nil
    end
    return decoded
end

local function resolve_secret_value(val)
    if type(val) == "function" then
        local ok, res = pcall(val)
        if ok then
            return non_empty(res)
        end
        return nil
    end
    return non_empty(val)
end

local function clamp_pct(pct)
    if type(pct) ~= "number" or pct ~= pct then
        return nil
    end
    return math.max(0, math.min(100, math.floor(pct + 0.5)))
end

local function extract_host(url)
    if type(url) ~= "string" then
        return nil
    end
    local host = url:match("^https?://([^/%?:]+)")
    return host or url
end

local function currency_symbol(currency)
    local code = type(currency) == "string" and currency:upper() or ""
    if code == "CNY" or code == "RMB" then
        return "¥"
    elseif code == "USD" then
        return "$"
    elseif code == "EUR" then
        return "€"
    elseif code ~= "" then
        return code .. " "
    end
    return ""
end

local function provider_config(provider_id)
    local cfg = config.providers and config.providers[provider_id]
    if type(cfg) == "table" then
        return cfg
    end
    return {}
end

local function notify_listeners(provider_id, result)
    for _, fn in ipairs(vim.list_extend({}, listeners)) do
        pcall(fn, provider_id, result)
    end
    pcall(vim.cmd.redrawstatus, { bang = true })
end

local function base_result(provider_id, overrides)
    local cfg = provider_config(provider_id)
    local result = {
        provider = provider_id,
        label = cfg.label or provider_id,
        source = cfg.source or provider_id,
        status = "error",
        summary = nil,
        statusline_summary = nil,
        short_label = nil,
        message = nil,
        items = {},
        dashboard_url = cfg.dashboard_url,
        terminal_cmd = cfg.terminal_cmd,
        fetched_at = os.time(),
    }
    if type(overrides) == "table" then
        for k, v in pairs(overrides) do
            if v ~= nil then
                result[k] = v
            end
        end
    end
    return result
end

local function min_number(a, b)
    if a == nil then
        return b
    end
    if b == nil then
        return a
    end
    return math.min(a, b)
end

local function format_window_summary(pct_5h, pct_w)
    local parts = {}
    if type(pct_5h) == "number" then
        table.insert(parts, string.format("5H%d%%", pct_5h))
    end
    if type(pct_w) == "number" then
        table.insert(parts, string.format("W%d%%", pct_w))
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, "|")
end

local function min_remaining_summary(items)
    local best = nil
    for _, item in ipairs(items or {}) do
        if type(item.remaining_pct) == "number" then
            if not best or item.remaining_pct < best then
                best = item.remaining_pct
            end
        end
    end
    if best ~= nil then
        return string.format("%d%%", best)
    end
    return nil
end

--- Parse ISO-8601 UTC or offset timestamp into Unix epoch seconds using
--- Howard Hinnant's civil-to-days algorithm (avoids local timezone/DST drift).
---@param ts string|nil
---@return integer|nil
function M.parse_iso8601_utc(ts)
    if type(ts) ~= "string" then
        return nil
    end
    local year, month, day, hour, min, sec, rest =
        ts:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
    if not year then
        return nil
    end
    year = tonumber(year)
    month = tonumber(month)
    day = tonumber(day)
    hour = tonumber(hour)
    min = tonumber(min)
    sec = tonumber(sec)
    if not (year and month and day and hour and min and sec) then
        return nil
    end
    if month < 1 or month > 12 or day < 1 or day > 31 then
        return nil
    end

    rest = rest:gsub("^%.%d+", "")
    local offset_sec = 0
    if rest == "" or rest == "Z" or rest == "z" then
        offset_sec = 0
    else
        local sign, oh, om = rest:match("^([+-])(%d%d):?(%d%d)$")
        if not sign then
            return nil
        end
        offset_sec = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "+" and 1 or -1)
    end

    local y = year - (month <= 2 and 1 or 0)
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month + (month > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + hour * 3600 + min * 60 + sec - offset_sec
end

--- Format a reset timestamp as a compact relative countdown + local clock string.
---@param ts string|number|nil
---@param now integer|nil
---@return string|nil
function M.format_reset_time(ts, now)
    local epoch = type(ts) == "number" and ts or M.parse_iso8601_utc(ts)
    if not epoch then
        return nil
    end
    local current = now or os.time()
    local diff = epoch - current
    if diff <= 0 then
        return "resetting soon"
    end
    if diff >= 86400 then
        local days = math.floor(diff / 86400)
        local hours = math.floor((diff % 86400) / 3600)
        return string.format("%dd %dh (%s)", days, hours, os.date("%m-%d", epoch))
    end
    local hours = math.floor(diff / 3600)
    local mins = math.floor((diff % 3600) / 60)
    if hours > 0 then
        return string.format("%dh %dm (%s)", hours, mins, os.date("%H:%M", epoch))
    end
    return string.format("%dm (%s)", math.max(1, mins), os.date("%H:%M", epoch))
end

--- Format large token counts compactly (e.g. 4.5M, 114.6K, 601).
---@param n number|nil
---@return string
function M.format_compact_number(n)
    if type(n) ~= "number" or n ~= n then
        return "0"
    end
    local abs_n = math.abs(n)
    local function fmt(val, suffix)
        local s = string.format("%.1f", val):gsub("%.0$", "")
        return s .. suffix
    end
    if abs_n >= 1e9 then
        return fmt(n / 1e9, "B")
    elseif abs_n >= 1e6 then
        return fmt(n / 1e6, "M")
    elseif abs_n >= 1e3 then
        return fmt(n / 1e3, "K")
    end
    return tostring(math.floor(n + 0.5))
end

local function escape_curl_cfg(s)
    return (tostring(s):gsub("[\r\n]", ""):gsub("\\", "\\\\"):gsub('"', '\\"'))
end

local function run_cmd(cmd, opts, cb)
    opts = opts or {}
    local argv
    if type(cmd) == "string" then
        if is_windows() then
            argv = { "cmd.exe", "/c", cmd }
        else
            argv = { "sh", "-c", cmd }
        end
    elseif type(cmd) == "table" and #cmd > 0 then
        argv = vim.deepcopy(cmd)
        local exe = argv[1]
        if is_windows() then
            local resolved = vim.fn.exepath(exe)
            if resolved ~= "" then
                argv[1] = resolved
            end
            local ext = vim.fn.fnamemodify(argv[1], ":e"):lower()
            if ext == "cmd" or ext == "bat" then
                table.insert(argv, 1, "/c")
                table.insert(argv, 1, "cmd.exe")
            end
        end
    else
        vim.schedule(function()
            cb({ ok = false, code = -1, stdout = "", stderr = "Invalid command" })
        end)
        return
    end

    local ok, err = pcall(vim.system, argv, {
        text = true,
        stdin = opts.stdin,
        timeout = opts.timeout_ms or config.timeout_ms,
    }, function(obj)
        vim.schedule(function()
            cb({
                ok = obj.code == 0,
                code = obj.code,
                stdout = obj.stdout or "",
                stderr = obj.stderr or "",
            })
        end)
    end)
    if not ok then
        vim.schedule(function()
            cb({ ok = false, code = -1, stdout = "", stderr = tostring(err) })
        end)
    end
end

local function http_request(method, url, headers, opts, cb)
    opts = opts or {}
    local curl_bin = (is_windows() and vim.fn.executable("curl.exe") == 1) and "curl.exe" or "curl"
    if vim.fn.executable(curl_bin) == 0 then
        vim.schedule(function()
            cb({ ok = false, status_code = nil, body = "", error = "curl not found in PATH" })
        end)
        return
    end

    local timeout_ms = opts.timeout_ms or config.timeout_ms
    local timeout_sec = math.max(1, math.ceil(timeout_ms / 1000))
    local cfg_lines = {}
    for k, v in pairs(headers or {}) do
        if v ~= nil and v ~= "" then
            table.insert(cfg_lines, 'header = "' .. escape_curl_cfg(k .. ": " .. v) .. '"')
        end
    end

    local argv = {
        curl_bin,
        "-sS",
        "-m",
        tostring(timeout_sec),
    }
    if method == "POST" then
        table.insert(argv, "-X")
        table.insert(argv, "POST")
        table.insert(argv, "-d")
        table.insert(argv, opts.body or "{}")
    end
    table.insert(argv, "-w")
    table.insert(argv, "\n" .. HTTP_STATUS_MARKER .. "%{http_code}")
    table.insert(argv, "-K")
    table.insert(argv, "-")
    table.insert(argv, url)

    run_cmd(argv, {
        stdin = table.concat(cfg_lines, "\n") .. "\n",
        timeout_ms = timeout_ms + 2000,
    }, function(res)
        local stdout = res.stdout or ""
        local body, code_str = stdout:match("^(.*)\n" .. HTTP_STATUS_MARKER .. "(%d+)%s*$")
        local status_code = code_str and tonumber(code_str) or nil
        if not body then
            body = stdout
        end
        if not res.ok then
            local msg = non_empty(res.stderr) or ("curl exit " .. tostring(res.code))
            cb({
                ok = false,
                status_code = status_code,
                body = body,
                error = msg,
            })
            return
        end
        local http_ok = status_code ~= nil and status_code >= 200 and status_code < 300
        cb({
            ok = http_ok,
            status_code = status_code,
            body = body,
            error = http_ok and nil or ("HTTP " .. tostring(status_code or "error")),
        })
    end)
end

local function http_get(url, headers, opts, cb)
    return http_request("GET", url, headers, opts, cb)
end

local function http_post(url, headers, body, opts, cb)
    local req_opts = vim.tbl_extend("force", opts or {}, { body = body or "{}" })
    return http_request("POST", url, headers, req_opts, cb)
end

local function format_credits(n)
    if type(n) ~= "number" or n ~= n then
        return "0"
    end
    local s = string.format("%.2f", n)
    s = s:gsub("0+$", ""):gsub("%.$", "")
    if s == "" or s == "-0" then
        return "0"
    end
    return s
end

local function format_compact_credits(n)
    if type(n) ~= "number" or n ~= n or n <= 0 then
        return "0"
    end
    if n >= 10 then
        return tostring(math.floor(n + 0.5))
    end
    local s = string.format("%.1f", n):gsub("%.0$", "")
    if s == "" or s == "-0" then
        return "0"
    end
    return s
end

local function agy_bucket_rank(bucket)
    local window = type(bucket.window) == "string" and bucket.window:lower() or ""
    local id = type(bucket.id) == "string" and bucket.id:lower() or ""
    local name = type(bucket.name) == "string" and bucket.name:lower() or ""
    if window == "5h" or id:find("5h", 1, true) or name:find("five hour", 1, true) then
        return 1
    elseif window == "weekly" or id:find("weekly", 1, true) or name:find("weekly", 1, true) then
        return 2
    end
    return 3
end

local function attach_reset_texts(items)
    for _, item in ipairs(items or {}) do
        if item.reset_at and not item.reset_text then
            item.reset_text = M.format_reset_time(item.reset_at)
        end
    end
end

--- Parse `agy usage --json` stdout into a normalized quota result.
---@param stdout string
---@return table
function M._parse_agy(stdout)
    local cfg = provider_config("agy")
    local raw = strip_bom(stdout)
    local ok, decoded = pcall(vim.json.decode, raw)
    if not ok or type(decoded) ~= "table" then
        return base_result("agy", {
            source = "Antigravity",
            status = "error",
            message = "Failed to parse agy usage JSON",
            terminal_cmd = cfg.terminal_cmd or "/usage",
        })
    end

    local items = {}
    local min_5h, min_w = nil, nil
    local groups = decoded.command and decoded.command.data and decoded.command.data.groups
    if type(groups) == "table" and #groups > 0 then
        for _, group in ipairs(groups) do
            if type(group) == "table" and type(group.buckets) == "table" then
                local sorted = vim.deepcopy(group.buckets)
                table.sort(sorted, function(a, b)
                    return agy_bucket_rank(a) < agy_bucket_rank(b)
                end)
                for _, bucket in ipairs(sorted) do
                    if type(bucket) == "table" then
                        local pct = nil
                        if type(bucket.remaining_fraction) == "number" then
                            local frac = math.max(0, math.min(1, bucket.remaining_fraction))
                            pct = clamp_pct(frac * 100)
                        end
                        local item = {
                            group = group.name,
                            label = bucket.name or bucket.window or bucket.id or "Limit",
                            remaining_pct = pct,
                            reset_at = non_empty(bucket.reset_time),
                            detail = non_empty(bucket.description),
                        }
                        if pct ~= nil then
                            local rank = agy_bucket_rank(bucket)
                            if rank == 1 then
                                min_5h = min_number(min_5h, pct)
                            elseif rank == 2 then
                                min_w = min_number(min_w, pct)
                            end
                            table.insert(items, item)
                        end
                    end
                end
            end
        end
    elseif type(decoded.response) == "string" and trim(decoded.response) ~= "" then
        for line in decoded.response:gmatch("[^\r\n]+") do
            local parts = vim.split(line, "\t", { plain = true })
            if #parts >= 3 then
                local label = non_empty(parts[2]) or "Limit"
                local pct_str = parts[3]:match("(%d+%.?%d*)%%")
                local pct = pct_str and clamp_pct(tonumber(pct_str)) or nil
                if pct ~= nil then
                    local lower = label:lower()
                    if lower:find("five hour", 1, true) or lower:find("5h", 1, true) then
                        min_5h = min_number(min_5h, pct)
                    elseif lower:find("weekly", 1, true) then
                        min_w = min_number(min_w, pct)
                    end
                end
                table.insert(items, {
                    group = non_empty(parts[1]),
                    label = label,
                    remaining_pct = pct,
                    reset_at = non_empty(parts[4]),
                })
            end
        end
    end

    attach_reset_texts(items)
    if #items == 0 then
        return base_result("agy", {
            source = "Antigravity",
            status = "error",
            message = "No quota buckets returned by agy usage",
            terminal_cmd = cfg.terminal_cmd or "/usage",
        })
    end

    local summary = min_remaining_summary(items)
    return base_result("agy", {
        source = "Antigravity",
        status = "ok",
        summary = summary,
        statusline_summary = format_window_summary(min_5h, min_w) or summary,
        items = items,
        terminal_cmd = cfg.terminal_cmd or "/usage",
    })
end

--- Parse OpenCode Go `/inference/go/v1/usage` JSON body into normalized quota result.
---@param body string
---@return table
function M._parse_opencode_go(body)
    local cfg = provider_config("opencode")
    local ok, decoded = pcall(vim.json.decode, strip_bom(body))
    if not ok or type(decoded) ~= "table" or type(decoded.usage) ~= "table" then
        return base_result("opencode", {
            source = "OpenCode Go",
            status = "error",
            message = "Failed to parse OpenCode Go usage JSON",
            dashboard_url = cfg.dashboard_url or "https://opencode.ai/console",
        })
    end

    local windows = {
        { key = "rolling", label = "5h Rolling" },
        { key = "weekly", label = "Weekly" },
        { key = "monthly", label = "Monthly" },
    }
    local items = {}
    local pct_5h, pct_w = nil, nil
    for _, win in ipairs(windows) do
        local entry = decoded.usage[win.key]
        if type(entry) == "table" and type(entry.percent) == "number" then
            -- OpenCode Go returns USED percentage; convert to REMAINING percentage.
            local remaining = clamp_pct(100 - entry.percent)
            if win.key == "rolling" then
                pct_5h = remaining
            elseif win.key == "weekly" then
                pct_w = remaining
            end
            table.insert(items, {
                label = win.label,
                remaining_pct = remaining,
                reset_at = non_empty(entry.resetsAt),
                status = non_empty(entry.status),
            })
        end
    end

    attach_reset_texts(items)
    if #items == 0 then
        return base_result("opencode", {
            source = "OpenCode Go",
            status = "error",
            message = "No usage windows in OpenCode Go response",
            dashboard_url = cfg.dashboard_url or "https://opencode.ai/console",
        })
    end

    local summary = min_remaining_summary(items)
    return base_result("opencode", {
        source = "OpenCode Go",
        status = "ok",
        summary = summary,
        statusline_summary = format_window_summary(pct_5h, pct_w) or summary,
        items = items,
        dashboard_url = cfg.dashboard_url or "https://opencode.ai/console",
    })
end

--- Parse `opencode stats --days 0 --json` stdout into a partial fallback result.
---@param stdout string
---@param reason string|nil
---@return table
function M._parse_opencode_stats(stdout, reason)
    local cfg = provider_config("opencode")
    local ok, decoded = pcall(vim.json.decode, strip_bom(stdout))
    if not ok or type(decoded) ~= "table" then
        return base_result("opencode", {
            source = "OpenCode",
            status = "error",
            message = reason or "Failed to parse opencode stats JSON",
            dashboard_url = cfg.dashboard_url or "https://opencode.ai/console",
        })
    end

    local sessions = tonumber(decoded.sessions) or 0
    local prompts = tonumber(decoded.prompts) or 0
    local steps = tonumber(decoded.steps) or 0
    local tokens = type(decoded.tokens) == "table" and decoded.tokens or {}
    local cache_tok = type(tokens.cache) == "table" and tokens.cache or {}

    local items = {
        {
            label = "Today",
            value_text = string.format(
                "%d sessions · %d prompts · %d steps",
                sessions,
                prompts,
                steps
            ),
            status = "info",
        },
        {
            label = "Tokens",
            value_text = string.format(
                "in %s · out %s · cache %s",
                M.format_compact_number(tonumber(tokens.input) or 0),
                M.format_compact_number(tonumber(tokens.output) or 0),
                M.format_compact_number(tonumber(cache_tok.read) or 0)
            ),
            status = "info",
        },
    }

    local msg = "OpenCode Go quota unavailable"
    if non_empty(reason) then
        msg = msg .. " (" .. reason .. ")"
    end
    msg = msg .. "; showing today's local stats"

    return base_result("opencode", {
        source = "OpenCode Local Stats (Today)",
        status = "partial",
        summary = nil,
        message = msg,
        items = items,
        dashboard_url = cfg.dashboard_url or "https://opencode.ai/console",
    })
end

--- Parse DeepSeek `/user/balance` JSON body into normalized quota result.
---@param body string
---@param model string|nil
---@return table
function M._parse_deepseek_balance(body, model)
    local cfg = provider_config("claude")
    local source = non_empty(model) and ("DeepSeek API · " .. model) or "DeepSeek API"
    local dashboard_url = cfg.dashboard_url or "https://platform.deepseek.com/usage"
    local terminal_cmd = cfg.terminal_cmd or "/cost"

    local ok, decoded = pcall(vim.json.decode, strip_bom(body))
    if not ok or type(decoded) ~= "table" then
        return base_result("claude", {
            source = source,
            status = "error",
            message = "Failed to parse DeepSeek balance JSON",
            dashboard_url = dashboard_url,
            terminal_cmd = terminal_cmd,
        })
    end

    local infos = type(decoded.balance_infos) == "table" and decoded.balance_infos or {}
    local items = {}
    local summary = nil

    for _, info in ipairs(infos) do
        if type(info) == "table" then
            local sym = currency_symbol(info.currency)
            local total = tostring(info.total_balance or "0.00")
            local total_text = sym .. total
            if not summary then
                summary = total_text
            end
            local detail_parts = {}
            if info.topped_up_balance ~= nil then
                table.insert(detail_parts, "topped up " .. sym .. tostring(info.topped_up_balance))
            end
            if info.granted_balance ~= nil then
                table.insert(detail_parts, "granted " .. sym .. tostring(info.granted_balance))
            end
            local status = decoded.is_available == false and "warn" or "ok"
            table.insert(items, {
                label = "Balance (" .. tostring(info.currency or "?") .. ")",
                value_text = total_text,
                detail = #detail_parts > 0 and table.concat(detail_parts, " · ") or nil,
                status = status,
            })
        end
    end

    if #items == 0 then
        return base_result("claude", {
            source = source,
            status = "error",
            message = "No balance entries returned by DeepSeek API",
            dashboard_url = dashboard_url,
            terminal_cmd = terminal_cmd,
        })
    end

    local msg = decoded.is_available == false and "Account balance unavailable / exhausted" or nil
    return base_result("claude", {
        source = source,
        status = "ok",
        short_label = "DS",
        summary = summary,
        statusline_summary = summary,
        message = msg,
        items = items,
        dashboard_url = dashboard_url,
        terminal_cmd = terminal_cmd,
    })
end

--- Parse Anthropic `/api/oauth/usage` JSON body into normalized quota result.
---@param body string
---@return table
function M._parse_claude_oauth_usage(body)
    local cfg = provider_config("claude")
    local dashboard_url = cfg.dashboard_url or "https://claude.ai/settings/usage"
    local terminal_cmd = cfg.terminal_cmd or "/usage"

    local ok, decoded = pcall(vim.json.decode, strip_bom(body))
    if not ok or type(decoded) ~= "table" then
        return base_result("claude", {
            source = "Claude OAuth",
            status = "error",
            message = "Failed to parse Claude OAuth usage JSON",
            dashboard_url = dashboard_url,
            terminal_cmd = terminal_cmd,
        })
    end

    local fields = {
        { key = "five_hour", label = "5h Limit", include_summary = true },
        { key = "seven_day", label = "7d Weekly", include_summary = true },
        { key = "seven_day_sonnet", label = "7d Sonnet", include_summary = false },
        { key = "seven_day_opus", label = "7d Opus", include_summary = false },
    }
    local items = {}
    local summary_items = {}
    local pct_5h, pct_w = nil, nil
    for _, field in ipairs(fields) do
        local entry = decoded[field.key]
        if type(entry) == "table" and type(entry.utilization) == "number" then
            -- Anthropic utilization is USED percentage (0..100); convert to REMAINING.
            local remaining = clamp_pct(100 - entry.utilization)
            if field.key == "five_hour" then
                pct_5h = remaining
            elseif field.key == "seven_day" then
                pct_w = remaining
            end
            local item = {
                label = field.label,
                remaining_pct = remaining,
                reset_at = non_empty(entry.resets_at),
            }
            table.insert(items, item)
            if field.include_summary then
                table.insert(summary_items, item)
            end
        end
    end

    local extra = decoded.extra_usage
    if type(extra) == "table" and extra.is_enabled == true then
        local used = tonumber(extra.used_credits)
        local limit = tonumber(extra.monthly_limit)
        local value_text = nil
        local remaining_pct = nil
        if used and limit and limit > 0 then
            remaining_pct = clamp_pct((1 - used / limit) * 100)
            value_text = string.format("%.2f / %.2f used", used, limit)
        elseif type(extra.utilization) == "number" then
            remaining_pct = clamp_pct(100 - extra.utilization)
        else
            value_text = "Enabled"
        end
        table.insert(items, {
            label = "Extra Usage",
            remaining_pct = remaining_pct,
            value_text = value_text,
            status = value_text and not remaining_pct and "info" or nil,
        })
    end

    attach_reset_texts(items)
    if #items == 0 then
        return base_result("claude", {
            source = "Claude OAuth",
            status = "error",
            message = "No quota windows returned by Claude OAuth usage API",
            dashboard_url = dashboard_url,
            terminal_cmd = terminal_cmd,
        })
    end

    local summary = min_remaining_summary(#summary_items > 0 and summary_items or items)
    return base_result("claude", {
        source = "Claude OAuth",
        status = "ok",
        short_label = "CL",
        summary = summary,
        statusline_summary = format_window_summary(pct_5h, pct_w) or summary,
        items = items,
        dashboard_url = dashboard_url,
        terminal_cmd = terminal_cmd,
    })
end

local function extract_opencode_token_from_export(stdout)
    local ok, decoded = pcall(vim.json.decode, strip_bom(stdout))
    if not ok or type(decoded) ~= "table" then
        return nil
    end

    local entry = nil
    if vim.islist(decoded) then
        for _, item in ipairs(decoded) do
            if type(item) == "table" and item.active == true then
                entry = item
                break
            end
        end
        entry = entry or decoded[1]
    else
        entry = decoded
    end
    if type(entry) ~= "table" then
        return nil
    end

    local value = type(entry.value) == "table" and entry.value or {}
    return non_empty(value.access)
        or non_empty(value.key)
        or non_empty(entry.access)
        or non_empty(entry.key)
        or non_empty(entry.token)
end

local function read_opencode_auth_file_token()
    local data_home = non_empty(vim.env.XDG_DATA_HOME) or (home_dir() .. "/.local/share")
    local path = vim.fs.normalize(data_home .. "/opencode/auth.json")
    local decoded = read_json_file(path)
    if not decoded then
        return nil
    end
    for _, key in ipairs({ "opencode-go", "opencode" }) do
        local entry = decoded[key]
        if type(entry) == "table" then
            local tok = non_empty(entry.key) or non_empty(entry.access) or non_empty(entry.token)
            if tok then
                return tok
            end
        end
    end
    return nil
end

local function fetch_opencode_stats_fallback(reason, done)
    if vim.fn.executable("opencode") == 0 then
        done(base_result("opencode", {
            source = "OpenCode Go",
            status = "unavailable",
            message = reason or "opencode CLI not found in PATH",
            dashboard_url = provider_config("opencode").dashboard_url
                or "https://opencode.ai/console",
        }))
        return
    end
    run_cmd({ "opencode", "stats", "--days", "0", "--json" }, {}, function(res)
        if not res.ok then
            done(base_result("opencode", {
                source = "OpenCode Go",
                status = "error",
                message = reason or non_empty(res.stderr) or "opencode stats failed",
                dashboard_url = provider_config("opencode").dashboard_url
                    or "https://opencode.ai/console",
            }))
            return
        end
        done(M._parse_opencode_stats(res.stdout, reason))
    end)
end

local function fetch_opencode_with_token(token, done)
    local cfg = provider_config("opencode")
    local endpoint = cfg.endpoint or "https://opencode.ai/inference/go/v1/usage"
    http_get(endpoint, {
        Authorization = "Bearer " .. token,
        Accept = "application/json",
    }, {}, function(resp)
        if not resp.ok then
            fetch_opencode_stats_fallback(resp.error or "request failed", done)
            return
        end
        local parsed = M._parse_opencode_go(resp.body)
        if parsed.status ~= "ok" then
            fetch_opencode_stats_fallback(parsed.message, done)
            return
        end
        done(parsed)
    end)
end

local function fetch_opencode(done)
    local cfg = provider_config("opencode")
    local token = resolve_secret_value(cfg.api_key) or non_empty(vim.env.OPENCODE_API_KEY)
    if token then
        fetch_opencode_with_token(token, done)
        return
    end

    if vim.fn.executable("opencode") == 1 then
        run_cmd({ "opencode", "auth", "export", "opencode" }, {}, function(res)
            local exported = res.ok and extract_opencode_token_from_export(res.stdout) or nil
            if exported then
                fetch_opencode_with_token(exported, done)
                return
            end
            local fallback_tok = read_opencode_auth_file_token()
            if fallback_tok then
                fetch_opencode_with_token(fallback_tok, done)
                return
            end
            fetch_opencode_stats_fallback("no OpenCode API token found", done)
        end)
        return
    end

    local fallback_tok = read_opencode_auth_file_token()
    if fallback_tok then
        fetch_opencode_with_token(fallback_tok, done)
        return
    end

    done(base_result("opencode", {
        source = "OpenCode Go",
        status = "unavailable",
        message = "opencode CLI not found and no OPENCODE_API_KEY set",
        dashboard_url = cfg.dashboard_url or "https://opencode.ai/console",
    }))
end

local function fetch_agy(done)
    local cfg = provider_config("agy")
    local cmd = cfg.cmd or { "agy", "usage", "--json" }
    local exe = type(cmd) == "table" and cmd[1] or trim(cmd):match("^(%S+)")
    if not exe or vim.fn.executable(exe) == 0 then
        done(base_result("agy", {
            source = "Antigravity",
            status = "unavailable",
            message = string.format("'%s' not found in PATH", tostring(exe or "agy")),
            terminal_cmd = cfg.terminal_cmd or "/usage",
        }))
        return
    end
    run_cmd(cmd, {}, function(res)
        if not res.ok then
            done(base_result("agy", {
                source = "Antigravity",
                status = "error",
                message = non_empty(res.stderr)
                    or non_empty(res.stdout)
                    or ("agy usage exit " .. tostring(res.code)),
                terminal_cmd = cfg.terminal_cmd or "/usage",
            }))
            return
        end
        done(M._parse_agy(res.stdout))
    end)
end

local function claude_config_dir()
    return non_empty(vim.env.CLAUDE_CONFIG_DIR) or (home_dir() .. "/.claude")
end

local function detect_claude_base_url()
    local cfg = provider_config("claude")
    local env_base = non_empty(cfg.base_url) or non_empty(vim.env.ANTHROPIC_BASE_URL)
    if env_base then
        return env_base
    end
    local settings = read_json_file(vim.fs.normalize(claude_config_dir() .. "/settings.json")) or {}
    local settings_env = type(settings.env) == "table" and settings.env or {}
    return non_empty(settings_env.ANTHROPIC_BASE_URL)
end

local function refresh_claude_short_label(base_url)
    local url = base_url ~= nil and base_url or detect_claude_base_url()
    claude_detected_short_label = (url and url:lower():find("deepseek.com", 1, true)) and "DS"
        or "CL"
end

local function read_claude_oauth_file(dir)
    local creds = read_json_file(vim.fs.normalize(dir .. "/.credentials.json"))
    if creds and type(creds.claudeAiOauth) == "table" then
        return non_empty(creds.claudeAiOauth.accessToken)
    end
    return nil
end

local function fetch_claude_oauth_with_token(token, done)
    local cfg = provider_config("claude")
    local endpoint = cfg.endpoint or "https://api.anthropic.com/api/oauth/usage"
    http_get(endpoint, {
        Authorization = "Bearer " .. token,
        ["anthropic-beta"] = "oauth-2025-04-20",
        Accept = "application/json",
    }, {}, function(resp)
        if not resp.ok then
            done(base_result("claude", {
                source = "Claude OAuth",
                status = "error",
                message = resp.error or "Failed to fetch Claude OAuth usage",
                dashboard_url = cfg.dashboard_url or "https://claude.ai/settings/usage",
                terminal_cmd = cfg.terminal_cmd or "/usage",
            }))
            return
        end
        done(M._parse_claude_oauth_usage(resp.body))
    end)
end

local function fetch_claude(done)
    local cfg = provider_config("claude")
    local dir = claude_config_dir()
    local settings = read_json_file(vim.fs.normalize(dir .. "/settings.json")) or {}
    local settings_env = type(settings.env) == "table" and settings.env or {}

    local base_url = non_empty(cfg.base_url)
        or non_empty(vim.env.ANTHROPIC_BASE_URL)
        or non_empty(settings_env.ANTHROPIC_BASE_URL)
    refresh_claude_short_label(base_url or "")
    local auth_token = resolve_secret_value(cfg.api_key)
        or non_empty(vim.env.ANTHROPIC_AUTH_TOKEN)
        or non_empty(vim.env.ANTHROPIC_API_KEY)
        or non_empty(settings_env.ANTHROPIC_AUTH_TOKEN)
        or non_empty(settings_env.ANTHROPIC_API_KEY)
    local model = non_empty(vim.env.ANTHROPIC_MODEL) or non_empty(settings_env.ANTHROPIC_MODEL)

    if base_url and base_url:lower():find("deepseek.com", 1, true) then
        local source = model and ("DeepSeek API · " .. model) or "DeepSeek API"
        local dashboard_url = cfg.dashboard_url or "https://platform.deepseek.com/usage"
        local terminal_cmd = cfg.terminal_cmd or "/cost"
        if not auth_token then
            done(base_result("claude", {
                source = source,
                status = "unavailable",
                message = "No DeepSeek auth token found in env or ~/.claude/settings.json",
                dashboard_url = dashboard_url,
                terminal_cmd = terminal_cmd,
            }))
            return
        end
        local endpoint = cfg.endpoint or "https://api.deepseek.com/user/balance"
        http_get(endpoint, {
            Authorization = "Bearer " .. auth_token,
            Accept = "application/json",
        }, {}, function(resp)
            if not resp.ok then
                done(base_result("claude", {
                    source = source,
                    status = "error",
                    message = resp.error or "Failed to fetch DeepSeek balance",
                    dashboard_url = dashboard_url,
                    terminal_cmd = terminal_cmd,
                }))
                return
            end
            done(M._parse_deepseek_balance(resp.body, model))
        end)
        return
    end

    if not base_url or base_url:lower():find("anthropic.com", 1, true) then
        local oauth_token = resolve_secret_value(cfg.oauth_token)
            or non_empty(vim.env.CLAUDE_CODE_OAUTH_TOKEN)
            or read_claude_oauth_file(dir)
        if oauth_token then
            fetch_claude_oauth_with_token(oauth_token, done)
            return
        end
        if vim.fn.has("mac") == 1 and vim.fn.executable("security") == 1 then
            run_cmd(
                { "security", "find-generic-password", "-s", "Claude Code-credentials", "-w" },
                {},
                function(res)
                    local kc_tok = nil
                    if res.ok then
                        local ok, creds = pcall(vim.json.decode, strip_bom(res.stdout))
                        if
                            ok
                            and type(creds) == "table"
                            and type(creds.claudeAiOauth) == "table"
                        then
                            kc_tok = non_empty(creds.claudeAiOauth.accessToken)
                        end
                    end
                    if kc_tok then
                        fetch_claude_oauth_with_token(kc_tok, done)
                    else
                        done(base_result("claude", {
                            source = "Claude OAuth",
                            status = "unavailable",
                            message = "No Claude OAuth token found in keychain or .credentials.json",
                            dashboard_url = cfg.dashboard_url or "https://claude.ai/settings/usage",
                            terminal_cmd = cfg.terminal_cmd or "/usage",
                        }))
                    end
                end
            )
            return
        end
        done(base_result("claude", {
            source = "Claude OAuth",
            status = "unavailable",
            message = "No Claude OAuth token found in ~/.claude/.credentials.json",
            dashboard_url = cfg.dashboard_url or "https://claude.ai/settings/usage",
            terminal_cmd = cfg.terminal_cmd or "/usage",
        }))
        return
    end

    local host = extract_host(base_url) or base_url
    done(base_result("claude", {
        source = "Custom Endpoint (" .. host .. ")",
        status = "manual",
        dashboard_url = cfg.dashboard_url,
        terminal_cmd = cfg.terminal_cmd or "/cost",
        items = {
            {
                label = "Endpoint",
                value_text = host,
                detail = "Configure quota.providers.claude to fetch balance",
                status = "info",
            },
        },
    }))
end

local function read_codebuddy_auth(cfg)
    local store_path = non_empty(cfg.auth_store)
        or non_empty(vim.env.CODEBUDDY_AUTH_STORE)
        or non_empty(vim.env.CODEBUDDY_AUTH_FILE_PATH)
    if store_path then
        store_path = vim.fs.normalize(store_path)
        if vim.fn.isdirectory(store_path) == 1 then
            store_path = vim.fs.normalize(store_path .. "/Tencent-Cloud.coding-copilot.info")
        end
    elseif is_windows() then
        local local_app = non_empty(vim.env.LOCALAPPDATA) or (home_dir() .. "/AppData/Local")
        store_path = vim.fs.normalize(
            local_app .. "/CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info"
        )
    elseif vim.fn.has("mac") == 1 then
        store_path = vim.fs.normalize(
            home_dir()
                .. "/Library/Application Support/CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info"
        )
    else
        local data_home = non_empty(vim.env.XDG_DATA_HOME) or (home_dir() .. "/.local/share")
        store_path = vim.fs.normalize(
            data_home .. "/CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info"
        )
    end

    local store_token = nil
    local domain = nil
    local decoded = read_json_file(store_path)
    if decoded and type(decoded.auth) == "table" then
        if type(decoded.auth.accessToken) == "string" then
            store_token = non_empty(decoded.auth.accessToken)
        end
        if type(decoded.auth.domain) == "string" then
            domain = non_empty(decoded.auth.domain)
        end
    end

    local token = resolve_secret_value(cfg.access_token)
        or resolve_secret_value(cfg.api_key)
        or non_empty(vim.env.CODEBUDDY_AUTH_TOKEN)
        or non_empty(vim.env.CODEBUDDY_API_KEY)
        or store_token

    return { token = token, domain = domain }
end

local codebuddy_kind_names = {
    plan_base = "Plan Base",
    plan_bonus = "Plan Bonus",
    addon = "Add-on",
    benefit = "Bonus",
    model_exclusive = "Model Exclusive",
}

--- Parse CodeBuddy `/billing/meter/get-user-resource-summary` JSON body into normalized quota result.
---@param body string
---@param model string|nil
---@param dashboard_url string|nil
---@return table
function M._parse_codebuddy_summary(body, model, dashboard_url)
    local cfg = provider_config("codebuddy")
    local url = non_empty(dashboard_url)
        or cfg.dashboard_url
        or "https://copilot.tencent.com/profile/"
    local terminal_cmd = cfg.terminal_cmd or "/cost"

    local ok, decoded = pcall(vim.json.decode, strip_bom(body))
    if not ok or type(decoded) ~= "table" then
        return base_result("codebuddy", {
            source = "CodeBuddy",
            status = "error",
            message = "Failed to parse CodeBuddy credits JSON",
            dashboard_url = url,
            terminal_cmd = terminal_cmd,
        })
    end

    if decoded.code ~= nil and decoded.code ~= 0 then
        return base_result("codebuddy", {
            source = "CodeBuddy",
            status = "error",
            message = non_empty(decoded.msg) or ("CodeBuddy API error " .. tostring(decoded.code)),
            dashboard_url = url,
            terminal_cmd = terminal_cmd,
        })
    end

    local data = decoded.data
    if type(data) ~= "table" then
        return base_result("codebuddy", {
            source = "CodeBuddy",
            status = "error",
            message = "Missing data field in CodeBuddy credits response",
            dashboard_url = url,
            terminal_cmd = terminal_cmd,
        })
    end

    local total_credits = tonumber(data.TotalCredits)
    if total_credits == nil and type(data.CreditGroups) == "table" then
        local sum = 0
        local found = false
        for _, g in ipairs(data.CreditGroups) do
            if type(g) == "table" and g.CycleRemainCapacity ~= nil then
                sum = sum + (tonumber(g.CycleRemainCapacity) or 0)
                found = true
            end
        end
        if found then
            total_credits = sum
        end
    end
    if total_credits == nil then
        return base_result("codebuddy", {
            source = "CodeBuddy",
            status = "error",
            message = "No credit total found in CodeBuddy response",
            dashboard_url = url,
            terminal_cmd = terminal_cmd,
        })
    end

    local plan_name = non_empty(data.SubscriptionPackageName)
    local source = plan_name and ("CodeBuddy · " .. plan_name) or "CodeBuddy"
    local items = {
        {
            label = "Total Credits",
            value_text = format_credits(total_credits),
            status = total_credits > 0 and "ok" or "warn",
        },
    }

    if type(data.CreditGroups) == "table" then
        for _, g in ipairs(data.CreditGroups) do
            if type(g) == "table" then
                local total = tonumber(g.CycleTotalCapacity) or 0
                local remain = tonumber(g.CycleRemainCapacity) or 0
                if total > 0 or remain > 0 then
                    local label = non_empty(g.Name)
                        or codebuddy_kind_names[g.Kind]
                        or non_empty(g.Kind)
                        or "Credits"
                    if total > 0 then
                        table.insert(items, {
                            label = label,
                            remaining_pct = clamp_pct((remain / total) * 100),
                            value_text = format_credits(remain) .. " / " .. format_credits(total),
                        })
                    else
                        table.insert(items, {
                            label = label,
                            value_text = format_credits(remain),
                            status = "ok",
                        })
                    end
                end
            end
        end
    end

    if non_empty(model) then
        table.insert(items, {
            label = "Active Model",
            value_text = model,
            status = "info",
        })
    end

    return base_result("codebuddy", {
        source = source,
        status = "ok",
        summary = format_credits(total_credits) .. " cr",
        statusline_summary = format_compact_credits(total_credits),
        items = items,
        dashboard_url = url,
        terminal_cmd = terminal_cmd,
    })
end

local function fetch_codebuddy(done)
    local cfg = provider_config("codebuddy")
    local cb_dir = home_dir() .. "/.codebuddy"
    local settings = read_json_file(vim.fs.normalize(cb_dir .. "/settings.json"))
    local model = settings and non_empty(settings.model) or nil
    if not model then
        local prefs = read_json_file(vim.fs.normalize(cb_dir .. "/chat-model-preferences-v2.json"))
        if prefs and type(prefs.global) == "table" then
            model = non_empty(prefs.global.lastModelId)
        end
    end

    local auth = read_codebuddy_auth(cfg)
    local raw_base = non_empty(cfg.api_base)
        or non_empty(vim.env.CODEBUDDY_USAGE_API_BASE)
        or auth.domain
        or "https://www.codebuddy.cn"
    if not raw_base:match("^https?://") then
        raw_base = "https://" .. raw_base
    end
    local base_url = raw_base:gsub("/+$", "")
    local base_lower = base_url:lower()
    local default_dashboard = (
        base_lower:find("codebuddy.ai", 1, true) or base_lower:find("workbuddy.ai", 1, true)
    )
            and "https://www.codebuddy.ai/profile"
        or "https://copilot.tencent.com/profile/"
    local dashboard_url = non_empty(cfg.dashboard_url) or default_dashboard
    local terminal_cmd = cfg.terminal_cmd or "/cost"

    if not auth.token then
        local items = {}
        if model then
            table.insert(items, {
                label = "Active Model",
                value_text = model,
                status = "info",
            })
        end
        table.insert(items, {
            label = "Quota",
            value_text = "Not logged in / no local auth token",
            detail = "[o] web console  [u] send /cost",
            status = "info",
        })

        done(base_result("codebuddy", {
            source = "CodeBuddy",
            status = "manual",
            summary = nil,
            items = items,
            dashboard_url = dashboard_url,
            terminal_cmd = terminal_cmd,
        }))
        return
    end

    local endpoint = non_empty(cfg.endpoint)
        or (base_url .. "/billing/meter/get-user-resource-summary")
    http_post(
        endpoint,
        {
            Authorization = "Bearer " .. auth.token,
            ["Content-Type"] = "application/json",
            Accept = "application/json",
        },
        "{}",
        {},
        function(resp)
            if not resp.ok then
                local msg
                if resp.status_code == 401 or resp.status_code == 403 then
                    msg = "CodeBuddy token expired or unauthorized (HTTP "
                        .. tostring(resp.status_code)
                        .. "); re-login via codebuddy"
                else
                    msg = resp.error or "Failed to fetch CodeBuddy credits"
                end
                done(base_result("codebuddy", {
                    source = "CodeBuddy",
                    status = "error",
                    message = msg,
                    dashboard_url = dashboard_url,
                    terminal_cmd = terminal_cmd,
                }))
                return
            end
            done(M._parse_codebuddy_summary(resp.body, model, dashboard_url))
        end
    )
end

local function fetch_dsh_deepseek(token, done)
    local cfg = provider_config("dsh")
    local endpoint = cfg.endpoint or "https://api.deepseek.com/user/balance"
    http_get(endpoint, {
        Authorization = "Bearer " .. token,
        Accept = "application/json",
    }, {}, function(resp)
        if not resp.ok then
            done(base_result("dsh", {
                source = "DeepSeek API",
                status = "error",
                message = resp.error or "Failed to fetch DeepSeek balance",
                dashboard_url = cfg.dashboard_url or "https://platform.deepseek.com/usage",
            }))
            return
        end
        local parsed = M._parse_deepseek_balance(resp.body, nil)
        parsed.provider = "dsh"
        parsed.label = cfg.label or "dsh"
        parsed.source = cfg.source or "DeepSeek API"
        parsed.dashboard_url = cfg.dashboard_url or "https://platform.deepseek.com/usage"
        parsed.terminal_cmd = cfg.terminal_cmd
        done(parsed)
    end)
end

local function normalize_custom_result(provider_id, value)
    if type(value) ~= "table" then
        return base_result(provider_id, {
            status = "error",
            message = "Custom quota provider returned invalid result",
        })
    end
    local res = base_result(provider_id, value)
    if res.items then
        attach_reset_texts(res.items)
    end
    if res.summary == nil and res.status == "ok" then
        res.summary = min_remaining_summary(res.items)
    end
    return res
end

local function build_ctx(provider_id)
    local cfg = provider_config(provider_id)
    return {
        provider = provider_id,
        config = vim.deepcopy(cfg),
        timeout_ms = config.timeout_ms,
        run_cmd = run_cmd,
        http_get = http_get,
        http_post = http_post,
        parse_iso8601_utc = M.parse_iso8601_utc,
        format_reset_time = M.format_reset_time,
        format_compact_number = M.format_compact_number,
        base_result = function(overrides)
            return base_result(provider_id, overrides)
        end,
    }
end

local function parse_generic_cmd_output(provider_id, stdout)
    local raw = strip_bom(stdout)
    local ok, decoded = pcall(vim.json.decode, raw)
    if ok and type(decoded) == "table" then
        if decoded.items ~= nil or decoded.status ~= nil or decoded.summary ~= nil then
            if decoded.status == nil then
                decoded.status = "ok"
            end
            return normalize_custom_result(provider_id, decoded)
        end
    end
    local items = {}
    for line in raw:gmatch("[^\r\n]+") do
        local clean = trim(line)
        if clean ~= "" then
            table.insert(items, {
                label = "Output",
                value_text = clean,
                status = "info",
            })
        end
    end
    if #items == 0 then
        return base_result(provider_id, {
            status = "error",
            message = "Custom quota command returned empty output",
        })
    end
    return base_result(provider_id, {
        status = "ok",
        summary = items[1].value_text:match("(%d+%%)"),
        items = items,
    })
end

local function dispatch_fetch(provider_id, done)
    local cfg = provider_config(provider_id)
    local ctx = build_ctx(provider_id)

    if type(cfg.fetch) == "function" then
        local finished = false
        local function finish(res)
            if finished then
                return
            end
            finished = true
            vim.schedule(function()
                done(normalize_custom_result(provider_id, res))
            end)
        end
        local ok, ret = pcall(cfg.fetch, ctx, finish)
        if not ok then
            finish({
                status = "error",
                message = "Custom fetch error: " .. tostring(ret),
            })
        elseif type(ret) == "table" then
            finish(ret)
        end
        return
    end

    if cfg.cmd ~= nil then
        run_cmd(cfg.cmd, {}, function(res)
            if not res.ok then
                done(base_result(provider_id, {
                    status = "error",
                    message = non_empty(res.stderr)
                        or non_empty(res.stdout)
                        or ("Command failed (exit " .. tostring(res.code) .. ")"),
                }))
                return
            end
            if type(cfg.parse) == "function" then
                local ok, parsed = pcall(cfg.parse, res.stdout, ctx)
                if not ok then
                    done(base_result(provider_id, {
                        status = "error",
                        message = "Custom parse error: " .. tostring(parsed),
                    }))
                    return
                end
                done(normalize_custom_result(provider_id, parsed))
                return
            end
            done(parse_generic_cmd_output(provider_id, res.stdout))
        end)
        return
    end

    if provider_id == "agy" then
        fetch_agy(done)
    elseif provider_id == "opencode" then
        fetch_opencode(done)
    elseif provider_id == "claude" then
        fetch_claude(done)
    elseif provider_id == "codebuddy" then
        fetch_codebuddy(done)
    elseif provider_id == "dsh" then
        local tok = resolve_secret_value(cfg.api_key) or non_empty(vim.env.DEEPSEEK_API_KEY)
        if tok then
            fetch_dsh_deepseek(tok, done)
            return
        end
        done(base_result(provider_id, {
            source = "dsh",
            status = "manual",
            dashboard_url = cfg.dashboard_url or "https://platform.deepseek.com/usage",
            items = {
                {
                    label = "Quota",
                    value_text = "Set DEEPSEEK_API_KEY or quota.providers.dsh",
                    status = "info",
                },
            },
        }))
    else
        done(base_result(provider_id, {
            status = "manual",
            items = {
                {
                    label = "Quota",
                    value_text = "Not configured",
                    detail = "Add quota.providers." .. provider_id .. " in setup()",
                    status = "info",
                },
            },
        }))
    end
end

local function can_auto_fetch(provider_id)
    local cfg = provider_config(provider_id)
    if cfg.enabled == false then
        return false
    end
    if type(cfg.fetch) == "function" or cfg.cmd ~= nil then
        return true
    end
    if
        provider_id == "agy"
        or provider_id == "opencode"
        or provider_id == "claude"
        or provider_id == "codebuddy"
    then
        return true
    end
    if provider_id == "dsh" then
        return (resolve_secret_value(cfg.api_key) or non_empty(vim.env.DEEPSEEK_API_KEY)) ~= nil
    end
    return false
end

function M.get_config()
    return vim.deepcopy(config)
end

--- Discover ordered quota provider entries combining active slots (1-4) and
--- any extra enabled custom providers configured in `quota.providers`.
---@param opts table|nil
---@return table[]
function M.get_entries(opts)
    local slots_by_cli = {}
    local slot_order = {}
    for _, slot in ipairs(state.get_slot_entries(opts)) do
        if slot.cli and slot.cli ~= "" then
            if not slots_by_cli[slot.cli] then
                slots_by_cli[slot.cli] = {}
                table.insert(slot_order, slot.cli)
            end
            table.insert(slots_by_cli[slot.cli], slot.index)
        end
    end

    local ids = {}
    local seen = {}
    local function add(id)
        if type(id) ~= "string" then
            return
        end
        local clean = trim(id):lower()
        if clean == "" or seen[clean] then
            return
        end
        if provider_config(clean).enabled == false then
            return
        end
        seen[clean] = true
        table.insert(ids, clean)
    end

    if type(config.order) == "table" and #config.order > 0 then
        for _, id in ipairs(config.order) do
            add(id)
        end
    else
        for _, cli in ipairs(slot_order) do
            add(cli)
        end
        local extra = {}
        for id, cfg in pairs(config.providers or {}) do
            if type(id) == "string" and type(cfg) == "table" and cfg.enabled ~= false then
                table.insert(extra, id:lower())
            end
        end
        table.sort(extra)
        for _, id in ipairs(extra) do
            add(id)
        end
    end

    local entries = {}
    for _, id in ipairs(ids) do
        local cfg = provider_config(id)
        table.insert(entries, {
            provider = id,
            label = cfg.label or id,
            slots = slots_by_cli[id] or {},
            can_auto_fetch = can_auto_fetch(id),
        })
    end
    return entries
end

function M.get_cached(provider_id)
    if type(provider_id) ~= "string" then
        return nil
    end
    return cache[provider_id:lower()]
end

function M.is_fresh(provider_id)
    local result = M.get_cached(provider_id)
    if not result or result.status == "loading" or not result.fetched_at then
        return false
    end
    local ttl = (result.status == "error" or result.status == "unavailable") and config.error_ttl
        or config.cache_ttl
    return (os.time() - result.fetched_at) < ttl
end

function M.subscribe(fn)
    if type(fn) ~= "function" then
        return
    end
    for _, existing in ipairs(listeners) do
        if existing == fn then
            return
        end
    end
    table.insert(listeners, fn)
end

function M.unsubscribe(fn)
    for i = #listeners, 1, -1 do
        if listeners[i] == fn then
            table.remove(listeners, i)
        end
    end
end

function M.fetch(provider_id, opts, cb)
    opts = opts or {}
    if type(provider_id) ~= "string" or trim(provider_id) == "" then
        if cb then
            cb(nil)
        end
        return
    end
    local id = trim(provider_id):lower()

    if not opts.force and M.is_fresh(id) then
        local cached = cache[id]
        if cb then
            vim.schedule(function()
                cb(cached)
            end)
        end
        return
    end

    if in_flight[id] then
        if cb then
            table.insert(in_flight[id], cb)
        end
        return
    end

    in_flight[id] = cb and { cb } or {}
    local prev = cache[id]
    if not prev or (opts.force and not opts.keep_stale) then
        local loading = base_result(id, {
            status = "loading",
            source = prev and prev.source or (provider_config(id).source or id),
            dashboard_url = prev and prev.dashboard_url or provider_config(id).dashboard_url,
            terminal_cmd = prev and prev.terminal_cmd or provider_config(id).terminal_cmd,
            fetched_at = nil,
        })
        cache[id] = loading
        notify_listeners(id, loading)
    end

    dispatch_fetch(id, function(result)
        cache[id] = result
        local waiters = in_flight[id] or {}
        in_flight[id] = nil
        notify_listeners(id, result)
        for _, waiter in ipairs(waiters) do
            pcall(waiter, result)
        end
    end)
end

function M.refresh_all(opts, cb)
    opts = opts or {}
    local entries = M.get_entries()
    if #entries == 0 then
        if cb then
            vim.schedule(function()
                cb({})
            end)
        end
        return
    end

    local results = {}
    local remaining = #entries
    for _, entry in ipairs(entries) do
        M.fetch(entry.provider, opts, function(res)
            results[entry.provider] = res
            remaining = remaining - 1
            if remaining == 0 and cb then
                cb(results)
            end
        end)
    end
end

function M.refresh_auto(opts, cb)
    opts = opts or {}
    local targets = {}
    for _, entry in ipairs(M.get_entries()) do
        if entry.can_auto_fetch then
            table.insert(targets, entry)
        end
    end
    if #targets == 0 then
        if cb then
            vim.schedule(function()
                cb({})
            end)
        end
        return
    end

    local results = {}
    local remaining = #targets
    for _, entry in ipairs(targets) do
        M.fetch(entry.provider, opts, function(res)
            results[entry.provider] = res
            remaining = remaining - 1
            if remaining == 0 and cb then
                cb(results)
            end
        end)
    end
end

function M.get_statusline_mode()
    if not config.enabled or config.statusline == false then
        return false
    end
    if config.statusline == "active" then
        return "active"
    end
    return "all"
end

local function cached_statusline_value(cached)
    if not cached or (cached.status ~= "ok" and cached.status ~= "partial") then
        return nil
    end
    return non_empty(cached.statusline_summary) or non_empty(cached.summary)
end

function M.get_statusline_label(provider_id)
    local id = type(provider_id) == "string" and trim(provider_id):lower() or ""
    if id == "" then
        return ""
    end
    local cfg = provider_config(id)
    local cached = cache[id]
    local builtin_short = id == "claude" and claude_detected_short_label or default_short_labels[id]
    local fallback_label = non_empty(cfg.label) or id
    return non_empty(cfg.short_label)
        or non_empty(config.statusline_labels and config.statusline_labels[id])
        or non_empty(cached and cached.short_label)
        or builtin_short
        or fallback_label:upper()
end

function M.is_statusline_loading(cli_name)
    if not config.statusline_show_loading or type(cli_name) ~= "string" then
        return false
    end
    local id = trim(cli_name):lower()
    if id == "" then
        return false
    end
    local cached = cache[id]
    if cached_statusline_value(cached) ~= nil then
        return false
    end
    return (cached and cached.status == "loading") or in_flight[id] ~= nil
end

function M.stop_background_refresh()
    if refresh_timer then
        refresh_timer:stop()
        if not refresh_timer:is_closing() then
            refresh_timer:close()
        end
        refresh_timer = nil
    end
    vim.api.nvim_clear_autocmds({ group = timer_group })
end

function M.start_background_refresh()
    M.stop_background_refresh()

    if
        not config.enabled
        or M.get_statusline_mode() ~= "all"
        or not config.statusline_auto_fetch
    then
        return
    end

    local timer = vim.uv.new_timer()
    if not timer then
        return
    end

    timer:unref()
    refresh_timer = timer

    local repeat_ms = (type(config.refresh_interval) == "number" and config.refresh_interval > 0)
            and math.floor(config.refresh_interval * 1000)
        or 0
    timer:start(
        200,
        repeat_ms,
        vim.schedule_wrap(function()
            M.refresh_auto({ force = true, keep_stale = true })
        end)
    )

    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = timer_group,
        callback = function()
            M.stop_background_refresh()
        end,
    })
end

--- Pure in-memory formatter for persistent statusline display (zero sync I/O).
---@param opts table|nil
---@return string
function M.format_quota_statusline(opts)
    opts = opts or {}
    if M.get_statusline_mode() == false then
        return ""
    end

    local exclude = type(opts.exclude_cli) == "string" and trim(opts.exclude_cli):lower() or nil
    if exclude == "" then
        exclude = nil
    end

    local parts = {}
    local any_ready = false
    local any_loading = false

    for _, entry in ipairs(M.get_entries({ cached = true })) do
        if not exclude or entry.provider ~= exclude then
            local cached = cache[entry.provider]
            local summary = cached_statusline_value(cached)
            if summary then
                table.insert(
                    parts,
                    string.format("[%s|%s]", M.get_statusline_label(entry.provider), summary)
                )
                any_ready = true
            elseif
                config.statusline_show_loading
                and ((cached and cached.status == "loading") or in_flight[entry.provider])
            then
                table.insert(
                    parts,
                    string.format("[%s|..]", M.get_statusline_label(entry.provider))
                )
                any_loading = true
            end
        end
    end

    if not any_ready then
        return any_loading and "[...]" or ""
    end

    local out = table.concat(parts, " ")
    if opts.escape ~= false then
        out = (out:gsub("%%", "%%%%"))
    end
    return out
end

--- Non-blocking summary lookup for statusline(). Never performs synchronous I/O.
---@param cli_name string|nil
---@return string|nil
function M.get_statusline_summary(cli_name)
    if M.get_statusline_mode() == false then
        return nil
    end
    if type(cli_name) ~= "string" then
        return nil
    end
    local id = trim(cli_name):lower()
    if id == "" then
        return nil
    end

    local cached = cache[id]
    if config.statusline_auto_fetch and not M.is_fresh(id) and not in_flight[id] then
        if can_auto_fetch(id) then
            vim.schedule(function()
                M.fetch(id)
            end)
        end
    end

    return cached_statusline_value(cached)
end

function M.clear_cache()
    cache = {}
end

function M.setup(opts)
    opts = opts or {}
    config = vim.deepcopy(defaults)
    if type(opts.enabled) == "boolean" then
        config.enabled = opts.enabled
    end
    if opts.keymap == false then
        config.keymap = false
    elseif type(opts.keymap) == "string" then
        config.keymap = opts.keymap
    end
    if opts.statusline == false then
        config.statusline = false
    elseif opts.statusline == true or opts.statusline == "all" then
        config.statusline = "all"
    elseif opts.statusline == "active" then
        config.statusline = "active"
    end
    if type(opts.statusline_auto_fetch) == "boolean" then
        config.statusline_auto_fetch = opts.statusline_auto_fetch
    end
    if type(opts.statusline_show_loading) == "boolean" then
        config.statusline_show_loading = opts.statusline_show_loading
    end
    if type(opts.statusline_labels) == "table" then
        local labels = {}
        for k, v in pairs(opts.statusline_labels) do
            if type(k) == "string" and type(v) == "string" then
                local clean = non_empty(v)
                if clean then
                    labels[trim(k):lower()] = clean
                end
            end
        end
        config.statusline_labels = labels
    end
    if opts.refresh_interval == false then
        config.refresh_interval = 0
    elseif type(opts.refresh_interval) == "number" and opts.refresh_interval >= 0 then
        config.refresh_interval = opts.refresh_interval
    end
    if type(opts.cache_ttl) == "number" and opts.cache_ttl >= 0 then
        config.cache_ttl = opts.cache_ttl
    end
    if type(opts.error_ttl) == "number" and opts.error_ttl >= 0 then
        config.error_ttl = opts.error_ttl
    end
    if type(opts.timeout_ms) == "number" and opts.timeout_ms > 0 then
        config.timeout_ms = opts.timeout_ms
    end
    if type(opts.order) == "table" then
        config.order = vim.deepcopy(opts.order)
    end
    if type(opts.providers) == "table" then
        local normalized = {}
        for k, v in pairs(opts.providers) do
            if type(k) == "string" and type(v) == "table" then
                normalized[k:lower()] = v
            end
        end
        config.providers = normalized
    end
    cache = {}
    refresh_claude_short_label()
    M.start_background_refresh()
end

return M
