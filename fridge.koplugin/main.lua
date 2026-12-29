--[[
Fridge: a weather screen, a grocery list and this week for a Kindle running KOReader.
Pages: weather, groceries, this week. Swipe left/right to switch; hold an empty spot to close;
tap the bottom bar to refresh. Groceries and events live on the Kindle and are edited on it.

Data:  weather from Open-Meteo (no key). The grocery list lives on the Kindle: add items with
       the on-screen keyboard, tap to tick, hold to edit or delete.
Power: Wi-Fi is on only while fetching. On battery the Kindle suspends to RAM between
       updates and wakes on its real-time-clock alarm. On the charger it stays awake.

The Wi-Fi, RTC sleep, status-bar and keep-awake mechanisms are adapted from
aimrao/kindle-dashboard (MIT License, (c) 2026 Pankaj Yadav).
]]

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local T = require("ffi/util").template
local InputContainer = require("ui/widget/container/inputcontainer")
local LuaSettings = require("luasettings")
local RenderText = require("ui/rendertext")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local Screen = Device.screen

local BLACK = Blitbuffer.COLOR_BLACK
local WHITE = Blitbuffer.COLOR_WHITE
local GREY = Blitbuffer.Color8(0x50)  -- secondary text; 0x70 looked washed out on the real panel
local HAIR = Blitbuffer.Color8(0xC4)  -- hairline rules

local WEATHER_EVERY = 60 * 60
local RETRY_AFTER = 10 * 60
local NIGHT_FROM, NIGHT_TO = 23, 6     -- no fetching overnight
local AWAKE_AFTER_TOUCH = 120          -- stay awake this long after a touch or the power button
local NAP_MIN = 60

local PLUGIN_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local CA_FILE = "data/ca-bundle.crt" -- KOReader runs from its install directory
local ICON_FONT = "nerdfonts/symbols.ttf"

local DEFAULTS = {}
do
    local ok, d = pcall(dofile, PLUGIN_DIR .. "defaults.lua")
    if ok and type(d) == "table" then DEFAULTS = d end
end
local DEFAULT_LOCATION = DEFAULTS.location -- nil until the user picks a city (Tools → Fridge → City)
local SET_CITY = "Set your city: Tools menu → Fridge → City"

local W, H = 1072, 1448
local S = 1 -- scale from the 1072-wide design to this screen
local function px(n) return math.floor(n * S + 0.5) end

--------------------------------------------------------------------------
-- Weather codes (WMO) -> label, day glyph, night glyph (Weather Icons in KOReader's Nerd Font)

local WMO = {}
local function wmo(codes, label, day, night)
    for _i, c in ipairs(codes) do WMO[c] = { label, day, night or day } end
end
wmo({ 0 }, "Clear", "\u{E30D}", "\u{E32B}")
wmo({ 1 }, "Mostly clear", "\u{E30D}", "\u{E32B}")
wmo({ 2 }, "Partly cloudy", "\u{E302}", "\u{E37E}")
wmo({ 3 }, "Overcast", "\u{E312}")
wmo({ 45, 48 }, "Fog", "\u{E313}")
wmo({ 51, 53, 55, 56, 57 }, "Drizzle", "\u{E31B}")
wmo({ 61, 63, 66 }, "Rain", "\u{E318}")
wmo({ 65, 67 }, "Heavy rain", "\u{E318}")
wmo({ 80, 81 }, "Showers", "\u{E319}")
wmo({ 82 }, "Heavy showers", "\u{E319}")
wmo({ 71, 73, 75, 77, 85, 86 }, "Snow", "\u{E31A}")
wmo({ 95 }, "Thunderstorm", "\u{E31D}")
wmo({ 96, 99 }, "Thunder and hail", "\u{E314}")
local function weather_info(code, night)
    local w = WMO[code] or { "—", "\u{E312}", "\u{E312}" }
    return w[1], night and w[3] or w[2]
end

--------------------------------------------------------------------------
-- Fonts and text. Plugin fonts load through KOReader's font system by a path
-- relative to its ./fonts directory, so fallback glyphs and caching keep working.

local function plugin_font(file)
    if PLUGIN_DIR:sub(1, 1) == "/" then
        return string.rep("../", 16) .. PLUGIN_DIR:sub(2) .. "fonts/" .. file
    end
    return "../" .. PLUGIN_DIR:gsub("^%./", "") .. "fonts/" .. file
end

local FONT = {
    anton = plugin_font("Anton-Regular.ttf"),
    bold = plugin_font("FiraSans-Bold.ttf"),
    semi = plugin_font("FiraSans-SemiBold.ttf"),
    medium = plugin_font("FiraSans-Medium.ttf"),
    light = plugin_font("FiraSans-Light.ttf"),
    icon = ICON_FONT,
}

local _faces = {}
local function face(kind, size)
    local key = kind .. size
    if _faces[key] then return _faces[key] end
    local unit = Screen:scaleBySize(1000) / 1000
    local pt = math.max(6, px(size) / unit)
    local f = Font:getFace(FONT[kind] or kind, pt) or Font:getFace("cfont", pt)
    _faces[key] = f
    return f
end

local function ascent(f)
    local _h, a = f.ftsize:getHeightAndAscender()
    return a
end

local function width(f, s) return RenderText:sizeUtf8Text(0, 1e6, f, s, true, false).x end

-- Draws s with its ascender line at `top` (same anchor as the design mockups). Returns the width.
local function draw(bb, x, top, f, s, color)
    RenderText:renderUtf8Text(bb, x, top + ascent(f), f, s, true, false, color or BLACK)
    return width(f, s)
end

local function chars(s) return s:gmatch("[%z\1-\127\194-\244][\128-\191]*") end

local function tracked_width(f, s, t)
    local w, n = 0, 0
    for ch in chars(s) do w = w + width(f, ch); n = n + 1 end
    return w + t * math.max(0, n - 1)
end

local function tracked(bb, x, top, f, s, color, t)
    local x0 = x
    for ch in chars(s) do x = x + draw(bb, x, top, f, ch, color) + t end
    return x - x0 - t
end

local function fit(f, s, max_w)
    if width(f, s) <= max_w then return s end
    return RenderText:truncateTextByWidth(s, f, max_w, true, false)
end

local function hline(bb, x, y, w, thick, color) bb:paintRect(x, y, w, thick, color or BLACK) end

local function box_outline(bb, x, y, size, thick)
    bb:paintRect(x, y, size, thick, BLACK)
    bb:paintRect(x, y + size - thick, size, thick, BLACK)
    bb:paintRect(x, y, thick, size, BLACK)
    bb:paintRect(x + size - thick, y, thick, size, BLACK)
end

-- Ordered-dither gradient: reads as printed halftone on e-ink.
local BAYER = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 }
local function halftone(bb, x, y, w, h, from, to)
    for j = 0, h - 1 do
        local v = from + (to - from) * j / math.max(1, h - 1)
        local row = (j % 4) * 4
        for i = 0, w - 1 do
            local th = (BAYER[row + (i % 4) + 1] + 0.5) * 16
            bb:setPixel(x + i, y + j, v < th and BLACK or WHITE)
        end
    end
end

-- A black label tab with white tracked caps; returns its height.
local function tab(bb, x, y, label)
    local f = face("bold", 22)
    local lw = tracked_width(f, label, px(4))
    bb:paintRect(x, y, lw + px(30), px(38), BLACK)
    tracked(bb, x + px(15), y + px(8), f, label, WHITE, px(4))
    return px(38)
end

--------------------------------------------------------------------------
-- Small utilities

-- Time. The Kindle's clock and time zone can both be wrong: in airplane mode it never syncs, and the
-- zone is whatever was picked at setup. So the plugin keeps its own:
--   true UTC  = os.time() + clock_skew   (skew measured from each HTTPS reply's Date header)
--   local     = true UTC + utc_offset    (the weather location's offset from Open-Meteo, DST included)
-- Until the first fetch it falls back to the Kindle's own clock and zone.
local KINDLE_OFFSET = os.time() - os.time(os.date("!*t"))
local clock_skew, utc_offset = 0, nil
local function now_utc() return os.time() + clock_skew end
local function loc_secs(t) return (t or now_utc()) + (utc_offset or KINDLE_OFFSET) end
local function loc_date(fmt, t) return os.date("!" .. fmt, loc_secs(t)) end
local function loc_t(t) return os.date("!*t", loc_secs(t)) end

local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }
local function days_from_civil(y, m, d) -- days since 1970-01-01 for a proleptic Gregorian date
    y = m <= 2 and y - 1 or y
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * ((m + 9) % 12) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end
local function utc_epoch(y, m, d, hh, mm, ss)
    return days_from_civil(y, m, d) * 86400 + (hh or 0) * 3600 + (mm or 0) * 60 + (ss or 0)
end
local function http_date_utc(s) -- "Mon, 28 Dec 2026 18:38:00 GMT" -> epoch
    local d, mon, y, hh, mm, ss = (s or ""):match("(%d+) (%a+) (%d+) (%d+):(%d+):(%d+)")
    if not d or not MONTHS[mon] then return nil end
    return utc_epoch(tonumber(y), MONTHS[mon], tonumber(d), tonumber(hh), tonumber(mm), tonumber(ss))
end

local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function num(v) return type(v) == "number" and v or nil end
local function round(v) return math.floor(v + 0.5) end
local UNIT_F = false -- show °F (data stays in °C; thresholds are in °C)
local function deg(v)
    if not v then return "–" end
    return round(UNIT_F and (v * 9 / 5 + 32) or v) .. "°"
end

local function clock(ts)
    local t = loc_t(ts)
    local h = t.hour % 12
    if h == 0 then h = 12 end
    return string.format("%d:%02d %s", h, t.min, t.hour < 12 and "AM" or "PM")
end

local function hhmm12(s) -- "07:21" -> "7:21 AM"
    local h, m = (s or ""):match("^(%d+):(%d+)$")
    if not h then return nil end
    h = tonumber(h)
    return string.format("%d:%s %s", (h % 12 == 0) and 12 or (h % 12), m, h < 12 and "AM" or "PM")
end

local function is_night(t)
    local h = tonumber(loc_date("%H", t))
    return h >= NIGHT_FROM or h < NIGHT_TO
end

local function next_morning(now)
    local d = loc_t(now)
    local target = now - (d.hour * 3600 + d.min * 60 + d.sec) + NIGHT_TO * 3600 + 5
    if target <= now then target = target + 86400 end
    return target
end

--------------------------------------------------------------------------
-- Network

local function wifi_connected()
    if not Device:isKindle() then
        local ok, NetworkMgr = pcall(require, "ui/network/manager")
        return ok and NetworkMgr:isConnected()
    end
    local f = io.popen("lipc-get-prop com.lab126.wifid cmState 2>/dev/null")
    local state = f and f:read("*l") or ""
    if f then f:close() end
    return state == "CONNECTED"
end

local function wifi_on()
    if Device:isKindle() then
        os.execute("(lipc-set-prop com.lab126.cmd wirelessEnable 1; lipc-set-prop com.lab126.wifid enable 1) >/dev/null 2>&1")
    else
        pcall(function() require("ui/network/manager"):turnOnWifi() end)
    end
end

-- KOReader's SSH server needs Wi-Fi: never switch it off underneath an SSH session.
local function ssh_running()
    local f = io.open("/tmp/dropbear_koreader.pid", "r")
    if not f then return false end
    local pid = tonumber(f:read("*l") or "")
    f:close()
    if not pid then return false end
    local p = io.open("/proc/" .. pid .. "/stat", "r")
    if p then p:close(); return true end
    return false
end

-- Amazon's updater lives in /usr/bin until the jailbreak tools rename it. While it's there,
-- switching Wi-Fi on risks a firmware update that would undo the jailbreak: refuse.
local function ota_live()
    if not Device:isKindle() then return false end
    for _i, f in ipairs({ "/usr/bin/otaupd", "/usr/bin/otav3" }) do
        local h = io.open(f, "r")
        if h then h:close(); return true end
    end
    return false
end
local OTA_WARNING = "Updates not blocked: run KUAL > Rename OTA binaries"

local function wifi_off()
    if ssh_running() then return end
    local ok = pcall(function() require("ui/network/manager"):turnOffWifi() end)
    if not ok and Device:isKindle() then
        os.execute("lipc-set-prop com.lab126.cmd wirelessEnable 0 >/dev/null 2>&1")
    end
end

-- HTTPS GET that follows redirects itself (Google's CSV export always redirects to another host).
local function https_get(url)
    local https = require("ssl.https")
    local socketutil = require("socketutil")
    for _hop = 1, 6 do
        local sink = {}
        socketutil:set_timeout(10, 30)
        local ok, code, headers = https.request{
            url = url,
            sink = socketutil.table_sink(sink),
            headers = { ["User-Agent"] = "KOReader-fridge/1.0" },
            protocol = "any",
            options = { "all", "no_sslv2", "no_sslv3" },
            verify = "peer",
            cafile = CA_FILE,
            redirect = false,
        }
        socketutil:reset_timeout()
        if ok ~= 1 then return nil, tostring(code) end
        if code == 301 or code == 302 or code == 303 or code == 307 or code == 308 then
            local loc = headers and (headers.location or headers.Location)
            if not loc then return nil, "redirect without location" end
            if loc:sub(1, 1) == "/" then loc = url:match("^(https://[^/]+)") .. loc end
            url = loc
        elseif code ~= 200 then
            return nil, "HTTP " .. tostring(code)
        else
            return table.concat(sink), nil, headers
        end
    end
    return nil, "too many redirects"
end

--------------------------------------------------------------------------
-- RTC sleep: suspend to RAM until the real-time clock wakes the Kindle (same approach as TRMNL).

local RTC_DIR = (function()
    for _i, r in ipairs({ "/sys/class/rtc/rtc1", "/sys/class/rtc/rtc0" }) do
        local f = io.open(r .. "/wakealarm", "r")
        if f then f:close(); return r end
    end
end)()

local NAP_LOG = "/tmp/fridge-naps.log"
local function nap_log(msg)
    local f = io.open(NAP_LOG, "a")
    if not f then return end
    f:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n")
    local size = f:seek("end")
    f:close()
    if size and size > 16000 then
        os.execute("tail -n 100 " .. NAP_LOG .. " > " .. NAP_LOG .. ".tmp && mv " .. NAP_LOG .. ".tmp " .. NAP_LOG)
    end
end

local function kernel_nap(seconds)
    local t0 = os.time()
    os.execute(string.format("echo 0 > %s/wakealarm && echo +%d > %s/wakealarm && echo mem > /sys/power/state",
        RTC_DIR, seconds, RTC_DIR))
    return os.time() - t0
end

--------------------------------------------------------------------------
-- Kindle firmware 5.16+ draws its own status-bar clock over KOReader every minute
-- (JunoStatusBarDriver). Pause it while open; a watchdog resumes it if KOReader dies.

local STATUS_BAR = "JunoStatusBarDriver"
local STATUS_BAR_FLAG = "/tmp/fridge-statusbar-paused"
local statusbar_watchdog = false

local function own_pid()
    local f = io.open("/proc/self/stat", "r")
    if not f then return nil end
    local pid = tonumber((f:read("*l") or ""):match("^(%d+)"))
    f:close()
    return pid
end

local function pause_status_bar(on)
    if not Device:isKindle() then return end
    local pid = own_pid()
    if not pid then return end
    if not on then
        os.execute(string.format('[ "$(cat %s 2>/dev/null)" = "%d" ] && rm -f %s && killall -CONT %s >/dev/null 2>&1',
            STATUS_BAR_FLAG, pid, STATUS_BAR_FLAG, STATUS_BAR))
        return
    end
    if not statusbar_watchdog then
        statusbar_watchdog = true
        os.execute(string.format("(exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-; while kill -0 %d 2>/dev/null; do sleep 20; done; "
            .. '[ "$(cat %s 2>/dev/null)" = "%d" ] && rm -f %s && killall -CONT %s) </dev/null >/dev/null 2>&1 &',
            pid, STATUS_BAR_FLAG, pid, STATUS_BAR_FLAG, STATUS_BAR))
    end
    os.execute(string.format("killall -STOP %s >/dev/null 2>&1 && echo %d > %s", STATUS_BAR, pid, STATUS_BAR_FLAG))
end

--------------------------------------------------------------------------
-- The plugin

local Fridge = WidgetContainer:extend{
    name = "fridge",
    is_doc_only = false,
}

local opened_this_run = false

function Fridge:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/fridge.lua")
    UNIT_F = self:get("fahrenheit", DEFAULTS.fahrenheit or false) and true or false
    clock_skew = self:get("clock_skew", 0)
    utc_offset = self:get("utc_offset")
    self:migrate()
    self:pruneEvents()
    self.ui.menu:registerToMainMenu(self)
    if self:get("autostart", true) and not opened_this_run then
        opened_this_run = true
        UIManager:nextTick(function() self:show() end)
    end
end

function Fridge:get(key, default)
    local v = self.settings:readSetting(key)
    if v == nil then return default end
    return v
end

function Fridge:put(key, value)
    if value == nil then self.settings:delSetting(key) else self.settings:saveSetting(key, value) end
    self.settings:flush()
end

function Fridge:location() return self:get("location", DEFAULT_LOCATION) end
function Fridge:sleepEnabled() return self:get("sleep", true) end

-- Learn the true time from a server's Date header (ignores jitter under 3 s).
function Fridge:learnClock(headers)
    local srv = http_date_utc(headers and (headers.date or headers.Date))
    if not srv then return end
    local skew = srv - os.time()
    if math.abs(skew - clock_skew) >= 3 then
        clock_skew = skew
        self:put("clock_skew", skew)
    end
end

function Fridge:learnOffset(seconds)
    if type(seconds) == "number" and seconds ~= utc_offset then
        utc_offset = seconds
        self:put("utc_offset", seconds)
    end
end

function Fridge:addToMainMenu(menu_items)
    menu_items.fridge = {
        text = _("Fridge"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Open"), callback = function() self:show() end },
            {
                text = _("Open when KOReader starts"),
                checked_func = function() return self:get("autostart", true) end,
                callback = function() self:put("autostart", not self:get("autostart", true)) end,
            },
            {
                text = _("Sleep between updates on battery"),
                checked_func = function() return self:sleepEnabled() end,
                callback = function() self:put("sleep", not self:sleepEnabled()) end,
            },
            {
                text = _("Animate the Pokémon (tap it to play)"),
                checked_func = function() return self:get("animate") ~= false end,
                callback = function() self:put("animate", self:get("animate") == false) end,
            },
            {
                text = _("Live clock on battery (wakes every minute)"),
                checked_func = function() return self:clockOnBattery() end,
                callback = function() self:put("clock_on_battery", not self:clockOnBattery()) end,
            },
            {
                text_func = function()
                    local loc = self:location()
                    return loc and (_("City: ") .. loc.name) or _("City…")
                end,
                callback = function() self:openCityDialog() end,
            },
            {
                text = _("Temperatures in °F"),
                checked_func = function() return UNIT_F end,
                callback = function()
                    UNIT_F = not UNIT_F
                    self:put("fahrenheit", UNIT_F)
                    if self.view then self:redraw("full") end
                end,
            },
            {
                text_func = function() return self:syncOn() and _("Phone sync: Todoist (on)") or _("Phone sync: Todoist…") end,
                callback = function() self:openTokenDialog() end,
            },
            { text = _("Refresh now"), callback = function() self:show(); self:update(true) end },
        },
    }
end

--------------------------------------------------------------------------
-- Showing and closing

function Fridge:show()
    if self.view then return end
    self.prev_rotation = Screen:getRotationMode()
    if self.prev_rotation ~= Screen.DEVICE_ROTATED_UPRIGHT then
        UIManager:broadcastEvent(Event:new("SetRotationMode", Screen.DEVICE_ROTATED_UPRIGHT))
        if Screen:getRotationMode() ~= Screen.DEVICE_ROTATED_UPRIGHT then
            Screen:setRotationMode(Screen.DEVICE_ROTATED_UPRIGHT)
        end
    end
    W, H = Screen:getWidth(), Screen:getHeight()
    S = W / 1072
    _faces = {}
    self.page = self:get("page", "weather")
    self.last_touch = os.time()
    self.wifi_was_on = wifi_connected()
    self:useLeaveAsIsSleepScreen(true)
    pause_status_bar(true)

    local view = InputContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = W, h = H },
        covers_fullscreen = true,
    }
    local plugin = self
    local Page = Widget:extend{}
    function Page:getSize() return Geom:new{ w = W, h = H } end
    function Page:paintTo(bb, x, y)
        bb:paintRect(x, y, W, H, WHITE)
        if plugin.page == "groceries" then plugin:paintGroceries(bb, x, y)
        elseif plugin.page == "week" then plugin:paintWeek(bb, x, y)
        else plugin:paintWeather(bb, x, y) end
    end
    view[1] = Page:new{}

    local base_handle = view.handleEvent
    view.handleEvent = function(v, event)
        if event.handler == "onGesture" then
            local ges = event.args[1]
            self.last_touch = os.time()
            if self.nap_task then UIManager:unschedule(self.nap_task) end
            if ges.ges == "swipe" and (ges.direction == "west" or ges.direction == "east") then
                self:flip(ges.direction == "west" and 1 or -1)
                return true
            elseif ges.ges == "swipe" and (ges.direction == "north" or ges.direction == "south") then
                if self.page == "groceries" then self:scrollList(ges.direction == "north" and 1 or -1) end
                return true
            elseif ges.ges == "tap" then
                if ges.pos.y >= H - px(96) then self:update(true); return true end
                local hit = self:hitAt(ges.pos)
                local kind = hit and hit.kind
                if kind == "item" then self:toggleItem(hit.id)
                elseif kind == "add" then self:openAdd()
                elseif kind == "clear" then self:clearDone()
                elseif kind == "event" then self:openEventMenu(hit.id)
                elseif kind == "day" then self:openAddEvent(hit.key)
                elseif kind == "addevent" then self:openAddEvent()
                elseif kind == "today" then self.page = "week"; self:put("page", "week"); self:redraw("full")
                elseif kind == "buddy" or (not hit and self.page == "weather") then self:animate() end
                return true
            elseif ges.ges == "hold" then
                local hit = self:hitAt(ges.pos)
                if hit and hit.kind == "item" then self:openItemMenu(hit.id)
                elseif hit and hit.kind == "event" then self:openEventMenu(hit.id)
                elseif not hit then self:close() end
                return true
            end
            return true -- swallow everything else: nothing underneath should react
        end
        return base_handle(v, event)
    end
    view.onCloseWidget = function()
        self:stopTimers()
        self:useLeaveAsIsSleepScreen(false)
        pause_status_bar(false)
        self:setAwake(false)
        self.view = nil
        local prev = self.prev_rotation
        local restore_wifi = self.wifi_was_on
        UIManager:nextTick(function()
            if prev and Screen:getRotationMode() ~= prev then
                UIManager:broadcastEvent(Event:new("SetRotationMode", prev))
            end
            UIManager:setDirty("all", "full")
            if restore_wifi and not wifi_connected() then wifi_on() end
        end)
    end

    self.view = view
    self.tick_task = self.tick_task or function() self:tick() end
    self.nap_task = self.nap_task or function() self:doNap() end
    UIManager:show(view, "full")
    self:setAwake(true)
    UIManager:scheduleIn(1, self.tick_task)
    self:scheduleClock()
    UIManager:scheduleIn(1.5, function() self:animate() end)
end

function Fridge:close()
    if self.view then UIManager:close(self.view, "full") end
end

function Fridge:redraw(mode)
    if not self.view then return end
    UIManager:setDirty(self.view, mode or "full")
    if Device:isKindle() then -- keep a copy of what the panel shows, for checking over USB
        self.shot_task = self.shot_task or function()
            if self.view then
                pcall(function() Screen:shot(DataStorage:getDataDir() .. "/screenshots/fridge-" .. self.page .. ".png") end)
            end
        end
        UIManager:unschedule(self.shot_task)
        UIManager:scheduleIn(2, self.shot_task)
    end
end

local PAGES = { "weather", "groceries", "week" }

function Fridge:flip(dir)
    local at = 1
    for i, p in ipairs(PAGES) do if p == self.page then at = i end end
    self.page = PAGES[(at - 1 + (dir or 1)) % #PAGES + 1]
    self:put("page", self.page)
    self:redraw("full")
    self:maybeNap()
end

function Fridge:stopTimers()
    if self.anim_task then UIManager:unschedule(self.anim_task) end
    self.anim_frame = nil
    if self.clock_task then UIManager:unschedule(self.clock_task) end
    if self.tick_task then UIManager:unschedule(self.tick_task) end
    if self.nap_task then UIManager:unschedule(self.nap_task) end
end

function Fridge:onSuspend()
    self:stopTimers()
end

function Fridge:onResume()
    if not self.view then return end
    self.last_touch = os.time() -- woken with the power button: stay awake for a while
    self:setAwake(true)
    self.clock_stale = nil
    self:redraw("full")
    UIManager:scheduleIn(3, self.tick_task)
    self:scheduleClock()
    UIManager:scheduleIn(1, function() self:animate() end)
end

function Fridge:onCloseWidget()
    self:close()
end

-- Keep KOReader and the Kindle from sleeping on their own while open (Keep-alive plugin's switches).
function Fridge:setAwake(on)
    local ok, PluginShare = pcall(require, "pluginshare")
    if ok and PluginShare then
        PluginShare.pause_auto_suspend = on
        PluginShare.keepalive = on
    end
    pcall(function()
        if on and not self.standby_prevented then
            UIManager:preventStandby(); self.standby_prevented = true
        elseif not on and self.standby_prevented then
            UIManager:allowStandby(); self.standby_prevented = false
        end
    end)
    if Device:isKindle() then
        os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver " .. (on and "1" or "0") .. " >/dev/null 2>&1")
    end
end

-- While open, KOReader's sleep screen is "leave as is", so the power button keeps the dashboard visible.
function Fridge:useLeaveAsIsSleepScreen(on)
    local keys = { "screensaver_type", "screensaver_show_message" }
    if on then
        if not self:get("saved_sleep_screen") then
            local saved = {}
            for _i, k in ipairs(keys) do
                local v = G_reader_settings:readSetting(k)
                saved[k] = { set = v ~= nil, value = v }
            end
            self:put("saved_sleep_screen", saved)
        end
        G_reader_settings:saveSetting("screensaver_type", "disable")
        G_reader_settings:saveSetting("screensaver_show_message", false)
    else
        local saved = self:get("saved_sleep_screen")
        if saved then
            for _i, k in ipairs(keys) do
                local e = saved[k]
                if e and e.set then G_reader_settings:saveSetting(k, e.value) else G_reader_settings:delSetting(k) end
            end
            self:put("saved_sleep_screen", nil)
        end
    end
end

--------------------------------------------------------------------------
-- Scheduling: a minute tick while awake; fetch what's due; nap when nothing needs us.

function Fridge:dueAt(kind)
    local data = self:get(kind)
    return (data and data.at or 0) + WEATHER_EVERY
end

function Fridge:jobsDue(now, manual)
    local jobs = {}
    local night = is_night(now)
    if manual or (not night or not self:get("weather")) and now >= self:dueAt("weather") then
        table.insert(jobs, "weather")
    end
    return jobs
end

function Fridge:tick()
    if not self.view then return end
    UIManager:unschedule(self.tick_task)
    UIManager:scheduleIn(60, self.tick_task)
    self:update(false)
    self:maybeNap()
end

function Fridge:update(manual)
    if self.fetching or self.offline_test then return end
    if not self:location() and not self.city_query then
        self.last_error = SET_CITY
        if manual then self:redraw("full") end
        return
    end
    local now = now_utc()
    if not manual and self.retry_at and now < self.retry_at then return end
    local jobs = self:jobsDue(now, manual)
    if #jobs == 0 then return end
    self.fetching = true
    if manual then UIManager:show(InfoMessage:new{ text = _("Updating…"), timeout = 1 }) end

    local went_online = not wifi_connected()
    local function finish(errors)
        self.fetching = false
        self.last_error = #errors > 0 and table.concat(errors, "; ") or nil
        self.retry_at = self.last_error and (now_utc() + RETRY_AFTER) or nil
        if self.last_error then logger.warn("fridge:", self.last_error) end
        if went_online and self.view then UIManager:scheduleIn(1, wifi_off) end
        self:redraw("full")
        UIManager:scheduleIn(1, function() self:animate() end)
        if self.city_choices then
            local choices = self.city_choices
            self.city_choices = nil
            UIManager:scheduleIn(0.5, function() self:askWhichCity(choices) end)
        end
        self:maybeNap()
    end

    local function run()
        local errors, i = {}, 0
        if self.city_query then
            local q = self.city_query
            self.city_query = nil
            local results, gerr = self:geocode(q)
            if not results then
                return finish({ "City search failed: " .. tostring(gerr) })
            elseif #results == 0 then
                return finish({ "No city called " .. q })
            end
            self:setCity(results[1])
            if #results > 1 then self.city_choices = results end
        end
        local function step()
            i = i + 1
            local job = jobs[i]
            if not job then
                if self:get("weather") then pcall(self.fetchBuddy, self) end
                if self:syncOn() then
                    local ok, done, serr = pcall(self.syncTodoist, self)
                    if not ok or not done then
                        local st = self:get("todoist", {})
                        st.error = tostring(ok and serr or done)
                        self:put("todoist", st)
                        logger.warn("fridge: todoist", st.error)
                    end
                end
                return finish(errors)
            end
            local data, err
            data, err = self:fetchWeather()
            if data then self:put(job, data) else table.insert(errors, job .. ": " .. tostring(err)) end
            UIManager:nextTick(step) -- let touches through between requests
        end
        UIManager:nextTick(step)
    end

    self:ensureOnline(function(online)
        if online then return run() end
        self.fetching = false
        self.last_error = self.ota_warning and OTA_WARNING or "Wi-Fi did not connect"
        self.retry_at = now_utc() + RETRY_AFTER
        self:redraw("full")
        self:maybeNap()
    end)
end

-- cb(true) once Wi-Fi is connected (switching it on, polling up to 60 s), else cb(false).
function Fridge:ensureOnline(cb)
    if wifi_connected() then return cb(true) end
    if ota_live() then
        self.ota_warning = true
        return cb(false)
    end
    wifi_on()
    local tries = 0
    local function poll()
        tries = tries + 1
        if wifi_connected() then
            UIManager:scheduleIn(2, function() cb(true) end) -- give DHCP and DNS a moment
        elseif tries >= 30 then
            cb(false)
        else
            UIManager:scheduleIn(2, poll)
        end
    end
    UIManager:scheduleIn(2, poll)
end

function Fridge:fetchWeather()
    local loc = self:location()
    if not loc then return nil, SET_CITY end
    local url = string.format(
        "https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f"
        .. "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,is_day"
        .. "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset"
        .. "&timezone=auto&forecast_days=7", loc.lat, loc.lon)
    local body, err, headers = https_get(url)
    if not body then return nil, err end
    self:learnClock(headers)
    local ok, data = pcall(require("json").decode, body)
    if not ok or type(data) ~= "table" then return nil, "bad JSON" end
    self:learnOffset(data.utc_offset_seconds)
    local cur, daily = data.current or {}, data.daily or {}
    local w = {
        at = now_utc(),
        temp = num(cur.temperature_2m), feels = num(cur.apparent_temperature),
        humidity = num(cur.relative_humidity_2m), wind = num(cur.wind_speed_10m),
        code = num(cur.weather_code), is_day = cur.is_day ~= 0, days = {},
    }
    local times = type(daily.time) == "table" and daily.time or {}
    for i = 1, math.min(7, #times) do
        local function at(field) local t = daily[field]; return type(t) == "table" and t[i] or nil end
        local function hhmm(v) return type(v) == "string" and v:sub(12, 16) or nil end
        table.insert(w.days, {
            date = tostring(times[i]), code = num(at("weather_code")),
            max = num(at("temperature_2m_max")), min = num(at("temperature_2m_min")),
            rain = num(at("precipitation_probability_max")),
            sunrise = hhmm(at("sunrise")), sunset = hhmm(at("sunset")),
        })
    end
    return w
end

-- Forecast days from today on: Open-Meteo's list can start with yesterday just after midnight.
function Fridge:forecast()
    local w = self:get("weather")
    local today, out = loc_date("%Y-%m-%d"), {}
    for _i, d in ipairs(w and w.days or {}) do
        if d.date >= today then table.insert(out, d) end
    end
    return out
end

--------------------------------------------------------------------------
-- Sleep

function Fridge:napBlocker()
    if not self.view then return "closed" end
    if not self:sleepEnabled() then return "off" end
    if not (self.nap_fn or (Device:isKindle() and RTC_DIR)) then return "unsupported" end
    if self.fetching then return "updating" end
    if self.anim_frame then return "animating" end
    if ssh_running() then return "SSH server running" end
    if Device:hasBattery() and Device:getPowerDevice():isCharging() then return "charging" end
    if os.time() - (self.last_touch or 0) < AWAKE_AFTER_TOUCH then return "recently used" end
    if UIManager:getTopmostVisibleWidget() ~= self.view then return "dialog open" end
    return nil
end

function Fridge:maybeNap()
    if not self.nap_task then return end
    UIManager:unschedule(self.nap_task)
    if self:napBlocker() then return end
    UIManager:scheduleIn(3, self.nap_task) -- let the e-ink finish its refresh first
end

function Fridge:napTarget(now)
    local target
    if is_night(now) then
        target = next_morning(now)
    else
        target = self:dueAt("weather")
        if self.retry_at then target = math.min(target, self.retry_at) end
        if is_night(target) then target = next_morning(now) end
    end
    target = math.max(target, now + NAP_MIN)
    if self:clockOnBattery() then -- up at the next minute so the clock stays right
        local minute = now - now % 60 + 60
        if minute - now < 15 then minute = minute + 60 end
        target = math.min(target, minute)
    end
    return target
end

function Fridge:doNap()
    local blocker = self:napBlocker()
    if blocker then return end
    local now = now_utc()
    local seconds = self:napTarget(now) - now
    if seconds > 90 and not self.clock_stale then
        -- a long nap: hide the time rather than show a wrong one
        self.clock_stale = true
        if self.page == "weather" then UIManager:setDirty(self.view, "ui", self:clockRegion()) end
    end
    UIManager:forceRePaint()
    if not self.nap_fn then nap_log(string.format("nap %ds", seconds)) end
    local slept = (self.nap_fn or kernel_nap)(seconds)
    if slept < seconds - 5 then
        self.last_touch = os.time() -- woken early by the power button: stay up so it can be used
        if not self.nap_fn then nap_log(string.format("woken early after %ds", slept)) end
    end
    -- KOReader's timers use a monotonic clock that stops during suspend: run the tick now.
    if self.view then
        self.clock_stale = nil
        self:refreshClock()
        self:scheduleClock()
        UIManager:unschedule(self.tick_task)
        UIManager:nextTick(self.tick_task)
    end
end

--------------------------------------------------------------------------
-- Painting. Coordinates are for a 1072 × 1448 portrait screen (Paperwhite 3/4), scaled by px().

local M = 54

local CLOCK_W = 400 -- room kept for "12:59 PM" on the right of the weather header

local function clock_parts(t)
    local lt = loc_t(t)
    local h = lt.hour % 12
    return string.format("%d:%02d", h == 0 and 12 or h, lt.min), lt.hour < 12 and "AM" or "PM"
end

-- Live clock: on while awake; on battery only if allowed (it wakes the Kindle every minute).
function Fridge:clockOnBattery() return self:get("clock_on_battery", true) end

function Fridge:clockRegion()
    return Geom:new{ x = W - px(M) - px(CLOCK_W), y = px(50), w = px(CLOCK_W) + px(M), h = px(180) }
end

-- Weather page header: "MONDAY 28" on the left, the time on the right.
function Fridge:weatherHeader(bb, x, y)
    bb:paintRect(x, y, W, px(16), BLACK)
    halftone(bb, x, y + px(16), W, px(26), 40, 235)
    local title = loc_date("%A"):upper() .. " " .. tostring(tonumber(loc_date("%d")))
    local room = W - 2 * px(M) - px(CLOCK_W) - px(24)
    local size = 142
    while size > 96 and width(face("anton", size), title) > room do size = size - 6 end
    if width(face("anton", size), title) > room then
        title = loc_date("%a"):upper() .. " " .. tostring(tonumber(loc_date("%d")))
    end
    local ft = face("anton", size)
    draw(bb, x + px(M - 6), y + px(62) + math.floor((ascent(face("anton", 142)) - ascent(ft)) * 0.9), ft, title)
    if self.clock_stale then return end
    local hm, ap = clock_parts()
    local fb, fa = face("anton", 150), face("bold", 30)
    local ap_w = tracked_width(fa, ap, px(2))
    local right = x + W - px(M)
    local hx = right - ap_w - px(10) - width(fb, hm)
    draw(bb, hx, y + px(58), fb, hm)
    tracked(bb, right - ap_w, y + px(100), fa, ap, BLACK, px(2))
end

function Fridge:refreshClock()
    if not self.view or self.page ~= "weather" then return end
    local lt = loc_t()
    UIManager:setDirty(self.view, lt.min == 0 and "full" or "fast", self:clockRegion())
end

function Fridge:scheduleClock()
    self.clock_task = self.clock_task or function()
        if not self.view then return end
        self.clock_stale = nil
        self:refreshClock()
        self:scheduleClock()
    end
    UIManager:unschedule(self.clock_task)
    if not self.view then return end
    local lt = loc_t()
    UIManager:scheduleIn(60 - lt.sec + 0.3, self.clock_task)
end

function Fridge:header(bb, x, y, title, big)
    bb:paintRect(x, y, W, px(16), BLACK)
    halftone(bb, x, y + px(16), W, px(26), 40, 235)
    draw(bb, x + px(M - 6), y + px(62), face("anton", 142), title)
    if big then
        local fb = face("anton", 150)
        draw(bb, x + W - px(M) - width(fb, big), y + px(58), fb, big)
    end
end

function Fridge:footer(bb, x, y, left, right)
    local top = y + H - px(96)
    bb:paintRect(x, top, W, px(96), BLACK)
    local f = face("bold", 24)
    tracked(bb, x + px(M), top + px(34), f, left, WHITE, px(3.5))
    tracked(bb, x + W - px(M) - tracked_width(f, right, px(3.5)), top + px(34), f, right, WHITE, px(3.5))
    -- page indicator: filled square for this page, outline for the other
    local sz, gap = px(14), px(12)
    local cx = x + math.floor((W - (#PAGES * sz + (#PAGES - 1) * gap)) / 2)
    local cy = top + px(41)
    for i, p in ipairs(PAGES) do
        local bx = cx + (i - 1) * (sz + gap)
        if p == self.page then
            bb:paintRect(bx, cy, sz, sz, WHITE)
        else
            bb:paintRect(bx, cy, sz, sz, WHITE)
            bb:paintRect(bx + px(3), cy + px(3), sz - 2 * px(3), sz - 2 * px(3), BLACK)
        end
    end
end

function Fridge:updatedText()
    local w = self:get("weather")
    local at = w and w.at or 0
    if at == 0 then return "NOT UPDATED YET" end
    local s = "UPDATED " .. clock(at)
    if self.last_error and now_utc() - at > 3 * 3600 then s = "OFFLINE · " .. s end
    if Device:hasBattery() then
        local ok, cap = pcall(function() return Device:getPowerDevice():getCapacity() end)
        if ok and cap then s = s .. "  ·  " .. cap .. "%" end
    end
    return s
end

--------------------------------------------------------------------------
-- Weather buddy. A Pokemon of the day, picked to suit the weather, today's plans and holidays,
-- no repeats until all 1025 have shown. The Kindle fetches its sprite from PokeAPI once a day
-- (about 1 KB) during the normal weather fetch. If a download fails, the last Pokemon stays.

local ffi = require("ffi")
pcall(ffi.cdef, "void free(void *ptr);")
local lfs = require("libs/libkoreader-lfs")

local BUDDY = 290
local PK_DIR = DataStorage:getDataDir() .. "/fridge-pokemon"
local PK_URL = "https://raw.githubusercontent.com/PokeAPI/sprites/master/sprites/pokemon/%d.png"

local POKEDEX
local function pokedex()
    if not POKEDEX then
        POKEDEX = {}
        local ok, list = pcall(dofile, PLUGIN_DIR .. "pokedex.lua")
        for i, s in ipairs(ok and type(list) == "table" and list or {}) do
            local name, types = s:match("^(.-)|(.*)$")
            local set, first = {}, nil
            for t in (types or ""):gmatch("%a+") do set[t] = true; first = first or t end
            POKEDEX[i] = { name = name or "?", types = set, first = first or "normal" }
        end
    end
    return POKEDEX
end

-- WMO code -> mood (also the name of the drawn buddy)
local function mood_of(code, night, max)
    local m
    if code == nil then m = "cloudy"
    elseif code <= 1 then m = "sunny"
    elseif code == 2 then m = "partly"
    elseif code == 3 then m = "cloudy"
    elseif code == 45 or code == 48 then m = "fog"
    elseif code >= 51 and code <= 57 then m = "drizzle"
    elseif (code >= 61 and code <= 67) or (code >= 80 and code <= 82) then m = "rain"
    elseif (code >= 71 and code <= 77) or code == 85 or code == 86 then m = "snow"
    elseif code >= 95 then m = "thunder"
    else m = "cloudy" end
    if m == "sunny" and max and max >= 30 then m = "hot" end
    if night then
        if m == "sunny" or m == "hot" then return "night" end
        if m == "partly" or m == "cloudy" then return "night-cloudy" end
    end
    return m
end

local MOOD_TYPES = {
    sunny = { "fire", "grass", "flying", "normal" },
    hot = { "fire", "ground", "dragon" },
    partly = { "flying", "normal", "fairy", "grass" },
    cloudy = { "flying", "normal", "fairy", "steel" },
    fog = { "ghost", "psychic", "dark", "poison" },
    drizzle = { "water", "grass", "bug" },
    rain = { "water", "electric", "bug" },
    thunder = { "electric", "dragon", "dark" },
    snow = { "ice", "fairy", "steel" },
}

-- Holidays (MM-DD) -> hand-picked Pokemon
local HOLIDAYS = {
    ["01-01"] = { ids = { 385 }, say = "Happy New Year!" },           -- Jirachi
    ["02-14"] = { ids = { 370, 35, 468 }, say = "Happy Valentine's Day!" },          -- Luvdisc, Clefairy, Togekiss
    ["03-17"] = { ids = { 1, 152, 251 }, say = "Happy St. Patrick's Day!" },         -- Bulbasaur, Chikorita, Celebi
    ["07-04"] = { ids = { 6, 145, 250 }, say = "Happy 4th of July!" },               -- Charizard, Zapdos, Ho-Oh
    ["10-31"] = { ids = { 94, 92, 710, 778 }, say = "Happy Halloween!" },            -- Gengar, Gastly, Pumpkaboo, Mimikyu
    ["12-24"] = { ids = { 225, 471, 613 }, say = "Christmas Eve! Cozy night in." }, -- Delibird, Glaceon, Cubchoo
    ["12-25"] = { ids = { 225 }, say = "Merry Christmas!" },
    ["12-31"] = { ids = { 385, 151 }, say = "Last day of the year!" }, -- Jirachi, Mew
}

-- Words in today's events -> a Pokemon that fits them ("for: Dinner")
local EVENT_PICKS = {
    { words = { "dinner", "lunch", "brunch", "breakfast", "cook", "bbq", "potluck", "grocer", "costco" }, ids = { 143, 446 } },
    { words = { "doctor", "dentist", "clinic", "hospital", "checkup" }, ids = { 113, 242, 440 } },
    { words = { "concert", "music", "carnatic", "sing", "practice", "recital" }, ids = { 39, 648, 174 } },
    { words = { "birthday", "bday", "party", "celebrat", "anniversary" }, ids = { 35, 175, 468, 39 } },
    { words = { "gym", "workout", "run", "marathon", "yoga", "lift", "train" }, types = { "fighting" } },
    { words = { "hike", "trail", "climb", "camp" }, types = { "rock", "ground" } },
    { words = { "flight", "airport", "trip", "travel", "vacation" }, types = { "flying" } },
    { words = { "exam", "study", "interview", "class", "lecture" }, types = { "psychic" } },
    { words = { "meeting", "standup", "deploy", "work", "office", "review" }, ids = { 137, 233, 474, 81 } },
    { words = { "beach", "swim", "pool", "surf" }, types = { "water" } },
}

local function word_in(text, word)
    return (" " .. text:lower() .. " "):find("[^%a]" .. word) ~= nil
end

function Fridge:todayEvents()
    return self:eventsOn(loc_date("%Y-%m-%d"))
end

-- Today's Pokemon: { date, id, why }. Chosen once a day, from the day's forecast.
function Fridge:pickPokemon()
    local today = loc_date("%Y-%m-%d")
    local cur = self:get("pk")
    if cur and cur.date == today then return cur end
    local dex = pokedex()
    if #dex == 0 then return nil end
    local day = self:forecast()[1] or {}
    local w = self:get("weather") or {}

    local seen_list = self:get("pk_seen", {})
    local seen = {}
    for _i, id in ipairs(seen_list) do seen[id] = true end
    if #seen_list >= #dex then seen, seen_list = {}, {} end

    local function pool_for(ids, types)
        local out = {}
        if ids then
            for _i, id in ipairs(ids) do if dex[id] then table.insert(out, id) end end
        elseif types then
            for id, p in ipairs(dex) do
                if not seen[id] then
                    for _j, t in ipairs(types) do if p.types[t] then table.insert(out, id); break end end
                end
            end
        end
        return out
    end

    local pool, why = {}, nil
    local holiday = HOLIDAYS[loc_date("%m-%d")]
    if holiday then pool = pool_for(holiday.ids) end
    if #pool == 0 then
        for _i, e in ipairs(self:todayEvents()) do
            for _j, rule in ipairs(EVENT_PICKS) do
                for _k, word in ipairs(rule.words) do
                    if word_in(e.title, word) then
                        local ids = rule.ids and pool_for(rule.ids) or nil
                        if ids then -- skip the hand-picked ones already shown, unless all were
                            local fresh = {}
                            for _m, id in ipairs(ids) do if not seen[id] then table.insert(fresh, id) end end
                            ids = #fresh > 0 and fresh or ids
                        end
                        pool = ids or pool_for(nil, rule.types)
                        why = e.title
                        break
                    end
                end
                if #pool > 0 then break end
            end
            if #pool > 0 then break end
        end
    end
    if #pool == 0 then
        why = nil
        local mood = mood_of(day.code or w.code, false, day.max)
        local types = MOOD_TYPES[mood] or { "normal" }
        if day.max and day.max <= 8 and mood ~= "snow" then types = { "ice", types[1] } end
        pool = pool_for(nil, types)
    end
    if #pool == 0 then
        for id = 1, #dex do if not seen[id] then table.insert(pool, id) end end
    end
    if #pool == 0 then return nil end

    math.randomseed(os.time())
    local id = pool[math.random(#pool)]
    table.insert(seen_list, id)
    self:put("pk_seen", seen_list)
    cur = { date = today, id = id, why = why }
    self:put("pk", cur)
    return cur
end

local function pk_path(id) return PK_DIR .. "/" .. id .. ".png" end
local function is_file(p) return lfs.attributes(p, "mode") == "file" end

-- Runs while Wi-Fi is up for the weather. Never fails the weather update.
function Fridge:fetchBuddy()
    local pk = self:pickPokemon()
    if not pk or is_file(pk_path(pk.id)) then return end
    local body, err = https_get(string.format(PK_URL, pk.id))
    if not body or body:sub(1, 4) ~= "\137PNG" then
        logger.warn("fridge: sprite", pk.id, err or "not a PNG")
        return
    end
    lfs.mkdir(PK_DIR)
    local fh = io.open(pk_path(pk.id), "wb")
    if not fh then return end
    fh:write(body); fh:close()
    for f in lfs.dir(PK_DIR) do -- saved: drop older sprites
        if f:match("%.png$") and f ~= pk.id .. ".png" then os.remove(PK_DIR .. "/" .. f) end
    end
    self:put("pk_last", { id = pk.id })
end

-- Pixel sprite: trim the empty border, scale up by a whole number (crisp pixels), grey it for e-ink.
-- Decoded once and kept, so animation frames are cheap.
local SPRITES = {}
local function load_sprite(path)
    local sp = SPRITES[path]
    if sp ~= nil then return sp end
    local ok, img = pcall(function()
        local good, res = require("ffi/png").decodeFromFile(path, 4)
        return good and res or nil
    end)
    if not ok or not img then return false end
    local w, h, d = img.width, img.height, img.data
    local x0, y0, x1, y1 = w, h, -1, -1
    for j = 0, h - 1 do
        for i = 0, w - 1 do
            if d[(j * w + i) * 4 + 3] >= 128 then
                if i < x0 then x0 = i end
                if i > x1 then x1 = i end
                if j < y0 then y0 = j end
                if j > y1 then y1 = j end
            end
        end
    end
    sp = false
    if x1 >= 0 then
        local cw, ch, px_ = x1 - x0 + 1, y1 - y0 + 1, {}
        for j = 0, ch - 1 do
            for i = 0, cw - 1 do
                local o = ((y0 + j) * w + x0 + i) * 4
                if d[o + 3] >= 128 then
                    local l = (0.299 * d[o] + 0.587 * d[o + 1] + 0.114 * d[o + 2]) / 255
                    px_[j * cw + i] = math.floor((l ^ 1.35) * 15 + 0.5) * 17 -- a little darker: light sprites wash out
                end
            end
        end
        sp = { w = cw, h = ch, px = px_ }
    end
    ffi.C.free(d)
    for k in pairs(SPRITES) do SPRITES[k] = nil end -- one sprite a day: keep only this one
    SPRITES[path] = sp
    return sp
end

local GREYS = {}
local function grey(v)
    local c = GREYS[v]
    if not c then c = Blitbuffer.Color8(v); GREYS[v] = c end
    return c
end

local function paint_sprite(bb, path, x, y, box, dy, mirror)
    local sp = load_sprite(path)
    if not sp then return false end
    dy = dy or 0
    local cw, ch = sp.w, sp.h
    local s = math.max(1, math.min(5, math.floor(math.min(box / cw, (box - px(40)) / ch))))
    local ox = x + math.floor((box - cw * s) / 2)
    local floor_y = y + box - px(10)
    local oy = floor_y - ch * s - dy
    -- soft shadow under its feet, smaller while it is in the air
    local sw = math.floor(cw * s * 0.7 * (1 - dy / px(90)))
    for k = 0, px(10) do
        local half = math.floor(sw / 2 * math.sqrt(math.max(0, 1 - ((k - px(5)) / px(6)) ^ 2)))
        if half > 0 then bb:paintRect(ox + math.floor(cw * s / 2) - half, floor_y - px(3) + k, 2 * half, 1, grey(0xDD)) end
    end
    local p = sp.px
    for j = 0, ch - 1 do
        for i = 0, cw - 1 do
            local v = p[j * cw + i]
            if v then
                local col = mirror and (cw - 1 - i) or i
                bb:paintRect(ox + col * s, oy + j * s, s, s, grey(v))
            end
        end
    end
    return true
end

-- What the buddy says: the most useful thing about today, kept light.
function Fridge:buddyTip(w, mood)
    local days = self:forecast()
    local today, tomorrow = days[1] or {}, days[2] or {}
    local h = HOLIDAYS[loc_date("%m-%d")]
    if h then return h.say end
    local code_mood = mood_of(w.code, false)
    local rain = today.rain and round(today.rain) or 0
    if code_mood == "thunder" or mood_of(today.code, false) == "thunder" then return "Thunder today. Stay cozy!" end
    if code_mood == "rain" or code_mood == "drizzle" or rain >= 60 then return "Umbrella day: " .. rain .. "% rain" end
    if code_mood == "snow" then return "Snow day! Bundle up." end
    if today.max and today.max >= 30 then return "Hot one, " .. deg(today.max) .. "! Drink water." end
    if (w.temp and w.temp <= 5) or (today.max and today.max <= 8) then return "Brr, " .. deg(w.temp) .. ". Grab a jacket!" end
    if w.wind and w.wind >= 30 then return "Windy! Hold onto your hat." end
    if tomorrow.rain and tomorrow.rain >= 60 then return "Rain tomorrow (" .. round(tomorrow.rain) .. "%). Plan ahead!" end
    local n = #self:todayEvents()
    if n >= 3 then return "Big day: " .. n .. " things planned!" end
    if code_mood == "fog" then return "Foggy out. Drive slow!" end
    local hour = loc_t().hour
    if hour < 12 then return "Good morning!" end
    if hour < 17 then return (code_mood == "sunny" or code_mood == "partly") and "Lovely day out!" or "Have a good one!" end
    if hour < 22 then return "Good evening!" end
    return "Sleep well!"
end

local function speech_bubble(bb, x, y, w, h)
    local r, t = px(22), px(4)
    bb:paintRoundedRect(x, y, w, h, BLACK, r)
    bb:paintRoundedRect(x + t, y + t, w - 2 * t, h - 2 * t, WHITE, r - t)
    local tail, mid = px(26), y + math.floor(h / 2)
    for i = 0, tail do -- black tail pointing left, then its white inside
        local half = math.floor(i * 0.55)
        bb:paintRect(x - tail + i, mid - half, 1, 2 * half + 1, BLACK)
    end
    for i = 0, tail do
        local half = math.floor(i * 0.55) - px(5)
        if half > 0 then bb:paintRect(x - tail + i + px(6), mid - half, 1, 2 * half + 1, WHITE) end
    end
end

--------------------------------------------------------------------------
-- Animation: a short burst (about 3 s) of hops plus a weather layer, drawn with fast e-ink
-- refreshes of the buddy's box only, then one clean refresh. E-ink can't animate all the time.

local ANIM_FRAMES, ANIM_STEP = 14, 0.22

local function rnd_list(seed, n)
    local out, v = {}, seed
    for i = 1, n do v = (v * 1103515245 + 12345) % 2147483648; out[i] = v / 2147483648 end
    return out
end
local RND = rnd_list(7, 64)

local function line(bb, x0, y0, x1, y1, w, c) -- thick line from small squares
    local n = math.max(math.abs(x1 - x0), math.abs(y1 - y0))
    for k = 0, n do
        local t = n == 0 and 0 or k / n
        bb:paintRect(math.floor(x0 + (x1 - x0) * t), math.floor(y0 + (y1 - y0) * t), w, w, c)
    end
end

local function sparkle(bb, cx, cy, r, c)
    local t = math.max(2, math.floor(r / 4))
    bb:paintRect(cx - math.floor(t / 2), cy - r, t, 2 * r, c)
    bb:paintRect(cx - r, cy - math.floor(t / 2), 2 * r, t, c)
    local d = math.floor(r * 0.45)
    line(bb, cx - d, cy - d, cx + d, cy + d, math.max(2, t - 1), c)
    line(bb, cx - d, cy + d, cx + d, cy - d, math.max(2, t - 1), c)
end

-- frame: 1..ANIM_FRAMES, or nil when still
local function weather_layer(bb, x, y, box, mood, frame)
    if not frame then return end
    local f = frame
    if mood == "rain" or mood == "drizzle" or mood == "thunder" then
        local n, speed, len = mood == "drizzle" and 7 or 12, mood == "drizzle" and px(26) or px(44), px(26)
        for i = 1, n do
            local dx = math.floor(RND[i] * box)
            local yy = math.floor((RND[i + 20] * box + f * speed) % box)
            line(bb, x + dx, y + yy, x + dx - px(7), y + yy + len, px(4), BLACK)
        end
        if mood == "thunder" and (f == 6 or f == 7 or f == 11) then -- lightning flash
            local bx, by = x + box - px(70), y + px(4)
            local pts = { { 0, 0 }, { -22, 46 }, { -4, 46 }, { -26, 100 }, { 20, 34 }, { 2, 34 }, { 18, 0 } }
            for k = 1, #pts - 1 do
                line(bb, bx + px(pts[k][1]), by + px(pts[k][2]), bx + px(pts[k + 1][1]), by + px(pts[k + 1][2]), px(6), BLACK)
            end
        end
    elseif mood == "snow" then
        for i = 1, 9 do
            local yy = math.floor((RND[i + 30] * box + f * px(16)) % box)
            local dx = math.floor(RND[i] * box + math.sin((f + i) * 0.8) * px(12))
            sparkle(bb, x + dx, y + yy, px(9), BLACK)
        end
    elseif mood == "sunny" or mood == "hot" or mood == "partly" then
        local spots = { { 0.08, 0.10 }, { 0.90, 0.16 }, { 0.14, 0.62 }, { 0.92, 0.58 }, { 0.50, 0.02 } }
        for i, sp in ipairs(spots) do
            local on = (f + i) % 3 ~= 0
            local r = ((f + i) % 2 == 0) and px(16) or px(10)
            if on then sparkle(bb, x + math.floor(sp[1] * box), y + math.floor(sp[2] * box), r, BLACK) end
        end
    elseif mood == "fog" then
        for i = 0, 2 do
            local yy = y + box - px(70) + i * px(22)
            local shift = (f * px(10) + i * px(40)) % px(60)
            for k = 0, box - px(10), px(6) do
                local wy = math.floor(math.sin((k + shift) / px(18)) * px(5))
                bb:paintRect(x + k, yy + wy, px(6), px(5), grey(0x66))
            end
        end
    elseif mood == "night" or mood == "night-cloudy" then
        local fz = face("bold", 34)
        for i = 0, 2 do
            local t = (f + i * 4) % ANIM_FRAMES
            draw(bb, x + box - px(80) + i * px(18), y + px(150) - t * px(9), fz, "z")
        end
    end
end

-- Draws the buddy in a BUDDY-sized box; returns the label for the bubble ("SQUIRTLE · WATER") or nil.
function Fridge:paintBuddy(bb, x, y, w)
    local day = self:forecast()[1]
    local box = px(BUDDY)
    local frame = self.anim_frame
    local dy, mirror = 0, false
    if frame and frame < ANIM_FRAMES then
        dy = math.floor(math.abs(math.sin(frame * math.pi / 3.5)) * px(30))
        mirror = math.floor((frame - 1) / 2) % 2 == 1
    end
    table.insert(self.hits, { kind = "buddy", x = x, y = y, w = box, h = box })
    self.buddy_box = Geom:new{ x = x - px(6), y = y - px(10), w = box + px(12), h = box + px(14) }
    local mood = mood_of(w.code, w.is_day == false, day and day.max)
    local label
    local pk = self:get("pk")
    local today = pk and pk.date == loc_date("%Y-%m-%d") and is_file(pk_path(pk.id)) and pk or nil
    local shown = today or self:get("pk_last")
    if not (shown and is_file(pk_path(shown.id)) and paint_sprite(bb, pk_path(shown.id), x, y, box, dy, mirror)) then
        return false -- no Pokemon downloaded yet
    end
    local p = pokedex()[shown.id] or { name = "?", first = "" }
    label = p.name:upper()
    if today and today.why then label = label .. " · FOR " .. today.why:upper() else label = label .. " · " .. p.first:upper() end
    weather_layer(bb, x, y, box, mood, frame and frame < ANIM_FRAMES and frame or nil)
    return label
end

-- Play the burst. Safe to call any time; ignored when not on the weather page.
function Fridge:animate()
    if not self.view or self.page ~= "weather" or self.anim_frame or not self:get("weather") then return end
    if self:get("animate") == false then return end
    self.anim_frame = 0
    self.anim_task = self.anim_task or function()
        if not self.view or self.page ~= "weather" or not self.anim_frame then
            self.anim_frame = nil
            return
        end
        self.anim_frame = self.anim_frame + 1
        local last = self.anim_frame >= ANIM_FRAMES
        UIManager:setDirty(self.view, last and "flashui" or "fast", self.buddy_box)
        if last then
            UIManager:scheduleIn(0.5, function() self.anim_frame = nil; self:maybeNap() end)
        else
            UIManager:scheduleIn(ANIM_STEP, self.anim_task)
        end
    end
    UIManager:scheduleIn(ANIM_STEP, self.anim_task)
end

function Fridge:paintOta(bb, x, y)
    if not self.ota_warning then return end
    local fw = face("bold", 30)
    bb:paintRect(x + px(M), y + px(316), W - 2 * px(M), px(64), BLACK)
    draw(bb, x + px(M + 20), y + px(331), fw, fit(fw, OTA_WARNING:upper(), W - 2 * px(M + 20)), WHITE)
end

function Fridge:paintWeather(bb, x, y)
    self.hits = {}
    local w = self:get("weather")
    local night = w and w.is_day == false
    self:weatherHeader(bb, x, y)

    local loc = self:location()
    local meta = loc_date("%B"):upper() .. "   ·   " .. (loc and loc.name or "NO CITY SET"):upper()
    local sunset = w and self:forecast()[1] and hhmm12(self:forecast()[1].sunset)
    if sunset then meta = meta .. "   ·   SUNSET " .. sunset end
    tracked(bb, x + px(M), y + px(238), face("medium", 25), meta, GREY, px(2.5))
    hline(bb, x + px(M), y + px(300), W - 2 * px(M), px(5))

    if not w then
        local f = face("semi", 46)
        local msg = self.last_error and "No weather yet" or "Getting the weather…"
        draw(bb, x + px(M), y + px(420), f, msg)
        if self.last_error then
            draw(bb, x + px(M), y + px(490), face("light", 30), fit(face("light", 30), self.last_error, W - 2 * px(M)), GREY)
        end
        self:paintOta(bb, x, y)
        self:footer(bb, x, y, self:updatedText(), self:groceryTeaser())
        return
    end

    -- Hero: the buddy, condition, today's range, and what the buddy says
    local days = self:forecast()
    local today = days[1] or {}
    local label = weather_info(w.code, night)
    local who = self:paintBuddy(bb, x + px(M - 12), y + px(312), w)
    if who == false then -- before the first sprite download: the plain weather icon
        local _l, glyph = weather_info(w.code, night)
        local fi = face("icon", 220)
        draw(bb, x + px(M + 10), y + px(330), fi, glyph)
        who = nil
    end
    local cx = x + px(400)
    local rw = W - px(M) - px(400)
    local ftemp = face("anton", 96)
    local temp = deg(w.temp)
    draw(bb, cx, y + px(318), ftemp, temp)
    local lx = cx + width(ftemp, temp) + px(22)
    local fl = face("semi", 52)
    draw(bb, lx, y + px(318) + ascent(ftemp) - ascent(fl), fl, fit(fl, label, cx + rw - lx))
    local fr = face("medium", 34)
    local hl = "High " .. deg(today.max) .. "   Low " .. deg(today.min)
    draw(bb, cx, y + px(440), fr, hl)
    draw(bb, cx + width(fr, hl) + px(26), y + px(440), face("light", 34), "Feels " .. deg(w.feels), GREY)
    local by, bh = y + px(510), px(100)
    speech_bubble(bb, cx + px(10), by, rw - px(10), bh)
    local tip = self:buddyTip(w)
    local inner = rw - px(10) - px(52)
    if who then
        local fl = face("bold", 21)
        tracked(bb, cx + px(36), by + px(16), fl, fit(fl, who, inner), GREY, px(2))
        draw(bb, cx + px(36), by + px(46), face("semi", 32), fit(face("semi", 32), tip, inner))
    else
        local ft = face("semi", 34)
        draw(bb, cx + px(36), by + math.floor((bh - ascent(ft)) / 2) - px(4), ft, fit(ft, tip, inner))
    end
    self:paintOta(bb, x, y)

    -- Three stats
    local sy = y + px(636)
    local colw = math.floor((W - 2 * px(M)) / 3)
    local stats = {
        { "HUMIDITY", w.humidity and (round(w.humidity) .. "%") or "–" },
        { "WIND", w.wind and (UNIT_F and (round(w.wind * 0.621371) .. " mph") or (round(w.wind) .. " km/h")) or "–" },
        { "RAIN", today.rain and (round(today.rain) .. "%") or "–" },
    }
    for i, s in ipairs(stats) do
        local sx = x + px(M) + (i - 1) * colw
        tab(bb, sx, sy, s[1])
        draw(bb, sx, sy + px(52), face("anton", 70), s[2])
    end

    -- Next days
    local fy = y + px(800)
    hline(bb, x + px(M), fy - px(26), W - 2 * px(M), px(2), HAIR)
    tab(bb, x + px(M), fy, "NEXT DAYS")
    local n = math.min(5, math.max(0, #days - 1))
    if n > 0 then
        local dw = math.floor((W - 2 * px(M)) / n)
        for i = 1, n do
            local d = days[i + 1]
            local dx = x + px(M) + (i - 1) * dw
            local yy, mm, dd = d.date:match("(%d+)-(%d+)-(%d+)")
            local ts = os.time{ year = tonumber(yy), month = tonumber(mm), day = tonumber(dd), hour = 12 }
            local name = os.date("%a", ts):upper()
            local fn = face("bold", 26)
            local center = dx + math.floor(dw / 2)
            tracked(bb, center - math.floor(tracked_width(fn, name, px(3)) / 2), fy + px(58), fn, name, BLACK, px(3))
            local _l, g = weather_info(d.code, false)
            local fi = face("icon", 84)
            draw(bb, center - math.floor(width(fi, g) / 2), fy + px(92), fi, g)
            local fmax, fmin = face("anton", 52), face("light", 32)
            local smax, smin = deg(d.max), deg(d.min)
            draw(bb, center - math.floor(width(fmax, smax) / 2), fy + px(194), fmax, smax)
            draw(bb, center - math.floor(width(fmin, smin) / 2), fy + px(262), fmin, smin, GREY)
        end
    end

    -- What's on today
    hline(bb, x + px(M), y + px(1112), W - 2 * px(M), px(2), HAIR)
    self:paintToday(bb, x, y, y + px(1134), y + H - px(110))

    self:footer(bb, x, y, self:updatedText(), self:groceryTeaser())
end

--------------------------------------------------------------------------
-- The grocery list, kept on the Kindle: items = { { id, name, done, done_at } }

function Fridge:items() return self:get("items", {}) end

function Fridge:saveItems(items)
    self:put("items", items)
end

function Fridge:newId()
    local id = self:get("next_id", 1)
    self:put("next_id", id + 1)
    return id
end

-- One-time move from the old Google Sheet version: keep whatever list was last fetched.
function Fridge:migrate()
    if self:get("items") ~= nil then return end
    local items = {}
    local g = self:get("groceries")
    for _i, it in ipairs(g and g.items or {}) do
        if it.name and it.name ~= "" then
            table.insert(items, { id = self:newId(), name = it.name, done = false })
        end
    end
    self:put("items", items)
    self:put("groceries", nil)
    self:put("sheet_url", nil)
end

local function tidy(name)
    name = trim(name):gsub("%s+", " ")
    return (name:gsub("^%l", string.upper))
end

-- "milk, eggs ,bread" -> three items. Returns how many were added.
function Fridge:addItems(text)
    local items, added = self:items(), 0
    for part in (text or ""):gmatch("[^,\n]+") do
        local name = tidy(part)
        if name ~= "" then
            local id = self:newId()
            table.insert(items, { id = id, name = name, done = false })
            self:queueOp({ op = "add", lid = id, name = name })
            self.focus_id = id
            added = added + 1
        end
    end
    if added > 0 then self:saveItems(items) end
    return added
end

function Fridge:findItem(id)
    for i, it in ipairs(self:items()) do
        if it.id == id then return it, i end
    end
end

function Fridge:toggleItem(id)
    local items = self:items()
    for _i, it in ipairs(items) do
        if it.id == id then
            it.done = not it.done
            it.done_at = it.done and self:newId() or nil -- a sequence, not a time: two ticks in one second keep their order
            self:queueOp({ op = it.done and "close" or "open", lid = id })
        end
    end
    self:saveItems(items)
    self:redraw("ui")
end

function Fridge:renameItem(id, text)
    local name = tidy(text or "")
    if name == "" then return end
    local items = self:items()
    for _i, it in ipairs(items) do if it.id == id then it.name = name end end
    self:saveItems(items)
    self:queueOp({ op = "update", lid = id, name = name })
end

function Fridge:removeItem(id)
    self:queueOp({ op = "delete", lid = id, tid = (self:get("todo_map", {}))[tostring(id)] })
    local keep = {}
    for _i, it in ipairs(self:items()) do if it.id ~= id then table.insert(keep, it) end end
    self:saveItems(keep)
end

function Fridge:clearDone()
    local keep = {}
    for _i, it in ipairs(self:items()) do if not it.done then table.insert(keep, it) end end
    self:saveItems(keep)
    self:redraw("full")
end

--------------------------------------------------------------------------
-- Todoist sync for the grocery list (optional). The Kindle keeps working on its own; when a
-- token is set, each Wi-Fi window (hourly, or a tap on the footer) sends what changed here and
-- takes what changed on the phone. Todoist project: "Groceries". API v1 /sync.

local TODOIST_URL = "https://api.todoist.com/api/v1/sync"
local TODOIST_PROJECT = "Groceries"
local TOKEN_FILE = DataStorage:getDataDir() .. "/fridge-todoist.txt"

local function url_encode(s)
    return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function https_post(url, fields, headers)
    local https = require("ssl.https")
    local socketutil = require("socketutil")
    local ltn12 = require("ltn12")
    local parts = {}
    for k, v in pairs(fields) do table.insert(parts, url_encode(k) .. "=" .. url_encode(v)) end
    local body = table.concat(parts, "&")
    local sink = {}
    local h = { ["User-Agent"] = "KOReader-fridge/1.0", ["Content-Type"] = "application/x-www-form-urlencoded",
        ["Content-Length"] = tostring(#body) }
    for k, v in pairs(headers or {}) do h[k] = v end
    socketutil:set_timeout(10, 30)
    local ok, code = https.request{
        url = url, method = "POST", headers = h,
        source = ltn12.source.string(body), sink = socketutil.table_sink(sink),
        protocol = "any", options = { "all", "no_sslv2", "no_sslv3" }, verify = "peer", cafile = CA_FILE,
    }
    socketutil:reset_timeout()
    if ok ~= 1 then return nil, tostring(code) end
    if code ~= 200 then return nil, "HTTP " .. tostring(code), table.concat(sink) end
    return table.concat(sink)
end

local function new_uuid()
    local t = {}
    for i = 1, 16 do t[i] = math.random(0, 255) end
    t[7] = t[7] % 16 + 64; t[9] = t[9] % 64 + 128
    local h = {}
    for i = 1, 16 do h[i] = string.format("%02x", t[i]) end
    local s = table.concat(h)
    return s:sub(1, 8) .. "-" .. s:sub(9, 12) .. "-" .. s:sub(13, 16) .. "-" .. s:sub(17, 20) .. "-" .. s:sub(21)
end

function Fridge:todoistToken()
    local t = self:get("todoist_token")
    if t and t ~= "" then return t end
    local f = io.open(TOKEN_FILE, "r")
    if f then
        t = (f:read("*a") or ""):match("([%w]+)")
        f:close()
        if t and #t >= 20 then return t end
    end
end

function Fridge:syncOn() return self:todoistToken() ~= nil end

-- Changes made on the Kindle wait here until the next sync.
function Fridge:queueOp(op)
    if not self:syncOn() then return end
    local ops = self:get("todo_ops", {})
    table.insert(ops, op)
    self:put("todo_ops", ops)
end

local function tmap_get(map, lid) return map[tostring(lid)] end

function Fridge:syncPost(fields)
    local post = self.http_post or https_post -- tests swap in a fake Todoist
    local body, err = post(TODOIST_URL, fields, { Authorization = "Bearer " .. self:todoistToken() })
    if not body then return nil, err end
    local ok, data = pcall(require("json").decode, body)
    if not ok or type(data) ~= "table" then return nil, "bad reply" end
    return data
end

-- Apply items Todoist sent us (only our project).
function Fridge:applyServerItems(list, pid, map, full)
    local items = self:items()
    local by_lid, rev = {}, {}
    for i, it in ipairs(items) do by_lid[it.id] = i end
    for lid, tid in pairs(map) do rev[tid] = tonumber(lid) end
    local seen = {}
    local remove = {}
    for _i, si in ipairs(list or {}) do
        local tid = tostring(si.id)
        local lid = rev[tid]
        local mine = tostring(si.project_id) == tostring(pid)
        if si.is_deleted or not mine then
            if lid then remove[lid] = true; map[tostring(lid)] = nil end
        elseif lid and by_lid[lid] then
            seen[lid] = true
            local it = items[by_lid[lid]]
            it.name = si.content or it.name
            local done = si.checked and true or false
            if done ~= it.done then
                it.done = done
                it.done_at = done and self:newId() or nil
            end
        elseif not si.checked then
            local id = self:newId()
            table.insert(items, { id = id, name = tidy(si.content or "?"), done = false })
            map[tostring(id)] = tid
            seen[id] = true
        end
    end
    if full then
        -- A full sync lists open tasks only: ones we track that are missing were ticked or deleted elsewhere.
        local pending = {}
        for _i, op in ipairs(self:get("todo_ops", {})) do pending[op.lid] = true end
        for _i, it in ipairs(items) do
            if not seen[it.id] and tmap_get(map, it.id) and not it.done and not pending[it.id] then
                it.done = true
                it.done_at = self:newId()
            end
        end
    end
    local keep = {}
    for _i, it in ipairs(items) do if not remove[it.id] then table.insert(keep, it) end end
    self:saveItems(keep)
end

-- One sync. Returns true, or nil and an error. Never touches the list if Todoist can't be reached.
function Fridge:syncTodoist()
    if not self:syncOn() then return true end
    local st = self:get("todoist", {})
    local map = self:get("todo_map", {})
    local today = loc_date("%Y-%m-%d")
    local full = not st.sync_token or st.full_day ~= today

    -- Read first: on the first run find (or plan to create) the project and merge both lists.
    if full then
        local data, err = self:syncPost{ sync_token = "*", resource_types = '["projects","items"]' }
        if not data then return nil, err end
        local pid
        for _i, p in ipairs(data.projects or {}) do
            if p.name == TODOIST_PROJECT and not p.is_deleted and not p.is_archived then pid = tostring(p.id); break end
        end
        if pid and pid ~= st.project_id then st.project_id = pid end
        if not st.sync_token then
            -- first ever sync: match by name, then everything still open here goes up
            local by_name = {}
            for _i, si in ipairs(data.items or {}) do
                if tostring(si.project_id) == pid and not si.is_deleted then by_name[(si.content or ""):lower()] = tostring(si.id) end
            end
            local ops = {}
            for _i, it in ipairs(self:items()) do
                local tid = by_name[it.name:lower()]
                if tid then map[tostring(it.id)] = tid; by_name[it.name:lower()] = nil
                elseif not it.done then table.insert(ops, { op = "add", lid = it.id, name = it.name }) end
            end
            for _i, op in ipairs(self:get("todo_ops", {})) do if op.op ~= "add" then table.insert(ops, op) end end
            self:put("todo_ops", ops)
        end
        if st.project_id then self:applyServerItems(data.items, st.project_id, map, true) end
        st.sync_token = data.sync_token
        st.full_day = today
        self:put("todo_map", map)
        self:put("todoist", st)
    end

    -- Send what changed here, and read what changed there since the last token.
    local ops = self:get("todo_ops", {})
    local commands = {}
    local proj = st.project_id
    if not proj then
        table.insert(commands, { type = "project_add", temp_id = "proj", uuid = new_uuid(), args = { name = TODOIST_PROJECT } })
        proj = "proj"
    end
    local temps = {} -- temp_id -> local item id
    local adding = {} -- local item id -> temp_id, for adds in this same batch
    if proj == "proj" then
        local t = new_uuid()
        commands[1].temp_id = t
        temps[t] = "proj"
        proj = t
    end
    for _i, op in ipairs(ops) do
        local id = tmap_get(map, op.lid) or op.tid or adding[op.lid]
        local cmd
        if op.op == "add" then
            if not id then
                op.temp = op.temp or new_uuid()
                cmd = { type = "item_add", temp_id = op.temp, args = { content = op.name, project_id = proj } }
                adding[op.lid] = op.temp
                temps[op.temp] = op.lid
            end
        elseif id and op.op == "close" then cmd = { type = "item_complete", args = { id = id } }
        elseif id and op.op == "open" then cmd = { type = "item_uncomplete", args = { id = id } }
        elseif id and op.op == "update" then cmd = { type = "item_update", args = { id = id, content = op.name } }
        elseif id and op.op == "delete" then cmd = { type = "item_delete", args = { id = id } }
        end
        if cmd then
            op.uuid = op.uuid or new_uuid() -- same uuid on a retry: Todoist won't apply it twice
            cmd.uuid = op.uuid
            table.insert(commands, cmd)
        else
            op.skip = true -- nothing to send (already there, or its item never reached Todoist)
        end
    end
    local fields = { sync_token = st.sync_token or "*", resource_types = '["items"]' }
    if #commands > 0 then fields.commands = require("json").encode(commands) end
    local data, err = self:syncPost(fields)
    if not data then
        for _i, op in ipairs(ops) do op.skip = nil end
        self:put("todo_ops", ops) -- keep uuids for the retry
        return nil, err
    end

    for temp, real in pairs(data.temp_id_mapping or {}) do
        local who = temps[temp]
        if who == "proj" then st.project_id = tostring(real)
        elseif who then map[tostring(who)] = tostring(real) end
    end
    -- Ops that went through, or that Todoist refused for good (4xx), are finished.
    local status = data.sync_status or {}
    local left = {}
    for _i, op in ipairs(ops) do
        local s = op.uuid and status[op.uuid]
        local finished = op.skip or s == "ok" or (type(s) == "table" and (tonumber(s.http_code) or 500) < 500)
        op.skip = nil
        if finished then
            if op.op == "delete" then map[tostring(op.lid)] = nil end
        else
            table.insert(left, op)
        end
    end
    self:put("todo_ops", left)
    if st.project_id then self:applyServerItems(data.items, st.project_id, map, false) end
    st.sync_token = data.sync_token or st.sync_token
    st.at = now_utc()
    st.error = nil
    self:put("todo_map", map)
    self:put("todoist", st)
    return true
end

-- City: Open-Meteo's free geocoding (no key). Runs inside the normal Wi-Fi window.
function Fridge:geocode(name)
    local body, err = https_get("https://geocoding-api.open-meteo.com/v1/search?count=5&language=en&format=json&name="
        .. url_encode(name))
    if not body then return nil, err end
    local ok, data = pcall(require("json").decode, body)
    if not ok or type(data) ~= "table" then return nil, "bad reply" end
    local out = {}
    for _i, r in ipairs(data.results or {}) do
        if r.latitude and r.longitude then
            table.insert(out, { name = r.name, lat = r.latitude, lon = r.longitude,
                where = table.concat({ r.admin1 or "", r.country_code or "" }, ", "):gsub("^, ", "") })
        end
    end
    return out
end

function Fridge:setCity(c)
    self:put("location", { name = c.name, lat = c.lat, lon = c.lon })
    self:put("weather", nil) -- forces a fetch for the new place
end

function Fridge:askWhichCity(choices)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local rows = {}
    for _i, c in ipairs(choices) do
        table.insert(rows, { { text = c.name .. (c.where ~= "" and (" — " .. c.where) or ""), callback = function()
            UIManager:close(dlg)
            if c ~= choices[1] then self:setCity(c); self:update(true) end
        end } })
    end
    dlg = ButtonDialog:new{ title = _("Which one?"), buttons = rows }
    UIManager:show(dlg)
end

function Fridge:openCityDialog()
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    local loc = self:location()
    dlg = InputDialog:new{
        title = _("Your city"),
        input = loc and loc.name or "",
        input_hint = _("e.g. Seattle"),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
            { text = _("Find"), is_enter_default = true, callback = function()
                local q = trim(dlg:getInputText() or "")
                UIManager:close(dlg)
                if q == "" then return end
                self.city_query = q
                self:show()
                self:update(true)
            end },
        } },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function Fridge:syncText()
    local st = self:get("todoist") or {}
    if st.error then return "SYNC FAILED" end
    if st.at then return "SYNCED " .. loc_date("%I:%M %p", st.at):gsub("^0", "") end
    return "NOT SYNCED YET"
end

-- Open items in the order added, then ticked ones in the order they were ticked.
function Fridge:orderedItems()
    local open, done = {}, {}
    for _i, it in ipairs(self:items()) do table.insert(it.done and done or open, it) end
    table.sort(done, function(a, b) return (a.done_at or 0) < (b.done_at or 0) end)
    for _i, it in ipairs(done) do table.insert(open, it) end
    return open, #open - #done
end

function Fridge:scrollList(dir)
    local pages = self.list_pages or 1
    local p = math.max(1, math.min(pages, (self.list_page or 1) + dir))
    if p ~= self.list_page then
        self.list_page = p
        self:redraw("full")
    end
end

function Fridge:hitAt(pos)
    for _i, h in ipairs(self.hits or {}) do
        if pos.x >= h.x and pos.x < h.x + h.w and pos.y >= h.y and pos.y < h.y + h.h then return h end
    end
end

function Fridge:openTokenDialog()
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Todoist API token"),
        description = _("Todoist app → Settings → Integrations → Developer. Or save it as koreader/fridge-todoist.txt over USB."),
        input = self:get("todoist_token") or "",
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
            { text = _("Turn off"), callback = function()
                self:put("todoist_token", nil); self:put("todoist", nil); self:put("todo_ops", nil); self:put("todo_map", nil)
                UIManager:close(dlg)
            end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local t = (dlg:getInputText() or ""):match("([%w]+)")
                self:put("todoist_token", t)
                UIManager:close(dlg)
                if self.view then self:update(true) end
            end },
        } },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- Dialogs: KOReader's own keyboard and button menus.
function Fridge:openAdd()
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Add to the list"),
        input_hint = _("milk, eggs, bread"),
        description = _("Add several at once by separating them with commas."),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function()
                UIManager:close(dlg); self.dialog = nil; self:redraw("full")
            end },
            { text = _("Add"), id = "add", is_enter_default = true, callback = function()
                local text = dlg:getInputText()
                UIManager:close(dlg); self.dialog = nil
                self:addItems(text)
                self:redraw("full")
            end },
        } },
    }
    self.dialog = dlg
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function Fridge:openEdit(id)
    local it = self:findItem(id)
    if not it then return end
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Edit item"),
        input = it.name,
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function()
                UIManager:close(dlg); self.dialog = nil; self:redraw("full")
            end },
            { text = _("Save"), id = "save", is_enter_default = true, callback = function()
                local text = dlg:getInputText()
                UIManager:close(dlg); self.dialog = nil
                self:renameItem(id, text)
                self:redraw("full")
            end },
        } },
    }
    self.dialog = dlg
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function Fridge:openItemMenu(id)
    local it = self:findItem(id)
    if not it then return end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local function done() UIManager:close(dlg); self.dialog = nil end
    dlg = ButtonDialog:new{
        title = it.name,
        buttons = {
            { { text = _("Edit"), callback = function() done(); self:openEdit(id) end } },
            { { text = _("Delete"), callback = function() done(); self:removeItem(id); self:redraw("full") end } },
            { { text = _("Cancel"), callback = function() done(); self:redraw("ui") end } },
        },
    }
    self.dialog = dlg
    UIManager:show(dlg)
end

function Fridge:groceryTeaser()
    local _list, open = self:orderedItems()
    return open .. " TO BUY  ›"
end

local CHECK = "\u{F00C}" -- Font Awesome check, in KOReader's Nerd Font

function Fridge:button(bb, x, y, w, h, label, filled, kind)
    local r = px(14)
    if filled then
        bb:paintRoundedRect(x, y, w, h, BLACK, r)
    else
        bb:paintRoundedRect(x, y, w, h, BLACK, r)
        bb:paintRoundedRect(x + px(4), y + px(4), w - px(8), h - px(8), WHITE, math.max(0, r - px(4)))
    end
    local f = face("bold", 30)
    local tw = tracked_width(f, label, px(3))
    tracked(bb, x + math.floor((w - tw) / 2), y + math.floor((h - ascent(f)) / 2) - px(2), f, label,
        filled and WHITE or BLACK, px(3))
    table.insert(self.hits, { x = x, y = y, w = w, h = h, kind = kind })
end

function Fridge:paintGroceries(bb, x, y)
    self.hits = {}
    local list, open = self:orderedItems()
    self:header(bb, x, y, "GROCERIES", tostring(open))

    local w = self:get("weather")
    local meta = loc_date("%a %d %b"):upper()
    if w and w.temp then
        meta = meta .. "   ·   " .. deg(w.temp) .. (UNIT_F and "F " or "C ") .. (weather_info(w.code, w.is_day == false)):upper()
    end
    tracked(bb, x + px(M), y + px(238), face("medium", 25), meta, GREY, px(2.5))
    hline(bb, x + px(M), y + px(300), W - 2 * px(M), px(5))

    local FOOT = y + H - px(96)
    local BAR_H = px(86)
    local bar_y = FOOT - px(26) - BAR_H
    local top = y + px(326)
    local ROW = px(98)
    local per = math.max(1, math.floor((bar_y - px(44) - top) / ROW))
    local pages = math.max(1, math.ceil(#list / per))
    local page = self.list_page or 1
    if self.focus_id then -- jump to a just-added item
        for i, it in ipairs(list) do
            if it.id == self.focus_id then page = math.ceil(i / per) end
        end
        self.focus_id = nil
    end
    page = math.max(1, math.min(pages, page))
    self.list_page, self.list_pages = page, pages

    if #list == 0 then
        local f = face("semi", 52)
        local msg = "Nothing on the list"
        draw(bb, x + math.floor((W - width(f, msg)) / 2), y + px(560), f, msg, GREY)
        local f2 = face("light", 34)
        local hint = "Tap  + ADD ITEM  to start"
        draw(bb, x + math.floor((W - width(f2, hint)) / 2), y + px(640), f2, hint, GREY)
    end

    local f_item = face("semi", 50)
    local BOX = px(50)
    for i = (page - 1) * per + 1, math.min(#list, page * per) do
        local it = list[i]
        local ry = top + (i - (page - 1) * per - 1) * ROW
        local cy = ry + math.floor((ROW - BOX) / 2) - px(6)
        local bx = x + px(M)
        if it.done then
            bb:paintRect(bx, cy, BOX, BOX, BLACK)
            local fc = face("icon", 34)
            draw(bb, bx + math.floor((BOX - width(fc, CHECK)) / 2), cy + math.floor((BOX - ascent(fc)) / 2) - px(2), fc, CHECK, WHITE)
        else
            box_outline(bb, bx, cy, BOX, px(4))
        end
        local tx = bx + BOX + px(32)
        local name = fit(f_item, it.name, x + W - px(M) - tx)
        local ty = cy + math.floor((BOX - ascent(f_item)) / 2) - px(4)
        local tw = draw(bb, tx, ty, f_item, name, it.done and GREY or BLACK)
        if it.done then
            hline(bb, tx - px(4), cy + math.floor(BOX / 2) + px(2), tw + px(8), px(4), GREY)
        end
        hline(bb, x + px(M), ry + ROW - px(12), W - 2 * px(M), px(2), HAIR)
        table.insert(self.hits, { x = x, y = ry, w = W, h = ROW, kind = "item", id = it.id })
    end

    if pages > 1 then
        local f = face("bold", 24)
        local s = string.format("PAGE %d OF %d  ·  SWIPE UP OR DOWN", page, pages)
        tracked(bb, x + math.floor((W - tracked_width(f, s, px(3))) / 2), bar_y - px(40), f, s, GREY, px(3))
    end

    -- Bottom bar: add, and clear ticked items when there are some.
    local has_done = open < #list
    local full_w = W - 2 * px(M)
    local add_w = has_done and math.floor((full_w - px(18)) * 0.6) or full_w
    self:button(bb, x + px(M), bar_y, add_w, BAR_H, "+  ADD ITEM", true, "add")
    if has_done then
        local cw = full_w - add_w - px(18)
        self:button(bb, x + px(M) + add_w + px(18), bar_y, cw, BAR_H, "CLEAR DONE", false, "clear")
    end

    self:footer(bb, x, y, self:syncOn() and self:syncText() or self:updatedText(), "THIS WEEK  ›")
end

--------------------------------------------------------------------------
-- The week: events kept on the Kindle. events = { { id, title, date = "YYYY-MM-DD", time = "HH:MM" | nil } }

local DAY = 86400

-- Noon (location time) of the day containing t, as a true-UTC epoch. Day arithmetic from noon
-- never slips a date across a daylight-saving change.
local function local_noon(t)
    t = t or now_utc()
    local d = loc_t(t)
    return t - (d.hour * 3600 + d.min * 60 + d.sec) + 12 * 3600
end
local function key_of(t) return loc_date("%Y-%m-%d", t) end
local function noon_of_key(key) -- "YYYY-MM-DD" -> that day's local noon, true UTC
    local y, m, d = key:match("^(%d+)-(%d+)-(%d+)$")
    return utc_epoch(tonumber(y), tonumber(m), tonumber(d), 12) - (utc_offset or KINDLE_OFFSET)
end

local WEEKDAYS = { -- index = os.date wday (1 = Sunday)
    { "sunday", "sun" }, { "monday", "mon" }, { "tuesday", "tues", "tue" }, { "wednesday", "wed" },
    { "thursday", "thurs", "thur", "thu" }, { "friday", "fri" }, { "saturday", "sat" },
}
local MONTH_NAMES = {
    jan = 1, january = 1, feb = 2, february = 2, mar = 3, march = 3, apr = 4, april = 4, may = 5,
    jun = 6, june = 6, jul = 7, july = 7, aug = 8, august = 8, sep = 9, sept = 9, september = 9,
    oct = 10, october = 10, nov = 11, november = 11, dec = 12, december = 12,
}

local function remove_span(s, a, b)
    -- also drop a joining word just before the span ("at 3pm", "on friday")
    local before = s:sub(1, a - 1)
    local lb = before:lower()
    for _i, w in ipairs({ " at ", " on ", " next " }) do
        if lb:sub(-#w) == w then before = before:sub(1, -#w) .. " "; break end
    end
    return before .. " " .. s:sub(b + 1)
end

-- "dentist fri 3pm" -> { title = "Dentist", date = "YYYY-MM-DD", time = "15:00" }
-- Missing day or time come back nil so the caller can ask.
local function parse_event(text, now)
    local noon = local_noon(now)
    local today_wd = loc_t(noon).wday
    local s = " " .. (text or "") .. " "
    local date, time

    local TIME = {
        { "%f[%w](%d%d?):(%d%d)%s*([ap])%.?m?%.?%f[%W]", "hm12" },
        { "%f[%w](%d%d?)%s*([ap])%.?m%.?%f[%W]", "h12" },
        { "%f[%w](%d%d?)([ap])%f[%W]", "h12" },
        { "%f[%w](%d%d?):(%d%d)%f[%W]", "hm24" },
        { "%f[%w]noon%f[%W]", "noon" },
        { "%f[%w]midnight%f[%W]", "midnight" },
    }
    for _i, p in ipairs(TIME) do
        local a, b, c1, c2, c3 = s:lower():find(p[1])
        if a then
            local h, m
            if p[2] == "hm12" then h, m = tonumber(c1), tonumber(c2); if h > 12 then h = nil else h = h % 12 + (c3 == "p" and 12 or 0) end
            elseif p[2] == "h12" then h, m = tonumber(c1), 0; if h > 12 or h < 1 then h = nil else h = h % 12 + (c2 == "p" and 12 or 0) end
            elseif p[2] == "hm24" then h, m = tonumber(c1), tonumber(c2); if h >= 1 and h <= 6 then h = h + 12 end
            elseif p[2] == "noon" then h, m = 12, 0
            else h, m = 0, 0 end
            if h and h <= 23 and m and m <= 59 then
                time = string.format("%02d:%02d", h, m)
                s = remove_span(s, a, b)
                break
            end
        end
    end

    local function use(a, b, t)
        date = key_of(t)
        s = remove_span(s, a, b)
    end
    for _i, w in ipairs({ { "today", 0 }, { "tonight", 0 }, { "tomorrow", 1 }, { "tmrw", 1 }, { "tmr", 1 } }) do
        local a, b = s:lower():find("%f[%a]" .. w[1] .. "%f[%A]")
        if a then use(a, b, noon + w[2] * DAY); break end
    end
    if not date then
        for wd, names in ipairs(WEEKDAYS) do
            for _j, name in ipairs(names) do
                local a, b = s:lower():find("%f[%a]" .. name .. "%f[%A]")
                if a then
                    local offset = (wd - today_wd) % 7
                    if s:lower():sub(math.max(1, a - 5), a - 1) == "next " and offset == 0 then offset = 7 end
                    use(a, b, noon + offset * DAY)
                    break
                end
            end
            if date then break end
        end
    end
    if not date then -- 12/31, dec 31, 31 dec
        local function try(y, m, d, a, b)
            if not (m and d and m >= 1 and m <= 12 and d >= 1 and d <= 31) then return end
            local t = utc_epoch(y, m, d, 12) - (utc_offset or KINDLE_OFFSET)
            if t < noon - 30 * DAY then t = utc_epoch(y + 1, m, d, 12) - (utc_offset or KINDLE_OFFSET) end
            use(a, b, t)
        end
        local year = loc_t(noon).year
        local a, b, m, d = s:find("%f[%d](%d%d?)/(%d%d?)%f[%D]")
        if a then try(year, tonumber(m), tonumber(d), a, b) end
        if not date then
            local a2, b2, mon, d2 = s:lower():find("%f[%a](%a+)%s+(%d%d?)%f[%D]")
            if a2 and MONTH_NAMES[mon] then try(year, MONTH_NAMES[mon], tonumber(d2), a2, b2) end
        end
        if not date then
            local a3, b3, d3, mon3 = s:lower():find("%f[%d](%d%d?)%s+(%a+)%f[%A]")
            if a3 and MONTH_NAMES[mon3] then try(year, MONTH_NAMES[mon3], tonumber(d3), a3, b3) end
        end
    end

    local title = trim(s:gsub("%s+", " ")):gsub("^[%s,%.%-]+", ""):gsub("[%s,%.%-]+$", "")
    title = title:gsub("^[Aa]t%s+", ""):gsub("%s+[Aa]t$", ""):gsub("^[Oo]n%s+", ""):gsub("%s+[Oo]n$", "")
    return { title = tidy(title), date = date, time = time }
end

local function time12(hhmm) return hhmm and hhmm12(hhmm) or nil end

function Fridge:events() return self:get("events", {}) end
function Fridge:saveEvents(ev) self:put("events", ev) end

local function event_order(a, b)
    if a.date ~= b.date then return a.date < b.date end
    if (a.time ~= nil) ~= (b.time ~= nil) then return a.time == nil end -- all-day first
    if a.time ~= b.time then return (a.time or "") < (b.time or "") end
    return a.id < b.id
end

function Fridge:eventsOn(key)
    local out = {}
    for _i, e in ipairs(self:events()) do if e.date == key then table.insert(out, e) end end
    table.sort(out, event_order)
    return out
end

function Fridge:findEvent(id)
    for _i, e in ipairs(self:events()) do if e.id == id then return e end end
end

function Fridge:addEvent(title, date, time)
    local ev = self:events()
    local id = self:newId()
    table.insert(ev, { id = id, title = title, date = date, time = time })
    self:saveEvents(ev)
    return id
end

function Fridge:updateEvent(id, fields)
    local ev = self:events()
    for _i, e in ipairs(ev) do
        if e.id == id then for k, v in pairs(fields) do e[k] = v end; e.time = fields.time end
    end
    self:saveEvents(ev)
end

function Fridge:removeEvent(id)
    local keep = {}
    for _i, e in ipairs(self:events()) do if e.id ~= id then table.insert(keep, e) end end
    self:saveEvents(keep)
end

-- Forget events more than two weeks old.
function Fridge:pruneEvents()
    local cutoff = key_of(local_noon() - 14 * DAY)
    local keep, dropped = {}, false
    for _i, e in ipairs(self:events()) do
        if e.date >= cutoff then table.insert(keep, e) else dropped = true end
    end
    if dropped then self:saveEvents(keep) end
end

function Fridge:weekDays()
    local noon = local_noon()
    local mi = (loc_t(noon).wday + 5) % 7 -- Monday = 0
    local today = key_of(noon)
    local days = {}
    for i = 0, 6 do
        local t = noon + (i - mi) * DAY
        local k = key_of(t)
        table.insert(days, { key = k, ts = t, today = k == today, past = k < today })
    end
    return days
end

local function day_label(key, now)
    local noon = local_noon(now)
    local t = noon_of_key(key)
    if key == key_of(noon) then return "Today · " .. loc_date("%a %d", t):gsub(" 0", " ") end
    if key == key_of(noon + DAY) then return "Tomorrow · " .. loc_date("%a %d", t):gsub(" 0", " ") end
    return (loc_date("%a %d %b", t):gsub(" 0", " "))
end

-- Text that parses back to the same event, for editing.
local function event_text(e)
    local noon = local_noon()
    local t = noon_of_key(e.date)
    local diff = math.floor((t - noon) / DAY + 0.5)
    local day
    if diff == 0 then day = "today" elseif diff == 1 then day = "tomorrow"
    elseif diff > 1 and diff < 7 then day = loc_date("%a", t):lower()
    else day = string.format("%d/%d", tonumber(loc_date("%m", t)), tonumber(loc_date("%d", t))) end
    local s = e.title .. " " .. day
    if e.time then
        local h, m = e.time:match("(%d+):(%d+)")
        h, m = tonumber(h), tonumber(m)
        s = s .. " " .. ((h % 12 == 0) and 12 or h % 12) .. (m > 0 and string.format(":%02d", m) or "") .. (h < 12 and "am" or "pm")
    end
    return s
end

--------------------------------------------------------------------------
-- Adding and editing events

function Fridge:closeDialog(dlg)
    UIManager:close(dlg)
    if self.dialog == dlg then self.dialog = nil end
end

-- Ask for whatever the typed text didn't say, then save.
function Fridge:completeEvent(p, done)
    if p.title == "" then return end
    if not p.date then return self:askDay(function(key) p.date = key; self:completeEvent(p, done) end) end
    if p.time == false then p.time = nil
    elseif not p.time then return self:askTime(function(t) p.time = t or false; self:completeEvent(p, done) end) end
    done(p)
end

function Fridge:askDay(cb)
    local ButtonDialog = require("ui/widget/buttondialog")
    local noon = local_noon()
    local rows, dlg = {}, nil
    for i = 0, 13, 2 do
        local row = {}
        for j = i, i + 1 do
            local key = key_of(noon + j * DAY)
            table.insert(row, { text = day_label(key), callback = function() self:closeDialog(dlg); cb(key) end })
        end
        table.insert(rows, row)
    end
    table.insert(rows, { { text = _("Cancel"), callback = function() self:closeDialog(dlg); self:redraw("full") end } })
    dlg = ButtonDialog:new{ title = _("Which day?"), title_align = "center", buttons = rows }
    self.dialog = dlg
    UIManager:show(dlg)
end

function Fridge:askTime(cb)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local function pick(t) return function() self:closeDialog(dlg); cb(t) end end
    dlg = ButtonDialog:new{
        title = _("What time?"), title_align = "center",
        buttons = {
            { { text = _("All day"), callback = pick(nil) } },
            { { text = "9:00 AM", callback = pick("09:00") }, { text = _("Noon"), callback = pick("12:00") } },
            { { text = "6:00 PM", callback = pick("18:00") }, { text = _("Pick a time…"), callback = function()
                self:closeDialog(dlg)
                local DateTimeWidget = require("ui/widget/datetimewidget")
                local h = (loc_t().hour + 1) % 24
                local w
                w = DateTimeWidget:new{
                    hour = h, min = 0, ok_text = _("Set time"), title_text = _("Pick a time"),
                    callback = function(t) self.dialog = nil; cb(string.format("%02d:%02d", t.hour, t.min)) end,
                }
                self.dialog = w
                UIManager:show(w)
            end } },
            { { text = _("Cancel"), callback = function() self:closeDialog(dlg); self:redraw("full") end } },
        },
    }
    self.dialog = dlg
    UIManager:show(dlg)
end

function Fridge:saved(p)
    local week = self:weekDays()
    if p.date < week[1].key or p.date > week[7].key then
        UIManager:show(InfoMessage:new{
            text = T(_("Added for %1. It shows up when that week comes."), day_label(p.date)), timeout = 3,
        })
    end
    self:redraw("full")
end

function Fridge:openAddEvent(preset_day)
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = preset_day and T(_("Add to %1"), day_label(preset_day)) or _("Add to the week"),
        input_hint = preset_day and _("dentist 3pm") or _("dentist fri 3pm"),
        description = preset_day and _("Type what, and a time if you like.")
            or _("Type what, and a day and time if you like: \"gym tomorrow 7am\"."),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() self:closeDialog(dlg); self:redraw("full") end },
            { text = _("Add"), id = "add", is_enter_default = true, callback = function()
                local p = parse_event(dlg:getInputText())
                self:closeDialog(dlg)
                if preset_day and not p.date then p.date = preset_day end
                self:completeEvent(p, function(q)
                    self:addEvent(q.title, q.date, q.time)
                    self:saved(q)
                end)
            end },
        } },
    }
    self.dialog = dlg
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function Fridge:openEditEvent(id)
    local e = self:findEvent(id)
    if not e then return end
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Edit event"),
        input = event_text(e),
        description = _("Change the words, day or time."),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() self:closeDialog(dlg); self:redraw("full") end },
            { text = _("Save"), id = "save", is_enter_default = true, callback = function()
                local p = parse_event(dlg:getInputText())
                self:closeDialog(dlg)
                if not p.date then p.date = e.date end
                if not p.time then p.time = false end -- no time typed: all day
                self:completeEvent(p, function(q)
                    self:updateEvent(id, { title = q.title, date = q.date, time = q.time })
                    self:saved(q)
                end)
            end },
        } },
    }
    self.dialog = dlg
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function Fridge:openEventMenu(id)
    local e = self:findEvent(id)
    if not e then return end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local when = day_label(e.date) .. (e.time and ("  ·  " .. time12(e.time)) or "  ·  All day")
    dlg = ButtonDialog:new{
        title = e.title .. "\n" .. when, title_align = "center",
        buttons = {
            { { text = _("Edit"), callback = function() self:closeDialog(dlg); self:openEditEvent(id) end } },
            { { text = _("Delete"), callback = function() self:closeDialog(dlg); self:removeEvent(id); self:redraw("full") end } },
            { { text = _("Cancel"), callback = function() self:closeDialog(dlg); self:redraw("ui") end } },
        },
    }
    self.dialog = dlg
    UIManager:show(dlg)
end

--------------------------------------------------------------------------
-- Painting the week

-- Size steps, tried largest first until the week fits.
local WEEK_TIERS = {
    { line = 60, title = 38, time = 27, min_day = 106, empty = 76, past = 58, pad = 18 },
    { line = 52, title = 34, time = 25, min_day = 94, empty = 66, past = 52, pad = 14 },
    { line = 46, title = 30, time = 23, min_day = 82, empty = 58, past = 46, pad = 10 },
}

function Fridge:weekLayout(days, avail)
    local function plan(tier, cap)
        local total, rows = 0, {}
        for _i, d in ipairs(days) do
            local ev = self:eventsOn(d.key)
            local shown, more = #ev, 0
            if cap and shown > cap then shown, more = cap, #ev - cap end
            local h
            if d.past then h = px(tier.past)
            elseif #ev == 0 then h = px(d.today and tier.min_day or tier.empty)
            else h = math.max(px(tier.min_day), 2 * px(tier.pad) + (shown + (more > 0 and 1 or 0)) * px(tier.line)) end
            table.insert(rows, { day = d, events = ev, shown = shown, more = more, h = h })
            total = total + h
        end
        return rows, total
    end
    for _i, tier in ipairs(WEEK_TIERS) do
        local rows, total = plan(tier)
        if total <= avail then return rows, tier end
    end
    local tier = WEEK_TIERS[#WEEK_TIERS]
    for cap = 4, 1, -1 do
        local rows, total = plan(tier, cap)
        if total <= avail or cap == 1 then return rows, tier end
    end
end

function Fridge:weekTeaser()
    return "WEATHER  ›"
end

function Fridge:paintWeek(bb, x, y)
    self.hits = {}
    local days = self:weekDays()
    local upcoming = 0
    for _i, d in ipairs(days) do if not d.past then upcoming = upcoming + #self:eventsOn(d.key) end end
    self:header(bb, x, y, "THIS WEEK", tostring(upcoming))

    local first, last = days[1].ts, days[7].ts
    local range = (loc_date("%d %b", first):gsub("^0", "") .. " – " .. loc_date("%d %b", last):gsub("^0", "")):upper()
    local w = self:get("weather")
    if w and w.temp then range = range .. "   ·   " .. deg(w.temp) .. "C " .. (weather_info(w.code, w.is_day == false)):upper() end
    tracked(bb, x + px(M), y + px(238), face("medium", 25), range, GREY, px(2.5))
    hline(bb, x + px(M), y + px(300), W - 2 * px(M), px(5))

    local FOOT = y + H - px(96)
    local BAR_H = px(86)
    local bar_y = FOOT - px(26) - BAR_H
    local top = y + px(318)
    local rows, tier = self:weekLayout(days, bar_y - px(18) - top)

    local DB = px(150)                 -- date block width
    local ex = x + px(M) + DB + px(26) -- events column
    local TW = px(150)                 -- time column width
    local f_title, f_time = face("semi", tier.title), face("medium", tier.time)
    local f_wd = face("bold", 21)
    local yy = top
    for ri, r in ipairs(rows) do
        local d, h = r.day, r.h
        local bx = x + px(M)
        if d.past then
            local f = face("bold", 21)
            local lbl = (loc_date("%a", d.ts) .. " " .. loc_date("%d", d.ts):gsub("^0", "")):upper()
            local fy = yy + math.floor((h - ascent(f)) / 2) - px(2)
            tracked(bb, bx + px(6), fy, f, lbl, GREY, px(3))
            local names = {}
            for _i, e in ipairs(r.events) do table.insert(names, e.title) end
            local s = #names > 0 and table.concat(names, "  ·  ") or "—"
            local fl = face("light", tier.time + 2)
            draw(bb, ex, yy + math.floor((h - ascent(fl)) / 2) - px(2), fl, fit(fl, s, x + W - px(M) - ex), GREY)
        else
            local fg = d.today and WHITE or BLACK
            if d.today then bb:paintRect(bx, yy + px(6), DB, h - px(12), BLACK) end
            local wd = d.today and "TODAY" or loc_date("%a", d.ts):upper()
            local num = loc_date("%d", d.ts):gsub("^0", "")
            -- Stack weekday over a big number when the row is tall enough to keep it big; otherwise one
            -- line, "29 TUE", like the slim free days. Never a shrunken number, never into the next row.
            local function cap(size) return RenderText:sizeUtf8Text(0, 1e6, face("anton", size), num, true, false).y_top end
            local stacked
            for size = 66, 54, -2 do
                if cap(size) + px(30) + 2 * px(tier.pad) <= h then stacked = size; break end
            end
            if stacked then
                tracked(bb, bx + px(16), yy + px(tier.pad) + px(2), f_wd, wd, fg, px(4))
                RenderText:renderUtf8Text(bb, bx + px(14), yy + px(tier.pad) + px(30) + cap(stacked),
                    face("anton", stacked), num, true, false, fg)
            else
                local size = 44
                while size > 28 and cap(size) > h - px(16) do size = size - 2 end
                local base = yy + math.floor((h + cap(size)) / 2)
                local nw = RenderText:renderUtf8Text(bb, bx + px(14), base, face("anton", size), num, true, false, fg)
                local lt = base - math.floor(cap(size) / 2) - math.floor(ascent(f_wd) * 0.62)
                tracked(bb, bx + px(14) + nw + px(10), lt, f_wd, wd, fg, px(4))
            end
            table.insert(self.hits, { x = bx, y = yy, w = DB, h = h, kind = "day", key = d.key })

            if #r.events == 0 then
                local fl = face("light", tier.time + 4)
                draw(bb, ex, yy + math.floor((h - ascent(fl)) / 2) - px(2), fl, "Free", GREY)
                table.insert(self.hits, { x = ex, y = yy, w = x + W - ex, h = h, kind = "day", key = d.key })
            else
                local n = r.shown + (r.more > 0 and 1 or 0)
                local ly = yy + math.floor((h - n * px(tier.line)) / 2)
                for i = 1, r.shown do
                    local e = r.events[i]
                    local by = ly + (i - 1) * px(tier.line)
                    local tt = e.time and time12(e.time) or "ALL DAY"
                    local ft = e.time and f_time or face("bold", tier.time - 5)
                    draw(bb, ex, by + math.floor((px(tier.line) - ascent(ft)) / 2) - px(2), ft, tt, GREY)
                    local tx = ex + TW
                    draw(bb, tx, by + math.floor((px(tier.line) - ascent(f_title)) / 2) - px(4), f_title,
                        fit(f_title, e.title, x + W - px(M) - tx), BLACK)
                    table.insert(self.hits, { x = ex, y = by, w = x + W - ex, h = px(tier.line), kind = "event", id = e.id })
                end
                if r.more > 0 then
                    local by = ly + r.shown * px(tier.line)
                    local fm = face("bold", tier.time - 2)
                    tracked(bb, ex + TW, by + math.floor((px(tier.line) - ascent(fm)) / 2), fm,
                        "+" .. r.more .. " MORE", GREY, px(3))
                    table.insert(self.hits, { x = ex, y = by, w = x + W - ex, h = px(tier.line), kind = "day", key = d.key })
                end
            end
        end
        if ri < #rows and not d.today and not rows[ri + 1].day.today then
            hline(bb, x + px(M), yy + h - px(1), W - 2 * px(M), px(2), HAIR)
        end
        yy = yy + h
    end

    self:button(bb, x + px(M), bar_y, W - 2 * px(M), BAR_H, "+  ADD EVENT", true, "addevent")
    self:footer(bb, x, y, self:updatedText(), self:weekTeaser())
end

-- The TODAY card on the weather page.
function Fridge:paintToday(bb, x, y, top, bottom)
    local today = key_of(local_noon())
    local ev = self:eventsOn(today)
    tab(bb, x + px(M), top, "TODAY")
    local line = px(46)
    local ly = top + px(50)
    local f_title, f_time = face("semi", 34), face("medium", 26)
    local TW = px(150)
    if #ev == 0 then
        local fl = face("light", 32)
        draw(bb, x + px(M), ly + px(4), fl, "Nothing planned today", GREY)
        local tom = self:eventsOn(key_of(local_noon() + DAY))
        if #tom > 0 then
            local e = tom[1]
            local s = "Tomorrow:  " .. (e.time and (time12(e.time) .. "  ") or "") .. e.title
            draw(bb, x + px(M), ly + line + px(4), fl, fit(fl, s, W - 2 * px(M)), GREY)
        end
    else
        local max_lines = math.max(1, math.floor((bottom - ly) / line))
        local shown = math.min(#ev, max_lines)
        if #ev > max_lines then shown = max_lines - 1 end
        for i = 1, shown do
            local e = ev[i]
            local by = ly + (i - 1) * line
            draw(bb, x + px(M), by + px(10), e.time and f_time or face("bold", 21), e.time and time12(e.time) or "ALL DAY", GREY)
            draw(bb, x + px(M) + TW, by + px(4), f_title, fit(f_title, e.title, W - 2 * px(M) - TW))
        end
        if #ev > shown then
            local fm = face("bold", 22)
            tracked(bb, x + px(M) + TW, ly + shown * line + px(10), fm, "+" .. (#ev - shown) .. " MORE  ·  SWIPE TO THIS WEEK", GREY, px(3))
        end
    end
    table.insert(self.hits, { x = x, y = top, w = W, h = bottom - top, kind = "today" })
end

Fridge.parse_event = parse_event
Fridge.event_text = event_text
Fridge.key_of = key_of
Fridge.pokedex = pokedex
Fridge.PK_DIR = PK_DIR
Fridge.ANIM_FRAMES = ANIM_FRAMES
Fridge.TODOIST_URL = TODOIST_URL
Fridge.set_units_f = function(v) UNIT_F = v end
Fridge.SET_CITY = SET_CITY
Fridge.local_noon = local_noon

-- Exposed for tests.
Fridge.https_get = https_get
Fridge.OTA_WARNING = OTA_WARNING
Fridge.http_date_utc = http_date_utc
Fridge.utc_epoch = utc_epoch
Fridge.loc_date = loc_date
Fridge.now_utc = now_utc

return Fridge
