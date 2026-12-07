--------------------------------------------------------------------------------
-- Coax remote — the dispatcher
--
-- One command table (M.run) behind three front ends:
--   web  : coaxweb.lua serves the phone remote + a JSON API
--   cli  : `coax full`, `coax ch 113` -> bin/coax -> hs -c 'coax.run(...)'
--   file : `echo full > /tmp/coax_cmd`, watched with hs.pathwatcher
--
-- Coax is driven through its menu bar (hs.application:selectMenuItem) rather
-- than keystrokes wherever a menu item exists — the menus are the most stable
-- handle on the app, since its window is a single Metal-drawn view with no
-- titled controls. A few on-screen HUD buttons (the info-pane toggle, the
-- FULL SCRN panel toggle) have no menu equivalent at all; those are reached by
-- walking the window's AX tree and matching on AXDescription instead (see
-- findHudButton). Note that "full screen" means two unrelated things here —
-- fullScreen() sizes the window, panelFullScreen() sizes the stream panel inside
-- it — and the AX layer unhelpfully labels both "Enter Full Screen". Channel
-- menu titles embed the programme that is on right now ("CH 113: Horror - Nope
-- (6:45PM-9PM)"), so they go stale: every lookup can refetch and retry once.
--
-- Usage from your ~/.hammerspoon/init.lua:
--     coax = require("coax").start()
--------------------------------------------------------------------------------

local BUNDLE   = "com.out-to-lunch.PlexOVision"
local CMD_FILE = "/tmp/coax_cmd"
local LOG_FILE = "/tmp/coax_log"
local SETTLE   = 0.2  -- seconds to let Coax come forward before driving it

-- Every submenu under Watch that holds channels. "Chaos" arrived with Coax
-- 1.5.4; a category missing from the running build is simply skipped.
local CATEGORIES = { "Genre", "Studio", "Decades", "Recents", "Director",
                     "Collections", "Actors", "Chaos", "Now Playing", "Weather" }

-- Coax 1.5.4+ writes the tuned channel and the whole guide here for its
-- widgets, rewriting it on every channel change. It is the only reading of
-- "what's on" left since 1.5.4 stopped putting the channel in the window title.
local NOW_FILE = os.getenv("HOME") ..
    "/Library/Group Containers/group.pro.out-to-lunch.coax/now-playing.json"

-- Loaded up front so the `hs` CLI doesn't print "-- Loading extension: …" into
-- the reply the phone is about to read.
require("hs.application"); require("hs.audiodevice"); require("hs.eventtap")
require("hs.alert"); require("hs.timer"); require("hs.pathwatcher"); require("hs.fs")
local ax = require("hs.axuielement")

local M = {}

local function log(line)
    local f = io.open(LOG_FILE, "a")
    if f then f:write(os.date("%F %T ") .. line .. "\n"); f:close() end
end

--------------------------------------------------------------------------------
-- app handle
--------------------------------------------------------------------------------

-- Returns Coax, launching and focusing it if needed. `noLaunch` asks about the
-- app without starting it (used by status).
local function app(noLaunch)
    local a = hs.application.get(BUNDLE)
    if not a then
        if noLaunch then return nil end
        hs.application.launchOrFocusByBundleID(BUNDLE)
        for _ = 1, 40 do                     -- up to 10s for a cold launch
            hs.timer.usleep(250000)
            a = hs.application.get(BUNDLE)
            if a then break end
        end
    end
    if not a then return nil end
    if not noLaunch and not a:isFrontmost() then
        a:activate()
        hs.timer.usleep(SETTLE * 1e6)
    end
    return a
end

--------------------------------------------------------------------------------
-- menu plumbing
--------------------------------------------------------------------------------

-- getMenuItems() walks every channel submenu, so cache it for the life of one
-- command instead of paying for it per lookup.
local menuCache, menuCacheAt = nil, 0

local function menus(a, fresh)
    local now = hs.timer.secondsSinceEpoch()
    if fresh or not menuCache or (now - menuCacheAt) > 5 then
        menuCache, menuCacheAt = a:getMenuItems() or {}, now
    end
    return menuCache
end

-- Items under a menu path, e.g. children(a, {"Watch", "Genre"}).
local function children(a, path, fresh)
    local list = menus(a, fresh)
    for _, want in ipairs(path) do
        local hit
        for _, item in ipairs(list or {}) do
            if item.AXTitle == want then hit = item; break end
        end
        if not hit or not hit.AXChildren then return nil end
        list = hit.AXChildren[1]
    end
    return list
end

-- Flat channel list: { num, name, now, title, cat }, sorted by channel number.
local function channels(a, fresh)
    local out = {}
    for _, cat in ipairs(CATEGORIES) do
        for _, item in ipairs(children(a, { "Watch", cat }, fresh) or {}) do
            local num, rest = (item.AXTitle or ""):match("^CH (%d+):%s*(.*)$")
            if num then
                local name = rest:match("^(.-)%s+%-%s+") or rest
                out[#out + 1] = { num = tonumber(num), name = name, cat = cat,
                                  now = rest:sub(#name + 4), title = item.AXTitle }
            end
        end
        fresh = false  -- one refetch covers every category
    end
    table.sort(out, function(x, y) return x.num < y.num end)
    return out
end

-- Tune to the first channel `match` accepts. Retries once against fresh menus,
-- because a title captured a minute ago may name the previous programme.
local function tune(a, match, fresh)
    for _, c in ipairs(channels(a, fresh)) do
        if match(c) then
            if a:selectMenuItem({ "Watch", c.cat, c.title }) then return c end
            break
        end
    end
    if not fresh then return tune(a, match, true) end
    return nil
end

local function describe(c)
    return string.format("CH %d: %s — %s", c.num, c.name, c.now)
end

--------------------------------------------------------------------------------
-- individual actions
--------------------------------------------------------------------------------

-- The View menu carries exactly one of Enter/Exit Full Screen, which is also how
-- we read the current state. `want` = true / false / nil (toggle).
local function fullScreen(a, want)
    local isFull = a:findMenuItem({ "View", "Exit Full Screen" }) ~= nil
    if want == nil then want = not isFull end
    if want ~= isFull then
        a:selectMenuItem({ "View", want and "Enter Full Screen" or "Exit Full Screen" })
    end
    return want and "full screen" or "windowed"
end

-- Finds an AXButton in Coax's main window by its AXDescription — the only
-- handle on HUD controls the menu bar doesn't cover (they carry no AXTitle,
-- just a description matching the on-screen label). Returns the button and
-- the description it matched, since the description also names the state
-- ("Hide info pane" = currently shown, "Show Info" = currently hidden).
local function findHudButton(a, wantDescs, node, depth)
    if not node then
        local win = a:mainWindow()
        if not win then return nil end
        node = ax.windowElement(win)
        depth = 0
    end
    if depth > 8 then return nil end
    if node:attributeValue("AXRole") == "AXButton" then
        local desc = node:attributeValue("AXDescription")
        if desc and wantDescs[desc] then return node, desc end
    end
    for _, kid in ipairs(node:attributeValue("AXChildren") or {}) do
        local hit, hitDesc = findHudButton(a, wantDescs, kid, depth + 1)
        if hit then return hit, hitDesc end
    end
    return nil
end

-- Coax 1.5.4 still has both HUD buttons in the guide's control column, with the
-- same descriptions; while the full-screen player is up it exposes nothing, and
-- the three-way read in panelIsFull covers that. (Its separate Window > Control
-- Panel is no use here: opening it over full screen blanks the TV and closes
-- the player.)

-- Coax's own mute (1.5.4+): a guide-column button described "Mute"/"Unmute" —
-- the label names the action, so "Unmute" means muted. It's the only mute that
-- reaches Coax's audio (Weather music included) on an HDMI set.
-- Last state seen, because the full-screen player hides the button.
local coaxMutedKnown = nil

local function coaxMuteButton(a)
    local btn, d = findHudButton(a, { Mute = true, Unmute = true })
    if d then coaxMutedKnown = (d == "Unmute") end
    return btn, d
end

-- `want` = true / false / nil (toggle), like fullScreen().
local function infoPane(a, want)
    local btn, desc = findHudButton(a, { ["Hide info pane"] = true, ["Show Info"] = true, ["Show info pane"] = true })
    if not btn then
        -- The info pane belongs to the guide; the full-screen player hides it.
        return "info is a guide control — tap FULL SCRN to go back to the guide"
    end
    local isShown = desc == "Hide info pane"  -- the label names the action, not the state
    if want == nil then want = not isShown end
    if want ~= isShown then btn:performAction("AXPress") end
    return want and "info pane shown" or "info pane hidden"
end

-- The in-app twin of fullScreen(), and the one you actually reach for. Coax's
-- guide plays the stream in a panel beside the EPG; its "FULL SCRN" HUD button
-- hands the whole app view to the player. That button's AXDescription is
-- "Enter Full Screen" — the very same string as the View menu item, which is the
-- trap: the menu item resizes the *window*, the button resizes the *panel*.
-- There is no menu equivalent, and no key shortcut for entering.
--
-- Reading the state is a three-way match, because the player's HUD auto-hides a
-- few seconds in and takes the entire AX subtree with it:
--     "Enter Full Screen" present  -> guide view    (panel not full)
--     "Back to Guide"    present   -> player view   (panel full, HUD still up)
--     nothing at all               -> player view   (panel full, HUD hidden)
-- The guide's own HUD never auto-hides, so an empty tree is unambiguous.
local function panelIsFull(a)
    local _, desc = findHudButton(a, { ["Enter Full Screen"] = true, ["Back to Guide"] = true })
    if desc == "Enter Full Screen" then return false end
    return true
end

-- Coax 1.5.4 plays full screen in a second window titled like the guide's, so
-- while it's up the Window menu lists that title twice, the player's ticked.
-- Leaving it: press the unticked entry (the guide window comes forward and its
-- pane reads "Playing in Window"), then the pane's "Bring Back", which returns
-- the stream to the pane and closes the player window — the same path Coax
-- takes itself. Escape can't be used: it takes the guide window out of macOS
-- full screen instead. Returns true if it applied (a 1.5.4 player was up).
local function leavePlayerWindow(a)
    local win = a:mainWindow()
    local title = win and win:title()
    if not title then return false end
    local appEl = ax.applicationElement(a)
    appEl:setTimeout(1)
    local guideItem, count = nil, 0
    for _, m in ipairs(appEl:attributeValue("AXMenuBar"):attributeValue("AXChildren") or {}) do
        if m:attributeValue("AXTitle") == "Window" then
            local menu = (m:attributeValue("AXChildren") or {})[1]
            for _, item in ipairs(menu and menu:attributeValue("AXChildren") or {}) do
                if item:attributeValue("AXTitle") == title then
                    count = count + 1
                    if (item:attributeValue("AXMenuItemMarkChar") or "") == "" then guideItem = item end
                end
            end
        end
    end
    if count < 2 or not guideItem then return false end
    guideItem:performAction("AXPress")
    for _ = 1, 30 do                                   -- up to 1.5 s for the pane
        hs.timer.usleep(50000)
        local back = findHudButton(a, { ["Bring Back"] = true })
        if back then back:performAction("AXPress"); return true end
    end
    return true
end

-- `want` = true / false / nil (toggle), like fullScreen().
local function panelFullScreen(a, want)
    local isFull = panelIsFull(a)
    if want == nil then want = not isFull end
    if want ~= isFull then
        if want then
            local btn = findHudButton(a, { ["Enter Full Screen"] = true })
            if not btn then return "FULL SCRN button not on screen" end
            btn:performAction("AXPress")
        elseif not leavePlayerWindow(a) then
            -- Coax 1.5.3 and earlier: Escape backs out of the player whether or
            -- not its HUD is still up ("Back to Guide" vanishes with the HUD).
            hs.eventtap.keyStroke({}, "escape")
        end
        -- Then wait for the view to actually swap. The web remote paints its key
        -- from the state travelling back with this very reply, and the player
        -- takes a beat to tear down — returning early lights the key wrong until
        -- the next poll corrects it. Report what we observe, not what we asked
        -- for, so a press that didn't take says so.
        for _ = 1, 20 do
            hs.timer.usleep(100000)
            isFull = panelIsFull(a)
            if isFull == want then break end
        end
    end
    return isFull and "panel full screen" or "panel in guide"
end

local function theme(a, want)
    local items = children(a, { "View", "Theme" }, true) or {}
    local current
    for _, i in ipairs(items) do
        if (i.AXMenuItemMarkChar or "") ~= "" then current = i.AXTitle end
    end
    if not want then want = (current == "Retro") and "Modern" or "Retro" end
    want = want:sub(1, 1):upper() .. want:sub(2):lower()
    if want ~= current then a:selectMenuItem({ "View", "Theme", want }) end
    return "theme " .. want:lower()
end

-- What's on: { num, name, now, title } or nil.
--
-- Coax up to 1.5.3 put the channel in its window title ("CH 113: Horror"). 1.5.4
-- titles the window after the library instead ("Film"), but writes
-- now-playing.json for its widgets. That file is ~1 MB — the full guide — and a
-- full hs.json decode stalls Hammerspoon for seconds, so it's read raw, only
-- when its mtime moves, and picked apart with balanced-brace patterns (key
-- order changes from one write to the next, so nothing may assume it).
local nowCache = { mtime = nil }

local function fromNowFile()
    local attr = hs.fs.attributes(NOW_FILE)
    if not attr then return nil end
    if nowCache.mtime ~= attr.modification then
        local f = io.open(NOW_FILE, "r")
        if not f then return nil end
        local raw = f:read("*a"); f:close()
        local num = tonumber(raw:match('"currentChannelNumber"%s*:%s*(%d+)') or "")
        local block
        if num then
            -- Coax writes keys in no fixed order, so take whole channel objects
            -- (balanced braces) and keep the one carrying this number.
            local list = raw:match('"channels"%s*:%s*(%b[])') or ""
            local want = '"channelNumber"%s*:%s*' .. num .. '[,}]'
            for obj in list:sub(2):gmatch("%b{}") do
                if obj:find(want) then block = obj; break end
            end
        end
        nowCache = { mtime = attr.modification, num = num, block = block }
    end
    if not nowCache.num then return nil end

    local c = { num = nowCache.num, name = "" }
    local block = nowCache.block or ""
    c.name = (block:match('"channelTitle"%s*:%s*"(.-[^\\])"') or ""):gsub("\\/", "/")
    -- ISO-8601 UTC strings compare correctly as plain strings.
    local utcNow = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local progs = block:match('"programs"%s*:%s*(%b[])') or ""
    for prog in progs:sub(2):gmatch("%b{}") do
        local st = prog:match('"startTime"%s*:%s*"([^"]+)"')
        local en = prog:match('"endTime"%s*:%s*"([^"]+)"')
        if st and en and st <= utcNow and utcNow < en then
            c.now = (prog:match('"title"%s*:%s*"(.-[^\\])"') or ""):gsub("\\/", "/")
            break
        end
    end
    c.title = c.name ~= "" and string.format("CH %d: %s", c.num, c.name)
                         or string.format("CH %d", c.num)
    return c
end

-- Weather and Now Playing aren't lineup channels, so now-playing.json has no
-- entry for them — only the number. Their names come from the Watch menus,
-- looked up at most once a minute per channel (a menu walk is ~0.3 s).
local menuNames = {}

local function nameFromMenus(a, num)
    local hit = menuNames[num]
    local now = hs.timer.secondsSinceEpoch()
    if hit and now - hit.at < 60 then return hit end
    hit = { at = now }
    for _, c in ipairs(channels(a)) do
        if c.num == num then hit.name = c.name; hit.now = c.now:gsub("%s*%b()$", ""); break end
    end
    menuNames[num] = hit
    return hit
end

local function current(a)
    local c = fromNowFile()
    if c and c.name == "" then
        local m = nameFromMenus(a, c.num)
        if m.name then
            c.name, c.now = m.name, c.now or m.now
            c.title = string.format("CH %d: %s", c.num, c.name)
        end
    end
    if c then return c end
    for _, w in ipairs(a:allWindows()) do          -- Coax 1.5.3 and earlier
        local t = w:title()
        if type(t) == "string" and t:match("^CH %d+") then
            local num, name = t:match("^CH (%d+):%s*(.*)$")
            return { num = tonumber(num), name = name, title = t }
        end
    end
end

-- Reads one submenu straight off the AX menu bar: { {title, checked, el}, … }.
-- getMenuItems() would walk all ~400 channel items too, which is far too slow
-- for the phone's status poll; this touches a few dozen elements.
local function submenu(a, path)
    local node = ax.applicationElement(a)
    node:setTimeout(1)
    node = node:attributeValue("AXMenuBar")
    for _, want in ipairs(path) do
        if not node then return nil end
        local hit
        for _, kid in ipairs(node:attributeValue("AXChildren") or {}) do
            if kid:attributeValue("AXTitle") == want then hit = kid; break end
        end
        if not hit then return nil end
        node = (hit:attributeValue("AXChildren") or {})[1]   -- its AXMenu
    end
    if not node then return nil end
    local out = {}
    for _, item in ipairs(node:attributeValue("AXChildren") or {}) do
        local title = item:attributeValue("AXTitle") or ""
        if title ~= "" then
            out[#out + 1] = { title = title, el = item,
                              checked = (item:attributeValue("AXMenuItemMarkChar") or "") ~= "" }
        end
    end
    return out
end

-- Coax 1.5.4's Watch > Sleep Timer: Off, 10 minutes, 30 minutes, 1 hour, and
-- "End of <the programme on now>". Returns the checked entry's title, "Off",
-- or nil on a build without the menu.
local function sleepTimerState(a)
    for _, i in ipairs(submenu(a, { "Watch", "Sleep Timer" }) or {}) do
        if i.checked then return i.title end
    end
    return nil
end

-- `want`: "off" | "10" | "30" | "60"/"1h" | "end", or nil to cycle
-- Off -> End of film -> 30 minutes -> 1 hour -> Off.
local function sleepTimer(a, want)
    local items = submenu(a, { "Watch", "Sleep Timer" })
    if not items then return "this Coax has no sleep timer" end
    local function find(test)
        for _, i in ipairs(items) do if test(i.title) then return i end end
    end
    local byKey = {
        off  = function(t) return t == "Off" end,
        ["10"] = function(t) return t:match("^10 min") end,
        ["30"] = function(t) return t:match("^30 min") end,
        ["60"] = function(t) return t:match("^1 hour") end,
        ["end"] = function(t) return t:match("^End of ") end,
    }
    want = (want or ""):lower():gsub("%s+", "")
    want = ({ ["1h"] = "60", hour = "60", ["1hour"] = "60", none = "off", ["0"] = "off",
              film = "end", movie = "end", show = "end" })[want] or want
    if want == "" then
        local t = "Off"
        for _, i in ipairs(items) do if i.checked then t = i.title end end
        if t == "Off" then want = "end"
        elseif t:match("^End of ") then want = "30"
        elseif t:match("^30 min") then want = "60"
        else want = "off" end
    end
    local test = byKey[want]
    if not test then return "usage: timer [off|10|30|60|end]" end
    local item = find(test)
    if not item then return "no sleep timer option '" .. want .. "' right now" end
    -- Pick it by its live title: "End of …" names whatever is on this minute.
    if not a:selectMenuItem({ "Watch", "Sleep Timer", item.title }) then
        item.el:performAction("AXPress")
    end
    local now = sleepTimerState(a) or item.title
    return now == "Off" and "sleep timer off" or ("sleep timer: " .. now)
end

-- A set on HDMI/DisplayPort — the Hisense this Mac drives — owns its own mixer:
-- macOS reports nil for volume and mute and silently drops any set. Say so,
-- rather than reporting back the number we just made up. Switch the output to
-- the MacBook speakers and these come alive on their own.
local function noSoftwareVolume(dev)
    return string.format("%s controls its own volume — use the TV remote", dev:name())
end

-- Coax 1.5.4 added Watch > Volume Up/Down, but on this setup they change
-- nothing audible: Coax logs every press, its own slider sat at 0% while a film
-- played at full volume, and the Weather channel's music ignores them too. So
-- they are deliberately not used; an HDMI set stays "use the TV remote".
local function volume(arg, a)
    local dev = hs.audiodevice.defaultOutputDevice()
    if not dev then return "no audio output device" end
    local cur = dev:outputVolume()
    if not cur then return noSoftwareVolume(dev) end

    local new
    if arg == "up" or arg == "+" then new = cur + 10
    elseif arg == "down" or arg == "-" then new = cur - 10
    elseif tonumber(arg) then new = tonumber(arg)
    else return string.format("volume %d%%", math.floor(cur + 0.5)) end

    new = math.max(0, math.min(100, new))
    dev:setOutputVolume(new)
    if new > 0 and dev:outputMuted() then dev:setOutputMuted(false) end

    -- Read it back: the device gets the last word, not our arithmetic.
    return string.format("volume %d%%", math.floor((dev:outputVolume() or new) + 0.5))
end

local function mute()
    local dev = hs.audiodevice.defaultOutputDevice()
    if not dev then return "no audio output device" end
    local muted = dev:outputMuted()
    if muted == nil then return noSoftwareVolume(dev) end
    dev:setOutputMuted(not muted)
    return (not muted) and "muted" or "unmuted"
end

-- Match a category the way it would be typed from a phone: "nowplaying", "now
-- playing" and "now" should all land.
local function matchCategory(arg)
    if not arg or arg == "" then return nil end
    local want = arg:lower():gsub("%s+", "")
    for _, cat in ipairs(CATEGORIES) do
        if cat:lower():gsub("%s+", "") == want then return cat end
    end
    for _, cat in ipairs(CATEGORIES) do
        if cat:lower():gsub("%s+", ""):find(want, 1, true) then return cat end
    end
    return nil
end

--------------------------------------------------------------------------------
-- command table
--------------------------------------------------------------------------------

local H = {}

-- Coax 1.5.4 added Watch > Channel Up/Down; older builds only had the arrow keys.
H["u"] = function(a)
    if not a:selectMenuItem({ "Watch", "Channel Up" }) then hs.eventtap.keyStroke({}, "up") end
    return "channel up"
end
H["d"] = function(a)
    if not a:selectMenuItem({ "Watch", "Channel Down" }) then hs.eventtap.keyStroke({}, "down") end
    return "channel down"
end

-- The rarer of the two full screens: the app *window* against the desktop. On
-- the TV this is set once and forgotten, which is why the remote hides it behind
-- a long press rather than a tap.
H["full"] = function(a, arg)
    local want = nil
    if arg == "on" or arg == "1" then want = true end
    if arg == "off" or arg == "0" then want = false end
    return fullScreen(a, want)
end

-- The everyday one: the stream panel against the guide. See panelFullScreen for
-- why this can't just be H["full"] with a different argument.
H["scrn"] = function(a, arg)
    local want = nil
    if arg == "on" or arg == "1" then want = true end
    if arg == "off" or arg == "0" or arg == "guide" then want = false end
    return panelFullScreen(a, want)
end

-- The third of the declutter toggles, and neither of the two above: not the
-- window, not the panel, but the metadata/EPG overlay drawn on top of them — a
-- cinema-style declutter with no menu item and no key shortcut.
H["info"] = function(a, arg)
    local want = nil
    if arg == "on" or arg == "1" or arg == "show" then want = true end
    if arg == "off" or arg == "0" or arg == "hide" then want = false end
    return infoPane(a, want)
end

H["ch"] = function(a, arg)
    local n = tonumber(arg)
    if not n then return "usage: ch <number>" end
    local c = tune(a, function(x) return x.num == n end)
    return c and describe(c) or ("no channel " .. n)
end

H["find"] = function(a, arg)
    if arg == "" then return "usage: find <text>" end
    local needle = arg:lower()
    local c = tune(a, function(x) return x.title:lower():find(needle, 1, true) ~= nil end)
    return c and describe(c) or ("nothing matching '" .. arg .. "'")
end

H["chaos"] = function(a, arg)
    local cat = matchCategory(arg)
    if arg ~= "" and not cat then return "unknown category '" .. arg .. "'" end
    -- Skip whatever is already on: a shuffle that lands where you started
    -- reads as a broken button.
    local on = current(a)
    local onNum = on and on.num
    local pool = {}
    for _, c in ipairs(channels(a)) do
        if (not cat or c.cat == cat) and c.num ~= onNum then pool[#pool + 1] = c end
    end
    if #pool == 0 then return "no channels found" end
    local pick = pool[math.random(#pool)]
    local c = tune(a, function(x) return x.num == pick.num end)
    return c and ("chaos → " .. describe(c)) or "could not tune"
end

H["cat"] = function(a, arg)
    local cat = matchCategory(arg)
    if not cat then return "usage: cat <" .. table.concat(CATEGORIES, "|"):lower() .. ">" end
    local c = tune(a, function(x) return x.cat == cat end)
    return c and describe(c) or ("no channels under " .. cat)
end

-- The one-of-a-kind channels get their own verbs, so a Shortcut can just say
-- "weather" and the remote can give them a button each.
H["weather"] = function(a) return H["cat"](a, "Weather") end
H["whatson"] = function(a) return H["cat"](a, "Now Playing") end
H["recent"]  = function(a) return H["cat"](a, "Recents") end

H["theme"] = function(a, arg) return theme(a, arg ~= "" and arg or nil) end

H["wt"] = function(a)
    return a:selectMenuItem({ "Watch", "Watch Together" }) and "watch together" or "unavailable"
end

H["multi"] = function(a)
    return a:selectMenuItem({ "View", "Multi-Window" }) and "multi-window" or "unavailable"
end

H["vol"]  = function(a, arg) return volume(arg ~= "" and arg or nil, a) end
-- On an HDMI set macOS has no mute to give, so press Coax's own. That button
-- lives in the guide, so from the full-screen player hop out, press, hop back.
H["mute"] = function(a)
    local dev = hs.audiodevice.defaultOutputDevice()
    if dev and dev:outputMuted() ~= nil then return mute() end
    local wasFull = panelIsFull(a)
    if wasFull then panelFullScreen(a, false) end
    local btn, d = coaxMuteButton(a)
    local reply
    if btn then
        btn:performAction("AXPress")
        coaxMutedKnown = (d ~= "Unmute")
        reply = d == "Unmute" and "Coax unmuted" or "Coax muted"
    else
        reply = "Coax's mute button isn't on screen"
    end
    if wasFull then panelFullScreen(a, true) end
    return reply
end

H["open"] = function(a) return a and "Coax is up" or "could not launch Coax" end

H["quit"] = function(a) a:kill(); return "Coax quit" end

H["timer"] = function(a, arg) return sleepTimer(a, arg ~= "" and arg or nil) end

H["screenoff"] = function() hs.execute("pmset displaysleepnow"); return "display off" end

H["status"] = function()
    local s = M.state()
    if not s.running then return "Coax is not running" end
    -- Two independent full screens, so name the one being reported. The window
    -- axis earns a word only when it's in the unusual state.
    local bits = { s.channel and (s.channel .. (s.now and (" — " .. s.now) or ""))
                   or "no channel playing" }
    bits[#bits + 1] = s.panel and "panel full screen" or "panel in guide"
    if s.coaxMuted then bits[#bits + 1] = "Coax muted" end
    if not s.full then bits[#bits + 1] = "app windowed" end
    if not s.canVolume then
        bits[#bits + 1] = (s.device or "output") .. " volume"
    elseif s.muted then
        bits[#bits + 1] = "muted"
    else
        bits[#bits + 1] = string.format("vol %d%%", s.volume)
    end
    if s.sleepTimer then bits[#bits + 1] = "sleep: " .. s.sleepTimer end
    return table.concat(bits, " | ")
end

H["list"] = function(a, arg)
    local cat = matchCategory(arg)
    if arg ~= "" and not cat then return "unknown category '" .. arg .. "'" end
    local lines = {}
    for _, c in ipairs(channels(a)) do
        if not cat or c.cat == cat then
            lines[#lines + 1] = string.format("%d  %s (%s)", c.num, c.name, c.cat)
        end
    end
    return #lines > 0 and table.concat(lines, "\n") or "no channels found"
end

H["help"] = function()
    return table.concat({
        "u | d                channel up / down",
        "scrn [on|off]        stream panel full screen (the app's FULL SCRN)",
        "full [on|off]        the app *window's* full screen — a different thing",
        "info [on|off]        toggle the info/EPG overlay (cinema declutter)",
        "ch <n>               tune to channel n",
        "find <text>          tune to first channel matching text",
        "chaos [category]     random channel (optionally within a category)",
        "cat <category>       first channel of a category",
        "weather | whatson | recent   the one-off channels",
        "list [category]      list channels",
        "theme [retro|modern] switch theme",
        "wt                   Watch Together",
        "multi                Multi-Window",
        "vol <up|down|0-100>  set volume     mute   toggle mute",
        "timer [off|10|30|60|end]  sleep timer; no arg cycles off/end/30/60",
        "status               what's playing, both full screen states, volume",
        "open | quit          launch / quit Coax",
        "screenoff            put the display to sleep",
        "categories: " .. table.concat(CATEGORIES, ", "),
    }, "\n")
end

-- Spellings a Shortcut (or a tired thumb) might send, mapped to canonical verbs.
local ALIAS = {
    up = "u", ["ch+"] = "u", chup = "u", next = "u", ["+"] = "u",
    down = "d", ["ch-"] = "d", chdown = "d", prev = "d", ["-"] = "d",
    fs = "full", fullscreen = "full", window = "full",
    panel = "scrn", fullscrn = "scrn", stream = "scrn", big = "scrn",
    overlay = "info", hud = "info",
    shuffle = "chaos", random = "chaos",
    tune = "ch", channel = "ch",
    search = "find",
    category = "cat", genre = "cat",
    together = "wt", watchtogether = "wt",
    volume = "vol",
    sleeptimer = "timer", stopafter = "timer",
    meteo = "weather", forecast = "weather",
    now = "whatson", nowplaying = "whatson", onnow = "whatson",
    recents = "recent", new = "recent",
    guide = "list", channels = "list",
    launch = "open", power = "quit",
    sleep = "screenoff", display = "screenoff",
    ["?"] = "help", h = "help", stat = "status",
}

--------------------------------------------------------------------------------
-- structured accessors (the web remote wants data, not sentences)
--------------------------------------------------------------------------------

-- Neither of these focuses Coax: polling for status shouldn't yank the app
-- forward while you're using the Mac for something else.

function M.state()
    local a = app(true)
    if not a then return { running = false } end
    local dev = hs.audiodevice.defaultOutputDevice()
    local level = dev and dev:outputVolume()
    local c = current(a) or {}
    return {
        running   = true,
        channel   = c.title,
        num       = c.num,
        name      = c.name,
        now       = c.now,
        full      = a:findMenuItem({ "View", "Exit Full Screen" }) ~= nil,
        -- Only builds before 1.5.4 have a panel/info the remote can see; on
        -- newer ones these stay nil and the phone drops those keys.
        panel     = panelIsFull(a),
        infoShown = select(2, findHudButton(a, { ["Hide info pane"] = true, ["Show Info"] = true, ["Show info pane"] = true })) == "Hide info pane",
        -- Coax's in-app mute: true/false when its button is on screen (guide),
        -- nil while the full-screen player hides it.
        coaxMuted = (function() coaxMuteButton(a); return coaxMutedKnown end)(),
        device    = dev and dev:name() or nil,
        -- nil, not 0: an HDMI set has no software volume at all, and the remote
        -- greys its volume keys out rather than pretending they do something.
        volume    = level and math.floor(level + 0.5) or nil,
        muted     = dev and dev:outputMuted() or false,
        canVolume = level ~= nil,
        -- nil when off, so the remote only lights the key when it's armed.
        sleepTimer = (function()
            local t = sleepTimerState(a)
            if t and t ~= "Off" then return t end
        end)(),
    }
end

function M.channels(fresh)
    local a = app(true)
    if not a then return {} end
    local out = {}
    for _, c in ipairs(channels(a, fresh)) do
        out[#out + 1] = { num = c.num, name = c.name, cat = c.cat, now = c.now }
    end
    return out
end

--------------------------------------------------------------------------------
-- entry point
--------------------------------------------------------------------------------

-- Runs one command line ("ch 113", "full off"). Always returns a string: the
-- CLI prints it straight back to the phone.
function M.run(line)
    line = tostring(line or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if line == "" then return "" end

    local verb, arg = line:match("^(%S+)%s*(.*)$")
    verb = ALIAS[verb:lower()] or verb:lower()
    local handler = H[verb]
    if not handler then
        return "unknown command '" .. verb .. "' — try: help"
    end

    -- status must not resurrect a quit app; everything else launches on demand.
    local a = app(verb == "status")
    if not a and verb ~= "status" then return "could not reach Coax" end

    local ok, result = pcall(handler, a, arg)
    if not ok then
        log("ERROR " .. line .. ": " .. tostring(result))
        return "error: " .. tostring(result)
    end
    result = tostring(result)
    log(line .. " -> " .. result:gsub("\n", " / "):sub(1, 120))
    if verb ~= "list" then hs.alert.show(result, 0.8) end
    return result
end

--------------------------------------------------------------------------------
-- file front end (the original iPhone Shortcuts write here)
--------------------------------------------------------------------------------

local function handleCmd()
    local f = io.open(CMD_FILE, "r"); if not f then return end
    local line = (f:read("*a") or ""):gsub("^%s+", ""):gsub("%s+$", ""); f:close()
    if line == "" then return end
    local w = io.open(CMD_FILE, "w"); if w then w:close() end  -- consume, then act
    M.run(line)
end

-- Starts the file watcher and the web front end. Returns the module so a config
-- can do:  coax = require("coax").start()
function M.start(opts)
    opts = opts or {}
    M.watcher = hs.pathwatcher.new(CMD_FILE, handleCmd):start()
    math.randomseed(math.floor(hs.timer.secondsSinceEpoch() * 1000))
    require("hs.ipc")                        -- lets bin/coax reach this config
    if opts.web ~= false then
        M.web = require("coaxweb").start(M, opts)
    end
    if opts.alert ~= false then hs.alert.show("Coax remote loaded") end
    return M
end

return M
