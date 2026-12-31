--[[--
Memória: tells whether the device still has free memory, and logs enough to
tell an unexpected close from a requested restart. It also cleans up after a
book is opened or closed, and in a pause if the plugins' memory grew a lot.
]]
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Core = require("memoria_core")

local Memoria = WidgetContainer:extend{
    name = "memoria",
    is_doc_only = false,
    settings_key = "memoria", -- lets KOReader offer "Delete plugin and settings"
}

local CHECK_SECS = 120
local SETTLE_SECS = 5 -- opening and closing a book still allocate for a moment

local IDLE_SECS = 10 -- without a touch: a pause of the reader, not a page turn
local ALERT_MB = 250 -- the alert threshold offered when the device has memory to spare
local QR_BYTES, QR_PARTS = 600, 3 -- what a phone still reads from a 600 px wide screen
local ALERT_DELAY_SECS = 15 -- after the cleanup that follows opening a book

-- Shared by the instances of the file browser and of each book.
local started, stopped, book_was_open = false, false, false
local quit_orig, quit_hook
local Status, checker_orig, checker_hook -- KOReader's alert module

-- Reloading an EPUB replaces every plugin instance, so its state lives here.
local reload -- the reload in progress: { file, before }
local suspended = false

local function setting(key, default)
    local t = G_reader_settings:readSetting("memoria")
    if type(t) ~= "table" or t[key] == nil then return default end
    return t[key]
end

local function save(key, value)
    if stopped then return end -- the menu may outlive the deleted settings
    local t = G_reader_settings:readSetting("memoria")
    if type(t) ~= "table" then t = {} end
    t[key] = value
    G_reader_settings:saveSetting("memoria", t)
end

local function auto() return setting("auto", true) end
local function limit() return tonumber(setting("limit")) or Core.LIMIT_MB end

--- KOReader's own alert: its threshold if on, and whether it restarts by itself.
local function alert()
    if not G_reader_settings:isTrue("device_status_memory_alarm") then return nil, false end
    return G_reader_settings:readSetting("device_status_memory_threshold", 100),
        G_reader_settings:isTrue("device_status_memory_auto_restart")
end

--- Whether the alert only gets in the way: the device would still have memory
-- to spare with KOReader at the higher threshold.
local function alertTooLow(s)
    local threshold, restarts = alert()
    return threshold and threshold < ALERT_MB and not restarts and s.rss and s.free
        and s.free - (ALERT_MB - s.rss) >= Core.OK_FREE_MB
end

local function verdict(free)
    if not free then return nil end
    return free < Core.LOW_FREE_MB and "baixa" or free < Core.OK_FREE_MB and "apertada" or "boa"
end

local function fill(text, values) return (text:gsub("{(%w+)}", function(k) return tostring(values[k] or "?") end)) end

local function describe(before, after)
    return fill("limpeza: {a} -> {b} MB, {ms} ms", { a = before.rss, b = after.rss, ms = Core.last and Core.last.ms })
end

local function info(text, icon)
    UIManager:show(require("ui/widget/infomessage"):new{
        text = text,
        icon = icon,
        flush_events_on_show = true, -- a tap made during the cleanup must not dismiss it
    })
end

-- Life cycle ----------------------------------------------------------

local function startSession()
    started = true
    Core.startSession(require("datastorage"):getDataDir() .. "/memoria.log")
    -- kept until read, or the next normal restart would lose it
    if Core.crashed then save("unseen", Core.previous) end
    quit_orig = UIManager.quit
    quit_hook = function(um, code, ...)
        if not stopped and code ~= false then pcall(Core.endSession, code) end
        return quit_orig(um, code, ...)
    end
    UIManager.quit = quit_hook
    -- KOReader checks the moment a book opens, when memory is at its highest
    -- and nothing was cleaned yet: leave that first check for a bit later
    local ok, class = pcall(require, "apps/reader/modules/readerdevicestatus")
    if ok and type(class.startMemoryChecker) == "function" then
        Status, checker_orig = class, class.startMemoryChecker
        checker_hook = function(st, sync)
            if sync or stopped or not alert() or not st.checkHighMemoryUsage then return checker_orig(st, sync) end
            UIManager:scheduleIn(ALERT_DELAY_SECS, st.checkHighMemoryUsage)
        end
        Status.startMemoryChecker = checker_hook
    end
end

function Memoria:init()
    -- KOReader keeps creating a removed plugin until it restarts
    if stopped then return end
    if not started then startSession() end
    self.check = function()
        local s = Core.sample()
        Core.logIfMoved(s)
        self:autoClean(s)
        UIManager:scheduleIn(CHECK_SECS, self.check)
    end
    self.touched = function()
        self.last_touch = os.time()
        if self.waiting or suspended or stopped then return end
        self.waiting = true
        UIManager:scheduleIn(IDLE_SECS, self.pause)
    end
    self.pause = function()
        local left = IDLE_SECS - (os.time() - self.last_touch)
        if left > 0 and left <= IDLE_SECS then return UIManager:scheduleIn(left, self.pause) end
        self.waiting = false
        if not auto() then return end
        local before, after = Core.pauseClean()
        if before then Core.log("pausa, " .. describe(before, after), after) end
    end
    if UIManager.event_hook then UIManager.event_hook:register("InputEvent", self.touched) end
    self.settle = function() self:settled() end
    self.clean_now = function() self:cleanNow() end
    self.reload_now = function() self:reloadBook() end
    self.unsettled = self.ui.document ~= nil or book_was_open
    if self.ui.document then book_was_open = true end
    self:startTimers()
    self:hookAlert()
    self.ui.menu:registerToMainMenu(self)
end

function Memoria:stopTimers()
    if not self.check then return end
    UIManager:unschedule(self.check)
    UIManager:unschedule(self.settle)
    UIManager:unschedule(self.pause)
    self.waiting = false
    UIManager:unschedule(self.clean_now)
    UIManager:unschedule(self.reload_now)
end

function Memoria:startTimers()
    if stopped then return end
    self:stopTimers()
    UIManager:scheduleIn(CHECK_SECS, self.check)
    if self.unsettled then UIManager:scheduleIn(SETTLE_SECS, self.settle) end
end

function Memoria:onSuspend()
    suspended = true
    self:stopTimers()
end

function Memoria:onResume()
    suspended = false
    self:startTimers()
end

function Memoria:onCloseWidget()
    self:stopTimers()
    if self.offer then UIManager:close(self.offer); self.offer = nil end -- asked again with the next book
    if self.touched and UIManager.event_hook then UIManager.event_hook:unregister("InputEvent", self.touched) end
end

--- A book was just opened, or closed (then this is the file browser).
function Memoria:settled()
    self.unsettled = false
    local what = "livro fechado"
    if self.ui.document then
        -- only the extension: the log is meant to be sent to others
        local ext = tostring(self.ui.document.file):match("%.(%w+)$") or "?"
        what = "livro aberto (" .. ext:lower() .. ")"
    else
        book_was_open = false
    end
    local done = reload
    reload = nil
    if done and self.ui.document and done.file == self.ui.document.file then return self:reloaded(done) end
    if not auto() then return Core.log(what) end
    local before, after = Core.clean()
    Core.log(what .. ", " .. describe(before, after), after)
end

function Memoria:autoClean(s)
    if not auto() then return end
    local before, after = Core.maybeClean(self.ui, s, limit())
    if before then Core.log(describe(before, after), after) end
end

-- Reloading an EPUB ---------------------------------------------------

--- Whether KOReader is about to reload this book by itself, as it does a few
--- seconds after the font or margins change. Doing it now would throw away its
--- background work and make the person wait for a full layout.
local function reloadComing(ui) return ui.rolling.rendering_state ~= nil end

function Memoria:reloadBook()
    local ui = self.ui
    if stopped or not (ui.document and ui.rolling) then return end
    if reloadComing(ui) then
        return info("O KOReader já vai recarregar este livro sozinho, em alguns segundos.")
    end
    reload = { file = ui.document.file, before = Core.sample() }
    ui:reloadDocument()
end

--- The book is back: clean, and measure from before the reload.
function Memoria:reloaded(done)
    local _, after = Core.clean()
    Core.log(fill("livro recarregado: {a} -> {b} MB", { a = done.before.rss, b = after.rss }), after)
    self:showResult(done.before, after, true)
end

--- KOReader's "High memory usage" alert: note it, and clean first in a PDF or CBZ.
--- Then KOReader measures again and decides for itself, as always.
function Memoria:hookAlert()
    local st = self.ui.devicestatus
    local orig = st and st.checkHighMemoryUsage
    if type(orig) ~= "function" then return end
    local function interval() return (st.memory_interval_m or 5) * 60 end
    local function swap(from, to, delay)
        st.checkHighMemoryUsage = to
        if alert() then
            UIManager:unschedule(from)
            UIManager:scheduleIn(delay, to)
        end
    end
    local hook
    hook = function(...)
        local ok, delay = pcall(function()
            if stopped then return nil end
            -- KOReader checks while waking up, before this plugin hears of it
            if suspended then return ALERT_DELAY_SECS end
            local s = Core.sample()
            if not s.rss or s.rss < st.memory_threshold then return nil end
            self:autoClean(s)
            s = Core.sample()
            if s.rss < st.memory_threshold then return nil end
            Core.log("aviso de memória do KOReader", s)
            if alertTooLow(s) and setting("keep_alert") ~= st.memory_threshold then
                if not self.offer then self:offerAlert(s) end
                return interval()
            end
        end)
        if not (ok and delay) then return orig(...) end
        UIManager:unschedule(hook)
        UIManager:scheduleIn(delay, hook)
    end
    -- at KOReader's start its first check came before this plugin
    swap(orig, hook, st.memory_confirm_box and interval() or ALERT_DELAY_SECS)
    self.unhookAlert = function()
        if st.checkHighMemoryUsage == hook then swap(hook, orig, interval()) end
    end
end

function Memoria:raiseAlert()
    G_reader_settings:saveSetting("device_status_memory_threshold", ALERT_MB)
    local st = self.ui.devicestatus
    if st then st.memory_threshold = ALERT_MB end -- KOReader reads the setting only when a book opens
    Core.log("aviso do KOReader mudado para " .. ALERT_MB .. " MB")
end

--- Shown once in place of KOReader's alert. If declined, KOReader's own
--- alert goes on as before.
function Memoria:offerAlert(s)
    local threshold = alert()
    self.offer = require("ui/widget/confirmbox"):new{
        text = fill("O KOReader usa {rss} MB e passou do seu aviso, de {threshold} MB.\n\nMas ainda sobram {free} MB livres no aparelho. Não é preciso reiniciar.\n\nQuer que o aviso só apareça a partir de {new} MB?",
            { rss = s.rss, free = s.free, threshold = threshold, new = ALERT_MB }),
        icon = "notice-info",
        dismissable = false,
        cancel_text = "Manter " .. threshold .. " MB",
        cancel_callback = function() self.offer = nil; save("keep_alert", threshold) end,
        ok_text = "Mudar para " .. ALERT_MB .. " MB",
        ok_callback = function() self.offer = nil; self:raiseAlert() end,
    }
    UIManager:show(self.offer)
end

--- Called by KOReader when the plugin is disabled or deleted.
function Memoria:stopPlugin()
    if stopped then return end
    self:onCloseWidget()
    if self.unhookAlert then self.unhookAlert() end
    if UIManager.quit == quit_hook then UIManager.quit = quit_orig end
    if Status and Status.startMemoryChecker == checker_hook then Status.startMemoryChecker = checker_orig end
    -- or this session would look like an unexpected close if enabled again
    Core.log("fim: plugin desligado")
    Core.log_path = nil
    stopped = true
end

--- Called before stopPlugin, which then has no log left to write to.
function Memoria:deletePluginSettings()
    if not Core.log_path then return end
    os.remove(Core.log_path)
    os.remove(Core.log_path .. ".antigo")
    Core.log_path = nil
end

-- Screens -------------------------------------------------------------

function Memoria:cleanNow()
    local before, after = Core.clean()
    Core.log("manual, " .. describe(before, after), after)
    self:showResult(before, after, false)
end

function Memoria:showResult(before, after, was_reload)
    local head = was_reload and "Livro recarregado.\n" or ""
    if not (before.rss and after.rss) then
        return info((was_reload and head or "Limpeza feita. ") .. "Não foi possível medir o resultado.")
    end
    local gain = Core.gain(before, after)
    local text = gain >= Core.USEFUL_MB
        and "Liberados {gain} MB.\n\nO KOReader usava {before} MB e agora usa {after} MB."
        or (was_reload and "Quase nada foi liberado." or "Quase nada para liberar agora.")
            .. "\n\nO KOReader usa {after} MB."
    if after.free then
        text = text .. "\nSobram {free} MB livres no aparelho."
        if after.free < Core.OK_FREE_MB then
            text = text .. (self.ui.document
                and "\n\nPara tentar liberar mais, feche o livro ou reinicie o KOReader."
                or "\n\nPara tentar liberar mais, reinicie o KOReader.")
        end
    end
    info(head .. fill(text, { gain = gain, before = before.rss, after = after.rss, free = after.free }))
end

function Memoria:summaryText(s)
    local threshold, restarts = alert()
    local state = verdict(s.free)
    local out = { ({
        boa = "A memória está boa agora.\nSobram {free} MB livres no aparelho.",
        apertada = "A memória está apertada agora.\nSobram {free} MB livres no aparelho.",
        baixa = "A memória está baixa agora.\nSobram só {free} MB livres no aparelho. O KOReader pode ficar lento ou fechar.",
    })[state] or "Não foi possível medir a memória livre deste aparelho." }
    if s.rss then
        out[#out + 1] = "O KOReader usa {rss} MB. Maior uso visto desde que abriu: {peak} MB."
    end
    if restarts then
        out[#out + 1] = "Atenção: o reinício automático está ligado. O KOReader pode reiniciar sozinho durante a leitura ao chegar a {threshold} MB."
        out[#out + 1] = "Para desligar: Dispositivo > Alertas de estado do dispositivo > Reinicialização automática."
    elseif state == "boa" and Core.min_free < Core.LOW_FREE_MB then
        out[#out + 1] = "Desde que o KOReader abriu, já chegou a sobrar só {min} MB."
    elseif state == "boa" and threshold and Core.peak >= threshold then
        out[#out + 1] = "O aviso do KOReader aparece a partir de {threshold} MB. Ele olha só o que o KOReader usa, não o que sobra no aparelho. Por isso pode aparecer mesmo com memória livre."
        if alertTooLow(s) then out[#out] = out[#out] .. " Sugiro mudar para " .. ALERT_MB .. " MB." end
    end
    return fill(table.concat(out, "\n\n"),
        { free = s.free, rss = s.rss, peak = Core.peak, threshold = threshold, min = Core.min_free })
end

function Memoria:showSummary(touchmenu)
    local s = Core.sample()
    local short = s.free and s.free < Core.OK_FREE_MB
    local raise = verdict(s.free) == "boa" and Core.min_free >= Core.LOW_FREE_MB
        and Core.peak >= (alert() or math.huge) and alertTooLow(s)
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = self:summaryText(s),
        icon = short and "notice-warning" or "notice-info",
        cancel_text = "Fechar",
        other_buttons_first = true,
        other_buttons = { { { text = "Detalhes técnicos", callback = function() self:showDetails() end } } },
        no_ok_button = not (short or raise),
        ok_text = raise and "Mudar aviso" or "Liberar agora",
        ok_callback = function()
            if raise then return self:raiseAlert() end
            -- pages are only dropped when nothing is open above the book
            if touchmenu then touchmenu:closeMenu() end
            UIManager:scheduleIn(0.5, self.clean_now)
        end,
    })
end

function Memoria:detailsText()
    local s = Core.sample()
    local threshold, restarts = alert()
    local v = {
        free = s.free, total = s.total, min = Core.min_free, rss = s.rss, files = s.files, lua = s.lua,
        peak = Core.peak, limit = limit(), threshold = threshold,
    }
    local out = {
        "Agora",
        "Livre no aparelho: {free} de {total} MB",
        "Menor valor livre visto: {min} MB",
        "KOReader usa: {rss} MB",
        "Maior uso visto: {peak} MB",
        "Programas e fontes: {files} MB (não dá para liberar)",
        "Plugins e telas (Lua): {lua} MB",
        "",
        "Configuração",
        "Limpeza automática: " .. (auto() and "ligada (PDF e CBZ: {limit} MB)" or "desligada"),
        "Aviso do KOReader: " .. (threshold and "a partir de {threshold} MB" or "desligado"),
        "Reinício automático: " .. (restarts and "ligado" or "desligado"),
    }
    for i, l in ipairs(out) do out[i] = fill(l, v) end
    local function add(l) out[#out + 1] = l end
    local closed = setting("unseen") or Core.crashed and Core.previous
    if closed then
        add("\nFechamento sem aviso")
        add(closed.line)
        if closed.error then add("Erro no crash.log: " .. (closed.clue or closed.error)) end
    end
    add("\nRegistro (mais recente primeiro)")
    local lines = Core.tail(15)
    for i = #lines, 1, -1 do add(lines[i]) end
    if #lines == 0 then add("Nenhum registro ainda.") end
    pcall(function()
        local names = {}
        for _, p in ipairs(require("pluginloader").enabled_plugins) do names[#names + 1] = p.name end
        table.sort(names)
        add("\nPlugins ligados (" .. #names .. ")")
        add(table.concat(names, ", "))
    end)
    return table.concat(out, "\n")
end

function Memoria:showDetails()
    local viewer
    viewer = require("ui/widget/textviewer"):new{
        title = "Detalhes técnicos",
        text = self:detailsText(),
        show_menu = false,
        buttons_table = { { { text = "Fechar", callback = function() UIManager:close(viewer) end } } },
    }
    UIManager:show(viewer)
end

local function closedText(p)
    local out = { "O KOReader parou sem registrar a saída." }
    local month, day, time = tostring(p.date):match("^%d+%-(%d+)%-(%d+) (%d+:%d+)")
    if month and p.rss and p.free then
        out[2] = fill("Última medida: {d}/{m} às {t}.\nO KOReader usava {rss} MB e sobravam {free} MB no aparelho.",
            { d = day, m = month, t = time, rss = p.rss, free = p.free })
        out[3] = p.free < Core.LOW_FREE_MB
            and "A memória estava baixa. Isso pode ter contribuído, mas não prova a causa."
            or "A memória não estava baixa nesse momento, mas pode ter mudado depois."
    else
        out[2] = "Não há medida de memória desse momento."
    end
    if p.error == "memory" then
        out[#out + 1] = "O KOReader anotou um erro de falta de memória."
    elseif p.error then
        out[#out + 1] = "O KOReader anotou um erro interno. Ele está nos detalhes técnicos."
    elseif p.kind == "died" then
        out[#out + 1] = "O Kindle continuou ligado. Pode ter sido um travamento do KOReader."
    else
        out[#out + 1] = (out[3] and "Também pode" or "Pode") .. " ter sido um travamento, a bateria no fim ou o Kindle reiniciado."
    end
    out[#out + 1] = "Se acontecer de novo, use \"Enviar registro para ajuda\"."
    return table.concat(out, "\n\n")
end

local function helpText()
    local log = require("datastorage"):getDataDir() .. "/memoria.log"
    local old = io.open(log .. ".antigo")
    if old then old:close() end
    local steps
    if require("device"):isKindle() then
        steps = "1. Saia do KOReader.\n2. Ligue o Kindle ao computador pelo cabo.\n3. Abra o Kindle e a pasta koreader.\n4. "
            .. (old and "Copie os arquivos memoria.log e memoria.log.antigo e envie" or "Copie o arquivo memoria.log e envie")
            .. " para quem está ajudando."
    else
        steps = "O arquivo é " .. log
    end
    return "O registro é um arquivo de texto com horários e números de memória. Ele não traz nomes de livros.\n\n"
        .. steps
end

--- The summary as QR codes, one at a time: read by the phone's camera, with no
--- network. The phone gets plain text, which can be pasted anywhere.
function Memoria:showCodes(n)
    local Device, Geom = require("device"), require("ui/geometry")
    if not self.codes then
        local v = {
            v = self.version, model = Device.model, ko = select(2, pcall(function() return require("version"):getShortVersion() end)),
            peak = Core.peak, min = Core.min_free, auto = auto() and "sim" or "nao", alert = alert() or "nao",
            plugins = #(package.loaded["pluginloader"] and package.loaded["pluginloader"].enabled_plugins or {}),
        }
        self.codes = Core.summary(fill("Memoria {v} {model} KOReader {ko} | {plugins} plugins | maior uso {peak} | menor livre {min} | limpeza {auto} | aviso {alert}", v),
            QR_BYTES, QR_PARTS)
    end
    n = n or 1
    local total, box = #self.codes, nil
    local function go(to)
        UIManager:close(box)
        if to then self:showCodes(to) else self.codes = nil end
    end
    local row = { { text = "Fechar", callback = function() go(nil) end } }
    if n > 1 then row[#row + 1] = { text = "Anterior", callback = function() go(n - 1) end } end
    if n < total then row[#row + 1] = { text = "Próximo", callback = function() go(n + 1) end } end
    local side = math.floor(math.min(Device.screen:getWidth(), Device.screen:getHeight()) * 0.8)
    box = require("ui/widget/buttondialog"):new{
        title = fill("Código {n} de {total}\nAponte a câmera do celular, copie o texto e envie para quem está ajudando.", { n = n, total = total }),
        title_align = "center",
        dismissable = false,
        width_factor = 0.95,
        buttons = { row },
    }
    box:addWidget(require("ui/widget/container/centercontainer"):new{
        dimen = Geom:new{ w = box:getAddedWidgetAvailableWidth(), h = side },
        require("ui/widget/qrwidget"):new{ text = "[" .. n .. "/" .. total .. "] " .. self.codes[n], width = side, height = side },
    })
    UIManager:show(box)
end

function Memoria:shareLog()
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = "Dá para enviar um resumo do registro só com o celular. Ele aparece em até " .. QR_PARTS
            .. " códigos QR, sem Wi-Fi e sem computador.\n\nO resumo traz horários, números de memória e o fim das sessões. Não traz nomes de livros.",
        icon = "notice-info",
        cancel_text = "Fechar",
        ok_text = "Mostrar códigos",
        ok_callback = function() self:showCodes() end,
        other_buttons_first = true,
        other_buttons = { { { text = "Arquivo completo, pelo cabo", callback = function() info(helpText()) end } } },
    })
end

-- Update --------------------------------------------------------------

local function waiting(text, work)
    local box = require("ui/widget/infomessage"):new{ text = text }
    UIManager:show(box)
    UIManager:forceRePaint() -- the download holds the screen until it ends
    local ok, res, err = pcall(work)
    UIManager:close(box)
    if ok and res then return res end
    info(ok and err or "A atualização falhou por um erro interno. Nada foi confirmado.", "notice-warning")
end

function Memoria:update()
    require("ui/network/manager"):runWhenOnline(function()
        local Ota = require("memoria_ota")
        local list = waiting("Procurando atualização…", Ota.check)
        if not list then return end
        if not Ota.newer(list.version, self.version) then
            return info("Você já tem a versão mais nova (" .. self.version .. ").")
        end
        UIManager:show(require("ui/widget/confirmbox"):new{
            text = fill("Há uma versão nova do Memória: {new}. A sua é a {old}.\n\nSuas configurações e o registro ficam guardados.",
                { new = list.version, old = self.version }),
            cancel_text = "Agora não",
            ok_text = "Atualizar",
            ok_callback = function()
                if waiting("Baixando a atualização…", function() return Ota.install(list, self.path) end) then
                    Core.log("atualizado para " .. list.version)
                    UIManager:askForRestart("Memória atualizado para a versão " .. list.version .. ". Ela começa a valer quando o KOReader reiniciar.")
                end
            end,
        })
    end)
end

-- Menu ----------------------------------------------------------------

function Memoria:menuItems()
    local items = {}
    local unseen = setting("unseen")
    if unseen then
        items[1] = {
            text = "O KOReader fechou sem avisar",
            keep_menu_open = true,
            separator = true,
            callback = function(touchmenu)
                save("unseen", nil)
                info(closedText(unseen), "notice-warning")
                if touchmenu then
                    touchmenu.item_table = self:menuItems() -- without this item
                    touchmenu:updateItems(1)
                end
            end,
        }
    end
    for _, item in ipairs{
        {
            text = "Como está a memória",
            keep_menu_open = true,
            callback = function(touchmenu) self:showSummary(touchmenu) end,
        },
        {
            text = "Liberar memória agora",
            help_text = "Devolve o que o KOReader guardou e não está usando. Costuma render mais depois de usar telas pesadas ou de abrir e fechar um livro.\n\nNão apaga livros, anotações nem o ponto da leitura.",
            separator = not self.ui.rolling,
            callback = function() UIManager:scheduleIn(0.5, self.clean_now) end, -- after the menu closes
        },
        self.ui.document and self.ui.rolling and {
            text = "Recarregar o livro para liberar memória",
            help_text = "Fecha e abre de novo este livro, na mesma página. Às vezes libera mais do que a limpeza; às vezes, quase nada. O resultado aparece na tela.\n\nDestaques, anotações e estatísticas ficam guardados.",
            separator = true,
            callback = function() UIManager:scheduleIn(0.5, self.reload_now) end,
        } or false,
        {
            text = "Limpeza automática",
            help_text = "Limpa alguns segundos depois de abrir ou fechar um livro. Em PDF e CBZ, limpa também durante a leitura, quando for preciso. Funciona em silêncio.\n\nEm qualquer livro, e também na biblioteca, limpa se a memória dos plugins crescer " .. Core.GROWTH_MB .. " MB. Espera você ficar " .. IDLE_SECS .. " segundos sem tocar na tela.",
            checked_func = auto,
            callback = function() save("auto", not auto()) end,
        },
        {
            text_func = function() return "PDF e CBZ: limpar acima de " .. limit() .. " MB" end,
            help_text = "Vale para a memória que o KOReader usa com um PDF ou CBZ aberto. A limpeza também acontece se sobrar menos de " .. Core.LOW_FREE_MB .. " MB no aparelho. Não muda nada em EPUB.\n\nSe você usa o aviso de memória do KOReader, escolha aqui um valor menor que o dele.",
            enabled_func = auto,
            keep_menu_open = true,
            separator = true,
            callback = function(touchmenu)
                UIManager:show(require("ui/widget/spinwidget"):new{
                    value = limit(),
                    value_min = 60, value_max = 400, value_step = 5, value_hold_step = 20,
                    default_value = Core.LIMIT_MB,
                    unit = "MB",
                    title_text = "PDF e CBZ: limpar acima de",
                    callback = function(spin)
                        save("limit", spin.value)
                        if touchmenu then touchmenu:updateItems() end
                    end,
                })
            end,
        },
        {
            text = "Enviar registro para ajuda",
            keep_menu_open = true,
            callback = function() self:shareLog() end,
        },
        {
            text = "Procurar atualização (versão " .. tostring(self.version) .. ")",
            help_text = "Procura no GitHub, pelo Wi-Fi, só quando você toca aqui. Pergunta antes de instalar.",
            keep_menu_open = true,
            callback = function() self:update() end,
        },
    } do if item then items[#items + 1] = item end end
    return items
end

function Memoria:addToMainMenu(menu_items)
    menu_items.memoria = {
        text_func = function()
            if setting("unseen") then return "Memória: veja o aviso" end
            local free = Core.device()
            return free and fill("Memória: {v} ({free} MB livres)", { v = verdict(free), free = free }) or "Memória"
        end,
        help_text = "Serve principalmente para entender o que acontece: mostra quanta memória sobra no aparelho e registra quando o KOReader fecha sem avisar.\n\nA limpeza automática pode devolver memória ao abrir ou fechar um livro e nas pausas da leitura, se os plugins tiverem acumulado sobras.",
        sorting_hint = "more_tools",
        sub_item_table_func = function() return self:menuItems() end,
    }
end

return Memoria
