local ModuleBase = require("Buffer.Misc.ModuleBase")
local Language = require("Buffer.Misc.Language")
local Utils = require("Buffer.Misc.Utils")

local Module = ModuleBase:new("bow", 
    {
        charge_level = -1,
        all_arrow_types = false,
        unlimited_bottles = false,
        max_trick_arrow_gauge = false,
        unlimited_bladescale = false,
        always_critical_distance = false,
        unlimited_tracer_duration = false,
        auto_dodge = false,
        auto_dodge_cancel = false
    }
)

local WEAPON_BOW = 11 -- app.WeaponDef.TYPE.BOW
local HIT_SUCCESS, HIT_PASS = 0, 2 -- app.Hit.RESULT, PASS doesn't register the hit so the same attack is reported again while it overlaps
local DAMAGE_TYPE_NONE, DAMAGE_TYPE_GESTURE = -1, 5 -- app.HitDef.DAMAGE_TYPE, GESTURE makes the hunter react to a nearby attack without being interrupted
local CONDITION_NONE = 0 -- app.HitDef.CONDITION.NONE
local DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST = 7, 12 -- app.PlayerCommand.TYPE, DODGE to DODGE_RIGHT (which ones are used depends on the action)
local CANCEL_DODGE = 3 -- Cancel index of app.motion_track.WpCancelBase._Dodge, the Charging Sidestep uses it too
local LAYER_BASE = 0 -- app.AppActionDef.LAYER.BASE
local PAD_DODGE = 7 -- app.PlayerKey.PAD.DODGE
local STAMINA_BASIC_DODGE = 2 -- app.HunterStaminaUseTrigger.TYPE_Fixed.BASIC_DODGE, checked before every bow dodge including the Charging Sidestep
local DODGE_START_FRAMES = 2 -- Invincibility starts at the end of the dodge's first frame, so hits are ignored until the next frame

-- Local variables
local tetrad_shot_active = false
local dodge_start_frames = 0
local cancel_operation = nil -- Address of the app.cHunterOperation that should cancel into a dodge on its next command update

-- Check if the hit is an attack from a monster or the environment that is worth dodging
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

-- Check if the current action can be canceled into a dodge, even if it's too early to do so
local function has_dodge_command(operation, command)
    return operation:call("containsCancelIndexInCurrentBTableNoLock(System.Int32, app.AppActionDef.LAYER, app.PlayerCommand.TYPE)", CANCEL_DODGE, LAYER_BASE, command)
end

-- Get the operation if a dodge input would be accepted right now, otherwise nil
local function get_dodge_receiver(character)
    local operation = Utils.get_master_player_info():get_Controller():get_ControllerEntity():get_field("_Operation")
    if operation:get_StopBTable() then return nil end

    local stamina = character:get_HunterStamina()
    if not stamina:call("checkStaminaEnough(app.HunterStaminaUseTrigger.TYPE_Fixed)", STAMINA_BASIC_DODGE) then return nil end

    local commands = operation:get_CommandController()
    for command = DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST do
        if commands:call("checkCancelMotion(System.Int32)", command) then return operation end
        if Module.data.auto_dodge_cancel and has_dodge_command(operation, command) then return operation end
    end
    return nil
end

-- Add a single press of the dodge button, the game picks the dodge and its direction
local function press_dodge(operation)
    local request = sdk.create_instance("app.PlayerDef.cAdditionalInputRequest")
    request:call(".ctor")
    request:set_field("_Pad", PAD_DODGE)
    request:set_field("_OnTrigger", true)
    request:set_field("_On", true)
    operation:get_CommandController():call("requestAdditinalInput(app.PlayerDef.cAdditionalInputRequest)", request)
    if Module.data.auto_dodge_cancel then cancel_operation = operation:get_address() end
end

-- Dodge the hit if possible, returns true if the hit should be ignored
local function try_dodge(hit)
    local character = Utils.get_master_character()
    if character:get_WeaponType() ~= WEAPON_BOW or not character:get_IsWeaponOn() then return false end
    if not is_enemy_attack(hit) then return false end
    if dodge_start_frames > 0 then return true end

    local operation = get_dodge_receiver(character)
    if not operation then return false end
    press_dodge(operation)
    dodge_start_frames = DODGE_START_FRAMES
    return true
end

function Module.create_hooks()

    -- Watch for weapon changes, need to re-apply the default arrow types 
    sdk.hook(sdk.find_type_definition("app.HunterCharacter"):get_method("changeWeapon"), function(args) 
        local managed = sdk.to_managed_object(args[2])
        if not managed:get_type_definition():is_a("app.HunterCharacter") then return end
        if not managed:get_IsMaster() then return end
        
        Module:reset()
    end)
    
    
    -- Watch for reserve weapon changes
    sdk.hook(sdk.find_type_definition("app.HunterCharacter"):get_method("changeWeaponFromReserve"), function(args) 
        local managed = sdk.to_managed_object(args[2])
        if not managed:get_type_definition():is_a("app.HunterCharacter") then return end
        if not managed:get_IsMaster() then return end

        Module:reset()
    end)

    -- Weapon changes
    
    Module:init_stagger("bow_handling_update", 10)
    sdk.hook(sdk.find_type_definition("app.cHunterWp11Handling"):get_method("doUpdate"), function(args) 
        if not Module:is_active() then return end
        local managed = sdk.to_managed_object(args[2])
        if not Module:weapon_hook_guard(managed, "app.cHunterWp11Handling") then return end

        -- weapon_hook_guard also lets NPC hunters through
        if dodge_start_frames > 0 and not managed:get_Hunter():get_HunterStatus():get_IsNpc() then
            dodge_start_frames = dodge_start_frames - 1
        end

        local weapon_id = managed:get_Hunter():get_WeaponID()

        -- Charge Level
        if Module.data.charge_level ~= -1 then
            managed:set_field("<ChargeLv>k__BackingField", Module.data.charge_level)
        end

        if not Module:should_execute_staggered("bow_handling_update") then return end

        -- Update cached values
        Module:update_cached_modifications(managed)

        --* <BottleType>k__BackingField
            -- 1 = Close Range
            -- 2 = Power
            -- 3 = Pierce
            -- 4 = Paralysis
            -- 5 = Poison
            -- 6 = Sleep
            -- 7 = Blast
            -- 8 = Exhaust

        -- Unlimited bottles
        if Module.data.unlimited_bottles then
            -- Check for Tetrad Shot skill (index 38)
            tetrad_shot_active = Utils.has_skill(managed:get_Hunter(), 38)

            local max_bottle_num = tetrad_shot_active and 7 or 10

            managed:set_field("<BottleNum>k__BackingField", max_bottle_num)
            managed:set_field("<BottleShotCount>k__BackingField", 10 - max_bottle_num)
        end

        -- Trick Arrow Gauge 
        if Module.data.max_trick_arrow_gauge then
            managed:get_field("<ArrowGauge>k__BackingField"):set_field("_Value", 100)
        end

        -- Bladescale Loading
        if Module.data.unlimited_bladescale then
            -- Check for Bladescale Loading skill (index 201)
            if Utils.has_skill(managed:get_Hunter(), 201) then
                managed:set_field("<Skill218BottleNum>k__BackingField", 3)
            end
        end

    end)

    -- Tracer arrow (Tsugiya) that is attached to a monster
    sdk.hook(sdk.find_type_definition("app.mcShellPlWp11ArrowTsugiyaAttach"):get_method("update"), function(args)
        if not Module.data.unlimited_tracer_duration then return end
        local managed = sdk.to_managed_object(args[2])
        if not managed then return end

        local shell = managed:get_Shell()
        if not shell then return end

        -- Only modify tracers shot by the master player
        if not shell:get_field("IsMasterShell") then return end

        -- Unlimited tracer duration (_LifeTimer is a struct, so it needs to be set back on the shell)
        local life_timer = shell:get_field("_LifeTimer")
        life_timer:set_field("_Timer", 0.0)
        shell:set_field("_LifeTimer", life_timer)
    end)

    -- Auto Dodge
    sdk.hook(sdk.find_type_definition("app.HunterCharacter"):get_method("doHit_DamagePreProcess"), function(args)
        if not Module.data.auto_dodge then return end
        -- True if the Discerning Dodge's hitbox was hit, ignoring it would prevent Discerning Dodges
        if sdk.to_int64(args[4]) & 0xFF ~= 0 then return end
        local character = Utils.get_master_character()
        if not character or character:get_address() ~= sdk.to_int64(args[2]) then return end
        thread.get_hook_storage().hit = sdk.to_managed_object(args[3])
    end, function(retval)
        local hit = thread.get_hook_storage().hit
        if not hit or sdk.to_int64(retval) & 0xFFFFFFFF ~= HIT_SUCCESS then return retval end
        if try_dodge(hit) then return sdk.to_ptr(HIT_PASS) end
        return retval
    end)

    -- Auto Dodge, cancel the current action
    sdk.hook(sdk.find_type_definition("app.cHunterOperation"):get_method("updateCommand"), function(args)
        if not cancel_operation or sdk.to_int64(args[2]) ~= cancel_operation then return end
        cancel_operation = nil
        thread.get_hook_storage().operation = sdk.to_managed_object(args[2])
    end, function(retval)
        local operation = thread.get_hook_storage().operation
        if not operation then return retval end
        -- A dodge pressed too early is still a normal command, it's only missing from the cancel commands
        local result = operation:get_CommandResult()
        for command = DODGE_COMMAND_FIRST, DODGE_COMMAND_LAST do
            if result:checkNormalCommand(command) then result:enableCancelCommand(command) end
        end
        return retval
    end)
end

function Module:update_cached_modifications(managed)
    if not managed then
        local player = Utils.get_master_character()
        if not player then return end
        managed = player:get_WeaponHandling()
    end
    
    if not managed then return end
    if not Module:weapon_hook_guard(managed, "app.cHunterWp11Handling") then return end
    local weapon_id = managed:get_Hunter():get_WeaponID()

    -- All arrow types
    local bottle_infos = managed:get_field("<BottleInfos>k__BackingField")
    Module:cache_and_update_array_toggle("bottle_infos_" .. weapon_id, bottle_infos, "<CanLoading>k__BackingField", Module.data.all_arrow_types)

    -- Always critical distance
    local arrow_params = Utils.get_shell_params(managed:get_field("_ShellList"), "app.cShellminiParamPlWp11Arrow")
    Module:cache_and_update_array_value("critical_begin_dist_" .. weapon_id, arrow_params, "_Critical_Begin_Dist", Module.data.always_critical_distance and 0.0 or -1)
    Module:cache_and_update_array_value("critical_end_dist_" .. weapon_id, arrow_params, "_Critical_End_Dist", Module.data.always_critical_distance and 9999.0 or -1)
end

function Module.add_ui()
    local changed, any_changed = false, false
    local languagePrefix = Module.title .. "."

    changed, Module.data.charge_level = imgui.slider_int(Language.get(languagePrefix .. "charge_level"), Module.data.charge_level, -1, 3, Module.data.charge_level == -1 and Language.get("base.disabled") or "%d")
    any_changed = any_changed or changed

    changed, Module.data.all_arrow_types = imgui.checkbox(Language.get(languagePrefix .. "all_arrow_types"), Module.data.all_arrow_types)
    any_changed = any_changed or changed

    imgui.begin_table(Module.title.."1", 2, nil, nil, nil)
    imgui.table_next_row()
    imgui.table_next_column()

    changed, Module.data.unlimited_bottles = imgui.checkbox(Language.get(languagePrefix .. "unlimited_bottles"), Module.data.unlimited_bottles)
    any_changed = any_changed or changed
    if  tetrad_shot_active then
        imgui.same_line()
        Utils.tooltip(Language.get(languagePrefix .. "tetrad_shot_active"))
    end

    imgui.table_next_column()

    changed, Module.data.unlimited_bladescale = imgui.checkbox(Language.get(languagePrefix .. "unlimited_bladescale"), Module.data.unlimited_bladescale)
    any_changed = any_changed or changed

    imgui.end_table()

    changed, Module.data.max_trick_arrow_gauge = imgui.checkbox(Language.get(languagePrefix .. "max_trick_arrow_gauge"), Module.data.max_trick_arrow_gauge)
    any_changed = any_changed or changed

    changed, Module.data.always_critical_distance = imgui.checkbox(Language.get(languagePrefix .. "always_critical_distance"), Module.data.always_critical_distance)
    any_changed = any_changed or changed

    changed, Module.data.unlimited_tracer_duration = imgui.checkbox(Language.get(languagePrefix .. "unlimited_tracer_duration"), Module.data.unlimited_tracer_duration)
    any_changed = any_changed or changed

    changed, Module.data.auto_dodge = imgui.checkbox(Language.get(languagePrefix .. "auto_dodge"), Module.data.auto_dodge)
    any_changed = any_changed or changed
    if Module.data.auto_dodge then
        changed, Module.data.auto_dodge_cancel = imgui.checkbox(Language.get(languagePrefix .. "auto_dodge_cancel"), Module.data.auto_dodge_cancel)
        any_changed = any_changed or changed
    end

    if any_changed then
        Module:update_cached_modifications()
    end

    return any_changed
end

local function reset_weapon(weapon)
    local weapon_id = weapon:get_Hunter():get_WeaponID()
    -- Restore original arrow types
    local bottle_infos = weapon:get_field("<BottleInfos>k__BackingField")
    Module:cache_and_update_array_toggle("bottle_infos_" .. weapon_id, bottle_infos, "<CanLoading>k__BackingField", false)

    -- Restore original critical distances
    local arrow_params = Utils.get_shell_params(weapon:get_field("_ShellList"), "app.cShellminiParamPlWp11Arrow")
    Module:cache_and_update_array_value("critical_begin_dist_" .. weapon_id, arrow_params, "_Critical_Begin_Dist", -1)
    Module:cache_and_update_array_value("critical_end_dist_" .. weapon_id, arrow_params, "_Critical_End_Dist", -1)
end

function Module.reset()
    local player = Utils.get_master_character()
    if not player then return end

    if player:get_WeaponType() == 11 then 
        reset_weapon(player:get_WeaponHandling())
    end
    if player:get_ReserveWeaponType() == 11 then 
        reset_weapon(player:get_ReserveWeaponHandling())
    end

end

return Module
