-- palpedia.lua: shows a SPECIES' configured evolutions and their
-- requirements (level, conditions, costs priced at the pair's minimum
-- level) on its Palpedia (Paldex) entry. Pure presentation, fail-closed:
-- reads the tree through the evolution module's species describe API and
-- paints text labels; no game state is ever written.
--
-- Surface (from the build-matched SDK headers):
--   UPalUIPaldex               the Paldex screen's native base - the
--                              FindAllOf render target (one overlay holding
--                              the entry list + the detail card)
--   PalUIPaldex:CreateDisplayInfo        native OPEN/refresh trigger; after
--                              it runs, self carries the whole entry table
--   PalUIPaldex:GetFilteredDisplayInfoArray  list rebuild (filter/sort)
--   PalHUDService.TransientData.LastOpenedPaldexCharacter
--                              the selected species as a plain CharacterID
--                              FName - there is NO native per-selection
--                              function, so a short poll runs ONLY while
--                              the Paldex is on screen and re-renders when
--                              this breadcrumb changes
local Config = require("config")
local Role = require("role")
local I18n = require("i18n")

local Palpedia = {}

-- the mod's proven text label class (same recipe as radialmenu/statuspage)
local CONTENT_WBP = "/Game/Pal/Blueprint/UI/PlayerRadialMenu/WBP_PlayerRadialMenu_MenuContent.WBP_PlayerRadialMenu_MenuContent_C"

local api = nil          -- { describeSpecies = fn(idString) -> lines[] or nil }
local disabled = false   -- fail-closed latch
local pageRef = nil      -- the Paldex instance our labels belong to
local labels = {}
local censusDone = false
local lastShownId = nil
local watching = false   -- selection poll runs only while the Paldex lives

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

local countLogged = false
local function findPage()
    local onScreen, lastValid, total = nil, nil, 0
    pcall(function()
        for _, w in ipairs(FindAllOf("PalUIPaldex") or {}) do
            if w and w:IsValid() then
                total = total + 1
                lastValid = w
                -- the Palpedia is a CHILD of the main menu, never a viewport
                -- top-level: IsInViewport() is false even while it is on
                -- screen (proven by the gen-1 diagnostic). The widget's own
                -- visibility flag is the usable on-screen signal.
                local vp = false
                pcall(function() vp = w:IsInViewport() == true end)
                if not vp then
                    pcall(function() vp = w:IsVisible() == true end)
                end
                if vp then onScreen = w end
            end
        end
    end)
    if Config.devMode and not countLogged then
        countLogged = true
        Log(string.format("[palpedia] findPage: %d PalUIPaldex instance(s), onScreen=%s",
            total, tostring(onScreen ~= nil)))
    end
    return onScreen or lastValid
end

local function isCanvas(w)
    local ok, full = pcall(function() return w:GetClass():GetFullName() end)
    return ok and type(full) == "string" and full:find("CanvasPanel", 1, true) ~= nil
end

local function findCanvas(page)
    local canvas = nil
    pcall(function()
        local root = page:GetRootWidget()
        if not (root and root:IsValid()) then return end
        if isCanvas(root) then
            canvas = root
            return
        end
        local n = 0
        pcall(function() n = root:GetChildrenCount() end)
        for i = 0, (n or 0) - 1 do
            local child = nil
            pcall(function() child = root:GetChildAt(i) end)
            if child and child:IsValid() and isCanvas(child) then
                canvas = child
                return
            end
        end
    end)
    return canvas
end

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
-- on a transient soft skip (page race, canvas miss, label class not yet
-- loaded) so the watch retries instead of committing its dedup key
local function render(id)
    if disabled then return false end
    local lines = nil
    if id and id ~= "" and id ~= "None" then
        pcall(function() lines = api.describeSpecies(id) end)
    end
    local page = findPage()
    if not page then return false end
    if page ~= pageRef then
        labels = {}
        pageRef = page
    end
    census(page)
    if not lines or #lines == 0 then
        for _, w in ipairs(labels) do
            pcall(function() if w:IsValid() then setLabelText(w, " ") end end)
        end
        return true -- legitimate blank: species has no configured pairs
    end
    table.insert(lines, 1, I18n.msg("statusEvolveHeader"))
    local c = cfg()
    local maxLines = math.floor(tonumber(c.maxLines) or 8)
    local x = tonumber(c.x) or 1180
    local y = tonumber(c.y) or 300
    local lineH = tonumber(c.lineHeight) or 26
    local canvas = findCanvas(page)
    if not canvas then
        if Config.devMode then
            Log("[palpedia] no canvas panel reachable on this page - skipped")
        end
        return false
    end
    local needCreate = false
    for i = 1, math.min(#lines, maxLines) do
        local w = labels[i]
        if not (w and w:IsValid()) then
            needCreate = true
            break
        end
    end
    if needCreate then
        -- the label class loads with its asset (radial wheel); not-loaded
        -- is transient, so skip and retry rather than latch disabled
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
            pcall(function() w:SetVisibility(4) end)
        else
            w = makeLabel(page, lines[i])
            if not w then
                disabled = true
                Log("[palpedia] label creation failed - evolution info disabled this session")
                return false
            end
            local placed = pcall(function()
                canvas:AddChildToCanvas(w)
                local lib = StaticFindObject("/Script/UMG.Default__WidgetLayoutLibrary")
                local slot = lib:SlotAsCanvasSlot(w)
                slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
                slot:SetAlignment({ X = 0, Y = 0 })
                slot:SetAutoSize(true)
                slot:SetPosition({ X = x, Y = y + (i - 1) * lineH })
                w:SetVisibility(4) -- SelfHitTestInvisible: never eats clicks
            end)
            if not placed then
                disabled = true
                Log("[palpedia] label placement failed - evolution info disabled this session")
                return false
            end
            labels[i] = w
        end
    end
    for i = #lines + 1, #labels do
        if labels[i] then
            pcall(function()
                if labels[i]:IsValid() then setLabelText(labels[i], " ") end
            end)
        end
    end
    return true
end

-- current selection from the HUD service breadcrumb (plain CharacterID)
local lastLoggedId = nil
local function selectedSpecies()
    local id = nil
    pcall(function()
        local hud = FindFirstOf("PalHUDService")
        if hud and hud:IsValid() then
            id = hud.TransientData.LastOpenedPaldexCharacter:ToString()
        end
    end)
    if Config.devMode and id ~= lastLoggedId then
        lastLoggedId = id
        Log("[palpedia] breadcrumb: " .. tostring(id))
    end
    return id
end

-- selection watch: runs ONLY while a Paldex instance is alive on screen
-- (armed by the open hook, exits the moment the page goes away), so the
-- idle cost outside the Palpedia is zero. Generation token: a rapid
-- close-and-reopen inside one poll gap must never revive the OLD loop
-- (its exit read would otherwise see the re-armed flag and stack loops).
local watchGen = 0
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
            local page = findPage()
            local alive = false
            if page then
                -- child-of-menu widget: IsInViewport() lies (see findPage);
                -- own visibility flag keeps the watch alive while the tab
                -- shows, and ends it when the menu hides or destroys it
                pcall(function() alive = page:IsInViewport() == true end)
                if not alive then
                    pcall(function() alive = page:IsVisible() == true end)
                end
            end
            if not alive then
                if Config.devMode then
                    Log(string.format("[palpedia] watch gen %d ending (page %s)",
                        myGen, page and "off-screen" or "gone"))
                end
                watching = false
                lastShownId = nil
                return
            end
            local id = selectedSpecies()
            if id and id ~= "" and id ~= "None" and id ~= lastShownId then
                -- commit the dedup key only when render actually painted or
                -- legitimately blanked: soft skips retry next tick. A stale
                -- breadcrumb from a previous visit may paint once over the
                -- list view - cosmetic, self-corrects on first navigation.
                local ok, done = pcall(render, id)
                if not ok then
                    disabled = true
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

    -- OPEN/refresh: after CreateDisplayInfo the page and its entry table
    -- are settled; self IS the live page, no find race
    local openLogged, filterLogged = false, false
    if pcall(function()
        RegisterHook("/Script/Pal.PalUIPaldex:CreateDisplayInfo",
            function() end,
            function(self)
                pcall(function()
                    if Config.devMode and not openLogged then
                        openLogged = true
                        Log("[palpedia] CreateDisplayInfo fired")
                    end
                    lastShownId = nil -- force a re-render for the new page
                    armWatch()
                end)
            end)
    end) then registered = registered + 1 end

    -- list rebuild (filter/sort changes) may reconstruct the detail card
    if pcall(function()
        RegisterHook("/Script/Pal.PalUIPaldex:GetFilteredDisplayInfoArray",
            function() end,
            function(self, FilterInfo)
                pcall(function()
                    if Config.devMode and not filterLogged then
                        filterLogged = true
                        Log("[palpedia] GetFilteredDisplayInfoArray fired")
                    end
                    lastShownId = nil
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
