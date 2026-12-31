--[[--
Memory readings, cleanup and log. No screens here.
Every KOReader internal is optional: if one is missing, that step is skipped.
]]
local M = {
    LIMIT_MB = 130,       -- default: KOReader memory that triggers a cleanup
    LOW_FREE_MB = 40,     -- free device memory: "low", and triggers a cleanup regardless
    OK_FREE_MB = 80,      -- free device memory: "fine" from here up
    GAP = 300,            -- seconds between automatic cleanups
    GAP_USELESS = 1800,   -- the same, when the last one gained almost nothing
    USEFUL_MB = 5,
    GROWTH_MB = 25,       -- Lua growth since the last cleanup that makes a pause worth using
    LOG_STEP_MB = 10,     -- samples are logged only when usage moved this much
    LOG_MAX = 64 * 1024,
    log_path = nil,
    peak = 0,             -- highest use seen this session
    min_free = nil,       -- lowest free device memory seen this session
    previous = nil,       -- how the last session ended, see startSession
    floor = nil,          -- Lua memory right after the last cleanup
    crashed = nil,        -- its last log line, only if it ended unexpectedly
}

local ffi_ok, ffi = pcall(require, "ffi")
if ffi_ok then pcall(ffi.cdef, "int malloc_trim(size_t pad);") end

local function read(path, last_bytes)
    local f = io.open(path, "r")
    if not f then return nil end
    if last_bytes then f:seek("set", math.max(0, f:seek("end") - last_bytes)) end
    local s = f:read("*a")
    f:close()
    return s
end

local function pagesToMB(pages) return pages and math.floor(tonumber(pages) / 256) end

--- MB used by KOReader: the same figure as KOReader's own alert.
-- Second value: how much of it is files (programs, fonts), which no cleanup
-- can give back and the kernel drops by itself when memory is short.
function M.rss()
    local rss, files = (read("/proc/self/statm") or ""):match("^%d+%s+(%d+)%s+(%d+)")
    return pagesToMB(rss), pagesToMB(files)
end

--- Free and total device memory, in MB.
function M.device()
    local s = read("/proc/meminfo")
    if not s then return nil end
    local function kb(k) return tonumber(s:match(k .. ":%s*(%d+)")) end
    local total = kb("MemTotal")
    local free = kb("MemAvailable") or ((kb("MemFree") or 0) + (kb("Buffers") or 0) + (kb("\nCached") or 0))
    return math.floor(free / 1024), total and math.floor(total / 1024)
end

function M.sample()
    local rss, files = M.rss()
    local free, total = M.device()
    if rss and rss > M.peak then M.peak = rss end
    if free and free < (M.min_free or math.huge) then M.min_free = free end
    return { rss = rss, files = files, free = free, total = total, lua = math.floor(collectgarbage("count") / 1024) }
end

--- Panel zoom shows a bitmap owned by the page cache, so pages may only go
--- when nothing is open above the book.
local function pagesUnused()
    local R = package.loaded["apps/reader/readerui"]
    local reader = type(R) == "table" and R.instance
    if not reader then return true end
    local ok, top = pcall(function() return package.loaded["ui/uimanager"]:getTopmostVisibleWidget() end)
    return ok and top ~= nil and (top == reader or top.name == "ReaderUI")
end

--- Whether a cleanup can free anything while this book is open. An EPUB keeps
-- its text inside crengine, which offers no way to let go of it, and does not
-- use DocCache: measured, cleaning gave back nothing and only cost a pause.
function M.canCleanWhileReading(ui)
    return ui ~= nil and ui.document ~= nil and not ui.rolling
end

--- Hands memory back. Returns the samples before and after.
-- What pays off is malloc_trim after a book was opened or closed. DocCache only
-- matters for PDF, CBZ and the like, or right after one of them.
-- `quiet` spares the caches of other plugins: they would only build them again.
function M.clean(quiet)
    local before = M.sample()
    local started = os.clock()
    if not quiet then pcall(function() -- other plugins that listen (Repouso does)
        local critical = before.free and before.free < M.LOW_FREE_MB
        package.loaded["ui/uimanager"]:broadcastEvent(
            require("ui/event"):new("MemoryReclaim", critical and "critical" or "soft"))
    end) end
    if pagesUnused() then
        pcall(function() package.loaded["document/doccache"]:clear() end)
    end
    collectgarbage()
    -- without this the C library keeps the freed blocks and usage barely drops
    if ffi_ok then pcall(function() ffi.C.malloc_trim(0) end) end
    local ms = math.floor((os.clock() - started) * 1000)
    local after = M.sample()
    M.floor = after.lua
    M.last = { at = os.time(), before = before, after = after, ms = ms }
    return before, after
end

function M.gain(before, after) return (before.rss or 0) - (after.rss or 0) end

--- Automatic cleanup, if `s` asks for it and the last one was not just now.
function M.maybeClean(ui, s, limit, now)
    if not M.canCleanWhileReading(ui) then return nil end
    now = now or os.time()
    local high = s.rss and s.rss >= limit
    local low = s.free and s.free < M.LOW_FREE_MB
    if not (high or low) then return nil end
    if M.next_at and now < M.next_at and M.next_at - now <= M.GAP_USELESS then return nil end
    local before, after = M.clean()
    M.next_at = now + (M.gain(before, after) >= M.USEFUL_MB and M.GAP or M.GAP_USELESS)
    return before, after
end

--- Cleanup for a pause in reading, EPUB included: with many plugins the Lua
-- part piles up garbage, mostly after heavy screens. Runs only if it grew.
function M.pauseClean(now)
    local lua = collectgarbage("count") / 1024
    M.floor = M.floor or lua
    local growth = lua - M.floor
    if growth < M.GROWTH_MB then return nil end
    now = now or os.time()
    -- twice the growth means something new and heavy: do not sit out a long wait
    if M.next_at and now < M.next_at and M.next_at - now <= M.GAP_USELESS
        and (growth < 2 * M.GROWTH_MB or now - M.last.at < M.GAP) then return nil end
    local before, after = M.clean(true)
    M.next_at = now + (M.gain(before, after) >= M.USEFUL_MB and M.GAP or M.GAP_USELESS)
    return before, after
end

-- Log -----------------------------------------------------------------

-- Lines never carry book names: people send this file to others.
function M.log(what, s)
    if not M.log_path then return end
    s = s or M.sample()
    M.logged, M.logged_free = s.rss, s.free
    local f = io.open(M.log_path, "a")
    if not f then return end
    f:write(string.format("%s | koreader %s MB | livre %s MB | lua %d MB | arquivos %s MB | %s\n",
        os.date("%Y-%m-%d %H:%M:%S"), s.rss or "?", s.free or "?", s.lua, s.files or "?", what))
    -- the lines that matter come just before a freeze: do not leave them in RAM
    pcall(function() require("ffi/util").fsyncOpenedFile(f) end)
    local size = f:seek("end")
    f:close()
    if size > M.LOG_MAX then os.rename(M.log_path, M.log_path .. ".antigo") end
end

--- Logs `s` if KOReader's use moved, or if the device is running short.
function M.logIfMoved(s)
    local moved = s.rss and math.abs(s.rss - (M.logged or 0)) >= M.LOG_STEP_MB
    local short = s.free and s.free < M.OK_FREE_MB
        and math.abs(s.free - (M.logged_free or math.huge)) >= M.LOG_STEP_MB
    if moved or short then M.log("medida", s) end
end

--- The last `n` log lines.
function M.tail(n)
    local out = {}
    for line in (M.log_path and read(M.log_path) or ""):gmatch("[^\n]+") do out[#out + 1] = line end
    while #out > n do table.remove(out, 1) end
    return out
end

-- Summary -------------------------------------------------------------

local PLAIN = { ["á"]="a", ["à"]="a", ["ã"]="a", ["â"]="a", ["é"]="e", ["ê"]="e", ["í"]="i", ["ó"]="o", ["ô"]="o",
    ["õ"]="o", ["ú"]="u", ["ç"]="c", ["Ú"]="U", ["É"]="E", ["Í"]="I" }

--- "12-30 21:47 k187 l71 p41 medida": KOReader, free (livre) and plugins, in MB.
-- No accents: phones disagree on how to read them in a QR code.
local function short(line)
    local date, k, l, lua, what = line:match("^%d+%-(%S+ %d+:%d+):%d+ | koreader (%S+) MB | livre (%S+) MB | lua (%S+) MB | arquivos %S+ MB | (.*)$")
    if not date then return nil end
    return (("%s k%s l%s p%s %s"):format(date, k, l, lua, what):gsub("[\195][\128-\191]", PLAIN):gsub("[\128-\255]", "?"))
end

--- The log in few characters, cut into `pages` parts of at most `size` bytes:
-- first the unexpected ends, then as many recent lines as fit.
function M.summary(head, size, pages)
    local lines, ends = {}, {}
    for _, path in ipairs{ M.log_path .. ".antigo", M.log_path } do
        for line in (read(path) or ""):gmatch("[^\n]+") do
            local text = short(line)
            if text then
                lines[#lines + 1] = text
                if text:find("sessao anterior", 1, true) or text:find("fim: erro", 1, true) then ends[#ends + 1] = text end
            end
        end
    end
    local room = (size - 1) * (pages - 1) -- the last part absorbs what cutting at lines wastes
    local out, used = { head }, #head
    local function add(line, at)
        if used + #line + 1 > room then return false end
        table.insert(out, at, line)
        used = used + #line + 1
        return true
    end
    if #ends > 0 then
        add("QUEDAS E ERROS", 2)
        for i = #ends, math.max(1, #ends - 4), -1 do if not add(ends[i]:sub(1, 260), #out + 1) then break end end
    end
    add("RECENTES", #out + 1)
    local at = #out + 1
    for i = #lines, 1, -1 do if not add(lines[i]:sub(1, 260), at) then break end end
    local parts = { "" }
    for _, line in ipairs(out) do
        if #parts[#parts] + #line + 1 > size then parts[#parts + 1] = "" end
        parts[#parts] = parts[#parts] .. line .. "\n"
    end
    return parts
end

-- Session end ---------------------------------------------------------

--- Changes each time the Kindle itself starts.
function M.bootId()
    return (read("/proc/sys/kernel/random/boot_id") or ""):match("^%x+")
end

-- Error messages that can be repeated as they are: none quotes a path or a title.
local KNOWN = {
    "attempt to [%w ]*%w", "bad argument #%d+", "stack overflow",
}

--- What crash.log says about the end of the previous run: "memory", "file.lua:12"
-- or nil, and a longer clue for the log. nil proves nothing: a killed process
-- writes nothing there. Nothing else is copied, since it may quote a book's path.
function M.crashLogError(path)
    -- all of it (KOReader keeps 500 KB): one plugin's dump can fill most of the file
    local text = read(path, 1024 * 1024) or ""
    local last_s, prev_e, from -- reader.lua prints this banner when it starts
    from = 1
    while true do
        local s, e = text:find("launching...", from, true)
        if not s then break end
        prev_e, last_s, from = last_s and from or 1, s, e + 1
    end
    if not last_s then return nil end
    local run = text:sub(prev_e, last_s - 1) -- what follows is the current run
    if run:find("not enough memory", 1, true) or run:find("bad_alloc", 1, true) then return "memory", "falta de memória" end
    local at, stop, where, message = 1, nil, nil, nil
    while true do -- the last one, if there are several
        local s, e, w, m = run:find("luajit: [^\n]-([%w_%-%./]+%.lua:%d+):?([^\n]*)", at)
        if not s then break end
        at, stop, where, message = e + 1, e, w, m
    end
    if not where then return nil end
    local clue = where
    for _, known in ipairs(KNOWN) do
        local found = message:match(known)
        if found then clue = clue .. " " .. found break end
    end
    local calls = {}
    for line in run:sub(stop + 1, stop + 4000):gmatch("\n%s+([%w_%-%./]+%.lua:%d+): in ") do
        if line ~= where and #calls < 4 then calls[#calls + 1] = line end
    end
    if #calls > 0 then clue = clue .. " < " .. table.concat(calls, " < ") end
    return where, clue
end

local function lastBoot(path)
    for _, p in ipairs{ path, path .. ".antigo" } do
        local boot = (read(p) or ""):match("^.*| início | boot (%S+)")
        if boot then return boot ~= "?" and boot or nil end
    end
end

local ENDS = { -- text after "fim: " -> kind
    ["reinício pedido"] = "restart",
    ["saída normal"] = "exit",
    ["Kindle desligado ou reiniciado"] = "poweroff",
    ["erro"] = "error",
}

--- Opens this session's log and works out how the previous one ended.
function M.startSession(path)
    M.log_path, M.ended = path, nil
    M.previous, M.crashed = nil, nil
    local boot = M.bootId()
    local last = M.tail(1)[1] or (read(path .. ".antigo") or ""):match("([^\n]+)\n*$")
    if last then
        local date, rss, free = last:match("^(%S+ %S+) | koreader (%S+) MB | livre (%S+) MB")
        local p = { date = date, rss = tonumber(rss), free = tonumber(free), line = last }
        local how = last:match("| fim: (.*)")
        if how then
            for text, kind in pairs(ENDS) do
                if how:find(text, 1, true) == 1 then p.kind = kind end
            end
            p.kind = p.kind or "exit"
        else
            local before = lastBoot(path)
            p.kind = not (before and boot) and "unknown" or before == boot and "died" or "rebooted"
            M.crashed = last
        end
        if M.crashed or p.kind == "error" then p.error, p.clue = M.crashLogError((path:match("^.*/") or "") .. "crash.log") end
        M.previous = p
        if M.crashed then
            M.log("a sessão anterior terminou sem se despedir: " .. ({
                died = "o KOReader caiu, o Kindle seguiu ligado",
                rebooted = "o Kindle reiniciou desde então",
                unknown = "não sei se o Kindle reiniciou",
            })[p.kind] .. (p.clue and (" | crash.log: " .. p.clue) or ""))
        elseif p.clue then
            M.log("erro da sessão anterior | crash.log: " .. p.clue)
        end
    end
    M.log("início | boot " .. (boot or "?"))
end

--- Who asked for the restart: the first code outside this plugin and UIManager.
local function caller()
    for level = 3, 12 do
        local i = debug.getinfo(level, "Sl")
        if not i then return "?" end
        if i.currentline > 0 and not i.short_src:find("memoria", 1, true)
            and not i.short_src:find("uimanager", 1, true) then
            return i.short_src .. ":" .. i.currentline
        end
    end
    return "?"
end

function M.endSession(code)
    -- UIManager quits again without a code while closing: the first call counts
    if M.ended and code == nil then return end
    M.ended = true
    local um = package.loaded["ui/uimanager"]
    local how
    if code == 85 then how = "reinício pedido por " .. caller()
    -- on Kindle a power off passes no code, so the code alone would look like an exit
    elseif code == 88 or (type(um) == "table" and um._entered_poweroff_stage) then how = "Kindle desligado ou reiniciado"
    elseif code == nil or code == 0 then how = "saída normal"
    else how = "erro (código " .. tostring(code) .. ")" end
    M.log("fim: " .. how)
end

return M
