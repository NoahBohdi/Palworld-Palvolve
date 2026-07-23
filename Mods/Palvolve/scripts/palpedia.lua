-- palpedia.lua: an "Evolutions" tab on the Palpedia. The tab is a CLONE of
-- the game's own WBP_Paldex_tab widget, added into the same container as
-- Stats/Habitat (native look, native position); clicking it opens a panel
-- listing what the selected species evolves into and what each target
-- needs - target name on one line, requirements indented beneath. Clicking
-- Stats or Habitat closes the panel (real tab semantics), the toggle key
-- (default V) works as the keyboard shortcut, and everything hides when
-- the Palpedia leaves the screen.
--
-- Click handling is GEOMETRY HIT-TESTING, not widget events: UMG click
-- delegates cannot be bound from UE4SS Lua, but every widget reports its
-- viewport rectangle (SlateBlueprintLibrary LocalToViewport - the same
-- out-param call style radialmenu's CalcAdditionalWidgetPosition proved)
-- and the player controller reports the mouse. A 120ms watch polls both
-- ONLY while the Palpedia is on screen, on cached references - no object
-- scans per tick (the earlier per-tick scans were a measurable stutter).
--
-- If any cloning step fails (game patch moved the widgets), the tab falls
-- back to a text label at a config position, still clickable by rect and
-- still key-toggleable. Pure presentation, fail-closed: no game state is
-- ever written.
local Config = require("config")
local Role = require("role")
local I18n = require("i18n")

local Palpedia = {}

-- the mod's proven text label class (same recipe as radialmenu/statuspage)
local CONTENT_WBP = "/Game/Pal/Blueprint/UI/PlayerRadialMenu/WBP_PlayerRadialMenu_MenuContent.WBP_PlayerRadialMenu_MenuContent_C"
local TAB_WBP_CLASS = "WBP_Paldex_tab_C" -- the game's own tab widget class

local api = nil          -- { describeSpecies = fn(idString) -> lines[] or nil }
local disabled = false   -- fail-closed latch
local pageRef = nil      -- live Paldex widget, captured from the open hook
local hudRef = nil       -- PalHUDService, found once and cached
local mapRef = nil       -- WBP_Paldex_Map widget (Habitat tab), cached
local labels = {}        -- panel label widgets, index -> widget
local ourTab = nil       -- our Evolutions tab widget
local tabMode = nil      -- "cloned" (native look) | "overlay" (fallback)
local gameTabs = {}      -- the game's own tab widgets (for close-on-click)
local cloneFailed = false   -- a clone proved invisible: stay on overlay mode
local cloneVerified = false -- the clone measured a real on-screen size
local cloneCheckTicks = 0
local panelShown = false
local lastWant = false   -- edge detector for show/hide transitions
local mouseWasDown = false
local lastShownId = nil
local watching = false
local watchGen = 0
local censusDone = false
local tabCensusDone = false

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

local function hideOverlayTab()
    if tabMode == "overlay" and ourTab then
        pcall(function() if ourTab:IsValid() then ourTab:SetVisibility(1) end end)
    end
    -- a cloned tab lives inside the page's own tree and hides with it
end

local function dropAllLabels()
    for _, w in ipairs(labels) do
        pcall(function() if w:IsValid() then w:RemoveFromParent() end end)
    end
    labels = {}
    if ourTab then
        pcall(function() if ourTab:IsValid() then ourTab:RemoveFromParent() end end)
        ourTab = nil
    end
    tabMode = nil
    gameTabs = {}
end

-- devMode: one-time structure dumps for future layout refinement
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

-- first TextBlock-like widget inside a widget subtree (bounded descent);
-- used to relabel our cloned tab
local function findTextBlockIn(w, depth)
    if not w or depth > 5 then return nil end
    local valid = false
    pcall(function() valid = w:IsValid() end)
    if not valid then return nil end
    local full = ""
    pcall(function() full = w:GetClass():GetFullName() end)
    if full:find("TextBlock", 1, true) then return w end
    local root = nil
    pcall(function() root = w:GetRootWidget() end)
    if root and root ~= w then
        local hit = findTextBlockIn(root, depth + 1)
        if hit then return hit end
    end
    local n = 0
    pcall(function() n = w:GetChildrenCount() end)
    for i = 0, (n or 0) - 1 do
        local child = nil
        pcall(function() child = w:GetChildAt(i) end)
        local hit = findTextBlockIn(child, depth + 1)
        if hit then return hit end
    end
    return nil
end

-- viewport rectangle of a live widget (SlateBlueprintLibrary; out-params
-- as tables, the proven CalcAdditionalWidgetPosition call style)
local function rectOf(w)
    local rect = nil
    pcall(function()
        if not (w and w:IsValid() and pageRef and pageRef:IsValid()) then return end
        local slate = StaticFindObject("/Script/UMG.Default__SlateBlueprintLibrary")
        if not (slate and slate:IsValid()) then return end
        local geo = w:GetCachedGeometry()
        local size = slate:GetLocalSize(geo)
        local outPixel, outViewport = {}, {}
        slate:LocalToViewport(pageRef, geo, { X = 0, Y = 0 }, outPixel, outViewport)
        if type(outViewport.X) == "number" and size and type(size.X) == "number"
            and size.X > 0 then
            rect = { x = outViewport.X, y = outViewport.Y, w = size.X, h = size.Y }
        end
    end)
    return rect
end

local function mouseViewportPos()
    local pos = nil
    pcall(function()
        local layout = StaticFindObject("/Script/UMG.Default__WidgetLayoutLibrary")
        if not (layout and layout:IsValid() and pageRef and pageRef:IsValid()) then return end
        local p = layout:GetMousePositionOnViewport(pageRef)
        if p and type(p.X) == "number" then pos = p end
    end)
    return pos
end

local function mouseDown()
    local down = false
    pcall(function()
        local pc = Role.getLocalPlayerController()
        if pc and pc:IsValid() then
            down = pc:IsInputKeyDown({ KeyName = FName("LeftMouseButton") }) == true
        end
    end)
    return down
end

-- create our Evolutions tab: clone the game's own tab widget into the same
-- container as Stats/Habitat (native look); fall back to an overlay label
local function ensureTab(page)
    local ok = false
    pcall(function() ok = ourTab and ourTab:IsValid() end)
    if ok then return end
    ourTab = nil
    tabMode = nil
    gameTabs = {}
    pcall(function()
        for _, t in ipairs(FindAllOf(TAB_WBP_CLASS) or {}) do
            if t and t:IsValid() then table.insert(gameTabs, t) end
        end
    end)
    local template = gameTabs[1]
    if template and not cloneFailed then
        if Config.devMode and not tabCensusDone then
            tabCensusDone = true
            pcall(function()
                Log("[palpedia] tab template: " .. template:GetClass():GetFullName()
                    .. " parent: " .. template:GetParent():GetClass():GetFullName())
            end)
            -- dump the template's subtree: teaches us the real text widget
            -- for driving a future proper clone
            local function dump(w, depth, path)
                if not w or depth > 4 then return end
                local full = ""
                pcall(function() full = w:GetClass():GetFullName() end)
                if full ~= "" then
                    Log("[palpedia] tab tree " .. path .. ": " .. full)
                end
                local root = nil
                pcall(function() root = w:GetRootWidget() end)
                if root and root ~= w then dump(root, depth + 1, path .. "/r") end
                local n = 0
                pcall(function() n = w:GetChildrenCount() end)
                for i = 0, (n or 0) - 1 do
                    local child = nil
                    pcall(function() child = w:GetChildAt(i) end)
                    if child then dump(child, depth + 1, path .. "/" .. i) end
                end
            end
            pcall(function() dump(template, 0, "t") end)
        end
        pcall(function()
            local parent = template:GetParent()
            if not (parent and parent:IsValid()) then return end
            local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
            local pc = Role.getLocalPlayerController()
            if not (lib and lib:IsValid() and pc and pc:IsValid()) then return end
            local clone = lib:Create(page, template:GetClass(), pc)
            if not (clone and clone:IsValid()) then return end
            local slot = parent:AddChild(clone)
            local slotOk = false
            pcall(function() slotOk = (slot and slot:IsValid()) == true end)
            if not slotOk then
                pcall(function() clone:RemoveFromParent() end)
                return
            end
            local tb = findTextBlockIn(clone, 0)
            if tb then
                local t = toText(I18n.msg("palpediaTabLabel"))
                if t then pcall(function() tb:SetText(t) end) end
            end
            ourTab = clone
            tabMode = "cloned"
            cloneVerified = false
            cloneCheckTicks = 0
        end)
    end
    if not ourTab and labelClassReady() then
        local c = cfg()
        ourTab = makeLabel(page, "[ " .. I18n.msg("palpediaTabLabel")
            .. " (" .. tostring(c.toggleKey or "V") .. ") ]")
        if ourTab then
            placeOverlay(ourTab, tonumber(c.tabX) or 1560, tonumber(c.tabY) or 118)
            tabMode = "overlay"
        end
    end
    if Config.devMode and ourTab then
        Log("[palpedia] Evolutions tab created (" .. tostring(tabMode) .. ")")
    end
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
-- on a transient soft skip so the watch retries without committing its key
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
                hideOverlayTab()
                Log("[palpedia] label creation failed - Evolutions tab disabled this session")
                return false
            end
            labels[i] = w
        else
            setLabelText(w, lines[i])
        end
        if not placeOverlay(w, x, y + (i - 1) * lineH) then
            disabled = true
            hidePanelLabels()
            hideOverlayTab()
            Log("[palpedia] overlay placement failed - Evolutions tab disabled this session")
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

-- current selection from the HUD service breadcrumb (plain CharacterID)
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

-- the Habitat tab's map widget: while visible, the panel steps aside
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

-- watch: 120ms ticks ONLY while the stored page is on screen (click
-- detection needs the tighter cadence; every tick works on cached refs).
-- Generation token: a rapid close-and-reopen must never revive a stale loop.
local function armWatch()
    if watching or disabled then return end
    watching = true
    watchGen = watchGen + 1
    local myGen = watchGen
    if Config.devMode then
        Log(string.format("[palpedia] watch armed (gen %d)", myGen))
    end
    findMapOnce()
    LoopAsync(120, function()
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
                mouseWasDown = false
                hidePanelLabels()
                hideOverlayTab()
                return
            end
            census(page)
            ensureTab(page)
            if tabMode == "overlay" and ourTab then
                -- overlays do not travel with the page; re-assert placement
                local c = cfg()
                placeOverlay(ourTab, tonumber(c.tabX) or 1560, tonumber(c.tabY) or 118)
            elseif tabMode == "cloned" and not cloneVerified then
                -- a raw clone of the game's tab can render as an EMPTY shell
                -- (its label/brush are injected by the sealed tabset logic):
                -- prove it actually takes up screen space a few frames after
                -- the add, else remove it and stay on the overlay fallback
                cloneCheckTicks = cloneCheckTicks + 1
                if cloneCheckTicks >= 3 then
                    local r = rectOf(ourTab)
                    if r and r.w > 8 and r.h > 8 then
                        cloneVerified = true
                        if Config.devMode then
                            Log(string.format("[palpedia] cloned tab visible (%.0fx%.0f)", r.w, r.h))
                        end
                    else
                        if Config.devMode then
                            Log("[palpedia] cloned tab is invisible (zero size) - overlay fallback")
                        end
                        pcall(function()
                            if ourTab:IsValid() then ourTab:RemoveFromParent() end
                        end)
                        ourTab = nil
                        tabMode = nil
                        cloneFailed = true -- ensureTab now builds the overlay
                    end
                end
            end
            -- click handling: rising edge, geometry hit-tests
            local down = mouseDown()
            if down and not mouseWasDown then
                local m = mouseViewportPos()
                if m then
                    local function hit(w)
                        local r = w and rectOf(w) or nil
                        return (r and m.X >= r.x and m.X <= r.x + r.w
                            and m.Y >= r.y and m.Y <= r.y + r.h) == true
                    end
                    if ourTab and hit(ourTab) then
                        panelShown = true
                    elseif panelShown then
                        for _, t in ipairs(gameTabs) do
                            if hit(t) then
                                panelShown = false
                                break
                            end
                        end
                    end
                end
            end
            mouseWasDown = down
            -- panel visibility: selected, and not covering the Habitat map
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
                local ok, done = pcall(render, page, id)
                if not ok then
                    disabled = true
                    hidePanelLabels()
                    hideOverlayTab()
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
                        dropAllLabels() -- fresh page instance: rebuild widgets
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

    -- keyboard shortcut for the tab (acts only while the Palpedia is up)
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
        Log(string.format("Palpedia evolutions active (%d/2 hooks, tab + %s key)",
            registered, keyName))
    else
        Log("Palpedia evolutions: no hooks registered - feature inactive")
    end
end

return Palpedia
