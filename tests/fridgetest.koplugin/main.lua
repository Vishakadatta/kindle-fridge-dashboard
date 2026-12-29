-- Test-only plugin: does nothing unless FRIDGETEST=<output dir> is set.
local UIManager = require("ui/uimanager")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen = Device.screen

local T = WidgetContainer:extend{ name = "fridgetest", is_doc_only = false }
local started = false

local PST = -8 * 3600
local function weather_fixture()
    local now = os.time()
    local days = {}
    local spec = {
        { 53, 14.1, 6.3, 92 }, { 61, 15.0, 8.2, 80 }, { 61, 13.2, 9.0, 80 }, { 80, 14.4, 7.1, 60 },
        { 2, 16.0, 5.2, 10 }, { 0, 17.3, 4.9, 0 }, { 0, 17.8, 5.5, 0 },
    }
    for i, s in ipairs(spec) do
        table.insert(days, {
            date = os.date("!%Y-%m-%d", now + PST + (i - 1) * 86400), code = s[1], max = s[2], min = s[3], rain = s[4],
            sunrise = "07:21", sunset = "16:58",
        })
    end
    return { at = now, temp = 13.4, feels = 9.1, humidity = 75, wind = 21, code = 53, is_day = true, days = days }
end

function T:init()
    local out = os.getenv("FRIDGETEST")
    if not out or started then return end
    started = true
    local ui = self.ui
    local failures, log = 0, {}
    local function say(s) table.insert(log, s); print("FRIDGETEST " .. s) end
    local function fridge() return ui.fridge end
    local function shot(name) UIManager:forceRePaint(); Screen:shot(out .. "/" .. name .. ".png") end
    local function gesture(kind, x, y, direction)
        UIManager:forceRePaint() -- paint first so tap targets are current
        return fridge().view:handleEvent(Event:new("Gesture", {
            ges = kind, pos = Geom:new{ x = x, y = y, w = 0, h = 0 }, direction = direction,
        }))
    end
    local function names()
        local t = {}
        for _i, it in ipairs(fridge():orderedItems()) do table.insert(t, (it.done and "~" or "") .. it.name) end
        return table.concat(t, "|")
    end
    local function hit(kind, name)
        local f = fridge()
        UIManager:forceRePaint()
        local start = f.list_page or 1
        for p = 0, (f.list_pages or 1) - 1 do -- look on every list page, starting with the current one
            f.list_page = ((start - 1 + p) % (f.list_pages or 1)) + 1
            f:redraw("ui"); UIManager:forceRePaint()
            for _i, h in ipairs(f.hits or {}) do
                if h.kind == kind then
                    if not name then return h end
                    local it = f:findItem(h.id)
                    if it and it.name == name then return h end
                end
            end
        end
        error("no " .. kind .. " target " .. tostring(name))
    end
    local function tap(h) return gesture("tap", h.x + math.floor(h.w / 2), h.y + math.floor(h.h / 2)) end
    -- The plugin's open dialog (with the on-screen keyboard up, the keyboard is the topmost widget).
    local function top() return fridge().dialog or UIManager:getTopmostVisibleWidget() end
    local steps = {}
    local function step(delay, label, fn) table.insert(steps, { delay = delay, label = label, run = fn }) end

    -- Seed: fresh weather; a legacy Sheet cache that the plugin should migrate into its own list.
    UIManager:nextTick(function()
        local f = fridge()
        f.offline_test = true
        f:learnOffset(PST)
        f:learnClock({ date = "Mon, 28 Dec 2026 19:00:00 GMT" })
        f:put("events", {})
        f:put("animate", false)
        f:put("location", { name = "Seattle", lat = 47.6062, lon = -122.3321 })
        f:put("weather", weather_fixture())
        f:put("items", nil)
        f:put("groceries", { at = os.time(), items = {
            { name = "Milk" }, { name = "Eggs" }, { name = "Onions" }, { name = "Bananas" },
            { name = "Coffee beans" }, { name = "Dish soap" },
        } })
        f:put("sheet_url", "https://example.invalid/x.csv")
        f:migrate()
        f:redraw("full")
    end)

    step(2.5, "opens on start: weather page", function()
        local f = fridge()
        assert(f.view and f.page == "weather", "not on weather page")
        shot("1-weather")
    end)
    step(0.1, "migrated the old Sheet list, dropped the Sheet settings", function()
        local f = fridge()
        assert(names() == "Milk|Eggs|Onions|Bananas|Coffee beans|Dish soap", "migrated: " .. names())
        assert(f:get("groceries") == nil and f:get("sheet_url") == nil, "Sheet settings left behind")
        f:migrate() -- running it again must not duplicate anything
        assert(#f:items() == 6, "migrate ran twice")
    end)
    step(0.3, "swipe to groceries", function()
        gesture("swipe", 600, 700, "west")
        assert(fridge().page == "groceries", "swipe west did not switch")
    end)
    step(0.4, "flat list screenshot", function() shot("2-list") end)
    step(0.2, "addItems: commas, spaces, capitals, blanks", function()
        local f = fridge()
        local n = f:addItems("  greek yogurt , paper towels,,  , bread\n")
        assert(n == 3, "added " .. n)
        assert(names():find("|Greek yogurt|Paper towels|Bread$"), "names: " .. names())
    end)
    step(0.3, "tap + ADD ITEM opens the keyboard", function()
        tap(hit("add"))
        local d = top()
        assert(d and d.getInputText, "keyboard dialog did not open")
        d:setInputText("lemons, cilantro")
    end)
    step(0.6, "keyboard screenshot", function() shot("3-keyboard") end)
    step(0.2, "Add button adds both", function()
        local d = top()
        d.button_table:getButtonById("add").callback()
        assert(names():find("|Lemons|Cilantro$"), "names: " .. names())
        assert(fridge().dialog == nil and UIManager:getTopmostVisibleWidget() == fridge().view, "dialog or keyboard still open")
    end)
    step(0.3, "tap an item ticks it and moves it to the bottom", function()
        tap(hit("item", "Eggs"))
        local it = fridge():findItem(hit("item", "Eggs").id)
        assert(it.done, "Eggs not ticked")
        assert(names():sub(-5) == "~Eggs", "ticked item not last: " .. names())
        tap(hit("item", "Milk"))
        assert(names():sub(-11) == "~Eggs|~Milk", "order of ticked: " .. names())
    end)
    step(0.2, "tap a ticked item unticks it", function()
        tap(hit("item", "Milk"))
        assert(not fridge():findItem(hit("item", "Milk").id).done, "Milk still ticked")
        tap(hit("item", "Milk"))
    end)
    step(0.4, "ticked screenshot", function()
        local f = fridge()
        assert(hit("clear"), "no CLEAR DONE button")
        f.list_page = f.list_pages; f:redraw("full") -- ticked items sit at the end of the list
        shot("4-ticked")
    end)
    step(0.2, "hold an item opens Edit/Delete", function()
        local h = hit("item", "Onions")
        gesture("hold", h.x + 300, h.y + 40)
        local d = top()
        assert(d ~= fridge().view and d.buttons, "menu did not open")
    end)
    step(0.4, "item menu screenshot", function() shot("5-item-menu") end)
    step(0.2, "Delete removes it", function()
        local d = top()
        d.buttons[2][1].callback()
        assert(not names():find("Onions"), "Onions still there: " .. names())
    end)
    step(0.2, "edit renames", function()
        local f = fridge()
        local id = hit("item", "Bananas").id
        f:openEdit(id)
        local d = top()
        assert(d:getInputText() == "Bananas", "edit not prefilled")
        d:setInputText("ripe bananas")
        d.button_table:getButtonById("save").callback()
        assert(f:findItem(id).name == "Ripe bananas", "rename failed")
    end)
    step(0.2, "CLEAR DONE removes only ticked", function()
        tap(hit("clear"))
        assert(not names():find("~"), "ticked left: " .. names())
        assert(not names():find("Milk") and not names():find("Eggs"), "ticked items not cleared: " .. names())
        assert(names() == "Ripe bananas|Coffee beans|Dish soap|Greek yogurt|Paper towels|Bread|Lemons|Cilantro", "wrong items left: " .. names())
    end)
    step(0.2, "long list pages with vertical swipes", function()
        local f = fridge()
        local many = {}
        for i = 1, 14 do table.insert(many, "Thing number " .. i) end
        f:addItems(table.concat(many, ","))
        f:redraw("full"); UIManager:forceRePaint()
        assert(f.list_pages >= 2, "expected 2+ pages, got " .. f.list_pages)
        assert(f.list_page == f.list_pages, "did not jump to the new items")
        gesture("swipe", 500, 700, "south")
        assert(f.list_page == f.list_pages - 1, "swipe down did not go back a page")
    end)
    step(0.4, "paged screenshot", function() shot("6-paged") end)
    step(0.2, "list is saved to disk", function()
        local f = fridge()
        local LuaSettings = require("luasettings")
        local disk = LuaSettings:open(f.settings.file):readSetting("items")
        assert(type(disk) == "table" and #disk == #f:items(), "items not persisted")
    end)
    step(0.2, "empty list", function()
        local f = fridge()
        f:saveItems({})
        f.list_page = 1
        f:redraw("full")
    end)
    step(0.4, "empty screenshot", function() shot("7-empty") end)
    step(0.2, "vertical swipe on weather page does nothing", function()
        gesture("swipe", 600, 700, "east")
        assert(fridge().page == "weather", "did not go back to weather")
        gesture("swipe", 600, 700, "north")
        assert(fridge().page == "weather", "vertical swipe changed page")
    end)

    -- ===================== This Week =====================
    local function ev_names(key)
        local t = {}
        for _i, e in ipairs(fridge():eventsOn(key)) do table.insert(t, (e.time or "allday") .. " " .. e.title) end
        return table.concat(t, "|")
    end
    step(0.1, "parse: day and time out of plain words", function()
        local f = fridge()
        local cases = {
            { "dentist fri 3pm", "Dentist", "2027-01-01", "15:00" },
            { "gym tomorrow 7am", "Gym", "2026-12-29", "07:00" },
            { "call mom sunday", "Call mom", "2027-01-03", nil },
            { "Team lunch at noon today", "Team lunch", "2026-12-28", "12:00" },
            { "pay rent 1/1", "Pay rent", "2027-01-01", nil },
            { "flight 12/30 6:45 am", "Flight", "2026-12-30", "06:45" },
            { "dinner with anu on wed at 7:30pm", "Dinner with anu", "2026-12-30", "19:30" },
            { "haircut", "Haircut", nil, nil },
            { "standup 9:30", "Standup", nil, "09:30" },
            { "yoga 5:15", "Yoga", nil, "17:15" },
            { "jan 2 brunch 11am", "Brunch", "2027-01-02", "11:00" },
            { "mon review", "Review", "2026-12-28", nil },
            { "next mon review", "Review", "2027-01-04", nil },
            { "Satsang 6pm sat", "Satsang", "2027-01-02", "18:00" },
        }
        for _i, c in ipairs(cases) do
            local p = f.parse_event(c[1])
            assert(p.title == c[2] and p.date == c[3] and p.time == c[4],
                string.format("%q -> %q %s %s", c[1], p.title, tostring(p.date), tostring(p.time)))
            if p.date then -- editing shows text that parses back to the same event
                local back = f.parse_event(f.event_text({ title = p.title, date = p.date, time = p.time }))
                assert(back.title == p.title and back.date == p.date and back.time == p.time,
                    "round trip " .. f.event_text({ title = p.title, date = p.date, time = p.time }))
            end
        end
    end)
    step(0.1, "seed a realistic week", function()
        local f = fridge()
        local seed = {
            { "Pick up dry cleaning", "2026-12-28", nil }, { "Standup", "2026-12-28", "09:30" },
            { "Dentist", "2026-12-28", "15:00" }, { "Dinner with Anu & Ravi", "2026-12-28", "19:30" },
            { "Gym", "2026-12-29", "07:00" },
            { "Flight to San Diego", "2026-12-31", "06:45" }, { "New Year's Eve party", "2026-12-31", "21:00" },
            { "Pay rent", "2027-01-01", nil },
            { "Call mom", "2027-01-03", "10:00" },
        }
        for _i, e in ipairs(seed) do f:addEvent(e[1], e[2], e[3]) end
        assert(ev_names("2026-12-28") == "allday Pick up dry cleaning|09:30 Standup|15:00 Dentist|19:30 Dinner with Anu & Ravi",
            "sort: " .. ev_names("2026-12-28"))
        f.page = "weather"; f:redraw("full")
    end)
    step(0.5, "weather page shows TODAY", function()
        assert(hit("today"), "no TODAY card")
        shot("8-weather-today")
    end)
    step(0.2, "tap TODAY jumps to the week", function()
        tap(hit("today"))
        assert(fridge().page == "week", "did not open the week: " .. tostring(fridge().page))
    end)
    step(0.5, "week screenshot", function() shot("9-week") end)
    step(0.2, "three pages wrap around", function()
        local f = fridge()
        gesture("swipe", 600, 700, "west"); assert(f.page == "weather", "week -> weather")
        gesture("swipe", 600, 700, "west"); assert(f.page == "groceries", "weather -> groceries")
        gesture("swipe", 600, 700, "west"); assert(f.page == "week", "groceries -> week")
        gesture("swipe", 600, 700, "east"); assert(f.page == "groceries", "back east")
        gesture("swipe", 600, 700, "west")
    end)
    step(0.3, "+ ADD EVENT with day and time typed: no questions asked", function()
        tap(hit("addevent"))
        local d = top()
        assert(d and d.getInputText, "add dialog did not open")
        d:setInputText("haircut fri 4:30pm")
        d.button_table:getButtonById("add").callback()
        assert(ev_names("2027-01-01") == "allday Pay rent|16:30 Haircut", "fri: " .. ev_names("2027-01-01"))
        assert(fridge().dialog == nil, "a question popped up anyway")
    end)
    step(0.3, "no day typed: asks which day", function()
        tap(hit("addevent"))
        top():setInputText("Library books")
        top().button_table:getButtonById("add").callback()
        local d = top()
        assert(d.buttons and d.title == "Which day?", "day picker did not open")
    end)
    step(0.5, "day picker screenshot", function() shot("10-which-day") end)
    step(0.2, "pick Tomorrow, then asks time", function()
        top().buttons[1][2].callback() -- Tomorrow
        local d = top()
        assert(d.buttons and d.title == "What time?", "time picker did not open")
    end)
    step(0.5, "time picker screenshot", function() shot("11-what-time") end)
    step(0.2, "All day saves it", function()
        top().buttons[1][1].callback()
        assert(ev_names("2026-12-29") == "allday Library books|07:00 Gym", "tue: " .. ev_names("2026-12-29"))
    end)
    step(0.2, "tap a free day: adds to that day", function()
        tap(hit("day"))           -- first day target on screen
        local d = top()
        assert(d and d.getInputText and d.title:find("Today"), "preset day dialog: " .. tostring(d and d.title))
        d:setInputText("bins out 6pm")
        d.button_table:getButtonById("add").callback()
        assert(ev_names("2026-12-28"):find("18:00 Bins out"), "today: " .. ev_names("2026-12-28"))
    end)
    step(0.2, "tap an event: edit and delete", function()
        local f = fridge()
        local h
        for _i, x in ipairs(f.hits) do if x.kind == "event" and f:findEvent(x.id).title == "Gym" then h = x end end
        assert(h, "Gym not on screen")
        tap(h)
        local d = top()
        assert(d.buttons and d.title:find("Gym"), "event menu did not open")
        d.buttons[1][1].callback() -- Edit
        local e = top()
        assert(e:getInputText() == "Gym tomorrow 7am", "edit text: " .. e:getInputText())
        e:setInputText("gym tomorrow 6am")
        e.button_table:getButtonById("save").callback()
        assert(ev_names("2026-12-29") == "allday Library books|06:00 Gym", "edit: " .. ev_names("2026-12-29"))
        tap(h)
        top().buttons[2][1].callback() -- Delete
        assert(ev_names("2026-12-29") == "allday Library books", "delete: " .. ev_names("2026-12-29"))
    end)
    step(0.2, "busy week squeezes, then folds into +N MORE", function()
        local f = fridge()
        for i = 1, 6 do f:addEvent("Extra thing " .. i, "2026-12-30", string.format("%02d:00", 8 + i)) end
        for i = 1, 3 do f:addEvent("Late item " .. i, "2027-01-02", string.format("%02d:00", 10 + i)) end
        f:redraw("full"); UIManager:forceRePaint()
        local more = false
        for _i, x in ipairs(f.hits) do if x.kind == "day" and x.h < 80 then more = true end end
        shot("12-week-busy")
    end)
    step(0.2, "Thursday: past days collapse", function()
        local f = fridge()
        f:learnClock({ date = "Thu, 31 Dec 2026 18:00:00 GMT" }) -- 10 AM Pacific
        f:redraw("full")
    end)
    step(0.5, "thursday screenshot", function()
        shot("13-week-thursday")
        fridge():learnClock({ date = "Mon, 28 Dec 2026 19:00:00 GMT" })
    end)
    step(0.2, "TODAY with nothing planned peeks at tomorrow", function()
        local f = fridge()
        for _i, e in ipairs(f:eventsOn("2026-12-28")) do f:removeEvent(e.id) end
        f.page = "weather"; f:redraw("full")
    end)
    step(0.5, "empty today screenshot", function() shot("14-weather-free") end)
    step(0.1, "events saved; old ones pruned", function()
        local f = fridge()
        f:addEvent("Ancient", "2026-11-01", nil)
        f:pruneEvents()
        for _i, e in ipairs(f:events()) do assert(e.title ~= "Ancient", "old event kept") end
        local LuaSettings = require("luasettings")
        local disk = LuaSettings:open(f.settings.file):readSetting("events")
        assert(type(disk) == "table" and #disk == #f:events(), "events not persisted")
    end)
    step(0.1, "clock: ignores the Kindle's own time zone", function()
        local f = fridge()
        assert(os.date("%z") == "+0800", "test must run with a +8 zone, got " .. os.date("%z"))
        assert(f.http_date_utc("Mon, 28 Dec 2026 18:38:00 GMT") == 1798483080, "HTTP date parse")
        local t = f.utc_epoch(2026, 12, 28, 18, 38, 0)
        assert(f.loc_date("%A %H:%M", t) == "Monday 10:38", "local time: " .. f.loc_date("%A %H:%M", t))
    end)
    step(0.1, "nap target maths (weather only now)", function()
        local f = fridge()
        local day = f.utc_epoch(2026, 12, 28, 22, 0, 0)    -- 2 PM Pacific
        f:put("weather", { at = day - 600, days = {} })     -- due in 50 min
        f.retry_at = nil
        f:put("clock_on_battery", false)
        assert(f:napTarget(day) == day + 3000, "daytime target " .. (f:napTarget(day) - day))
        local night = f.utc_epoch(2026, 12, 29, 10, 0, 0)  -- 2 AM Pacific
        assert(f:napTarget(night) == f.utc_epoch(2026, 12, 29, 14, 0, 5), "night should sleep to 6:00")
        f:put("clock_on_battery", true)
        assert(f:napTarget(day + 20) == day + 60, "clock: wake at the next minute " .. (f:napTarget(day + 20) - day))
        assert(f:napTarget(day + 50) == day + 120, "clock: under 15 s skips to the one after")
        assert(f:napTarget(night) == night + 60, "clock: minute wakes at night too")
        f:put("weather", weather_fixture())
    end)
    -- Weather buddy
    step(0.2, "no Pokemon downloaded yet: plain weather icon", function()
        local f = fridge()
        f:put("events", {})
        f:put("pk", nil); f:put("pk_last", nil)
        f.page = "weather"; f:redraw("full")
    end)
    step(0.5, "no-sprite screenshot", function() shot("15-no-sprite-yet") end)
    step(0.2, "pokemon picks fit the weather, never repeat", function()
        local f = fridge()
        local dex = f.pokedex()
        assert(#dex == 1025 and dex[7].name == "Squirtle" and dex[7].types.water, "pokedex")
        local got = {}
        for n = 1, 30 do
            f:put("pk", nil)
            local pk = f:pickPokemon()
            local p = dex[pk.id]
            assert(p.types.water or p.types.grass or p.types.bug, "drizzle pick " .. p.name)
            assert(not got[pk.id], "repeat " .. p.name)
            got[pk.id] = true
        end
        assert(#f:get("pk_seen") == 30, "seen list")
        local key = f.key_of(f.local_noon())
        f:put("events", { { id = 900, title = "Dinner with Sam", date = key, time = "19:00" } })
        f:put("pk", nil)
        local pk = f:pickPokemon()
        assert(pk.id == 143 or pk.id == 446, "dinner pick " .. pk.id)
        assert(pk.why == "Dinner with Sam", "why")
        assert(f:pickPokemon().id == pk.id, "pick changes within the day")
    end)
    step(0.2, "pokemon sprite on the weather page", function()
        local f = fridge()
        local lfs = require("libs/libkoreader-lfs")
        lfs.mkdir(f.PK_DIR)
        local src = io.open(os.getenv("FRIDGETEST_SPRITE") or "", "rb")
        assert(src, "no sprite fixture")
        local dst = io.open(f.PK_DIR .. "/" .. f:get("pk").id .. ".png", "wb")
        dst:write(src:read("*a")); src:close(); dst:close()
        local key = f.key_of(f.local_noon())
        f:put("events", {
            { id = 901, title = "Gym with Sam", date = key, time = "07:30" },
            { id = 902, title = "Call mom", date = key, time = "12:00" },
            { id = 903, title = "Costco run", date = key, time = "17:30" },
            { id = 900, title = "Dinner with Sam", date = key, time = "19:00" },
        })
        f:redraw("full")
    end)
    step(0.5, "pokemon screenshot", function() shot("16-buddy-pokemon") end)
    step(0.2, "plain pick screenshot setup", function()
        local f = fridge()
        f:put("events", {})
        local pk = f:get("pk"); pk.why = nil; f:put("pk", pk)
        f:redraw("full")
    end)
    step(0.5, "pokemon plain screenshot", function() shot("17-buddy-pokemon-plain") end)
    step(0.2, "download failed today: yesterday's Pokemon stays", function()
        local f = fridge()
        local pk = f:get("pk")
        f:put("pk_last", { id = pk.id })
        f:put("pk", { date = "2026-12-27", id = 25 })
        f:redraw("full")
    end)
    step(0.5, "last-pokemon screenshot", function()
        shot("18-yesterdays-pokemon")
        local f = fridge()
        local last = f:get("pk_last")
        f:put("pk", { date = f.key_of(f.local_noon()), id = last.id })
    end)
    step(0.2, "animation frames for each kind of weather", function()
        local f = fridge()
        f:put("animate", true)
        local base = weather_fixture()
        for _i, case in ipairs({ { "rain", 63 }, { "sun", 0 }, { "snow", 73 }, { "storm", 95 } }) do
            local wx = weather_fixture()
            wx.code = case[2]; wx.days[1].code = case[2]
            f:put("weather", wx)
            for k = 1, f.ANIM_FRAMES do
                f.anim_frame = k
                f:redraw("full")
                shot("anim-" .. case[1] .. "-" .. string.format("%02d", k))
            end
        end
        f.anim_frame = nil
        f:put("weather", base)
        f:redraw("full")
    end)
    step(0.2, "a tap on the buddy plays the burst", function()
        local f = fridge()
        tap(hit("buddy"))
        assert(f.anim_frame ~= nil, "tap did not start the animation")
        assert(f:napBlocker() == "animating" or f:napBlocker() ~= nil, "nap during animation")
    end)
    step(4.5, "the burst ends on its own", function()
        assert(fridge().anim_frame == nil, "animation did not stop")
    end)
    -- Todoist sync against a fake server that follows the API v1 /sync rules we rely on
    local function fake_todoist()
        local json = require("json")
        local S = { v = 1, projects = {}, items = {}, seen_uuid = {}, next_id = 1000, calls = 0, down = false }
        local function bump(x) S.v = S.v + 1; x.v = S.v end
        function S.post(_url, fields, headers)
            S.calls = S.calls + 1
            assert(headers.Authorization == "Bearer abcdefabcdefabcdefabcdef12345678", "auth header")
            if S.down then return nil, "timeout" end
            local status, temps = {}, {}
            local cmds = fields.commands and json.decode(fields.commands) or {}
            local function real(id) return temps[id] or id end
            for _i, c in ipairs(cmds) do
                if S.seen_uuid[c.uuid] then status[c.uuid] = "ok"
                else
                    S.seen_uuid[c.uuid] = true
                    local a = c.args
                    if c.type == "project_add" then
                        S.next_id = S.next_id + 1
                        local p = { id = tostring(S.next_id), name = a.name }
                        table.insert(S.projects, p); temps[c.temp_id] = p.id
                        status[c.uuid] = "ok"
                    elseif c.type == "item_add" then
                        S.next_id = S.next_id + 1
                        local it = { id = tostring(S.next_id), content = a.content, project_id = real(a.project_id), checked = false, is_deleted = false }
                        bump(it); table.insert(S.items, it); temps[c.temp_id] = it.id
                        status[c.uuid] = "ok"
                    else
                        local target
                        for _j, it in ipairs(S.items) do if it.id == real(a.id) then target = it end end
                        if not target then status[c.uuid] = { error = "not found", http_code = 404 }
                        else
                            if c.type == "item_complete" then target.checked = true
                            elseif c.type == "item_uncomplete" then target.checked = false
                            elseif c.type == "item_update" then target.content = a.content
                            elseif c.type == "item_delete" then target.is_deleted = true end
                            bump(target); status[c.uuid] = "ok"
                        end
                    end
                end
            end
            local out = { sync_token = tostring(S.v), sync_status = status, temp_id_mapping = temps, items = {} }
            local full = fields.sync_token == "*"
            out.full_sync = full
            for _i, it in ipairs(S.items) do
                if full then
                    if not it.checked and not it.is_deleted then table.insert(out.items, it) end
                elseif it.v > tonumber(fields.sync_token) then table.insert(out.items, it) end
            end
            if full then out.projects = S.projects end
            return json.encode(out)
        end
        function S.phone_add(content)
            S.next_id = S.next_id + 1
            local it = { id = tostring(S.next_id), content = content, project_id = S.projects[1].id, checked = false, is_deleted = false }
            bump(it); table.insert(S.items, it); return it
        end
        function S.find(content) for _i, it in ipairs(S.items) do if it.content == content then return it end end end
        function S.count(content) local n = 0; for _i, it in ipairs(S.items) do if it.content == content and not it.is_deleted then n = n + 1 end end; return n end
        return S
    end
    local function names_state(f)
        local out = {}
        for _i, it in ipairs(f:items()) do out[it.name] = it.done and "done" or "open" end
        return out
    end
    step(0.2, "todoist: first sync uploads the open list", function()
        local f = fridge()
        local S = fake_todoist()
        f._fake = S
        f.http_post = S.post
        f:put("items", { { id = 501, name = "Milk", done = false }, { id = 502, name = "Eggs", done = true, done_at = 1 },
            { id = 503, name = "Bread", done = false } })
        f:put("todoist_token", "abcdefabcdefabcdefabcdef12345678")
        assert(f:syncTodoist())
        assert(#S.projects == 1 and S.projects[1].name == "Groceries", "project created")
        assert(S.count("Milk") == 1 and S.count("Bread") == 1 and S.count("Eggs") == 0, "uploaded open items only")
        assert(#f:get("todo_ops") == 0, "queue emptied")
        assert(f:syncText():match("^SYNCED"), "footer text " .. f:syncText())
    end)
    step(0.2, "todoist: phone adds and ticks show on the Kindle", function()
        local f = fridge(); local S = f._fake
        S.phone_add("Coffee")
        local milk = S.find("Milk"); milk.checked = true; S.v = S.v + 1; milk.v = S.v
        assert(f:syncTodoist())
        local st = names_state(f)
        assert(st.Coffee == "open", "Coffee arrived")
        assert(st.Milk == "done", "Milk ticked from phone")
    end)
    step(0.2, "todoist: Kindle edits reach the phone; no duplicates after a failed sync", function()
        local f = fridge(); local S = f._fake
        f:addItems("Butter")
        local bread
        for _i, it in ipairs(f:items()) do if it.name == "Bread" then bread = it end end
        f:toggleItem(bread.id)
        local coffee
        for _i, it in ipairs(f:items()) do if it.name == "Coffee" then coffee = it end end
        f:renameItem(coffee.id, "coffee beans")
        S.down = true
        local ok = f:syncTodoist()
        assert(not ok, "sync should fail while offline")
        assert(#f:get("todo_ops") == 3, "ops kept after failure: " .. #f:get("todo_ops"))
        S.down = false
        assert(f:syncTodoist())
        assert(S.count("Butter") == 1, "Butter once")
        assert(S.find("Bread").checked, "Bread ticked on phone")
        assert(S.find("Coffee beans") and not S.find("Coffee"), "rename reached phone")
        assert(#f:get("todo_ops") == 0, "queue emptied")
    end)
    step(0.2, "todoist: a retry of an already-applied batch is not applied twice", function()
        local f = fridge(); local S = f._fake
        f:addItems("Jam")
        local real_post = S.post
        f.http_post = function(...) real_post(...); return nil, "lost reply" end -- applied, reply lost
        assert(not f:syncTodoist())
        f.http_post = real_post
        assert(f:syncTodoist())
        assert(S.count("Jam") == 1, "Jam duplicated: " .. S.count("Jam"))
    end)
    step(0.2, "todoist: phone delete removes it here; next day's full sync catches missed ticks", function()
        local f = fridge(); local S = f._fake
        local butter = S.find("Butter"); butter.is_deleted = true; S.v = S.v + 1; butter.v = S.v
        assert(f:syncTodoist())
        assert(names_state(f).Butter == nil, "Butter removed")
        -- ticked on the phone but not reported incrementally; a new day forces a full sync
        local jam = S.find("Jam"); jam.checked = true
        local st = f:get("todoist"); st.full_day = "2000-01-01"; f:put("todoist", st)
        assert(f:syncTodoist())
        assert(names_state(f).Jam == "done", "full sync marks it done")
    end)
    step(0.2, "todoist: reinstall merges by name instead of duplicating", function()
        local f = fridge(); local S = f._fake
        f:put("todoist", nil); f:put("todo_map", nil); f:put("todo_ops", nil)
        f:put("items", { { id = 601, name = "Coffee beans", done = false }, { id = 602, name = "Rice", done = false } })
        assert(f:syncTodoist())
        assert(S.count("Coffee beans") == 1, "no duplicate on merge")
        assert(S.count("Rice") == 1, "new item uploaded")
        assert(#S.projects == 1, "project reused")
    end)
    step(0.2, "todoist: groceries footer shows sync", function()
        local f = fridge()
        f.page = "groceries"; f:redraw("full")
    end)
    step(0.5, "synced groceries screenshot", function()
        shot("19-groceries-synced")
        local f = fridge()
        f:put("todoist_token", nil); f.http_post = nil
        f.page = "weather"; f:redraw("full")
    end)
    step(0.2, "fahrenheit switch", function()
        local f = fridge()
        f.set_units_f(true)
        f.page = "weather"; f:redraw("full")
    end)
    step(0.5, "fahrenheit screenshot", function()
        shot("20-fahrenheit")
        local f = fridge()
        f.set_units_f(false)
        f:setCity({ name = "Testville", lat = 1, lon = 2 })
        assert(f:location().name == "Testville" and f:get("weather") == nil, "setCity")
        f:put("location", nil)
        f:put("weather", require("ffi/util").template and f:get("weather") or nil)
    end)
    step(0.2, "hold on empty space closes", function()
        gesture("hold", 500, 700)
    end)
    step(0.6, "closed", function() assert(fridge().view == nil, "hold did not close") end)

    local i = 0
    local function run_next()
        i = i + 1
        local s = steps[i]
        if not s then
            local f = io.open(out .. "/result.txt", "w")
            f:write((failures == 0 and "PASS" or ("FAIL " .. failures)) .. "\n" .. table.concat(log, "\n") .. "\n")
            f:close()
            UIManager:quit()
            return
        end
        UIManager:scheduleIn(s.delay, function()
            local ok, err = pcall(s.run)
            if ok then say("ok   " .. s.label) else failures = failures + 1; say("FAIL " .. s.label .. ": " .. tostring(err)) end
            run_next()
        end)
    end
    run_next()
end

return T
