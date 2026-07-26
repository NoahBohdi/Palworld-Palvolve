-- Palvolve wild level limit ("devolve mode"): a WILD pal must never spawn as a
-- species its rolled level could not legitimately have reached. Every wild
-- spawn (overworld spawner lottery AND dungeon spawners - both derive from
-- APalNPCSpawnerBase) funnels through PalUtility's character-DB build family
-- BEFORE any actor exists, so a PRE-hook that rewrites the CharacterID param
-- makes stats/actor-class/moves/passives all follow the corrected species for
-- free.
--
--   mode "devolve" (default) - walk the chain down to the stage the level does
--     allow and rewrite the species to it.
--   mode "levelFloor"        - leave the species and instead raise the level to
--     that species' floor.
--
-- Two variants of the build carry the same first five params, so one handler
-- serves both:
--   GetInitializedCharacterSaveParemter                    (misspelled in game)
--   GetInitializedCharacterSaveParemter_PassiveSkillList
-- _ParamSetup is deliberately NOT rewritten (its explicit WazaList/StatusRank
-- are curated scripted spawns a species swap would desync); _NPCOtomo is left
-- alone too. In devMode a log-only post-hook on _ParamSetup records its fires
-- so its field pattern can be learned.
--
-- Authority-side only (host/dedicated server): wild pals are world simulation,
-- clients just see the result replicate. Depends only on config/role/
-- servercheck/boss_static - never on evolution.lua (though on a non-dedicated
-- host the gate only opens once servercheck classifies the world LOCAL, and
-- main.lua initializes servercheck alongside the evolution core).
local Config = require("config")
local Role = require("role")
local ServerCheck = require("servercheck")
local okBoss, BossSet = pcall(require, "boss_static")
if not okBoss then BossSet = nil end

local WildFilter = {}

local function Log(msg)
    print(string.format("[Palvolve] %s\n", msg))
end

-- Retry budget for hook registration: PalUtility is a /Script/Pal native so
-- registration takes on the first attempt in practice; this only bounds the
-- rare late-load retry before failing closed.
local HOOK_RETRY_BUDGET = 12 -- ~1 minute at the 5s cadence below

-- ---- module state (declared ABOVE every closure that captures it) ----------
local enabled = false      -- armed flag; latched false on init/registration failure (fail closed)
local mode = "devolve"     -- "devolve" | "levelFloor"
local exemptAlphas = true  -- BOSS_ (Alpha) spawns skipped when true
local parents = {}         -- parents[to] = { { from = id, minLevel = n }, ... } (evolution [+ adaptation])
local floors = {}          -- floors[X] = minimum level to legitimately BE X (absent = root / un-gated = 0)
local bestParent = {}      -- bestParent[X] = the `from` on X's cheapest ancestry path (settle-order: acyclic)
local cycleSeen = false    -- some species' every ancestry path was cyclic (left un-gated)
local fires = 0            -- devMode telemetry: hook fires this window
local rewrites = 0         -- devMode telemetry: rewrites this window

-- Alpha handling, mirroring evolution.lua's baseCharacterId: the pair map uses
-- base ids while alpha spawns carry a BOSS_ prefix. Returns (baseId, isAlpha).
local BOSS_PREFIX = "BOSS_"
local BOSS_PREFIX_LEN = #BOSS_PREFIX
local function baseId(rawId)
    if rawId:sub(1, BOSS_PREFIX_LEN) == BOSS_PREFIX then
        return rawId:sub(BOSS_PREFIX_LEN + 1), true
    end
    return rawId, false
end

-- floor(X): the minimum level at which a pal may legitimately BE species X -
-- the cheapest ancestry path's gating level. Precomputed by buildMap; absent
-- means root / un-gated.
local function floorOf(id)
    return floors[id] or 0
end

-- Descend the best-parent chain from `species` until a stage whose floor the
-- `level` already satisfies. bestParent edges follow valid (acyclic) ancestry
-- and always reach a floor-0 root, so this terminates; the counter is pure
-- insurance against any residual cycle.
local function devolveTarget(species, level)
    local cur = species
    local guard = 0
    while floorOf(cur) > level do
        local p = bestParent[cur]
        if not p then break end
        cur = p
        guard = guard + 1
        if guard > 64 then break end
    end
    -- a broken walk (guard trip / missing parent) must never emit a stage the
    -- level still cannot hold - not rewriting beats rewriting wrong
    if floorOf(cur) > level then return species end
    return cur
end

-- Precompute parents / floors / best-parent chain from Config.map ONCE. The
-- config_user overlay has already replaced Config.map wholesale by now (it runs
-- during config.lua load, before init), so this sees the final pairs.
local function buildMap(includeAdaptations)
    parents, floors, bestParent, cycleSeen = {}, {}, {}, false
    for _, pair in ipairs(Config.map) do
        if pair.enabled ~= false then
            local cat = pair.category
            -- evolution parents always; adaptation parents when included;
            -- funchain NEVER (matches the egg filter's ancestry semantics)
            if cat == "evolution" or (includeAdaptations and cat == "adaptation") then
                local list = parents[pair.to]
                if not list then list = {}; parents[pair.to] = list end
                table.insert(list, { from = pair.from, minLevel = pair.minLevel })
            end
        end
    end
    -- Settle-order relaxation (Dijkstra with path cost = the LARGEST minLevel
    -- along the path; floor = min of that over all ancestry paths). Each round
    -- settles the globally cheapest still-open species, and a species may only
    -- settle through a parent that is a root or already settled - so bestParent
    -- edges can never form a cycle, and no value is ever cached from a
    -- half-explored context (the flaw in a naive memoized DFS). Species whose
    -- every path is cyclic never settle: they keep floor 0 and are simply
    -- never rewritten (a broken map fails open).
    local settled = {}
    local unsettledCount = 0
    for _ in pairs(parents) do unsettledCount = unsettledCount + 1 end
    while unsettledCount > 0 do
        local pickId, pickFloor, pickFrom = nil, nil, nil
        for to, plist in pairs(parents) do
            if not settled[to] then
                for _, p in ipairs(plist) do
                    -- usable parent = settled, or a root (no parents entry)
                    if settled[p.from] or not parents[p.from] then
                        local need = p.minLevel or 1
                        local pf = floors[p.from] or 0
                        if pf > need then need = pf end
                        if pickFloor == nil or need < pickFloor then
                            pickId, pickFloor, pickFrom = to, need, p.from
                        end
                    end
                end
            end
        end
        if pickId == nil then break end -- the rest are all-cyclic
        settled[pickId] = true
        floors[pickId] = pickFloor
        bestParent[pickId] = pickFrom
        unsettledCount = unsettledCount - 1
    end
    if unsettledCount > 0 then cycleSeen = true end
end

-- Shared handler for both rewrite variants (same first five params). Cheap
-- early-outs run in the spec's order so the common non-target spawn costs one
-- id read + one table lookup; the real work (guid read, rewrite) is reached
-- only for actual evolution targets and is inner-shielded.
local function handleSpawn(CharacterID, Level, OwnerPlayerUId)
    if not enabled then return end
    -- authority gate (pure Lua, cheap), mirroring the primed scanner's: rewrite
    -- only where THIS process owns the world sim. The brief unknown-status
    -- window at world entry is an accepted gap.
    if not (Role.isDedicated() or ServerCheck.getStatus() == "local") then return end
    -- rolled species (the outer pcall in the callback shields a native throw)
    local rawId = CharacterID:get():ToString()
    if type(rawId) ~= "string" or rawId == "" then return end
    local base, isAlpha = baseId(rawId)
    if isAlpha and exemptAlphas then return end
    -- THE hot-path filter: not an evolution target -> done
    if not parents[base] then return end
    -- a real target: the rest is rare, inner-shielded so nothing escapes into
    -- the native caller even past the outer pcall (double shield)
    pcall(function()
        -- wildness: any non-zero guid component means an owned pal -> skip
        -- (same test as evolution.lua's isOwned, inverted)
        local g = OwnerPlayerUId:get()
        if not g then return end
        if g.A ~= 0 or g.B ~= 0 or g.C ~= 0 or g.D ~= 0 then return end
        local level = Level:get()
        if type(level) ~= "number" or level < 1 then return end
        local speciesFloor = floorOf(base)
        if level >= speciesFloor then return end
        if mode == "levelFloor" then
            -- user-map minLevel may be fractional; the param is an int32
            Level:set(math.floor(speciesFloor))
            rewrites = rewrites + 1
            if Config.devMode then
                Log(string.format("[wildfilter] level-floored %s lv %g -> %g",
                    rawId, level, speciesFloor))
            end
            return
        end
        -- devolve (default): drop to the stage the level allows
        local target = devolveTarget(base, level)
        if not target or target == base then return end
        local finalId = target
        if isAlpha then
            -- re-apply BOSS_ ONLY when the devolved species has a real alpha
            -- row (same consult as evolution.lua's alphaTargetId); without one
            -- the spawn class cannot resolve, so leave the spawn untouched
            -- rather than emit an invalid actor
            if BossSet and BossSet[target] then
                finalId = BOSS_PREFIX .. target
            else
                return
            end
        end
        CharacterID:set(FName(finalId))
        rewrites = rewrites + 1
        if Config.devMode then
            Log(string.format("[wildfilter] devolved %s lv %g -> %s (floor %g)",
                rawId, level, finalId, speciesFloor))
        end
    end)
end

-- Registered pre callback (both rewrite variants). Outer pcall = shield 1;
-- handleSpawn adds shield 2 around the rewrite. A Lua error must never reach
-- the native call.
local function preRewrite(self, WorldContextObject, CharacterID, UniqueNPCID, Level, OwnerPlayerUId)
    fires = fires + 1
    pcall(handleSpawn, CharacterID, Level, OwnerPlayerUId)
end

-- devMode-only log post-hook on _ParamSetup: learn its fire pattern in the
-- field without ever rewriting it. Level is the 4th param here too.
local function logParamSetup(self, WorldContextObject, CharacterID, UniqueNPCID, Level)
    pcall(function()
        local id = CharacterID:get():ToString()
        local level = Level:get()
        Log(string.format("[wildfilter] _ParamSetup fired: %s lv %g",
            tostring(id), level or 0))
    end)
end

function WildFilter.init()
    local cfg = Config.wildLevelLimit
    if not (cfg and cfg.enabled) then return end

    mode = (cfg.mode == "levelFloor") and "levelFloor" or "devolve"
    exemptAlphas = cfg.exemptAlphas ~= false
    local includeAdaptations = cfg.includeAdaptations ~= false

    buildMap(includeAdaptations)
    if cycleSeen then
        -- unconditional: the consequence (species silently un-gated) is a
        -- config-shape problem the user should see without devMode
        Log("wild level limit: cycle in the evolution/adaptation map - "
            .. "affected species left un-gated (never rewritten)")
    end

    enabled = true -- armed before registration; no hook can fire until hooked

    -- hook the pre-actor character-DB build family. natives take a (pre, post)
    -- pair: pre does the work, post is a no-op.
    local NOOP = function() end
    -- the two load-bearing rewrite hooks only; the devMode _ParamSetup
    -- diagnostic is registered best-effort below and never participates in the
    -- retry budget or the fail-closed latch
    local hooks = {
        { "/Script/Pal.PalUtility:GetInitializedCharacterSaveParemter", preRewrite, NOOP },
        { "/Script/Pal.PalUtility:GetInitializedCharacterSaveParemter_PassiveSkillList", preRewrite, NOOP },
    }

    -- register each target, pcall-guarded. Mirrors eggfilter.lua's retry
    -- discipline: the done-flag lives OUTSIDE the ExecuteInGameThread-queued
    -- closure because that call only QUEUES the work - a flag set inside is
    -- written after this tick already returned, so the NEXT tick observes it.
    local registered = {}
    local function tryHooks()
        local allOk = true
        for _, h in ipairs(hooks) do
            local path = h[1]
            if not registered[path] then
                local ok = pcall(RegisterHook, path, h[2], h[3])
                registered[path] = ok
                allOk = allOk and ok
            end
        end
        return allOk
    end
    if not tryHooks() then
        local hooksDone = false
        local attempts = 0
        LoopAsync(5000, function()
            if hooksDone then return true end
            attempts = attempts + 1
            if attempts > HOOK_RETRY_BUDGET then
                enabled = false -- fail closed: give up and disarm the hook body
                Log("wild level limit: hook registration failed after retries - disabled")
                return true
            end
            ExecuteInGameThread(function() hooksDone = tryHooks() end)
            return false
        end)
    end

    -- devMode-only _ParamSetup observation hook: log-only, best-effort (a
    -- failure here must never disarm the healthy rewrite hooks)
    if Config.devMode then
        local okPS = pcall(RegisterHook,
            "/Script/Pal.PalUtility:GetInitializedCharacterSaveParemter_ParamSetup",
            NOOP, logParamSetup)
        if not okPS then
            Log("[wildfilter] _ParamSetup diagnostic hook unavailable (log-only; feature unaffected)")
        end
    end

    -- devMode fire-rate telemetry: pure-Lua logging, no ExecuteInGameThread,
    -- loop not started at all when devMode is off.
    if Config.devMode then
        LoopAsync(60000, function()
            if not enabled then return true end -- ended by the fail-closed latch
            if fires > 0 then
                Log(string.format("[wildfilter] 60s: %g fires, %g rewrites", fires, rewrites))
                fires, rewrites = 0, 0
            end
            return false
        end)
    end

    Log(string.format("wild level limit armed (%s, adaptations %s)",
        mode, includeAdaptations and "included" or "excluded"))
end

return WildFilter
