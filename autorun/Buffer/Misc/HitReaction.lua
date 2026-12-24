local Utils = require("Buffer.Misc.Utils")

--- HitReaction
--- Reacts to hits with a move of the equipped weapon, hits are ignored until the move has started
local HitReaction = {
    ANY_WEAPON = -1 -- Weapon type for a reaction shared by every weapon, used when the weapon's own can't react
}

local HIT_SUCCESS, HIT_PASS = 0, 2 -- app.Hit.RESULT, PASS doesn't register the hit so the same attack is reported again while it overlaps
local DAMAGE_TYPE_NONE, DAMAGE_TYPE_GESTURE = -1, 5 -- app.HitDef.DAMAGE_TYPE, GESTURE makes the hunter react to a nearby attack without being interrupted
local CONDITION_NONE = 0 -- app.HitDef.CONDITION.NONE
local GUARD_REACTION_NONE = 0 -- app.HunterDef.GUARD_REACTION.NONE
local LAYER_OFFSET = 18 -- app.CollisionFilter.LAYER.ATTACK_PARRY_GET, the hitbox of an offset attack
local OFFSET_NONE = 0 -- app.HunterDef.PARRY_STATE.NONE
local STATUS_HYPER_ARMOR = 8 -- app.HunterDef.STATUS_FLAG.HYPER_ARMOR
local LAYER_BASE = 0 -- app.AppActionDef.LAYER.BASE
local START_FRAMES = 2 -- Invincibility starts at the end of the move's first frame, so hits are ignored until the next frame
local MAX_ATTEMPTS = 2 -- Requests in a row that can ignore hits without the move of a reaction starting
local RETRY_SECONDS = 0.15 -- A move protects the hunter for longer than this once it starts, so a request made sooner means the last move didn't start

-- Actions ("category:index") by app.WeaponDef.TYPE, a hit makes these counter while _ActionFlag1 is set
local COUNTERS = {
    [0] = { ["2:15"] = true, ["2:17"] = true }, -- Great Sword tackles
    [5] = { ["2:21"] = true, ["2:22"] = true, ["2:23"] = true }, -- Hunting Horn hilt stabs
    [8] = { ["2:31"] = true } -- Switch Axe counter rising slash
}

local weapons = {} -- Lists of registered reactions by app.WeaponDef.TYPE or ANY_WEAPON
local hooks_created = false
local ignoring = nil -- The requested move while hits are ignored: { operation = address, move = table, start_time = number, updates = number }
local offset_operation = nil -- Address of the operation if an attack was offset since its last command update
local stop_time = -math.huge -- When hits stopped being ignored
local attempts = {} -- Requests in a row by reaction, one that can't start its move leaves the hits to the next one

-- Check if the hit is an attack from a monster or the environment that is worth reacting to
local function is_enemy_attack(hit)
    local attack = hit:get_AttackData()
    if not attack then return false end
    local attack_type = attack:get_type_definition()
    if not attack_type:is_a("app.cAttackParamEm") and not attack_type:is_a("app.cAttackParamGimmick") then return false end
    local damage_type = attack:get_field("_DamageType")
    if damage_type == DAMAGE_TYPE_GESTURE then
        -- Only a few of these deal damage or inflict a condition
        return attack:get_field("_Attack") > 0 or attack:get_field("_AttackCond") ~= CONDITION_NONE
    end
    return damage_type ~= DAMAGE_TYPE_NONE
end

--- Get how the hunter would guard a hit, by letting the game write its decision to a temporary app.cHunterDamageInfo
--- @param character userdata The app.HunterCharacter
--- @param hit userdata The app.HitInfo
--- @return number reaction app.HunterDef.GUARD_REACTION
function HitReaction.get_guard_reaction(character, hit)
    local info = sdk.create_instance("app.cHunterDamageInfo")
    local reference = ValueType.new(sdk.find_type_definition("System.UInt64")) -- The methods take the info by reference
    reference:write_qword(0, info:get_address())
    local stock_damage = character:get_field("_StockDamage")
    for _, method in ipairs({ "setupAttackerInfo", "checkForceDie", "checkGuard" }) do -- checkGuard needs the results of the others
        stock_damage:call(method, hit, reference)
    end
    return info:get_field("_GuardReaction")
end

--- Get the current action of the hunter
--- @param character userdata The app.HunterCharacter
--- @return string action "category:index"
function HitReaction.get_action(character)
    local action = character:get_BaseActionController():get_CurrentActionID()
    return string.format("%d:%d", action._Category, action._Index)
end

--- Get the app.motion_track.HunterBasic of the current action
--- @param character userdata The app.HunterCharacter
--- @return userdata
function HitReaction.get_motion_track(character)
    return character:get_field("_HunterMotionSupporter"):get_field("_BaseBasicMotionSeq")
end

local function is_countering(character)
    local counters = COUNTERS[character:get_WeaponType()]
    return counters and counters[HitReaction.get_action(character)] and HitReaction.get_motion_track(character):get_field("_ActionFlag1")
end

-- Check if the hunter has just offset an attack, the game gives hyper armor against its other hits
local function has_offset(character)
    return character:call("checkHunterStatusFlag(app.HunterDef.STATUS_FLAG)", STATUS_HYPER_ARMOR)
        and character:get_WeaponHandling():call("get_ParryState") ~= OFFSET_NONE
end

-- Get the app.cHunterOperation of the master player
local function get_operation()
    return Utils.get_master_player_info():get_Controller():get_ControllerEntity():get_field("_Operation")
end

-- Request a move of the weapon if possible, returns true if it was requested
local function start_move(character, weapon, hit)
    local operation = get_operation()
    if operation:get_StopBTable() then return false end
    if os.clock() - stop_time >= RETRY_SECONDS then attempts = {} end
    local count = attempts[weapon] or 0
    if count >= MAX_ATTEMPTS then return false end
    local move = weapon.select_move(character, operation, hit)
    if not move then return false end

    attempts[weapon] = count + 1
    ignoring = { operation = operation:get_address(), move = move, start_time = os.clock(), updates = 0 }
    return true
end

-- Get the reactions that are turned on, the ones of the equipped weapon come first
local function get_enabled_reactions(character)
    local enabled = {}
    for _, weapon_type in ipairs({ character:get_WeaponType(), HitReaction.ANY_WEAPON }) do
        for _, weapon in ipairs(weapons[weapon_type] or {}) do
            if weapon.is_enabled(character) then enabled[#enabled + 1] = weapon end
        end
    end
    return enabled
end

local function stop_ignoring()
    ignoring = nil
    stop_time = os.clock()
end

-- React to the hit if possible, returns true if the hit should be ignored
local function try_react(hit)
    if not is_enemy_attack(hit) then return false end
    -- The hunter is created again when changing areas, which leaves the previous operation behind
    local operation = get_operation():get_address()
    if hit:get_CollisionLayer() == LAYER_OFFSET then
        offset_operation = operation
        return false
    end
    local character = Utils.get_master_character()
    if ignoring and ignoring.operation == operation then
        local is_ready = ignoring.move.is_ready
        if not is_ready or not is_ready(character) then return true end
        stop_ignoring()
        attempts = {} -- The move has started
    end

    if offset_operation == operation or has_offset(character) or is_countering(character) then return false end
    local is_guarded = HitReaction.get_guard_reaction(character, hit) ~= GUARD_REACTION_NONE
    for _, weapon in ipairs(get_enabled_reactions(character)) do
        local can_react = not is_guarded or (weapon.can_replace_guard and weapon.can_replace_guard(character))
        if can_react and start_move(character, weapon, hit) then return true end
    end
    return false
end

-- Apply the requested move on its first command update, and stop ignoring hits once it has started
local function update_move(operation)
    local character = Utils.get_master_character()
    if not character then return stop_ignoring() end

    ignoring.updates = ignoring.updates + 1
    if ignoring.updates == 1 then ignoring.move.apply(character, operation) end
    if ignoring.updates < START_FRAMES then return end
    local keep_ignoring = ignoring.move.keep_ignoring
    if not keep_ignoring or not keep_ignoring(character, os.clock() - ignoring.start_time) then stop_ignoring() end
end

local function create_hooks()
    sdk.hook(sdk.find_type_definition("app.HunterCharacter"):get_method("doHit_DamagePreProcess"), function(args)
        local hit = sdk.to_managed_object(args[3])
        -- True if the hitbox of a perfect dodge, a counter or an offset shot was hit, ignoring the first two would prevent them
        if sdk.to_int64(args[4]) & 0xFF ~= 0 and hit:get_CollisionLayer() ~= LAYER_OFFSET then return end
        local character = Utils.get_master_character()
        if not character or character:get_address() ~= sdk.to_int64(args[2]) then return end
        if #get_enabled_reactions(character) == 0 then return end
        thread.get_hook_storage().hit = hit
    end, function(retval)
        local hit = thread.get_hook_storage().hit
        if not hit or sdk.to_int64(retval) & 0xFFFFFFFF ~= HIT_SUCCESS then return retval end
        if try_react(hit) then return sdk.to_ptr(HIT_PASS) end
        return retval
    end)

    sdk.hook(sdk.find_type_definition("app.cHunterOperation"):get_method("updateCommand"), function(args)
        local address = sdk.to_int64(args[2])
        if offset_operation == address then
            offset_operation = nil
            -- Starting a move requested by another hit of the attack would interrupt the offset
            if ignoring then stop_ignoring() end
        end
        if not ignoring or address ~= ignoring.operation then return end
        local operation = sdk.to_managed_object(args[2])
        thread.get_hook_storage().operation = operation
        local move = ignoring.move
        if ignoring.updates == 0 then
            if move.start then move.start(operation) end
        elseif move.hold then
            move.hold(operation)
        end
    end, function(retval)
        local operation = thread.get_hook_storage().operation
        if operation then update_move(operation) end
        return retval
    end)
end

--- React to hits while a weapon is equipped (the hooks are created on the first call)
--- Reactions with the same weapon type are tried in the order they are registered
--- select_move returns the move to use for a hit, or nil to not react. A move has these functions:
---   start(operation) - Optional, called once, before the next command update
---   apply(character, operation) - Called once, after that command update
---   hold(operation) - Optional, called before the later command updates
---   keep_ignoring(character, seconds) - Optional, called after the later command updates, return true to keep ignoring hits
---   is_ready(character) - Optional, called for the hits in the meantime, return true to stop ignoring them
--- can_replace_guard is optional, return true to also react to hits the game would guard
--- @param weapon_type number app.WeaponDef.TYPE or HitReaction.ANY_WEAPON
--- @param weapon table { is_enabled = function(character) -> boolean, select_move = function(character, operation, hit) -> table|nil, can_replace_guard = (function(character) -> boolean)|nil }
function HitReaction.register(weapon_type, weapon)
    weapons[weapon_type] = weapons[weapon_type] or {}
    table.insert(weapons[weapon_type], weapon)
    if hooks_created then return end
    hooks_created = true
    create_hooks()
end

--- Check if the current action can be canceled into a command, even if it's too early to do so
--- @param operation userdata The app.cHunterOperation
--- @param cancel_index number The cancel index of the command, some commands are used by more than one
--- @param command number app.PlayerCommand.TYPE
--- @return boolean
function HitReaction.has_command(operation, cancel_index, command)
    return operation:call("containsCancelIndexInCurrentBTableNoLock(System.Int32, app.AppActionDef.LAYER, app.PlayerCommand.TYPE)", cancel_index, LAYER_BASE, command)
end

--- Check if the game accepts a command right now
--- @param operation userdata The app.cHunterOperation
--- @param command number app.PlayerCommand.TYPE
--- @return boolean
function HitReaction.is_accepted(operation, command)
    return operation:get_CommandController():call("checkCancelMotion(System.Int32)", command)
end

return HitReaction
