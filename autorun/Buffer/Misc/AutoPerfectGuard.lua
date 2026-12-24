local HitReaction = require("Buffer.Misc.HitReaction")

--- AutoPerfectGuard
--- Reacts to hits with the guard of the equipped weapon, the same attack is then perfectly guarded when it's reported again
local AutoPerfectGuard = {}

local COMMAND_KEEP_ATTACK_SP = 57 -- app.PlayerCommand.TYPE, the guard button being held
local GUARD_COMMANDS = { COMMAND_KEEP_ATTACK_SP, 26, 24 } -- The Heavy Bowgun uses ATTACK_00_01, or ATTACK_01 while charging a Wyvernblast Ignition
local CANCEL_GUARD = 8 -- Cancel index of app.motion_track.WpCancelBase._Guard, shared by every weapon that can guard
local PAD_ATTACK_SP = 2 -- app.PlayerKey.PAD.ATTACK_SP
local WEAPON_LANCE, WEAPON_HEAVY_BOWGUN = 6, 12 -- app.WeaponDef.TYPE
local STATUS_PERFECT_GUARD = 4 -- app.HunterDef.STATUS_FLAG.TECHNICAL_GUARD, set during the first moments of a guard
local PERFECT_GUARD_REACTIONS = { [4] = true, [5] = true, [6] = true } -- app.HunterDef.GUARD_REACTION, TECHNICAL, TECHNICAL_M and BLOCK (a Power Clash)
local FLAG_DISABLE_GUARD_START = 65 -- app.HunterDef.BTABLE_COMMAND_FLAG.DISABLE_GUARD_START, set while the Heavy Bowgun shoots
local LAYER_BASE = 0 -- app.AppActionDef.LAYER.BASE
local ACTION_GUARD, ACTION_LANCE_CANCEL_GUARD = "1:141", "2:68"
local START_LIMIT_SECONDS = 0.15 -- A guard can perfectly guard within a few frames, this stops ignoring hits if it never does

-- Actions ("category:index") of a guard, from its start to the reactions to guarded hits
local GUARD_ACTIONS = {}
for index = 141, 149 do GUARD_ACTIONS["1:" .. index] = true end

local is_laser_guard = sdk.find_type_definition("app.HunterUtil"):get_method("isLaserGuardShellObject")

local function is_perfect_guarding(character)
    return character:call("checkHunterStatusFlag(app.HunterDef.STATUS_FLAG)", STATUS_PERFECT_GUARD)
end

-- Check if the hit would be perfectly guarded if the hunter started to guard now
local function can_perfect_guard(character, hit)
    -- The game has already decided that it won't be
    if is_perfect_guarding(character) then return false end
    -- Lasers can't be perfectly guarded, and the game would remember this one as guarded
    if is_laser_guard:call(nil, hit:get_AttackObj(), character:get_WeaponType()) then return false end
    local status_flags = character:get_HunterStatus():get_HunterStatusFlag()
    status_flags:call("on(System.UInt32)", STATUS_PERFECT_GUARD)
    local reaction = HitReaction.get_guard_reaction(character, hit)
    status_flags:call("off(System.UInt32)", STATUS_PERFECT_GUARD)
    return PERFECT_GUARD_REACTIONS[reaction] == true
end

-- Hold the guard button until the next command update
local function hold_guard(operation, is_trigger)
    local request = sdk.create_instance("app.PlayerDef.cAdditionalInputRequest")
    request:call(".ctor")
    request:set_field("_Pad", PAD_ATTACK_SP)
    request:set_field("_OnTrigger", is_trigger)
    request:set_field("_On", true)
    operation:get_CommandController():call("requestAdditinalInput(app.PlayerDef.cAdditionalInputRequest)", request)
end

local function request_lance_guard(character)
    local action = ValueType.new(sdk.find_type_definition("ace.ACTION_ID"))
    action._Category, action._Index = 2, 68
    character:call("changeActionRequest(app.AppActionDef.LAYER, ace.ACTION_ID, System.Boolean)", LAYER_BASE, action, false)
end

local function is_starting_guard(character, seconds)
    local action = HitReaction.get_action(character)
    local is_guard = action == ACTION_GUARD or (action == ACTION_LANCE_CANCEL_GUARD and character:get_WeaponType() == WEAPON_LANCE)
    return is_guard and seconds <= START_LIMIT_SECONDS
end

-- The Heavy Bowgun also guards while it isn't attacking, without the player doing anything
local function is_guarding_by_itself(character)
    return character:get_WeaponType() == WEAPON_HEAVY_BOWGUN and not GUARD_ACTIONS[HitReaction.get_action(character)]
end

-- Check if the game would start a guard right now
local function can_guard_now(character, operation, command)
    return HitReaction.is_accepted(operation, command)
        and not character:call("checkHunterBTableCommandFlag(app.HunterDef.BTABLE_COMMAND_FLAG)", FLAG_DISABLE_GUARD_START)
end

--- Create the reaction, to pass to HitReaction.register
--- @param options table { is_enabled = function() -> boolean, cancels_attacks = function() -> boolean }
--- @return table reaction
function AutoPerfectGuard.new(options)
    -- Get the command that starts a guard in the current action, nil if it can't be used
    local function get_guard_command(character, operation)
        for _, command in ipairs(GUARD_COMMANDS) do
            if HitReaction.has_command(operation, CANCEL_GUARD, command) then
                return (options.cancels_attacks() or can_guard_now(character, operation, command)) and command or nil
            end
        end
        return nil
    end

    local function create_guard(command)
        local guard = {
            apply = function(character, operation)
                -- The action might have changed since the hit, and accepting a command doesn't check it
                if get_guard_command(character, operation) ~= command then return end
                if character:get_WeaponType() == WEAPON_LANCE and not HitReaction.is_accepted(operation, command) then
                    -- The Lance checks if the attack can be canceled on its own
                    request_lance_guard(character)
                else
                    -- The game skips the guard while this is set, even if its command is accepted
                    character:call("offHunterBTableCommandFlag(app.HunterDef.BTABLE_COMMAND_FLAG)", FLAG_DISABLE_GUARD_START)
                    operation:get_CommandResult():enableCancelCommand(command)
                end
            end,
            is_ready = is_perfect_guarding,
            keep_ignoring = is_starting_guard
        }
        if command == COMMAND_KEEP_ATTACK_SP then -- The guard ends when the button isn't held
            guard.start = function(operation) hold_guard(operation, true) end
            guard.hold = function(operation) hold_guard(operation, false) end
        end
        return guard
    end

    return {
        is_enabled = function(character) return options.is_enabled() and character:get_IsWeaponOn() end,
        can_replace_guard = is_guarding_by_itself,
        select_move = function(character, operation, hit)
            local command = get_guard_command(character, operation)
            if command and can_perfect_guard(character, hit) then return create_guard(command) end
            return nil
        end
    }
end

return AutoPerfectGuard
