-- Saddle-tech census (v1.7.6 staged rework, devMode only, read-only, zero
-- hooks). v1.7.5's first live visit ran the FULL by-value row loop in one
-- go and landed inside the same second as a CTD (0xfc00 read, new stack
-- hash) - by-value struct returns with nested TArrays are the wrapper-
-- construction fault class, and pcall cannot catch a native marshal fault.
-- This rework climbs a LADDER, one stage per 15s visit, with FLUSH-SAFE
-- crumbs (direct io write+flush+close - the Palcology lesson: a hard AV
-- eats the log's final second) written to Saved\Palvolve\
-- techcensus_stage.txt around EVERY unproven bridge call - including the
-- names-array fetch itself (a container-return marshal; leaving it outside
-- the bracket was the review blocker: a fault there would have left an
-- empty crumb file and taught nothing):
--   nameArray fetch  - TArray<FName> return (bracketed on first call)
--   stage 0  names   - ToString each name; publishes a keys-only TSV
--   stage 1  probe   - ONE by-value GetRecipeTechlonogy on the first row
--   stage 2  full    - the whole row loop; publishes the full TSV
-- A crash mid-call leaves "entering X" with no "survived X": convicted.
-- SETTLE: the ladder waits ~60s of CONTINUOUS world (cheap game-state
-- probe only - no census bridge call runs in the spawn window), and the
-- settle counter resets on world loss so a reload gets a full settle too.
-- Nothing bridge-derived is held across ticks; every stage re-fetches.
local Config = require("config")
local Role = require("role")

local TechCensus = {}

local function Log(msg)
    print(string.format("[Palvolve] %s\n", msg))
end

local function crumb(line)
    pcall(function()
        local f = io.open(os.getenv("LOCALAPPDATA")
            .. "\\Pal\\Saved\\Palvolve\\techcensus_stage.txt", "a")
        if f then
            f:write(line .. "\n")
            f:flush()
            f:close()
        end
    end)
end

function TechCensus.init()
    if not Config.devMode then return end
    if Config.techCensus == false then return end
    -- dedicated servers have no LOCAL player: GetLocalTechnologyData can
    -- never resolve, and the loop would queue doomed visits forever
    if Role.isDedicated() then return end
    -- session header so an orphaned "entering X" from a crashed run can
    -- never be confused with this run's lines (append-only by design:
    -- truncating at init would destroy unread crash evidence)
    crumb(string.format("--- session %s (v%s) ---",
        os.date("%Y-%m-%d %H:%M:%S"), tostring(Config.modVersion)))

    local stage = 0          -- 0 names, 1 probe, 2 full, 3 = done
    local settleTicks = 0    -- continuous-world counter; RESETS on world loss
    local settleAnchor = nil -- wall-clock of the first settled sighting: a
                             -- queued-closure burst can jump the tick count
                             -- in one frame, so BOTH must pass (review catch)
    local namesCrumbed = false
    local namesSurvived = false
    local stageTries = 0     -- Lua-level retry cap per stage
    local rows = nil         -- publish point for the async writer
    local finalized = false
    local writeFails = 0
    local attempts = 0

    -- td/names re-fetched EVERY stage visit: no bridge wrapper crosses a
    -- tick boundary. gs is passed in (already probed by the caller). The
    -- crumb bracket lives IMMEDIATELY around the container-return call so
    -- an early not-ready bail can never consume it - a bracket consumed by
    -- a bail would falsely exonerate the one call it exists to convict
    -- (review catch).
    local function fetchNames(gs)
        local util = StaticFindObject("/Script/Pal.Default__PalUtility")
        if not (util and util:IsValid()) then return nil end
        local td = nil
        pcall(function() td = util:GetLocalTechnologyData(gs) end)
        if not (td and td:IsValid()) then return nil end
        if not namesCrumbed then
            namesCrumbed = true
            crumb("entering nameArray fetch (first real call)")
        end
        local names = nil
        pcall(function() names = td:GetRecipeTechnologyRowNameArray(false) end)
        local n = 0
        pcall(function() n = #names end)
        if not namesSurvived then
            namesSurvived = true
            crumb(string.format("survived nameArray fetch (n=%d)", n))
        end
        if n == 0 then return nil end
        return td, names, n
    end

    LoopAsync(15000, function()
        if finalized then return true end
        if rows ~= nil then
            local count = #rows - 1
            local ok, err = pcall(function()
                local f = assert(io.open(os.getenv("LOCALAPPDATA")
                    .. "\\Pal\\Saved\\Palvolve\\saddletech_dump.tsv", "w"))
                f:write(table.concat(rows, "\n"))
                f:write("\n")
                f:close()
            end)
            if ok then
                Log(string.format(
                    "[techcensus] %d tech row(s) written to Saved\\Palvolve\\saddletech_dump.tsv (%s)",
                    count, (stage >= 3) and "full dump" or "keys only so far"))
                if stage >= 3 then finalized = true end
                -- force a re-settle before the next (riskier) stage: game-
                -- thread visits were suspended for the whole write window, so
                -- a world reload during a retry stretch would otherwise reach
                -- stage 1 with zero settle in the new world (review catch).
                -- Ordering matters: reset BEFORE rows=nil re-enables visits.
                settleTicks = 0
                settleAnchor = nil
                rows = nil
                writeFails = 0 -- per-publish budget, not a lifetime one
                return finalized
            end
            writeFails = writeFails + 1
            if writeFails == 1 then
                Log("[techcensus] dump write failed (will retry): " .. tostring(err))
            elseif writeFails >= 8 then
                Log("[techcensus] dump write failed 8 times - giving up: " .. tostring(err))
                finalized = true
                rows = nil
                return true
            end
            return false
        end
        ExecuteInGameThread(function()
            if rows ~= nil or finalized then return end
            attempts = attempts + 1
            pcall(function()
                if attempts == 12 and stage == 0 then
                    Log("[techcensus] still waiting (world settle / technology data)")
                end
                -- settle probe: game-state existence only - proven-safe, and
                -- the ONLY thing that runs during the spawn window. Resets
                -- on world loss so a mid-ladder reload re-settles fully.
                local gs = FindFirstOf("PalGameStateInGame")
                if not (gs and gs:IsValid()) then
                    settleTicks = 0
                    settleAnchor = nil
                    return
                end
                settleTicks = settleTicks + 1
                settleAnchor = settleAnchor or os.clock()
                -- BOTH must pass: ticks guard against world flapping, the
                -- wall clock against a queued-closure burst jumping the tick
                -- count in a single frame after a hard-blocked load
                if settleTicks < 4 or (os.clock() - settleAnchor) < 45 then return end
                -- first post-settle names fetch gets its own crumb bracket:
                -- if THIS call is the native-faulting one, the file says so
                if not namesCrumbed then
                    namesCrumbed = true
                    crumb("entering nameArray fetch (first post-settle)")
                end
                local td, names, n = fetchNames(gs)
                if not namesSurvived then
                    namesSurvived = true
                    crumb(string.format("survived nameArray fetch (%s)",
                        td and ("n=" .. n) or "not ready"))
                end
                if not td then return end
                -- Lua-level retry cap: a stage body that keeps throwing
                -- (outer pcall swallows it) must not append "entering X"
                -- forever - three tries, then the ladder abandons loudly
                stageTries = stageTries + 1
                if stageTries > 3 then
                    crumb(string.format("abandoning stage %d after 3 lua-level attempts", stage))
                    Log(string.format(
                        "[techcensus] stage %d kept failing at the Lua level - census abandoned", stage))
                    finalized = true
                    return
                end
                if stage == 0 then
                    crumb(string.format("entering names (n=%d)", n))
                    local out = { "rowKey\tLevelCap\tTier\tCost\trecipes" }
                    for i = 1, n do
                        local key = "row" .. i
                        pcall(function() key = names[i]:ToString() end)
                        out[#out + 1] = key .. "\t?\t?\t?\t"
                    end
                    crumb("survived names")
                    stage = 1
                    stageTries = 0
                    rows = out -- keys-only TSV; the ladder continues after the write
                    return
                end
                if stage == 1 then
                    crumb("entering probe (single by-value row read)")
                    local lc = "?"
                    local okRow = pcall(function()
                        local row = td:GetRecipeTechlonogy(names[1])
                        lc = tostring(row.LevelCap)
                        local parts = {}
                        pcall(function()
                            local rl = row.UnlockItemRecipes
                            for j = 1, #rl do parts[#parts + 1] = rl[j]:ToString() end
                        end)
                    end)
                    crumb(string.format("survived probe (ok=%s LevelCap=%s)",
                        tostring(okRow), lc))
                    Log(string.format(
                        "[techcensus] by-value probe survived (readable=%s) - full dump next tick",
                        tostring(okRow)))
                    stage = 2
                    stageTries = 0
                    return
                end
                if stage == 2 then
                    crumb(string.format("entering full loop (n=%d)", n))
                    local out = { "rowKey\tLevelCap\tTier\tCost\trecipes" }
                    local readFails = 0
                    for i = 1, n do
                        pcall(function()
                            -- key re-derived from THIS fetch: no cross-world
                            -- pairing of stale keys with fresh rows
                            local key = "row" .. i
                            pcall(function() key = names[i]:ToString() end)
                            local lc, tier, cost, recipes = "?", "?", "?", ""
                            local okRow = pcall(function()
                                local row = td:GetRecipeTechlonogy(names[i])
                                lc = tostring(row.LevelCap)
                                tier = tostring(row.Tier)
                                cost = tostring(row.Cost)
                                local parts = {}
                                pcall(function()
                                    local rl = row.UnlockItemRecipes
                                    for j = 1, #rl do parts[#parts + 1] = rl[j]:ToString() end
                                end)
                                recipes = table.concat(parts, ",")
                            end)
                            if not okRow then readFails = readFails + 1 end
                            out[#out + 1] = string.format("%s\t%s\t%s\t%s\t%s",
                                key, lc, tier, cost, recipes)
                        end)
                    end
                    crumb(string.format("survived full loop (%d fails)", readFails))
                    Log(string.format(
                        "[techcensus] read %d row(s), %d row-read failure(s) - writing full dump",
                        n, readFails))
                    stage = 3
                    stageTries = 0
                    rows = out
                    return
                end
            end)
        end)
        return false
    end)
end

return TechCensus
