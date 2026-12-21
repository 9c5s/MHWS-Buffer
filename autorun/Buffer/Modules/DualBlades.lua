local ModuleBase = require("Buffer.Misc.ModuleBase")
local Language = require("Buffer.Misc.Language")
local Utils = require("Buffer.Misc.Utils")
local HitReaction = require("Buffer.Misc.HitReaction")

local Module = ModuleBase:new("dual_blades", {
    demon_gauge = false,
    demon_boost = false,
    auto_dodge = false,
    auto_dodge_cancel = false
})

local WEAPON_DUAL_BLADES = 2 -- app.WeaponDef.TYPE.TWIN_SWORD

-- The game doesn't check stamina when dodging out of a sliding slash (2:35 and 2:39)
local function is_sliding_slash(character)
    local action = character:get_BaseActionController():get_CurrentActionID()
    return action._Category == 2 and (action._Index == 35 or action._Index == 39)
end

function Module.create_hooks()
    
    Module:init_stagger("dual_blades_handling_update", 10)
    sdk.hook(sdk.find_type_definition("app.cHunterWp02Handling"):get_method("doUpdate"), function(args) 
        if not Module:is_active() then return end
        local managed = sdk.to_managed_object(args[2])
        if not Module:weapon_hook_guard(managed, "app.cHunterWp02Handling") then return end

        if not Module:should_execute_staggered("dual_blades_handling_update") then return end

        -- Demon Gauge
        if Module.data.demon_gauge then 
            managed:get_field("<KijinGauge>k__BackingField"):set_field("_Value", 1.0)  
        end
        -- Demon Boost Mode
        if Module.data.demon_boost then 
            managed:set_field("<IsMikiriBuff>k__BackingField", true)
            managed:set_field("_MikiriBuffTimer", 20.0)
        end

    end)

    -- Auto Dodge
    HitReaction.register(WEAPON_DUAL_BLADES, HitReaction.new_dodge({
        is_enabled = function(character) return Module.data.auto_dodge and character:get_IsWeaponOn() end,
        cancels_attacks = function() return Module.data.auto_dodge_cancel end,
        ignores_stamina = is_sliding_slash
    }))
end

function Module.add_ui()
    local changed, any_changed = false, false
    local languagePrefix = Module.title .. "."
    
    changed, Module.data.demon_gauge = imgui.checkbox(Language.get(languagePrefix .. "demon_gauge"), Module.data.demon_gauge)
    any_changed = any_changed or changed
    changed, Module.data.demon_boost = imgui.checkbox(Language.get(languagePrefix .. "demon_boost"), Module.data.demon_boost)
    any_changed = any_changed or changed
    changed, Module.data.auto_dodge = imgui.checkbox(Language.get(languagePrefix .. "auto_dodge"), Module.data.auto_dodge)
    any_changed = any_changed or changed
    if Module.data.auto_dodge then
        changed, Module.data.auto_dodge_cancel = imgui.checkbox(Language.get(languagePrefix .. "auto_dodge_cancel"), Module.data.auto_dodge_cancel)
        any_changed = any_changed or changed
    end

    return any_changed
end

function Module.reset()
    -- Implement reset functionality if needed
end

return Module
