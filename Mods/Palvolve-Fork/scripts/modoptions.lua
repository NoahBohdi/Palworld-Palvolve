-- Palvolve in-game options: the Mod Options Framework (MOF) consumer side.
--
-- OPTIONAL integration by design. The framework is a separate mod; when it is
-- absent, stale or malformed this module registers nothing, says so in one
-- line, and the mod behaves exactly as it does with config.lua alone. No path
-- in this file may ever be able to break startup or a running session - every
-- risky step is pcall'd and every failure is a log line, never an error.
--
-- Three laws the framework's API document states and this file obeys:
--   * register_when_ready delivers its callback EXACTLY ONCE, inside a finite
--     ~3.85s startup window. Never wrap it in a retry loop of our own - the
--     SDK already owns the retry ladder and the session-race recovery.
--   * There are no push callbacks. Values are PULLED, and a change is
--     announced only by a generation counter, which we read from events we
--     ALREADY own (ModOptions.pump). The API forbids adding a LoopAsync/timer/
--     frame watcher just to watch settings; the house rules forbid a new
--     LoopAsync anyway. pump therefore has FIVE independent drivers - three
--     pollers plus two player actions - because a poller can be switched off
--     by a row in this very menu; see the comment on ModOptions.pump.
--   * Schema rejection is INVISIBLE - the SDK still hands us a settings table
--     when the framework threw the manifest away. So everything checkable is
--     checked HERE before registering (validateSchema below), and the
--     `constraints` feature is not used at all: one constraint failure at
--     load resets EVERY value in the framework's file back to defaults.
--
-- WHY THE CACHE FILE. The callback lands long after this mod's synchronous
-- startup has finished, but the options that ARM hooks (auto-evolve, the wild
-- filter, the Palpedia tab...) have to be right at init time. So an APPLIED
-- value - and only ever a deliberately applied one, never a value we merely
-- handed the framework as a seed - is mirrored into options_cache.lua beside
-- config_user.lua, and config.lua reads it as its top layer on the next launch:
--   config.lua defaults  <-  config_user.lua  <-  in-game options (top)
-- That, and nothing else, is what "Applies at next launch." on a row means.
--
-- AUTHORITY. Options are LOCAL, per-client and carry zero authority: the
-- framework's file is a UI file, never multiplayer truth. Host-only rows say
-- so in their description - on a connected client they change that client's
-- copy of Config and the host keeps deciding the world.

local Config = require("config")

local ModOptions = {}

local MOD_NAME = "Palvolve"
local SCHEMA_ID = "Palvolve-Fork"     -- stable forever: it names the framework's
                                      -- settings file (<id>.ini)
local SCHEMA_VERSION = 190            -- integer, tracks Config.modVersion 1.9.0.
                                      -- PURELY INFORMATIONAL: the framework
                                      -- writes it into a comment line at the top
                                      -- of <id>.ini and never reads or compares
                                      -- it on load, so bumping it migrates
                                      -- nothing - it only labels the file for a
                                      -- human reading a support log
local CACHE_FILE = "options_cache.lua"
local PUMP_INTERVAL_S = 2.0           -- floor between two generation reads

local function Log(msg)
    print(string.format("[%s] %s\n", MOD_NAME, msg))
end

-- The SDK is a plain file we ship (PalModOptionsClient.lua + pmo_json.lua).
-- A missing or broken copy is not fatal: Options stays nil and every entry
-- point below turns into a no-op.
local Options = nil
do
    local okSdk, sdk = pcall(require, "PalModOptionsClient")
    if okSdk and type(sdk) == "table"
        and type(sdk.register_when_ready) == "function" then
        Options = sdk
    else
        Log("[options] client SDK unavailable ("
            .. tostring(sdk) .. ") - in-game menu disabled")
    end
end

-- ------------------------------------------------------------------- rows
-- The row `key` IS the dotted path into Config: that identity is the whole
-- key -> config mapping, so there is no second table to keep in step and no
-- way for a key to point at the wrong setting. `mode` is ours, never emitted:
--   "live"    - the value is read at its use site, so it lands immediately
--   "restart" - the value was consumed once at arm time; it reaches the game
--               through the cache file at the next launch
-- Every `default` below is the SHIPPED config.lua default (verified against
-- it), NOT the running value: the framework's "Restore Defaults" must give
-- the player the released behaviour, and initial_values (built further down)
-- is what mirrors their current file into a first-time menu.
local ROWS = {
    { key = "section.evolution", type = "section", label = "Evolution" },
    {
        key = "autoEvolve.enabled", type = "boolean", default = true,
        mode = "restart", label = "Auto-Evolve",
        desc = "Applies at next launch. Free evolutions fire on their own for"
            .. " your summoned pal - no radial pick, no confirm key. Costed"
            .. " pairs never auto-fire.",
    },
    {
        key = "autoEvolve.basePals", type = "boolean", default = true,
        mode = "restart", label = "Base Workers Auto-Evolve",
        desc = "Applies at next launch. Host only. Camp workers transform on"
            .. " the spot when they reach the level of a free, condition-less"
            .. " pair.",
    },
    {
        key = "autoEvolve.cooldownSeconds", type = "integer", default = 30,
        minimum = 0, maximum = 600, step = 5,
        mode = "live", label = "Auto-Evolve Cooldown (s)",
        desc = "Spacing between auto-evolve attempts on the same pal. Kept"
            .. " above the worst-case presentation length so chained free"
            .. " evolutions cannot overlap.",
    },
    {
        key = "withdrawCancels", type = "boolean", default = true,
        mode = "live", label = "Withdraw Cancels Evolution",
        desc = "Recalling a pal during the dissolve aborts the evolution and"
            .. " refunds the stone and materials. Single player and co-op"
            .. " host only.",
    },
    {
        key = "unlockCatchTech", type = "boolean", default = true,
        mode = "live", label = "Unlock Catch Techs",
        desc = "An evolution unlocks the target species' catch-gated"
            .. " technologies (saddle, Pal gear), the way capturing one"
            .. " would.",
    },
    {
        key = "evolveProtection.enabled", type = "boolean", default = true,
        mode = "live", label = "Transformation Protection",
        desc = "An evolving pal cannot be killed while the sequence runs and"
            .. " always ends at full HP, even under fire.",
    },
    {
        key = "confirmKey", type = "keybind", default = "F2",
        mode = "restart", label = "Confirm Key",
        desc = "Applies at next launch. First press checks and announces the"
            .. " evolution, second press confirms it.",
    },

    { key = "section.wild", type = "section", label = "Wild World" },
    {
        key = "primedPals.enabled", type = "boolean", default = true,
        mode = "restart", label = "Primed Pals",
        desc = "Applies at next launch. Host only. A wild pal that already"
            .. " meets an evolution's level can be PRIMED: drop its HP in a"
            .. " fight and it evolves.",
    },
    {
        key = "primedPals.chance", type = "integer", default = 10,
        minimum = 0, maximum = 100, step = 1,
        mode = "live", label = "Primed Chance (%)",
        desc = "Host only. Percent of eligible wild pals that are primed. The"
            .. " roll is deterministic per pal, so a primed one stays primed"
            .. " across save and load.",
    },
    {
        key = "primedPals.hpThreshold", type = "number", default = 0.35,
        minimum = 0.05, maximum = 1.0, step = 0.05,
        mode = "live", label = "Primed HP Threshold",
        desc = "Host only. HP fraction a primed wild pal evolves below.",
    },
    {
        key = "primedPals.telegraphMs", type = "integer", default = 1800,
        minimum = 400, maximum = 10000, step = 100,
        mode = "live", label = "Primed Telegraph (ms)",
        desc = "Host only. Catch window before the swap: sphere the pal now and"
            .. " you catch the UN-evolved form; let it finish and you face the"
            .. " evolved one.",
    },
    {
        key = "wildLevelLimit.enabled", type = "boolean", default = true,
        mode = "restart", label = "Wild Level Limit",
        desc = "Applies at next launch. Host only. A wild pal that rolled a"
            .. " species its level could not have reached is rewritten before"
            .. " the actor exists.",
    },
    {
        key = "wildLevelLimit.mode", type = "enum", default = "devolve",
        choices = {
            { value = "devolve",    label = "Devolve to the allowed stage" },
            { value = "levelFloor", label = "Raise the level instead" },
        },
        mode = "restart", label = "Wild Limit Mode",
        desc = "Applies at next launch. Host only. Spawn the chain stage the"
            .. " rolled level allows, or keep the species and raise the level"
            .. " to that species' floor.",
    },
    {
        key = "wildLevelLimit.genderFaithful", type = "boolean", default = true,
        mode = "restart", label = "Gender-Faithful Spawns",
        desc = "Applies at next launch. Host only. A species every one of"
            .. " whose ancestry paths demands one gender only spawns wild as"
            .. " that gender.",
    },
    {
        key = "wildLevelLimit.npcOtomo", type = "boolean", default = true,
        mode = "restart", label = "Apply to NPC Pals",
        desc = "Applies at next launch. Host only. Guards', merchants' and"
            .. " faction NPCs' pals obey the same floors and gender rules."
            .. " Story NPCs are exempt.",
    },
    {
        key = "wildLevelLimit.exemptAlphas", type = "boolean", default = true,
        mode = "restart", label = "Exempt Alphas",
        desc = "Applies at next launch. Host only. Field bosses keep whatever"
            .. " the game rolled for them.",
    },
    {
        key = "wildLevelLimit.includeAdaptations", type = "boolean",
        default = true, mode = "restart", label = "Include Adaptations",
        desc = "Applies at next launch. Host only. Adaptation parents gate"
            .. " wild spawns like evolution parents do. Funchain links never"
            .. " gate either way.",
    },

    { key = "section.eggs", type = "section", label = "Eggs" },
    {
        key = "eggFilter.enabled", type = "boolean", default = true,
        mode = "restart", label = "Egg Filter",
        desc = "Applies at next launch. Host only. Eggs only ever hatch base"
            .. " forms - an evolved form is normalized back to its base"
            .. " species while hatching.",
    },
    {
        key = "eggFilter.gateCrossAdaptations", type = "boolean", default = true,
        mode = "restart", label = "Gate Cross-Species Adaptations",
        desc = "Applies at next launch. Host only. An adaptation that changes"
            .. " species gates eggs like an evolution; same-species element"
            .. " variants stay exempt.",
    },

    { key = "section.prompts", type = "section", label = "Prompts" },
    {
        key = "evolveNotify.enabled", type = "boolean", default = true,
        mode = "live", label = "Evolution Prompts",
        desc = "Your own pals announce their evolution in the game's notice"
            .. " feed. Wild and primed evolutions stay silent - those pals are"
            .. " not yours.",
    },
    {
        key = "evolveNotify.chatFallback", type = "boolean", default = true,
        mode = "live", label = "Chat Line Backup",
        desc = "Send a private chat line alongside the notice. A mod cannot"
            .. " observe whether the notice was drawn, so this is what"
            .. " guarantees you are told.",
    },
    {
        key = "evolveNotify.flavorLine", type = "boolean", default = true,
        mode = "live", label = "Pre-Evolution Beat",
        desc = "The anime beat: \"What's this? <name> is evolving?\" lands"
            .. " first and the transformation follows after the lead time"
            .. " below.",
    },
    {
        key = "evolveNotify.flavorLeadMs", type = "integer", default = 1500,
        minimum = 0, maximum = 5000, step = 100,
        mode = "live", label = "Beat Lead Time (ms)",
        desc = "Pause between that line and the start of the sequence. The pal"
            .. " keeps acting normally through it. 0 keeps the line and starts"
            .. " immediately.",
    },

    { key = "section.presentation", type = "section", label = "Presentation" },
    {
        key = "finale.style", type = "enum", default = "layered",
        choices = {
            { value = "layered", label = "Layered (recipe-driven)" },
            { value = "legacy",  label = "Legacy burst rosette" },
        },
        mode = "live", label = "Grand Finale Style",
        desc = "The effect stack at the reveal.",
    },
    {
        key = "digimon.elementColors", type = "boolean", default = true,
        mode = "live", label = "Element Colors",
        desc = "Tint the bursts and glow with the pals' elements (dissolve"
            .. " uses the old form, reveal the target). Off drops the layered"
            .. " finale's element layer.",
    },

    { key = "section.menus", type = "section", label = "Menus" },
    {
        key = "palpediaEvolutions.enabled", type = "boolean", default = true,
        mode = "restart", label = "Palpedia Evolutions Tab",
        desc = "Applies at next launch. An Evolutions tab beside the Palpedia's"
            .. " Stats/Habitat tabs lists what a species evolves into and what"
            .. " each target needs.",
    },
    {
        key = "palpediaEvolutions.toggleKey", type = "keybind", default = "V",
        mode = "restart", label = "Palpedia Tab Key",
        desc = "Applies at next launch. Keyboard shortcut for that tab; it"
            .. " acts only while the Palpedia is open.",
    },
    {
        key = "palpediaEvolutions.textScale", type = "number", default = 0.8,
        minimum = 0.4, maximum = 1.5, step = 0.05,
        mode = "live", label = "Palpedia Text Scale",
        desc = "Render scale of the panel's lines (1 = the game's default"
            .. " size). The tab label itself is never scaled.",
    },
    {
        key = "statusEvolutions.enabled", type = "boolean", default = false,
        mode = "restart", label = "Status Page Evolutions",
        desc = "Applies at next launch. Also print the evolution list on the"
            .. " pal detail overlay and the Party tab. Superseded by the"
            .. " Palpedia tab.",
    },

    { key = "section.costs", type = "section", label = "Costs & Naming" },
    {
        key = "costs.enabled", type = "boolean", default = false,
        mode = "live", label = "Material Costs",
        desc = "Charge materials derived from drop tables on top of the stone."
            .. " Off by default - the stone and essence chain already carries"
            .. " the price.",
    },
    {
        key = "stoneNames.primedNaming", type = "boolean", default = true,
        mode = "restart", label = "Primed Stone Naming",
        desc = "Applies at next launch. Name the stones for the primed economy"
            .. " (Unprimed / Primed Evolution Stone). Off restores the classic"
            .. " upstream names.",
    },

    { key = "section.advanced", type = "section", label = "Advanced" },
    {
        key = "worksuitRefresh", type = "boolean", default = true,
        mode = "live", label = "Work Suitability Refresh",
        desc = "Rebuild a pal's work-style ranks in place at the species swap"
            .. " instead of waiting for the next world load. The save is never"
            .. " affected either way.",
    },
    {
        key = "techLevelCap", type = "integer", default = 10,
        minimum = 1, maximum = 100, step = 1,
        mode = "restart", label = "Workbench Unlock Level",
        desc = "Applies at next launch. Technology stage the Pal Alchemy"
            .. " Workbench unlocks at. Game data, so the stage itself shows one"
            .. " launch later.",
    },
    {
        -- LIVE, but only half of what it drives is: the extra log detail is
        -- read at its use sites, while probes.lua, the census module and the
        -- per-tick telemetry loops are decided once at init (main.lua) and
        -- cannot be started mid-session. The description says so.
        key = "devMode", type = "boolean", default = false,
        mode = "live", label = "Developer Logging",
        desc = "Extra detail in the UE4SS log, immediately. The diagnostic"
            .. " modules and per-tick telemetry start at the next launch. For"
            .. " bug reports.",
    },
}

-- Filled by buildSchema (and only by it): the emitted value rows in order and
-- by key, plus the initial_values seed we handed the framework. Declared here
-- so every closure below closes over the same upvalue - SEED in particular is
-- read again in the init callback, where it is the yardstick for "the player
-- has never applied anything".
local VALUE_ROWS = {}
local ROW_BY_KEY = {}
local SEED = {}
local registered = false
local generation = 0
local lastPumpAt = 0
local restartAnnounced = {}
local applyFailed = false
local pumpFailed = false   -- one-shot for the sync path, see ModOptions.pump

-- --------------------------------------------------------------- utilities

-- The framework's OWN keybind allow-list, copied verbatim from the SDK's
-- file-local `valid_keybinds` (PalModOptionsClient.lua ~44-63, itself a copy of
-- main.lua's `keybind_by_name` ~44-72). It is NOT exported, so it has to live
-- here - and it MUST TRACK the framework's table: a name the framework does not
-- know is rejected by valid_keybind_name() and takes the WHOLE schema down
-- invisibly. UE4SS's own Key table is a strict SUPERSET of this list
-- (LEFT_ALT, LEFT_SHIFT, SEMI_COLON, GRAVE_ACCENT, the mouse buttons, OEM_*
-- ...), which is exactly the trap: those names index Key just fine and would
-- sail past a Key-only check.
local FRAMEWORK_KEYBINDS = {}
do
    for index = 1, 24 do
        FRAMEWORK_KEYBINDS["F" .. tostring(index)] = true
    end
    for code = string.byte("A"), string.byte("Z") do
        FRAMEWORK_KEYBINDS[string.char(code)] = true
    end
    for _, name in ipairs({
        "ZERO", "ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN",
        "EIGHT", "NINE", "NUM_ZERO", "NUM_ONE", "NUM_TWO", "NUM_THREE",
        "NUM_FOUR", "NUM_FIVE", "NUM_SIX", "NUM_SEVEN", "NUM_EIGHT",
        "NUM_NINE", "BACKSPACE", "TAB", "RETURN", "PAUSE", "CAPS_LOCK",
        "SPACE", "PAGE_UP", "PAGE_DOWN", "END", "HOME", "LEFT_ARROW",
        "UP_ARROW", "RIGHT_ARROW", "DOWN_ARROW", "PRINT_SCREEN", "INS",
        "DEL", "MULTIPLY", "ADD", "SUBTRACT", "DECIMAL", "DIVIDE",
        "NUM_LOCK", "SCROLL_LOCK",
    }) do
        FRAMEWORK_KEYBINDS[name] = true
    end
end

-- Both halves of the framework's valid_keybind_name(), in its order: the name
-- must be in the allow-list above FIRST, and only then does the running UE4SS
-- build have to know it. Every keybind default and every keybind VALUE goes
-- through here - row defaults (buildSchema drops a failing row), coerce (values
-- on their way into Config) and, through coerce/strict, the initial_values
-- seed, so a name the framework would reject can never reach the manifest by
-- any route. All three clauses of the framework's valid_keybind_name are
-- mirrored - allow-list, Key IS A TABLE, and a numeric code - because a Key
-- that is present but not a table would pass a laxer check here and be
-- rejected invisibly there. Indexing Key stays pcall'd for the build that
-- lacks the global entirely.
local function keyIsLive(name)
    if type(name) ~= "string" or name == "" then return false end
    if not FRAMEWORK_KEYBINDS[name] then return false end
    local okT, isTable = pcall(function() return type(Key) == "table" end)
    if not (okT and isTable) then return false end
    local ok, code = pcall(function() return Key[name] end)
    return ok and type(code) == "number"
end

-- Dotted key -> (owning table, final key). Answers nil unless every parent
-- table AND the leaf already exist: the menu may only overwrite settings
-- config.lua actually declares, never invent a key or a subtable.
local function slotOf(path)
    local t, last = Config, nil
    for part in path:gmatch("[^.]+") do
        if last ~= nil then
            t = t[last]
            if type(t) ~= "table" then return nil end
        end
        last = part
    end
    if last == nil or t[last] == nil then return nil end
    return t, last
end

-- Coerce + CLAMP, for values on their way into Config. Out-of-range numbers
-- are pulled to the edge rather than dropped: the framework already refuses
-- to store one, so this only ever matters for a hand-edited file.
local function coerce(row, value)
    local t = row.type
    if t == "boolean" then
        if type(value) == "boolean" then return value end
        return nil
    elseif t == "integer" or t == "number" then
        local n = tonumber(value)
        if n == nil or n ~= n or n == math.huge or n == -math.huge then
            return nil
        end
        if t == "integer" then n = math.floor(n + 0.5) end
        if row.minimum and n < row.minimum then n = row.minimum end
        if row.maximum and n > row.maximum then n = row.maximum end
        return n
    elseif t == "enum" then
        if type(value) ~= "string" then return nil end
        for _, choice in ipairs(row.choices) do
            if choice.value == value then return value end
        end
        return nil
    elseif t == "keybind" then
        return keyIsLive(value) and value or nil
    end
    return nil
end

-- Coerce with NO clamping, exactly as the SDK's normalize_value judges a
-- value: range AND step grid. Used to prove initial_values before emitting -
-- a single value the framework rejects there kills the whole schema silently.
local function strict(row, value)
    local v = coerce(row, value)
    if v == nil then return nil end
    if row.type ~= "integer" and row.type ~= "number" then return v end
    -- against the RAW number, not the clamped one: clamping is what we are
    -- checking for here
    local raw = tonumber(value)
    if raw == nil then return nil end
    if row.type == "integer" and math.abs(raw - v) > 1e-7 then return nil end
    if row.minimum and raw < row.minimum - 1e-7 then return nil end
    if row.maximum and raw > row.maximum + 1e-7 then return nil end
    if row.step and row.step > 0 then
        local ticks = (v - (row.minimum or 0)) / row.step
        if math.abs(ticks - math.floor(ticks + 0.5)) > 1e-6 then return nil end
    end
    return v
end

-- Pull a number onto the row's step grid (and back inside the range), so a
-- config_user value between two ticks can still seed the menu.
local function snap(row, n)
    local step = row.step
    if not step or step <= 0 then return n end
    local origin = row.minimum or 0
    n = origin + math.floor((n - origin) / step + 0.5) * step
    if row.maximum and n > row.maximum then n = n - step end
    if row.minimum and n < row.minimum then n = row.minimum end
    if row.type == "integer" then n = math.floor(n + 0.5) end
    return n
end

-- ------------------------------------------------------------- cache file
-- The third config layer, written on every successful apply and read by
-- config.lua at the next launch. Executable Lua on purpose: config.lua
-- already owns a loadfile route for config_user.lua and reuses it here, and
-- the file is ours alone - nothing else reads or ships it.
local function writeCache(values)
    local dir = Config.userDir
    if type(dir) ~= "string" or dir == "" then return false end
    local path = dir .. "\\" .. CACHE_FILE
    local tmp = path .. ".new"

    local parts = {
        "-- Palvolve in-game options cache. WRITTEN BY THE MOD at every Apply",
        "-- in the Mod Options menu, and read by config.lua as its TOP layer:",
        "--   config.lua defaults <- config_user.lua <- this file.",
        "-- Hand edits are pointless (the next Apply overwrites them); delete",
        "-- the file to fall back to config_user.lua.",
        "return {",
    }
    local n = 0
    for _, row in ipairs(VALUE_ROWS) do
        local v = coerce(row, values[row.key])
        if v ~= nil then
            local literal
            if type(v) == "boolean" then
                literal = tostring(v)
            elseif type(v) == "number" then
                -- %g, never %d: two of these rows are floats (hpThreshold,
                -- textScale) and %d raises on them. 14 digits keeps
                -- every integer row exact and a step-grid float within an ulp
                -- of itself - and the file stays readable, which matters
                -- because players are told they may delete it
                literal = string.format("%.14g", v)
            else
                literal = string.format("%q", v)
            end
            n = n + 1
            parts[#parts + 1] = string.format("    [%q] = %s,", row.key, literal)
        end
    end
    parts[#parts + 1] = "}"
    local body = table.concat(parts, "\n") .. "\n"

    local ok = false
    pcall(function()
        -- No mkdir here, deliberately: this runs on the GAME THREAD (every pump
        -- site enters through ExecuteInGameThread) and os.execute spawns
        -- cmd.exe synchronously, which would hitch the frame. `dir` is the same
        -- folder config_user.lua lives in and config.lua's user-file lookup
        -- already created it at load; if io.open still fails we log once and
        -- give up - only the mirror is missing, the mod itself is unaffected.
        local out = io.open(tmp, "wb")
        if out == nil then return end
        local wrote = out:write(body)
        local closed = out:close()
        ok = (wrote and closed) and true or false
    end)
    if not ok then
        pcall(os.remove, tmp)
        Log("[options] could not write the options cache at " .. path)
        return false
    end

    -- Never swap in a file config.lua cannot load: it is executed at the very
    -- top of the next launch, so a truncated write would take the whole mod
    -- with it. Prove it parses and returns a table before it replaces
    -- anything - same law techlevel.lua's data-half swap follows.
    local verified = false
    pcall(function()
        local chunk = loadfile(tmp)
        if chunk == nil then return end
        local okRun, result = pcall(chunk)
        verified = okRun and type(result) == "table"
    end)
    if not verified then
        pcall(os.remove, tmp)
        Log("[options] options cache did not verify - previous file kept")
        return false
    end

    -- os.rename will not clobber on Windows, so the old file goes first -
    -- which means a failed swap leaves NO cache at all (not the previous one:
    -- it is already gone). The restart rows then fall back to config_user on
    -- the next launch, and the write returns false so nothing promises
    -- otherwise; one more Apply restores the mirror.
    pcall(os.remove, path)
    local okSwap, res = pcall(os.rename, tmp, path)
    if not (okSwap and res) then
        pcall(os.remove, tmp)
        Log("[options] could not swap the options cache into place")
        return false
    end
    if Config.devMode then
        Log(string.format("[options] cache written (%d values) -> %s", n, path))
    end
    return true
end

-- ----------------------------------------------------------------- apply
-- values -> live Config. LIVE ROWS ONLY, on EVERY path including init: a
-- restart row was consumed once at arm time, so writing it now would leave the
-- session half-applied (the hook armed one way, Config claiming the other) -
-- exactly the state the whole restart/live split exists to prevent. Restart
-- values reach Config through config.lua's cache layer at load time and nowhere
-- else. The restart rows that DISAGREE with the running Config come back as
-- `pending` instead, for one notice.
--
-- `announce` false means "apply, but say nothing about the restart rows and
-- leave the announced-set untouched" - init uses it when the cache write that
-- WOULD carry those rows into the next launch did not happen, because a notice
-- promising a next launch would then be a lie, and marking them announced would
-- silence the honest notice at the player's next Apply.
local function applyValues(values, announce)
    if type(values) ~= "table" then return 0, nil end
    local applied, pending = 0, nil
    for _, row in ipairs(VALUE_ROWS) do
        local raw = values[row.key]
        if raw ~= nil then
            local v = coerce(row, raw)
            local t, last = nil, nil
            if v ~= nil then t, last = slotOf(row.key) end
            if t ~= nil then
                if row.mode == "live" then
                    t[last] = v
                    applied = applied + 1
                elseif announce then
                    if t[last] ~= v then
                        -- one notice per key: a later Apply that touches
                        -- something else must not re-announce a restart row
                        -- that is still pending
                        if not restartAnnounced[row.key] then
                            restartAnnounced[row.key] = true
                            pending = pending or {}
                            pending[#pending + 1] = row.label
                        end
                    else
                        restartAnnounced[row.key] = nil -- nothing pending now
                    end
                end
            end
        end
    end
    return applied, pending
end

-- ---------------------------------------------------------------- schema

-- Rejection is invisible, so every rule the framework and the SDK enforce is
-- re-checked here and a failure means we do NOT register: the mod keeps
-- working, only the menu is missing, and the log says exactly which row did
-- it. Deliberately paranoid - this runs once, at startup.
local function validateSchema(schema)
    if type(schema.id) ~= "string" or #schema.id < 1 or #schema.id > 64
        or schema.id:match("^[A-Za-z0-9_.-]+$") == nil then
        return "id must be 1-64 chars of A-Z a-z 0-9 _ . -"
    end
    if math.type(schema.version) ~= "integer" then
        return "version must be an integer"
    end
    if schema.apply_mode ~= "event" then
        return "apply_mode must be \"event\""
    end
    local rows = schema.options
    if type(rows) ~= "table" or #rows < 1 then return "no option rows" end
    if #rows > 128 then
        return string.format("%d rows exceeds the 128-row limit", #rows)
    end
    local seen = {}
    for i, row in ipairs(rows) do
        local at = string.format("row %d (%s)", i, tostring(row.key))
        if type(row.key) ~= "string" or #row.key < 1 or #row.key > 64
            or row.key:match("^[A-Za-z0-9_.-]+$") == nil then
            return at .. ": illegal key"
        end
        if seen[row.key] then return at .. ": duplicate key" end
        seen[row.key] = true
        if type(row.label) ~= "string" or row.label == "" then
            return at .. ": missing label"
        end
        if row.type ~= "section" then
            if row.default == nil then return at .. ": no default" end
            if row.type == "boolean" then
                if type(row.default) ~= "boolean" then
                    return at .. ": default is not a boolean"
                end
            elseif row.type == "integer" or row.type == "number" then
                if type(row.minimum) ~= "number"
                    or type(row.maximum) ~= "number" then
                    return at .. ": missing minimum/maximum"
                end
                if row.minimum > row.maximum then
                    return at .. ": minimum above maximum"
                end
                if type(row.step) ~= "number" or row.step <= 0 then
                    return at .. ": step must be greater than zero"
                end
                if type(row.default) ~= "number" then
                    return at .. ": default is not a number"
                end
                -- an integer row's default must be WHOLE independently of the
                -- step grid: normalize_number tests integrality first and
                -- answers nil before it ever looks at minimum/step, so 2.5 on a
                -- step-0.5 integer row is still an invalid default
                if row.type == "integer" and math.abs(row.default
                    - math.floor(row.default + 0.5)) > 1e-7 then
                    return at .. ": integer default is not a whole number"
                end
                if row.default < row.minimum or row.default > row.maximum then
                    return at .. ": default outside minimum/maximum"
                end
                local ticks = (row.default - row.minimum) / row.step
                if math.abs(ticks - math.floor(ticks + 0.5)) > 1e-6 then
                    return at .. ": default is off the step grid"
                end
            elseif row.type == "enum" then
                if type(row.choices) ~= "table" or #row.choices < 1 then
                    return at .. ": no choices"
                end
                if #row.choices > 64 then
                    return at .. ": more than 64 choices"
                end
                local hit, values = false, {}
                for _, choice in ipairs(row.choices) do
                    if type(choice.value) ~= "string" then
                        return at .. ": choice value is not a string"
                    end
                    -- normalize_option's own bounds on a choice value
                    if choice.value == "" or #choice.value > 128 then
                        return at .. ": choice value is empty or over 128 chars"
                    end
                    if values[choice.value] then
                        return at .. ": duplicate choice value"
                    end
                    values[choice.value] = true
                    if choice.value == row.default then hit = true end
                end
                if not hit then
                    return at .. ": default is not one of the choices"
                end
            elseif row.type == "keybind" then
                if not keyIsLive(row.default) then
                    return at .. ": default key is missing from the Key table"
                end
            else
                return at .. ": unsupported row type " .. tostring(row.type)
            end
        end
    end
    for key, value in pairs(schema.initial_values or {}) do
        local row = ROW_BY_KEY[key]
        if row == nil then
            return "initial_values names an unknown or section key: "
                .. tostring(key)
        end
        if strict(row, value) == nil then
            return "initial_values." .. key .. " is invalid for its row"
        end
    end
    return nil
end

-- Emits the framework's view of a row and NOTHING else: `mode` and `desc` are
-- ours, and an unrecognised field in a manifest is exactly the kind of thing
-- a validator throws a whole schema away over.
local function emitRow(row)
    local out = {
        key = row.key,
        type = row.type,
        label = row.label,
    }
    if row.desc then out.description = row.desc end
    if row.type == "section" then return out end
    out.default = row.default
    if row.minimum then out.minimum = row.minimum end
    if row.maximum then out.maximum = row.maximum end
    if row.step then out.step = row.step end
    if row.choices then
        out.choices = {}
        for i, choice in ipairs(row.choices) do
            out.choices[i] = { value = choice.value, label = choice.label }
        end
    end
    return out
end

local function buildSchema()
    VALUE_ROWS, ROW_BY_KEY, SEED = {}, {}, {}
    local options = {}
    for _, row in ipairs(ROWS) do
        -- Conditional keybind rows: a name the framework's allow-list does not
        -- carry, or that the running UE4SS build does not know, would reject
        -- the entire schema - and a silently empty menu is far worse than one
        -- missing row.
        if row.type == "keybind" and not keyIsLive(row.default) then
            Log("[options] '" .. row.label .. "' omitted: "
                .. tostring(row.default) .. " is not a key the options"
                .. " framework accepts")
        else
            options[#options + 1] = emitRow(row)
            if row.type ~= "section" then
                VALUE_ROWS[#VALUE_ROWS + 1] = row
                ROW_BY_KEY[row.key] = row
            end
        end
    end

    -- initial_values: the player's CURRENT merged config, so a first-time menu
    -- mirrors their file instead of the shipped defaults. Only used when the
    -- framework has no settings file yet; each value is snapped to its grid
    -- and then proven with the SDK's own rules, and anything that still does
    -- not fit is simply left out (the row falls back to its default). coerce()
    -- gates keybinds on the framework's allow-list too, so a config_user
    -- toggleKey like "LEFT_ALT" - a perfectly real UE4SS key - drops out HERE
    -- and can never poison the seed.
    local seed, seeded = {}, 0
    for _, row in ipairs(VALUE_ROWS) do
        local t, last = slotOf(row.key)
        if t ~= nil then
            local v = coerce(row, t[last])
            if v == nil and row.type == "keybind"
                and type(t[last]) == "string" and t[last] ~= row.default then
                -- worth a line: the player set this key themselves and the
                -- menu is about to show the default instead
                Log("[options] '" .. row.label .. "' keeps its default in the"
                    .. " menu: " .. tostring(t[last]) .. " is not a key the"
                    .. " options framework accepts")
            end
            -- snap only when the value does NOT already fit: snapping a value
            -- that was already on the grid just adds float noise to the file
            if v ~= nil and strict(row, v) == nil
                and (row.type == "integer" or row.type == "number") then
                v = snap(row, v)
            end
            if v ~= nil and strict(row, v) ~= nil then
                seed[row.key] = v
                seeded = seeded + 1
            end
        end
    end
    -- the yardstick the init callback measures the framework's delivered values
    -- against; kept whether or not it is emitted (an empty seed simply means
    -- every row's "untouched" value is its default)
    SEED = seed

    local schema = {
        id = SCHEMA_ID,
        -- INERT while apply_mode is "event": the framework only dereferences
        -- mod_folder to restart a mod, i.e. under apply_mode = "restart_mod".
        -- If anyone ever flips that, this string has to become the REAL
        -- deployed folder name - which is not "Palvolve-Fork" on a Workshop
        -- install, where Steam names the folder with a numeric id.
        mod_folder = "Palvolve-Fork",
        title = "Palvolve",
        description = "Evolve your captured Pals into stronger related forms,"
            .. " keeping their level, passives, IVs, souls, condenser rank and"
            .. " moves. Rows marked \"Host only.\" are decided by the world's"
            .. " host; rows marked \"Applies at next launch.\" arm a hook at"
            .. " startup and are stored until then.",
        version = SCHEMA_VERSION,
        apply_mode = "event",   -- SCHEMA level, never per row: we read the
                                -- generation from pollers we already own
        options = options,
    }
    -- an EMPTY table would json-encode as [] and read as a malformed map
    if seeded > 0 then schema.initial_values = seed end

    local why = validateSchema(schema)
    if why then return nil, why end
    return schema
end

-- ------------------------------------------------------------------ pump

-- The framework's Apply. THE deliberate act, and the only unconditional cache
-- write in the file.
--
-- The whole body is pcall'd because sync() treats a throwing apply callback as
-- "not applied": it returns the PREVIOUS generation, so the next pump sees the
-- same change again and re-runs the same failure every 2s forever. Swallowing
-- it lets the generation advance; the failure is logged once and the session
-- carries on with whatever landed before the throw.
local function onApply(values)
    local ok, err = pcall(function()
        -- write FIRST, announce from the result (fix-verify catch): a
        -- hardcoded announce promised "next launch" even when the mirror
        -- failed to land, and the one-shot latch then swallowed the honest
        -- notice on the retry that actually worked. writeCache reads no
        -- Config state and applyValues compares against Config, so the
        -- swap is order-safe.
        local wrote = writeCache(values)
        local applied, pending = applyValues(values, wrote)
        Log(string.format(
            "[options] %d live values applied from the menu", applied))
        if pending then
            Log("[options] " .. table.concat(pending, ", ")
                .. ": takes effect at the next launch")
        end
    end)
    if not ok and not applyFailed then
        applyFailed = true    -- one-shot: the same throw would otherwise repeat
                              -- at every Apply for the rest of the session
        Log("[options] applying the menu values failed: " .. tostring(err))
    end
end

-- generation() is one shared-variable read; sync() additionally decodes the
-- whole value blob on EVERY call, including the no-change path. So the cheap
-- read gates the documented one - same contract, no per-tick JSON.
local function pumpBody()
    local gen = Options.generation()
    if gen == generation then return end
    generation = select(1, Options.sync(generation, onApply))
end

-- Called from FIVE independent drivers, because any one of them can be switched
-- off - three of them by rows in this very menu:
--   * evolution.lua's auto-evolve poller  (only armed while autoEvolve.enabled)
--   * evolution.lua's primed-pal poller   (authority only, primedPals.enabled)
--   * evolution.lua's base-camp poller    (authority only, autoEvolve.basePals)
--   * evolution.lua's confirm-key handler (always armed off a dedicated server)
--   * radialmenu.lua's wheel-open hook    (always armed off a dedicated server)
-- The last two are the recovery path: a player who turns auto-evolve AND primed
-- pals off, or any connected client, would otherwise have no driver at all and
-- Apply would never take effect with no way back in-game.
-- Pure Lua: no game-thread entry, no UObject touch, nothing to IsValid-guard,
-- and the interval floor makes extra drivers free.
function ModOptions.pump()
    if not registered then return end
    local now = os.clock()
    if (now - lastPumpAt) < PUMP_INTERVAL_S then return end
    lastPumpAt = now
    local ok, err = pcall(pumpBody)
    -- one-shot, same reasoning as onApply's latch (fix-verify catch): a
    -- persistent throw here would otherwise print every interval for the rest
    -- of the session. The pump keeps running; only the line is silenced.
    if not ok and not pumpFailed then
        pumpFailed = true
        Log("[options] sync failed: " .. tostring(err))
    end
end

-- One shared-variable read, for gameplay keybinds that share a key with a
-- keybind row: while the framework is capturing a rebind the press is its.
function ModOptions.captureActive()
    if Options == nil or type(Options.capture_active) ~= "function" then
        return false
    end
    local ok, active = pcall(Options.capture_active)
    return ok and active == true
end

-- ------------------------------------------------------------------ init

function ModOptions.init()
    if Options == nil then return end
    local schema, why = buildSchema()
    if schema == nil then
        Log("[options] NOT registered - " .. tostring(why))
        return
    end
    local rows = #schema.options
    -- register_when_ready owns the whole readiness ladder and answers exactly
    -- once. Nothing below may retry it, and nothing may block on it: this
    -- returns immediately and the callback lands after startup has finished.
    -- The callback body needs no pcall of its own - the SDK's deliver() already
    -- wraps it (PalModOptionsClient.lua ~390), so a throw in here costs the
    -- cache write and the log lines and stops there. `registered` is set on the
    -- FIRST line for exactly that reason: the pump keeps working regardless.
    Options.register_when_ready(schema, function(settings, registrationError)
        if settings == nil then
            Log("[options] framework unavailable ("
                .. tostring(registrationError)
                .. ") - config.lua and config_user.lua decide everything")
            return
        end
        registered = true
        generation = Options.generation()

        -- THE CACHE IS A RECORD OF DELIBERATE APPLIES, NOTHING ELSE. On a first
        -- launch with the framework installed and no <id>.ini yet, `settings`
        -- is just defaults + the seed WE handed it - and the seed has already
        -- been snapped and clamped. Writing that would pin the rewritten values
        -- above config_user.lua forever, for all 34 keys, without the player
        -- ever opening the menu. So: measure every delivered value against what
        -- "no player choice yet" looks like (our seed for the row, else the
        -- row's shipped default) and only write when something differs, which
        -- means the player HAS applied before and the mirror went missing
        -- (deleted cache, a failed write, a hand edit).
        local drifted = 0
        for _, row in ipairs(VALUE_ROWS) do
            local got = coerce(row, settings[row.key])
            if got ~= nil then
                local seeded = SEED[row.key]
                local shipped = coerce(row, row.default)
                local untouched
                if type(got) == "number" then
                    -- every row's step is >= 0.05, so 1e-6 only ever absorbs
                    -- the framework's string round-trip, never a real change
                    untouched = (seeded ~= nil
                            and math.abs(got - seeded) <= 1e-6)
                        or (type(shipped) == "number"
                            and math.abs(got - shipped) <= 1e-6)
                else
                    untouched = (got == seeded) or (got == shipped)
                end
                if not untouched then drifted = drifted + 1 end
            end
        end
        -- Residual, accepted knowingly: a config_user edit made AFTER the
        -- framework wrote its file leaves the stored value matching neither the
        -- new seed nor the default, and reads as drift. The mirror it then
        -- writes is the menu's own state, which is what the player sees and
        -- what the next Apply would store anyway.
        local restored = false
        if drifted > 0 then
            restored = writeCache(settings)
            if restored then
                Log(string.format("[options] options cache rebuilt from the"
                    .. " menu's saved settings (%d values differ from this"
                    .. " config)", drifted))
            end
        end

        -- LIVE rows only, exactly like the Apply path (see applyValues): a
        -- restart row written here would contradict a hook that armed minutes
        -- ago. The restart rows that disagree are only ANNOUNCED when the
        -- rebuild above actually landed - that file is the one thing that makes
        -- "at the next launch" true, so without it there is nothing to promise.
        local applied, pending = applyValues(settings, restored)

        Log(string.format(
            "[options] in-game menu registered (schema v%d, %d rows); %d live"
            .. " values applied", SCHEMA_VERSION, rows, applied))
        if pending then
            Log("[options] " .. table.concat(pending, ", ")
                .. ": the menu already holds these, they apply at the next"
                .. " launch")
        end
    end)
end

return ModOptions
