-- Saddle-tech census (v1.7.5, devMode only, read-only): one-shot dump of the
-- recipe-unlock technology table via plain-return reflected getters - the one
-- call shape proven to work from Lua in this build. Feeds the saddle-sync
-- generator (saddle tech level = the species' evolution floor, user rulings
-- 2026-07-29: strict coincide, variants included) the input nothing on disk
-- contains: the tech ROW KEYS, their vanilla LevelCap/Tier, and the recipe
-- ids that link a tech to its species' saddle.
--
-- Zero hooks. The row struct arrives BY VALUE from GetRecipeTechlonogy (the
-- misspelling is the game's own - hook/call the exact name); by-value struct
-- field access from Lua is unproven on this build, so every row read is
-- individually guarded and a total failure still yields the row-key list,
-- which is half the value. Output: a TSV at Saved\Palvolve\
-- saddletech_dump.tsv (written OFF the game thread - the census queue
-- lesson: hundreds of lines printed in one game-thread tick is a freeze)
-- plus one summary log line.
local Config = require("config")
local Role = require("role")

local TechCensus = {}

local function Log(msg)
    print(string.format("[Palvolve] %s\n", msg))
end

function TechCensus.init()
    if not Config.devMode then return end
    -- dedicated servers have no LOCAL player, so GetLocalTechnologyData can
    -- never resolve there - without this gate the loop would queue a doomed
    -- game-thread visit every 15s for the process lifetime (the documented
    -- idle-ticks-off-the-game-thread server rule)
    if Role.isDedicated() then return end
    local rows = nil     -- publish point: game thread builds fully, assigns once
    local written = false
    local attempts = 0
    local writeFails = 0
    LoopAsync(15000, function()
        if written then return true end
        if rows ~= nil then
            -- async side: file write; a transient failure (editor holding the
            -- TSV open) keeps the built table and retries next tick rather
            -- than discarding a dump the game thread already paid for
            local count = #rows - 1
            local ok, err = pcall(function()
                local dir = os.getenv("LOCALAPPDATA") .. "\\Pal\\Saved\\Palvolve"
                local f = assert(io.open(dir .. "\\saddletech_dump.tsv", "w"))
                f:write(table.concat(rows, "\n"))
                f:write("\n")
                f:close()
            end)
            if ok then
                Log(string.format(
                    "[techcensus] %d tech rows dumped to Saved\\Palvolve\\saddletech_dump.tsv", count))
                written = true -- BEFORE clearing rows: the pair (nil, false)
                rows = nil     -- would re-open the game-thread guard window
                return true
            end
            writeFails = writeFails + 1
            if writeFails == 1 then
                Log("[techcensus] dump write failed (will retry): " .. tostring(err))
            elseif writeFails >= 8 then
                Log("[techcensus] dump write failed 8 times - giving up: " .. tostring(err))
                written = true
                rows = nil
                return true
            end
            return false
        end
        ExecuteInGameThread(function()
            if rows ~= nil or written then return end
            attempts = attempts + 1
            pcall(function()
                -- world + local-player gates: the technology data hangs off
                -- the local player state, which outlives the main menu check.
                -- Silence here is routine early on, so the 8th failed attempt
                -- (~2min) says so once - a tester must be able to tell "not
                -- ready yet" from "will never be ready" (review catch)
                if attempts == 8 then
                    Log("[techcensus] still waiting for technology data "
                        .. "(world or local player not ready)")
                end
                local gs = FindFirstOf("PalGameStateInGame")
                if not (gs and gs:IsValid()) then return end
                local util = StaticFindObject("/Script/Pal.Default__PalUtility")
                if not (util and util:IsValid()) then return end
                local td = nil
                pcall(function() td = util:GetLocalTechnologyData(gs) end)
                if not (td and td:IsValid()) then return end
                local names = nil
                pcall(function() names = td:GetRecipeTechnologyRowNameArray(false) end)
                local n = 0
                pcall(function() n = #names end)
                if n == 0 then return end -- not ready yet; next tick retries
                local out = { "rowKey\tLevelCap\tTier\tCost\trecipes" }
                local readFails = 0
                for i = 1, n do
                    pcall(function()
                        -- per-index fallback keeps keys UNIQUE even if
                        -- ToString fails wholesale - a dump of identical "?"
                        -- keys would kill the key-list degradation value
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
                -- measured-shape receipt: states outright whether by-value row
                -- reads work on this build (a play-test that cannot see this
                -- line proves nothing either way)
                Log(string.format(
                    "[techcensus] read %d row name(s), %d row-read failure(s) - writing dump",
                    n, readFails))
                rows = out -- publish LAST: the async side only acts on non-nil
            end)
        end)
        return false
    end)
end

return TechCensus
