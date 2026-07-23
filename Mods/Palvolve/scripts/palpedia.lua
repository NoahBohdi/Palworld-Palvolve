-- palpedia.lua: shows a SPECIES' configured evolutions and their
-- requirements (level, conditions, costs priced at the pair's minimum
-- level) on its Palpedia (Paldex) entry. Pure presentation, fail-closed:
-- reads the tree through the evolution module's species describe API and
-- paints text labels; no game state is ever written.
--
-- Rendering is a SCREEN-SPACE OVERLAY (label widgets AddToViewport'd at a
-- config position), deliberately independent of the Paldex's internal
-- widget tree: the live page has no reachable CanvasPanel (proven by the
-- devMode diagnostics), and any tree-attachment heuristic breaks with the
-- next layout patch. The labels show only while the Paldex is on screen.
--
-- Surface (SDK headers + live-session diagnostics):
--   PalUIPaldex:CreateDisplayInfo        native OPEN trigger; the post-hook
--                                        self IS the live page - stored and
--                                        reused (the proven radial pattern),
--                                        so watch ticks never scan objects
--   PalUIPaldex:GetFilteredDisplayInfoArray  list rebuild; re-arms the watch
--   PalHUDService.TransientData.LastOpenedPaldexCharacter
--                                        the selected species (plain
--                                        CharacterID FName; live-verified) -
--                                        polled at 300ms ONLY while the page
--                                        is on screen
--   IsInViewport() is FALSE for this page even on screen (it is a CHILD of
--   the main menu, not a viewport top-level) - IsVisible() is the usable
--   on-screen signal; both are accepted.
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
local labels = {}        -- overlay label widgets, index -> widget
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

local function hideLabels()
    for _, w in ipairs(labels) do
        pcall(function() if w:IsValid() then w:SetVisibility(1) end end) -- Collapsed
    end
end

local function dropLabels()
    for _, w in ipairs(labels) do
        pcall(function()
            if w:IsValid() then w:RemoveFromParent() end
        end)
    end
    labels = {}
end

-- devMode: one-time dump of the page's top-level structure (reference for
-- any future native-anchored layout work)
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

-- returns true when the block was painted or legitimately blanked; false
-- on a transient soft skip (label class not yet loaded) so the watch
-- retries later without committing its dedup key
local function render(page, id)
    if disabled then return false end
    local lines = nil
    if id and id ~= "" and id ~= "None" then
        pcall(function() lines = api.describeSpecies(id) end)
    end
    if not lines or #lines == 0 then
        hideLabels()
        return true -- legitimate blank: no configured pairs for this id
    end
    table.insert(lines, 1, I18n.msg("statusEvolveHeader"))
    local c = cfg()
    local maxLines = math.floor(tonumber(c.maxLines) or 8)
    local x = tonumber(c.x) or 1180
    local y = tonumber(c.y) or 300
    local lineH = tonumber(c.lineHeight) or 26
    -- the label class loads with its asset (radial wheel); not-loaded is
    -- transient - skip this render and retry rather than latch disabled
    local needCreate = false
    for i = 1, math.min(#lines, maxLines) do
        local w = labels[i]
        if not (w and w:IsValid()) then
            needCreate = true
            break
        end
    end
    if needCreate then
        local clsReady = false
        pcall(function()
            local cls = StaticFindObject(CONTENT_WBP)
            clsReady = (cls and cls:IsValid()) == true
        end)
        if not clsReady then return false end
    end
    for i = 1, math.min(#lines, maxLines) do
        local w = labels[i]
        if w and w:IsValid() then
            setLabelText(w, lines[i])
            pcall(function()
                w:SetPositionInViewport({ X = x, Y = y + (i - 1) * lineH }, true)
                w:SetVisibility(4) -- SelfHitTestInvisible: never eats clicks
            end)
        else
            w = makeLabel(page, lines[i])
            if not w then
                disabled = true
                Log("[palpedia] label creation failed - evolution info disabled this session")
                return false
            end
            local placed = pcall(function()
                w:AddToViewport(120) -- above the menu stack
                w:SetPositionInViewport({ X = x, Y = y + (i - 1) * lineH }, true)
                w:SetVisibility(4)
            end)
            if not placed then
                disabled = true
                Log("[palpedia] overlay placement failed - evolution info disabled this session")
                return false
            end
            labels[i] = w
        end
    end
    -- surplus labels from a previous, longer readout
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

-- selection watch: 300ms ticks ONLY while the stored page is on screen.
-- Each tick costs a few UFunction calls on cached refs - no object scans,
-- no logging, no tree walks (the previous per-tick FindAllOf retry loop
-- was a measurable stutter). Generation token: a rapid close-and-reopen
-- must never revive a stale loop.
local function armWatch()
    if watching or disabled then return end
    watching = true
    watchGen = watchGen + 1
    local myGen = watchGen
    if Config.devMode then
        Log(string.format("[palpedia] watch armed (gen %d)", myGen))
    end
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
                hideLabels()
                return
            end
            census(page)
            -- a list rebuild can kill our labels: force a repaint if so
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
                    hideLabels()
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
                        dropLabels() -- labels belong to the viewport, but a
                                     -- fresh page means a fresh session: rebuild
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

    if registered > 0 then
        Log(string.format("Palpedia evolutions active (%d/2 hooks)", registered))
    else
        Log("Palpedia evolutions: no hooks registered - feature inactive")
    end
end

return Palpedia
