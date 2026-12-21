local Utils = require("Buffer.Misc.Utils")

--- HitReaction
--- Reacts to hits with a move of the equipped weapon, hits are ignored until the move has started
local HitReaction = {}

local HIT_SUCCESS, HIT_PASS = 0, 2 -- app.Hit.RESULT, PASS doesn't register the hit so the same attack is reported again while it overlaps
local DAMAGE_TYPE_NONE, DAMAGE_TYPE_GESTURE = -1, 5 -- app.HitDef.DAMAGE_TYPE, GESTURE makes the hunter react to a nearby attack without being interrupted
local CONDITION_NONE = 0 -- app.HitDef.CONDITION.NONE
local DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST = 7, 12 -- app.PlayerCommand.TYPE, DODGE to DODGE_RIGHT (which ones are used depends on the action)
local CANCEL_DODGE = 3 -- Cancel index of app.motion_track.WpCancelBase._Dodge, shared by every weapon dodge
local LAYER_BASE = 0 -- app.AppActionDef.LAYER.BASE
local PAD_DODGE = 7 -- app.PlayerKey.PAD.DODGE
local STAMINA_BASIC_DODGE = 2 -- app.HunterStaminaUseTrigger.TYPE_Fixed.BASIC_DODGE, checked before every weapon dodge
local START_FRAMES = 2 -- Invincibility starts at the end of the move's first frame, so hits are ignored until the next frame
local MAX_ATTEMPTS = 2 -- Requests in a row that can ignore hits without the move starting
local RETRY_SECONDS = 0.15 -- A move protects the hunter for longer than this once it starts, so a request made sooner means the last move didn't start

local weapons = {} -- Registered weapons by app.WeaponDef.TYPE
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

    if move.start then move.start(operation) end
    ignoring = { operation = operation:get_address(), move = move, start_time = os.clock(), updates = 0 }
    return true
end

-- React to the hit if possible, returns true if the hit should be ignored
local function try_react(hit)
    if not is_enemy_attack(hit) then return false end
    -- The hunter is created again when changing areas, which leaves the previous operation behind
    if ignoring and ignoring.operation == get_operation():get_address() then return true end

    local character = Utils.get_master_character()
    return start_move(character, weapons[character:get_WeaponType()])
end

local function stop_ignoring()
    ignoring = nil
    stop_time = os.clock()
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
        local weapon = weapons[character:get_WeaponType()]
        if not weapon or not weapon.is_enabled(character) then return end
        thread.get_hook_storage().hit = sdk.to_managed_object(args[3])
    end, function(retval)
        local hit = thread.get_hook_storage().hit
        if not hit or sdk.to_int64(retval) & 0xFFFFFFFF ~= HIT_SUCCESS then return retval end
        if try_react(hit) then return sdk.to_ptr(HIT_PASS) end
        return retval
    end)

    sdk.hook(sdk.find_type_definition("app.cHunterOperation"):get_method("updateCommand"), function(args)
        if not ignoring or sdk.to_int64(args[2]) ~= ignoring.operation then return end
        thread.get_hook_storage().operation = sdk.to_managed_object(args[2])
    end, function(retval)
        local operation = thread.get_hook_storage().operation
        if operation then update_move(operation) end
        return retval
    end)
end

--- React to hits while a weapon is equipped (the hooks are created on the first call)
--- select_move returns the move to use for a hit, or nil to take the hit. A move has these functions:
---   start(operation) - Optional, called when the hit is ignored
---   apply(character, operation) - Called once, after the next command update
---   keep_ignoring(character, seconds) - Optional, called after the later command updates, return true to keep ignoring hits
--- @param weapon_type number app.WeaponDef.TYPE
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

-- Add a single press of the dodge button, the game picks the dodge and its direction
local function press_dodge(operation)
    local request = sdk.create_instance("app.PlayerDef.cAdditionalInputRequest")
    request:call(".ctor")
    request:set_field("_Pad", PAD_DODGE)
    request:set_field("_OnTrigger", true)
    request:set_field("_On", true)
    operation:get_CommandController():call("requestAdditinalInput(app.PlayerDef.cAdditionalInputRequest)", request)
end

-- Cancel the current action into the pressed dodge
local function cancel_into_dodge(operation)
    -- A dodge pressed too early is still a normal command, it's only missing from the cancel commands
    local result = operation:get_CommandResult()
    for command = DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST do
        if result:checkNormalCommand(command) then result:enableCancelCommand(command) end
    end
end

--- Dodge shared by the weapons that dodge, to pass to HitReaction.register
--- @param options table { is_enabled = function(character) -> boolean, cancels_attacks = function() -> boolean, ignores_stamina = function(character) -> boolean (optional) }
--- @return table weapon
function HitReaction.new_dodge(options)
    local function can_dodge(character, operation)
        if not (options.ignores_stamina and options.ignores_stamina(character))
            and not character:get_HunterStamina():call("checkStaminaEnough(app.HunterStaminaUseTrigger.TYPE_Fixed)", STAMINA_BASIC_DODGE) then
            return false
        end

        for command = DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST do
            if HitReaction.is_accepted(operation, command) then return true end
            if options.cancels_attacks() and HitReaction.has_command(operation, CANCEL_DODGE, command) then return true end
        end
        return false
    end

    local dodge = {
        start = press_dodge,
        apply = function(_, operation)
            if options.cancels_attacks() then cancel_into_dodge(operation) end
        end
    }

    return {
        is_enabled = options.is_enabled,
        select_move = function(character, operation)
            if can_dodge(character, operation) then return dodge end
            return nil
        end
    }
end

return HitReaction
