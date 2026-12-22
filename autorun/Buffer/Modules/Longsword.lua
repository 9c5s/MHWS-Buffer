local ModuleBase = require("Buffer.Misc.ModuleBase")
local Language = require("Buffer.Misc.Language")
local Utils = require("Buffer.Misc.Utils")
local HitReaction = require("Buffer.Misc.HitReaction")

local Module = ModuleBase:new("long_sword", {
    aura_level = -1,
    max_aura_gauge = false,
    max_spirit_gauge = false,
    auto_counter = false,
    auto_counter_cancel = false
})

local WEAPON_LONG_SWORD = 3 -- app.WeaponDef.TYPE.TACHI
local AURA_RED = 4 -- app.Wp03Def.AURA_LEVEL.RED
local SPIRIT_ROUNDSLASH = 13 -- Action index in category 2
local IAI_LIMIT_SECONDS = 0.1 -- The Iai Spirit Slash's counter hitbox appears after a frame, this stops ignoring hits if it never does
local FORESIGHT_HITBOX_SECONDS = 0.5 -- The game creates its own counter hitbox within this time of a Foresight Slash, and another one can't start this soon

local counter_hitbox_seen = false
local foresight_time = -math.huge -- When the last Foresight Slash was requested
local foresight_hitbox_created = false

-- Check if a Foresight Slash would start and counter, these conditions aren't part of the command so has_command and is_accepted ignore them
local function can_foresight_counter(character)
    local handling = character:get_WeaponHandling()
    local spirit_gauge = handling:call("get_RenkiGauge"):get_field("_Value")
    if handling:call("get_AuraLevel") == AURA_RED then return spirit_gauge > 0 end
    -- A Spirit Roundslash can only be followed by a Foresight Slash with a red aura
    local action = character:get_BaseActionController():get_CurrentActionID()
    if action._Category == 2 and action._Index == SPIRIT_ROUNDSLASH then return false end
    return spirit_gauge > 0 or handling:call("isPreRedAura")
end

-- An Iai Spirit Slash isn't invincible when it starts, so keep ignoring hits until the hitbox that counters them has been out for a frame
local function is_waiting_for_iai_hitbox(character, seconds)
    if counter_hitbox_seen or seconds > IAI_LIMIT_SECONDS then return false end
    local controller = character:get_BaseActionController()
    local action = controller:get_CurrentActionID()
    if action._Category ~= 2 or action._Index < 26 or action._Index > 29 then return false end -- One action for each aura level
    counter_hitbox_seen = controller:get_CurrentAction():get_field("_MikiriShell") ~= nil
    return true
end

-- The counter hitbox of a Foresight Slash with a red aura appears too late for quick attacks, so create it on the action's first update instead
local function update_foresight_hitbox(action_address)
    if os.clock() - foresight_time > FORESIGHT_HITBOX_SECONDS then return end
    local character = Utils.get_master_character()
    if not character or character:get_BaseActionController():get_CurrentAction():get_address() ~= action_address then return end
    -- The game creates a hitbox when this is true, a second one would counter the same attack again
    character:get_field("_HunterMotionSupporter"):get_field("_BaseBasicMotionSeq"):set_field("_ActionTrg1", not foresight_hitbox_created)
    foresight_hitbox_created = true
end

-- command is an app.PlayerCommand.TYPE, cancel_index is from app.motion_track.Wp03Cancel
local IAI_SPIRIT_SLASH = { command = 27, cancel_index = 30, can_counter = function() return true end, keep_ignoring = is_waiting_for_iai_hitbox }
local FORESIGHT_SLASH = { command = 32, cancel_index = 16, can_counter = can_foresight_counter }

-- Get the counter that can be used in the current action, otherwise nil
local function get_counter(character, operation)
    for _, counter in ipairs({ IAI_SPIRIT_SLASH, FORESIGHT_SLASH }) do
        if HitReaction.has_command(operation, counter.cancel_index, counter.command) then
            local is_accepted = Module.data.auto_counter_cancel or HitReaction.is_accepted(operation, counter.command)
            return is_accepted and counter.can_counter(character) and counter or nil
        end
    end
    return nil
end

local function select_move(character, operation)
    local counter = get_counter(character, operation)
    if not counter then return nil end
    counter_hitbox_seen = false
    return {
        apply = function(current_character, current_operation)
            -- The action might have changed since the hit, and accepting a command doesn't check it
            if get_counter(current_character, current_operation) ~= counter then return end
            current_operation:get_CommandResult():enableCancelCommand(counter.command)
            if counter == FORESIGHT_SLASH then foresight_time, foresight_hitbox_created = os.clock(), false end
        end,
        keep_ignoring = counter.keep_ignoring
    }
end

function Module.create_hooks()
    
    Module:init_stagger("long_sword_handling_update", 10)
    sdk.hook(sdk.find_type_definition("app.cHunterWp03Handling"):get_method("doUpdate"), function(args) 
        if not Module:is_active() then return end
        local managed = sdk.to_managed_object(args[2])
        if not Module:weapon_hook_guard(managed, "app.cHunterWp03Handling") then return end

        if not Module:should_execute_staggered("long_sword_handling_update") then return end

        -- Aura level
        if Module.data.aura_level ~= -1 then
            local current_aura_level = managed:get_field("<AuraLevel>k__BackingField")
            local target_aura_level = Module.data.aura_level
            if current_aura_level == 1 and target_aura_level == 1 then -- If setting to 1 from 0, need to fill the gauge to activate
                managed:get_field("<AuraGauge>k__BackingField"):set_field("_Value", 200)
            end
            managed:set_field("<AuraLevel>k__BackingField", Module.data.aura_level+1)
        end

        -- Max aura gauge
        if Module.data.max_aura_gauge then 
            managed:get_field("<AuraGauge>k__BackingField"):set_field("_Value", 195) 
        end

        -- Max spirit gauge
        if Module.data.max_spirit_gauge then 
            managed:get_field("<RenkiGauge>k__BackingField"):set_field("_Value", 100)
        end

        --? <KabutowariAuraLevel>k__BackingField -- The dropping from the sky attack, not sure what it does besides that it's associated with that
        --? _KijinChargeLv -- Not sure

    end)

    sdk.hook(sdk.find_type_definition("app.Wp03Action.cMikiriSlash"):get_method("doUpdate"), function(args)
        update_foresight_hitbox(sdk.to_int64(args[2]))
    end)

    -- Auto Counter, the weapon counts as sheathed at the end of a Spirit Roundslash so that isn't checked
    HitReaction.register(WEAPON_LONG_SWORD, {
        is_enabled = function() return Module.data.auto_counter end,
        select_move = select_move
    })
end

function Module.add_ui()
    local changed, any_changed = false, false
    local languagePrefix = Module.title .. "."
       
    changed, Module.data.aura_level = imgui.slider_int(Language.get(languagePrefix .. "aura_level"), Module.data.aura_level, -1, 3, Module.data.aura_level == -1 and Language.get("base.disabled") or "%d")   
    any_changed = any_changed or changed

    changed, Module.data.max_aura_gauge = imgui.checkbox(Language.get(languagePrefix .. "max_aura_gauge"), Module.data.max_aura_gauge)
    any_changed = any_changed or changed

    changed, Module.data.max_spirit_gauge = imgui.checkbox(Language.get(languagePrefix .. "max_spirit_gauge"), Module.data.max_spirit_gauge)
    any_changed = any_changed or changed

    changed, Module.data.auto_counter = imgui.checkbox(Language.get(languagePrefix .. "auto_counter"), Module.data.auto_counter)
    any_changed = any_changed or changed
    if Module.data.auto_counter then
        changed, Module.data.auto_counter_cancel = imgui.checkbox(Language.get(languagePrefix .. "auto_counter_cancel"), Module.data.auto_counter_cancel)
        any_changed = any_changed or changed
    end

    return any_changed
end

return Module
