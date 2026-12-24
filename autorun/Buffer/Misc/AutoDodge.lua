local HitReaction = require("Buffer.Misc.HitReaction")

--- AutoDodge
--- Reacts to hits with the dodge of the equipped weapon
local AutoDodge = {}

local DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST = 7, 12 -- app.PlayerCommand.TYPE, DODGE to DODGE_RIGHT (which ones are used depends on the action)
local CANCEL_DODGE = 3 -- Cancel index of app.motion_track.WpCancelBase._Dodge, shared by every weapon dodge
local PAD_DODGE = 7 -- app.PlayerKey.PAD.DODGE
local STAMINA_BASIC_DODGE, STAMINA_STEP_DODGE = 2, 3 -- app.HunterStaminaUseTrigger.TYPE_Fixed
local WEAPON_LANCE, WEAPON_SWITCH_AXE, WEAPON_HEAVY_BOWGUN, WEAPON_LIGHT_BOWGUN = 6, 8, 12, 13 -- app.WeaponDef.TYPE
local LAYER_BASE = 0 -- app.AppActionDef.LAYER.BASE
local COMMAND_DODGE_NEUTRAL = 8 -- app.PlayerCommand.TYPE.DODGE_NEUTRAL
local BOWGUN_CAN_STEP = 22 -- app.WeaponDef.CONTINUE_FLAG.WPGUN_CAN_STEP_DODGE
local PHASE_1, PHASE_2 = 0, 1 -- app.HunterDef.ACTION_PHASE

-- Actions ("category:index") by app.WeaponDef.TYPE
local COUNTERS = { -- A hit makes these counter while _ActionFlag1 is set
    [0] = { ["2:15"] = true, ["2:17"] = true }, -- Great Sword tackles
    [5] = { ["2:21"] = true, ["2:22"] = true, ["2:23"] = true }, -- Hunting Horn hilt stabs
    [WEAPON_SWITCH_AXE] = { ["2:31"] = true } -- Counter rising slash
}
local SLIDES = { -- The game doesn't check stamina when dodging out of these, or only during one phase of the action
    [1] = { ["2:40"] = true, ["2:41"] = PHASE_1, ["2:42"] = PHASE_1, ["2:43"] = true, ["2:44"] = true, ["2:45"] = PHASE_1, ["2:46"] = PHASE_1 },
    [2] = { ["2:35"] = true, ["2:39"] = true },
    [7] = { ["1:7"] = true, ["2:61"] = true, ["2:62"] = true, ["2:63"] = true, ["2:64"] = true },
    [9] = { ["2:51"] = true, ["2:52"] = true, ["2:53"] = true, ["2:54"] = PHASE_2, ["2:55"] = PHASE_2, ["2:56"] = PHASE_2 }
}

-- Get the value of the current action, nil if it isn't listed
local function find_action(character, actions_by_weapon)
    local actions = actions_by_weapon[character:get_WeaponType()]
    if not actions then return nil end
    local action = character:get_BaseActionController():get_CurrentActionID()
    return actions[string.format("%d:%d", action._Category, action._Index)]
end

-- Get the app.motion_track.HunterBasic of the current action
local function get_motion_track(character)
    return character:get_field("_HunterMotionSupporter"):get_field("_BaseBasicMotionSeq")
end

local function is_countering(character)
    return find_action(character, COUNTERS) and get_motion_track(character):get_field("_ActionFlag1")
end

local function is_sliding(character)
    local phase = find_action(character, SLIDES)
    return phase == true or (phase and get_motion_track(character):get_field("_ActionPhase") == phase)
end

-- Check if the current action is a Switch Axe attack that can be canceled into a sword mode dodge, idling and moving use the DODGE command instead
local function is_sword_attack(operation)
    local sword_dodge = ValueType.new(sdk.find_type_definition("ace.ACTION_ID"))
    sword_dodge._Category, sword_dodge._Index = 2, 55
    return operation:call("containsActionInCurrentBTableNoLock(ace.ACTION_ID, app.AppActionDef.LAYER, app.PlayerCommand.TYPE)",
        sword_dodge, LAYER_BASE, COMMAND_DODGE_NEUTRAL)
end

-- Get the stamina use the game checks before a dodge, nil if it doesn't check
local function get_stamina_use(character, operation)
    local weapon_type = character:get_WeaponType()
    if weapon_type == WEAPON_LANCE then return STAMINA_STEP_DODGE end
    if weapon_type == WEAPON_HEAVY_BOWGUN or weapon_type == WEAPON_LIGHT_BOWGUN then
        local can_step = character:call("checkWeaponContinueFlag(app.WeaponDef.CONTINUE_FLAG)", BOWGUN_CAN_STEP)
        return can_step and STAMINA_STEP_DODGE or STAMINA_BASIC_DODGE
    end
    if weapon_type == WEAPON_SWITCH_AXE and is_sword_attack(operation) then return nil end
    if is_sliding(character) then return nil end
    return STAMINA_BASIC_DODGE
end

local function has_stamina(character, operation)
    local use = get_stamina_use(character, operation)
    return not use or character:get_HunterStamina():call("checkStaminaEnough(app.HunterStaminaUseTrigger.TYPE_Fixed)", use)
end

-- Set how long the game waits before it accepts a press of the dodge button, returns the previous delay
local function set_dodge_delay(operation, seconds)
    local controller = operation:get_CommandController()
    local previous = controller:get_MergedVirtualInput():getLaggedKey(PAD_DODGE):get_LagTime()
    controller:call("setKeyLagTime(app.PlayerKey.PAD, System.Single)", PAD_DODGE, seconds)
    return previous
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

--- Create the reaction, to pass to HitReaction.register
--- @param options table { is_enabled = function() -> boolean, cancels_attacks = function() -> boolean }
--- @return table reaction
function AutoDodge.new(options)
    local function can_dodge(character, operation)
        if is_countering(character) or not has_stamina(character, operation) then return false end
        for command = DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST do
            if HitReaction.is_accepted(operation, command) then return true end
            if options.cancels_attacks() and HitReaction.has_command(operation, CANCEL_DODGE, command) then return true end
        end
        return false
    end

    local dodge_delay
    local dodge = {
        start = function(operation)
            -- A few weapons have a delay, the attack would hit before the dodge starts
            dodge_delay = set_dodge_delay(operation, 0)
            press_dodge(operation)
        end,
        apply = function(_, operation)
            set_dodge_delay(operation, dodge_delay)
            if options.cancels_attacks() then cancel_into_dodge(operation) end
        end
    }

    return {
        is_enabled = function(character) return options.is_enabled() and character:get_IsWeaponOn() end,
        select_move = function(character, operation)
            if can_dodge(character, operation) then return dodge end
            return nil
        end
    }
end

return AutoDodge
