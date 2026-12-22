local Utils = require("Buffer.Misc.Utils")

--- HitReaction
--- Reacts to hits with a move of the equipped weapon, hits are ignored until the move has started
local HitReaction = {
    ANY_WEAPON = -1 -- Weapon type for a reaction shared by every weapon, used when the weapon's own can't react
}

local HIT_SUCCESS, HIT_PASS = 0, 2 -- app.Hit.RESULT, PASS doesn't register the hit so the same attack is reported again while it overlaps
local DAMAGE_TYPE_NONE, DAMAGE_TYPE_GESTURE = -1, 5 -- app.HitDef.DAMAGE_TYPE, GESTURE makes the hunter react to a nearby attack without being interrupted
local CONDITION_NONE = 0 -- app.HitDef.CONDITION.NONE
local GUARD_TYPE_UNGUARDABLE, GUARD_TYPE_SKILL, GUARD_TYPE_SKILL_ALL_RANGE = 2, 3, 4 -- app.Hit.GUARD_TYPE
local LAYER_OFFSET = 18 -- app.CollisionFilter.LAYER.ATTACK_PARRY_GET, the hitbox of an offset attack
local OFFSET_NONE = 0 -- app.HunterDef.PARRY_STATE.NONE
local STATUS_GUARD, STATUS_POWER_GUARD, STATUS_PERFECT_GUARD, STATUS_HYPER_ARMOR = 2, 3, 4, 8 -- app.HunterDef.STATUS_FLAG
local SKILL_GUARD_UP = 28 -- app.HunterDef.Skill.HunterSkill_027
local WEAPON_LANCE = 6 -- app.WeaponDef.TYPE.LANCE
local LAYER_BASE = 0 -- app.AppActionDef.LAYER.BASE
local START_FRAMES = 2 -- Invincibility starts at the end of the move's first frame, so hits are ignored until the next frame
local MAX_ATTEMPTS = 2 -- Requests in a row that can ignore hits without the move starting
local RETRY_SECONDS = 0.15 -- A move protects the hunter for longer than this once it starts, so a request made sooner means the last move didn't start

local weapons = {} -- Registered reactions by app.WeaponDef.TYPE or ANY_WEAPON
local hooks_created = false
local ignoring = nil -- The requested move while hits are ignored: { operation = address, move = table, start_time = number, updates = number }
local stop_time = -math.huge -- When hits stopped being ignored
local attempts = 0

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

local function has_status(character, status)
    return character:call("checkHunterStatusFlag(app.HunterDef.STATUS_FLAG)", status)
end

-- Check if the hunter is guarding against the hit, with the same conditions as app.cHunterStockDamage.checkGuard
local function is_guarded(character, hit)
    local is_power_guard = has_status(character, STATUS_POWER_GUARD)
    if not is_power_guard and not has_status(character, STATUS_GUARD) and not has_status(character, STATUS_PERFECT_GUARD) then return false end

    local guard_type = hit:get_AttackData():get_field("_GuardType")
    if guard_type == GUARD_TYPE_UNGUARDABLE then return false end
    if (guard_type == GUARD_TYPE_SKILL or guard_type == GUARD_TYPE_SKILL_ALL_RANGE)
        and not character:get_HunterSkill():call("checkSkillActive(app.HunterDef.Skill)", SKILL_GUARD_UP) then
        return false
    end

    local weapon_type = character:get_WeaponType()
    local params = sdk.get_managed_singleton("app.PlayerManager"):get_Catalog():call("getWeaponActionParam(app.WeaponDef.TYPE)", weapon_type)
    local degree = params:get_field(is_power_guard and weapon_type == WEAPON_LANCE and "_PowerGuardDegree" or "_GuardDegree")
    local direction = character:get_WeaponHandling():call("getOverwriteGuardDir")
    return sdk.find_type_definition("app.HunterUtil"):get_method("isValidGuardDeg"):call(nil, hit, degree, direction)
end

-- Check if the hunter has just offset an attack, the game gives hyper armor against its other hits
local function has_offset(character)
    return has_status(character, STATUS_HYPER_ARMOR) and character:get_WeaponHandling():call("get_ParryState") ~= OFFSET_NONE
end

-- Get the app.cHunterOperation of the master player
local function get_operation()
    return Utils.get_master_player_info():get_Controller():get_ControllerEntity():get_field("_Operation")
end

-- Request a move of the weapon if possible, returns true if it was requested
local function start_move(character, weapon)
    local operation = get_operation()
    if operation:get_StopBTable() then return false end
    local move = weapon.select_move(character, operation)
    if not move then return false end

    local is_retry = os.clock() - stop_time < RETRY_SECONDS
    if is_retry and attempts >= MAX_ATTEMPTS then return false end
    attempts = is_retry and attempts + 1 or 1

    ignoring = { operation = operation:get_address(), move = move, start_time = os.clock(), updates = 0 }
    return true
end

-- Get the reactions that are turned on, the one of the equipped weapon comes first
local function get_enabled_reactions(character)
    local enabled = {}
    for _, weapon_type in ipairs({ character:get_WeaponType(), HitReaction.ANY_WEAPON }) do
        local weapon = weapons[weapon_type]
        if weapon and weapon.is_enabled(character) then enabled[#enabled + 1] = weapon end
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
    if hit:get_CollisionLayer() == LAYER_OFFSET then
        -- Canceling into a move requested by another hit of the attack would interrupt the offset
        if ignoring then stop_ignoring() end
        return false
    end
    -- The hunter is created again when changing areas, which leaves the previous operation behind
    if ignoring and ignoring.operation == get_operation():get_address() then return true end

    local character = Utils.get_master_character()
    if is_guarded(character, hit) or has_offset(character) then return false end
    for _, weapon in ipairs(get_enabled_reactions(character)) do
        if start_move(character, weapon) then return true end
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
        -- True if the hitbox of a perfect dodge or a counter was hit, ignoring it would prevent them
        if sdk.to_int64(args[4]) & 0xFF ~= 0 then return end
        local character = Utils.get_master_character()
        if not character or character:get_address() ~= sdk.to_int64(args[2]) then return end
        if #get_enabled_reactions(character) == 0 then return end
        thread.get_hook_storage().hit = sdk.to_managed_object(args[3])
    end, function(retval)
        local hit = thread.get_hook_storage().hit
        if not hit or sdk.to_int64(retval) & 0xFFFFFFFF ~= HIT_SUCCESS then return retval end
        if try_react(hit) then return sdk.to_ptr(HIT_PASS) end
        return retval
    end)

    sdk.hook(sdk.find_type_definition("app.cHunterOperation"):get_method("updateCommand"), function(args)
        if not ignoring or sdk.to_int64(args[2]) ~= ignoring.operation then return end
        local operation = sdk.to_managed_object(args[2])
        thread.get_hook_storage().operation = operation
        if ignoring.updates == 0 and ignoring.move.start then ignoring.move.start(operation) end
    end, function(retval)
        local operation = thread.get_hook_storage().operation
        if operation then update_move(operation) end
        return retval
    end)
end

--- React to hits while a weapon is equipped (the hooks are created on the first call)
--- select_move returns the move to use for a hit, or nil to take the hit. A move has these functions:
---   start(operation) - Optional, called once, before the next command update
---   apply(character, operation) - Called once, after that command update
---   keep_ignoring(character, seconds) - Optional, called after the later command updates, return true to keep ignoring hits
--- @param weapon_type number app.WeaponDef.TYPE or HitReaction.ANY_WEAPON
--- @param weapon table { is_enabled = function(character) -> boolean, select_move = function(character, operation) -> table|nil }
function HitReaction.register(weapon_type, weapon)
    weapons[weapon_type] = weapon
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
