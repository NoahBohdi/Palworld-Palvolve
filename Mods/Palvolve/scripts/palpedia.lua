-- palpedia.lua: an "Evolutions" pseudo-tab on the Palpedia. A tab-style
-- label sits beside the game's Stats/Habitat strip; pressing the toggle key
-- (default V, hinted on the label) opens a panel listing what the selected
-- species evolves into and what each target needs - target name on one
-- line, requirements indented beneath. The panel hides while the Habitat
-- map is up, when toggled off, and whenever the Palpedia leaves the screen.
--
-- Why a PSEUDO-tab: the real tabset's API lives inside pak-packed widget
-- blueprints (unreadable from disk, unhookable by name without guesswork),
-- so a key-toggled overlay is the robust equivalent - zero dependence on
-- the game's layout internals, which also survives game patches.
--
-- Rendering is a SCREEN-SPACE OVERLAY (labels AddToViewport'd): the live
-- page has no reachable CanvasPanel (proven via devMode diagnostics), and
-- IsInViewport() is FALSE for it even on screen (child of the main menu) -
-- IsVisible() is the usable on-screen signal. The page and HUD service are
-- captured once and reused; watch ticks never scan the object array (the
-- earlier per-tick scans were a measurable stutter).
--
-- Pure presentation, fail-closed: no game state is ever written.
local Config = require("config")
local Role = require("role")
local I18n = require("i18n")

local Palpedia = {}

-- the mod's proven text label class (same recipe as radialmenu/statuspage)
local CONTENT_WBP = "/Game/Pal/Blueprint/UI/PlayerRadialMenu/WBP_PlayerRadialMenu_MenuContent.WBP_PlayerRadialMenu_MenuContent_C"

local api = nil          -- { describeSpecies = fn(idString) -> lines[] or nil }
local disabled = false   -- fail-closed latch
local pageRef = nil      -- live Paldex widget, captured from the open hook
local hudRef = nil       -- PalHUDService, found once and cached
local mapRef = nil       -- WBP_Paldex_Map widget (Habitat tab), cached
local labels = {}        -- panel label widgets, index -> widget
local tabLabel = nil     -- the pseudo-tab label beside Stats/Habitat
local panelShown = false -- the pseudo-tab's toggle state
local lastWant = false   -- edge detector for show/hide transitions
local lastShownId = nil
local watching = false
local watchGen = 0
local censusDone = false

local function Log(msg)
    print(string.format("[Palvolve] %s\n", msg))
end

local function cfg()
    return Config.palpediaEvolutions or {}
end

-- FText fallback, same rationale as radialmenu.lua's toText
local fallbackAnnounced = false
local function toText(s)
    local okDirect, text = pcall(FText, s)
    if okDirect and text then return text end
    local okFallback, converted = pcall(function()
        local ktl = StaticFindObject("/Script/Engine.Default__KismetTextLibrary")
        if not (ktl and ktl:IsValid()) then return nil end
        return ktl:Conv_StringToText(s)
    end)
    if okFallback and converted then
        if not fallbackAnnounced then
            fallbackAnnounced = true
            Log("[palpedia] FText broken this session - using engine text converter")
        end
        return converted
    end
    return nil
end

local function setLabelText(widget, text)
    local t = toText(text)
    if not t then return end
    pcall(function() widget:SetText(t) end)
end

local function labelClassReady()
    local ready = false
    pcall(function()
        local cls = StaticFindObject(CONTENT_WBP)
        ready = (cls and cls:IsValid()) == true
    end)
    return ready
end

local function makeLabel(owner, text)
    local widget = nil
    pcall(function()
        local cls = StaticFindObject(CONTENT_WBP)
        local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        local pc = Role.getLocalPlayerController()
        if not (cls and cls:IsValid() and lib and lib:IsValid() and pc and pc:IsValid()) then return end
        widget = lib:Create(owner, cls, pc)
    end)
    if not (widget and widget:IsValid()) then return nil end
    setLabelText(widget, text)
    return widget
end

-- place (or re-place) an overlay label at viewport position x,y
local function placeOverlay(w, x, y)
    return pcall(function()
        if not w:IsInViewport() then w:AddToViewport(120) end
        w:SetPositionInViewport({ X = x, Y = y }, true)
        w:SetVisibility(4) -- SelfHitTestInvisible: never eats clicks
    end)
end

local function hidePanelLabels()
    for _, w in ipairs(labels) do
        pcall(function() if w:IsValid() then w:SetVisibility(1) end end) -- Collapsed
    end
end

local function hideTab()
    if tabLabel then
        pcall(function() if tabLabel:IsValid() then tabLabel:SetVisibility(1) end end)
    end
end

local function dropAllLabels()
    for _, w in ipairs(labels) do
        pcall(function() if w:IsValid() then w:RemoveFromParent() end end)
    end
    labels = {}
    if tabLabel then
        pcall(function() if tabLabel:IsValid() then tabLabel:RemoveFromParent() end end)
        tabLabel = nil
    end
end

-- devMode: one-time dump of the page's top-level structure
local function census(page)
    if censusDone or not Config.devMode then return end
    censusDone = true
    pcall(function()
        local root = page:GetRootWidget()
        if not (root and root:IsValid()) then return end
        Log("[palpedia] census root: " .. root:GetClass():GetFullName())
        local n = 0
        pcall(function() n = root:GetChildrenCount() end)
        for i = 0, (n or 0) - 1 do
            local child = nil
            pcall(function() child = root:GetChildAt(i) end)
            if child and child:IsValid() then
                Log(string.format("[palpedia] census child %d: %s",
                    i, child:GetClass():GetFullName()))
            end
        end
    end)
end

-- panel content: "Target: reqs" describe lines become a name line plus an
-- indented requirements line, so long requirement sets never run off-screen
local function panelLinesFor(id)
    local raw = nil
    pcall(function() raw = api.describeSpecies(id) end)
    if not raw or #raw == 0 then return nil end
    local out = { I18n.msg("statusEvolveHeader") }
    for _, line in ipairs(raw) do
        local name, reqs = line:match("^(.-):%s*(.+)$")
        if name and reqs then
            table.insert(out, name)
            table.insert(out, "    " .. reqs)
        else
            table.insert(out, line)
        end
    end
    return out
end

-- returns true when the panel was painted or legitimately blanked; false
-- on a transient soft skip (label class not yet loaded) so the watch
-- retries later without committing its dedup key
local function render(page, id)
    if disabled then return false end
    local lines = (id and id ~= "" and id ~= "None") and panelLinesFor(id) or nil
    if not lines then
        hidePanelLabels()
        return true -- legitimate blank: no configured pairs for this id
    end
    local c = cfg()
    local maxLines = math.floor(tonumber(c.maxLines) or 15)
    local x = tonumber(c.x) or 700
    local y = tonumber(c.y) or 280
    local lineH = tonumber(c.lineHeight) or 24
    local needCreate = false
    for i = 1, math.min(#lines, maxLines) do
        local w = labels[i]
        if not (w and w:IsValid()) then
            needCreate = true
            break
        end
    end
    if needCreate and not labelClassReady() then return false end
    for i = 1, math.min(#lines, maxLines) do
        local w = labels[i]
        if not (w and w:IsValid()) then
            w = makeLabel(page, lines[i])
            if not w then
                disabled = true
                hidePanelLabels()
                hideTab()
                Log("[palpedia] label creation failed - evolution tab disabled this session")
                return false
            end
            labels[i] = w
        else
            setLabelText(w, lines[i])
        end
        if not placeOverlay(w, x, y + (i - 1) * lineH) then
            disabled = true
            hidePanelLabels()
            hideTab()
            Log("[palpedia] overlay placement failed - evolution tab disabled this session")
            return false
        end
    end
    for i = #lines + 1, #labels do
        if labels[i] then
            pcall(function()
                if labels[i]:IsValid() then labels[i]:SetVisibility(1) end
            end)
        end
    end
    return true
end

-- current selection from the HUD service breadcrumb (plain CharacterID);
-- the service ref is cached - no per-tick FindFirstOf scans
local lastLoggedId = nil
local function selectedSpecies()
    local ok = false
    pcall(function() ok = hudRef and hudRef:IsValid() end)
    if not ok then
        hudRef = nil
        pcall(function() hudRef = FindFirstOf("PalHUDService") end)
    end
    local id = nil
    pcall(function()
        if hudRef and hudRef:IsValid() then
            id = hudRef.TransientData.LastOpenedPaldexCharacter:ToString()
        end
    end)
    if Config.devMode and id ~= lastLoggedId then
        lastLoggedId = id
        Log("[palpedia] breadcrumb: " .. tostring(id))
    end
    return id
end

-- the Habitat tab's map widget: while it is visible the player is on the
-- Habitat tab and the panel must stay out of the way. Found at most once
-- per watch arm (single bounded scan, not per-tick).
local function habitatVisible()
    local ok = false
    pcall(function() ok = mapRef and mapRef:IsValid() end)
    if not ok then return false end
    local vis = false
    pcall(function() vis = mapRef:IsVisible() == true end)
    return vis
end

local function findMapOnce()
    local ok = false
    pcall(function() ok = mapRef and mapRef:IsValid() end)
    if ok then return end
    mapRef = nil
    pcall(function()
        for _, w in ipairs(FindAllOf("WBP_Paldex_Map_C") or {}) do
            if w and w:IsValid() then
                mapRef = w
                break
            end
        end
    end)
end

-- selection watch: 300ms ticks ONLY while the stored page is on screen.
-- Generation token: a rapid close-and-reopen must never revive a stale
-- loop. Each tick costs a few UFunction calls on cached refs.
local function armWatch()
    if watching or disabled then return end
    watching = true
    watchGen = watchGen + 1
    local myGen = watchGen
    if Config.devMode then
        Log(string.format("[palpedia] watch armed (gen %d)", myGen))
    end
    findMapOnce()
    LoopAsync(300, function()
        if disabled or watchGen ~= myGen or not watching then
            if watchGen == myGen then watching = false end
            return true
        end
        ExecuteInGameThread(function()
            if disabled or watchGen ~= myGen or not watching then return end
            local page = pageRef
            local alive = false
            if page then
                pcall(function()
                    alive = page:IsValid()
                        and ((page:IsInViewport() == true) or (page:IsVisible() == true))
                end)
            end
            if not alive then
                if Config.devMode then
                    Log(string.format("[palpedia] watch gen %d ending (page hidden/gone)", myGen))
                end
                watching = false
                lastShownId = nil
                lastWant = false
                hidePanelLabels()
                hideTab()
                return
            end
            census(page)
            -- the pseudo-tab label shows whenever the Palpedia does
            local c = cfg()
            local tabOk = false
            pcall(function() tabOk = tabLabel and tabLabel:IsValid() end)
            if not tabOk then
                tabLabel = nil
                if labelClassReady() then
                    tabLabel = makeLabel(page, (tostring(c.toggleKey or "V"))
                        .. ": " .. I18n.msg("statusEvolveHeader"))
                end
            end
            if tabLabel then
                placeOverlay(tabLabel,
                    tonumber(c.tabX) or 1560, tonumber(c.tabY) or 118)
            end
            -- panel visibility: toggled on, and not covering the Habitat map
            local wantPanel = panelShown and not habitatVisible()
            if wantPanel ~= lastWant then
                lastWant = wantPanel
                if wantPanel then
                    lastShownId = nil -- rising edge: force a repaint
                else
                    hidePanelLabels()
                end
            end
            if not wantPanel then return end
            -- a rebuild can kill our labels: force a repaint if so
            if lastShownId then
                local w = labels[1]
                local wOk = false
                pcall(function() wOk = w and w:IsValid() end)
                if not wOk then lastShownId = nil end
            end
            local id = selectedSpecies()
            if id and id ~= "" and id ~= "None" and id ~= lastShownId then
                -- commit the dedup key only when render painted or
                -- legitimately blanked; soft skips retry on later ticks
                local ok, done = pcall(render, page, id)
                if not ok then
                    disabled = true
                    hidePanelLabels()
                    hideTab()
                    Log("[palpedia] render FAIL (disabled this session): " .. tostring(done))
                elseif done then
                    lastShownId = id
                end
            end
        end)
        return watchGen ~= myGen or not watching
    end)
end

function Palpedia.init(evolutionApi)
    api = evolutionApi
    if (cfg()).enabled == false then return end
    if Role.isDedicated() then return end

    local registered = 0
    local openLogged, filterLogged = false, false

    -- OPEN/refresh: the post-hook self IS the live page; store it so the
    -- watch never has to search for it (radialmenu's proven menuRef pattern)
    if pcall(function()
        RegisterHook("/Script/Pal.PalUIPaldex:CreateDisplayInfo",
            function() end,
            function(self)
                pcall(function()
                    local page = self:get()
                    if not (page and page:IsValid()) then return end
                    if Config.devMode and not openLogged then
                        openLogged = true
                        Log("[palpedia] CreateDisplayInfo fired")
                    end
                    if page ~= pageRef then
                        dropAllLabels() -- fresh page instance: rebuild overlays
                        pageRef = page
                    end
                    lastShownId = nil
                    armWatch()
                end)
            end)
    end) then registered = registered + 1 end

    -- list rebuild (filter/sort): can fire liberally (BlueprintPure), so it
    -- only re-arms the watch - never resets state per fire
    if pcall(function()
        RegisterHook("/Script/Pal.PalUIPaldex:GetFilteredDisplayInfoArray",
            function() end,
            function(self, FilterInfo)
                pcall(function()
                    if Config.devMode and not filterLogged then
                        filterLogged = true
                        Log("[palpedia] GetFilteredDisplayInfoArray fired")
                    end
                    armWatch()
                end)
            end)
    end) then registered = registered + 1 end

    -- the pseudo-tab's toggle key: global keybind, but it only acts while
    -- the Palpedia watch is alive (i.e. the Palpedia is on screen)
    local keyName = tostring((cfg()).toggleKey or "V")
    pcall(function()
        RegisterKeyBind(Key[keyName], function()
            ExecuteInGameThread(function()
                if disabled or not watching then return end
                panelShown = not panelShown
                if Config.devMode then
                    Log("[palpedia] panel toggled " .. (panelShown and "ON" or "OFF"))
                end
            end)
        end)
    end)

    if registered > 0 then
        Log(string.format("Palpedia evolutions active (%d/2 hooks, toggle %s)",
            registered, keyName))
    else
        Log("Palpedia evolutions: no hooks registered - feature inactive")
    end
end

return Palpedia
