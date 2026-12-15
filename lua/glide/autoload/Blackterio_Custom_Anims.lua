-- Location of this file: lua/glide/autoload/

Glide.Print( "%s - By Blackterio", "Custom Animations Control" )

--[[----------------------------------------
    Custom Animations Control System
    Control up to 64 animations; 1-9 have
    customizable keys, the rest are opened by
    aiming or clicking

    State is stored in two NW2Int bitmasks on the vehicle:
    "blackterio_anims" (animations 1-32, bit N-1 = animation N open)
    and "blackterio_anims_2" (animations 33-64).
    The server is authoritative; clients (including late
    joiners and players re-entering the PVS) read the
    bitmasks every frame and animate towards them.
------------------------------------------]]

-- Public namespace
BlackterioCustomAnims = BlackterioCustomAnims or {}

-- Default sounds

    local INITIAL_DEFAULT_SOUND = "blackterios_glide_vehicles/doors/busopen.wav"
    local FINISH_DEFAULT_SOUND  = "blackterios_glide_vehicles/doors/busclose.wav"

    --[[
    Other available sounds in this addon:

    "blackterios_glide_vehicles/doors/caropen.wav"
    "blackterios_glide_vehicles/doors/carclose.wav"
    "blackterios_glide_vehicles/doors/trunkhoodopen.wav"
    "blackterios_glide_vehicles/doors/trunkhoodclose.wav"
    "blackterios_glide_vehicles/doors/airrelease.mp3" // this was the original bus door sound before changing to the improved system

    --]]


-- Global cooldown (seconds) applied to every animation toggle.
local ANIM_COOLDOWN  = 0.5
local MAX_ANIMATIONS = 64   -- one bit each, 32 per NW2Int

-- Bone manipulations stay on the entity, so still bones aren't computed every frame
local BONE_SETTLE  = 0.25   -- seconds: the offset is measured on the previous frame's bone
local BONE_REFRESH = 0.5    -- seconds between writes, in case the game drops them

-- Looking for the place each animation sounds from (part maps, Blackterio_Custom_Anims_Aim.lua)
local CENTER_TRIES = 10
local CENTER_RETRY = 0.3     -- seconds between tries

BlackterioCustomAnims.MAX_ANIMATIONS = MAX_ANIMATIONS

-- Networked bitmasks holding the open/closed state of all animations
local NW_ANIMS_LOW  = "blackterio_anims"     -- 1-32
local NW_ANIMS_HIGH = "blackterio_anims_2"   -- 33-64

local bit_band, bit_bor, bit_bxor, bit_lshift = bit.band, bit.bor, bit.bxor, bit.lshift

local function GetAnimBits( vehicle )
    return vehicle:GetNW2Int( NW_ANIMS_LOW, 0 ), vehicle:GetNW2Int( NW_ANIMS_HIGH, 0 )
end

local function SetAnimBits( vehicle, low, high )
    vehicle:SetNW2Int( NW_ANIMS_LOW, low )
    vehicle:SetNW2Int( NW_ANIMS_HIGH, high )
end

-- The bitmask that holds an animation (one of the two given) and its bit in it
local function AnimBit( animIndex, low, high )
    if animIndex > 32 then return high, bit_lshift( 1, animIndex - 33 ) end
    return low, bit_lshift( 1, animIndex - 1 )
end

local function IsOpenIn( animIndex, low, high )
    return bit_band( AnimBit( animIndex, low, high ) ) ~= 0
end

--[[----------------------------------------
    Input group setup
------------------------------------------]]

-- Guarded registration: safe on autorefresh (no group reset, no
-- "Input action already exists" spam) and independent of which
-- Blackterio autoload file happens to run first.
if not Glide.InputGroups["door_animations"] then
    Glide.SetupInputGroup( "door_animations" )
end

local function AddActionOnce( action, defaultButton )
    if Glide.InputGroups["door_animations"][action] == nil then
        Glide.AddInputAction( "door_animations", action, defaultButton )
    end
end

AddActionOnce( "animation_1", KEY_PAD_1 )
AddActionOnce( "animation_2", KEY_PAD_2 )
AddActionOnce( "animation_3", KEY_PAD_3 )
AddActionOnce( "animation_4", KEY_PAD_4 )
AddActionOnce( "animation_5", KEY_PAD_5 )
AddActionOnce( "animation_6", KEY_PAD_6 )
AddActionOnce( "animation_7", KEY_PAD_7 )
AddActionOnce( "animation_8", KEY_PAD_8 )
AddActionOnce( "animation_9", KEY_PAD_9 )
AddActionOnce( "animation_all", KEY_PAD_0 )

-- Control names come from resource/localization/<lang>/blackterio_extra_functions.properties
-- (language.Add would override the translated phrases, so it's not used here)

--[[----------------------------------------
    Config helpers
------------------------------------------]]

-- Returns merged config (vehicle overrides + defaults)
local function GetVehicleAnimConfig( vehicle )
    if not IsValid( vehicle ) then return nil end

    local config = {
        count                = 3,
        names                = { "doorfront", "doormiddle", "doorback", "extra_1", "extra_2", "extra_3", "extra_4", "extra_5", "extra_6" },
        initialSound         = INITIAL_DEFAULT_SOUND,
        finishSound          = FINISH_DEFAULT_SOUND,
        duration             = 2.0,
        lerpType             = "smooth",
        soundFollowsDuration = false
    }

    if vehicle.GetAnimationConfig then
        local v = vehicle:GetAnimationConfig()
        if v then
            config.count        = v.count        or config.count
            config.names        = v.names        or config.names
            config.initialSound = v.initialSound or config.initialSound
            config.finishSound  = v.finishSound  or config.finishSound
            config.duration     = v.duration     or config.duration
            config.lerpType     = v.lerpType     or config.lerpType
            if v.soundFollowsDuration ~= nil then
                config.soundFollowsDuration = v.soundFollowsDuration
            end
            -- aimToggle = false opts this vehicle out of the aim-to-toggle
            -- system (Blackterio_Custom_Anims_Aim.lua)
            if v.aimToggle ~= nil then
                config.aimToggle = v.aimToggle
            end
            -- closesOnEnter = false keeps the doors open after the player
            -- enters through them (Blackterio_Custom_Anims_Aim.lua)
            if v.closesOnEnter ~= nil then
                config.closesOnEnter = v.closesOnEnter
            end
            -- aimToSit = true lets players aim at a seat and press [E]
            -- to sit there (Blackterio_Custom_Anims_Aim.lua)
            config.aimToSit = v.aimToSit == true
            -- clickToInteract = true lets seated players hold the free look
            -- key, aim at a part and click it (Blackterio_Custom_Anims_Aim.lua)
            config.clickToInteract = v.clickToInteract == true
        end
    end

    -- Per-animation sound overrides from GetAdvancedAnimationConfig
    -- Supports both function (ENT:GetAdvancedAnimationConfig()) and table property
    local advancedRaw
    if type( vehicle.GetAdvancedAnimationConfig ) == "function" then
        advancedRaw = vehicle:GetAdvancedAnimationConfig()
    elseif type( vehicle.GetAdvancedAnimationConfig ) == "table" then
        advancedRaw = vehicle.GetAdvancedAnimationConfig
    end

    if advancedRaw then
        config.animOverrides = {}
        for _, entry in ipairs( advancedRaw ) do
            if entry.name then
                config.animOverrides[entry.name] = {
                    customInitialSound   = entry.customInitialSound,
                    customFinishSound    = entry.customFinishSound,
                    duration             = entry.duration,
                    lerpType             = entry.lerpType,
                    soundFollowsDuration = entry.soundFollowsDuration,
                    isDoor               = entry.isDoor,
                    aimToggle            = entry.aimToggle,
                    aimEnter             = entry.aimEnter,
                    closesOnEnter        = entry.closesOnEnter,
                    clickToInteract      = entry.clickToInteract,
                    bones                = entry.bones,
                }
            end
        end
    end

    return config
end

-- Config is built once per entity (per realm) and cached on it.
-- Call BlackterioCustomAnims.InvalidateConfig( vehicle ) if the
-- vehicle's animation config changes at runtime.
local function GetCachedConfig( vehicle )
    local config = vehicle._bcaConfig

    if config == nil then
        config = GetVehicleAnimConfig( vehicle ) or false
        vehicle._bcaConfig = config
    end

    if config == false then return nil end
    return config
end

BlackterioCustomAnims.GetConfig = GetCachedConfig

--[[----------------------------------------
    Animation target: a pose parameter, or bones
    ("bones" in GetAdvancedAnimationConfig)
------------------------------------------]]

local function GetAnimBones( config, animName )
    local override = config.animOverrides and config.animOverrides[animName]
    return override and override.bones
end

-- ManipulateBonePosition works in the parent bone's axes: an offset measured there would stay
-- put while a door turns, so it's given in the bone's own axes and turned along with the bone
local function ToParentAxes( vehicle, id, offset )
    local bone   = vehicle:GetBoneMatrix( id )
    local parent = vehicle:GetBoneMatrix( vehicle:GetBoneParent( id ) )

    if bone and parent then
        local _, angles = WorldToLocal( vector_origin, bone:GetAngles(), vector_origin, parent:GetAngles() )
        offset:Rotate( angles )
    end

    return offset
end

-- value goes from 0 (closed) to 1 (open); pos / ang of each bone are the values at 1,
-- both in the bone's own axes
local function SetAnimationValue( vehicle, config, animName, value )
    local bones = GetAnimBones( config, animName )

    if not bones then
        vehicle:SetPoseParameter( animName, value )
        return
    end

    for _, bone in ipairs( bones ) do
        local id = vehicle:LookupBone( bone.name )

        if id then
            if bone.pos then vehicle:ManipulateBonePosition( id, ToParentAxes( vehicle, id, bone.pos * value ) ) end
            if bone.ang then vehicle:ManipulateBoneAngles( id, bone.ang * value ) end
        end
    end
end

-- Whether the model has something this animation can move
local function HasAnimationTarget( vehicle, config, animName )
    local bones = GetAnimBones( config, animName )
    if not bones then return vehicle:LookupPoseParameter( animName ) >= 0 end

    for _, bone in ipairs( bones ) do
        if vehicle:LookupBone( bone.name ) then return true end
    end

    return false
end

BlackterioCustomAnims.SetAnimationValue = SetAnimationValue
BlackterioCustomAnims.HasAnimationTarget = HasAnimationTarget

--[[----------------------------------------
    Sound emitters (CLIENT): each animation
    sounds from its own part, not from the
    origin of the vehicle
------------------------------------------]]

-- Any model, it is never drawn
local EMITTER_MODEL = "models/hunter/blocks/cube025x025x025.mdl"

local function RemoveSoundEmitters( vehicle )
    local emitters = vehicle._bcaEmitters
    if not emitters then return end

    for _, emitter in pairs( emitters ) do
        if IsValid( emitter ) then emitter:Remove() end
    end

    vehicle._bcaEmitters = nil
end

-- Where the sounds of an animation play from: an invisible model that follows the vehicle,
-- placed at the center of the animation's part (GetPartCenter, Blackterio_Custom_Anims_Aim.lua).
-- The vehicle itself (its origin) while the part isn't known
local function GetSoundEmitter( vehicle, animIndex )
    local emitters = vehicle._bcaEmitters
    local emitter  = emitters and emitters[animIndex]

    if IsValid( emitter ) then return emitter end

    local center = BlackterioCustomAnims.GetPartCenter and BlackterioCustomAnims.GetPartCenter( vehicle, animIndex )
    if not center then return vehicle end

    emitter = ClientsideModel( EMITTER_MODEL )
    if not IsValid( emitter ) then return vehicle end

    if not emitters then
        emitters = {}
        vehicle._bcaEmitters = emitters
        vehicle:CallOnRemove( "BlackterioSoundEmitters", RemoveSoundEmitters )
    end

    emitter:SetNoDraw( true )
    emitter:SetParent( vehicle )
    emitter:SetLocalPos( center )
    emitters[animIndex] = emitter

    return emitter
end

-- animIndex = nil (or false): from the origin of the vehicle
local function EmitAnimSound( vehicle, animIndex, snd )
    if not snd or snd == "" then return end

    local source = animIndex and GetSoundEmitter( vehicle, animIndex ) or vehicle
    source:EmitSound( snd, 70, 100, 1, CHAN_AUTO )
end

function BlackterioCustomAnims.InvalidateConfig( vehicle )
    if not IsValid( vehicle ) then return end

    -- Bones moved by the old config go back to their place (only the client animates)
    local config = vehicle._bcaConfig

    if vehicle._bcaLerp and config and config.animOverrides then
        for animName, override in pairs( config.animOverrides ) do
            if override.bones then SetAnimationValue( vehicle, config, animName, 0 ) end
        end
    end

    RemoveSoundEmitters( vehicle )

    vehicle._bcaConfig = nil
    vehicle._bcaLerp = nil
    vehicle._bcaCenters = nil
    -- Caches of the aim-to-toggle system (Blackterio_Custom_Anims_Aim.lua)
    vehicle._bcaAimParts = nil
    vehicle._bcaClickParts = nil
    vehicle._bcaClickCfg = nil
    vehicle.bcaHasEnterDoor = nil
end

-- Resolves a per-animation config param, falling back to the global config value.
local function GetAnimParam( config, animName, param )
    if animName then
        local override = config.animOverrides and config.animOverrides[animName]
        if override and override[param] ~= nil then
            return override[param]
        end
    end
    return config[param]
end

--[[----------------------------------------
    Toggle logic (SERVER only — Glide calls
    ENT:OnSeatInput on the server realm)
------------------------------------------]]

local function ToggleAnimation( vehicle, animIndex )
    if not SERVER then return end
    if not IsValid( vehicle ) then return end

    local config = GetCachedConfig( vehicle )
    if not config or animIndex > config.count then return end

    -- Global cooldown gate. The sounds play on each client when it sees the bit change
    -- (UpdateAnimations), from the part that moves
    local now = CurTime()
    local cooldowns = vehicle._bcaCooldown
    if not cooldowns then
        cooldowns = {}
        vehicle._bcaCooldown = cooldowns
    end
    if ( now - ( cooldowns[animIndex] or 0 ) ) < ANIM_COOLDOWN then return end
    cooldowns[animIndex] = now

    local low, high = GetAnimBits( vehicle )

    -- Flip the bit; clients pick this up in UpdateAnimations
    local bits, mask = AnimBit( animIndex, low, high )
    vehicle:SetNW2Int( animIndex > 32 and NW_ANIMS_HIGH or NW_ANIMS_LOW, bit_bxor( bits, mask ) )
end

-- Shared with the aim-to-toggle system, so keybinds and aiming go through
-- the same bitmask, cooldown and sounds.
BlackterioCustomAnims.ToggleAnimation = ToggleAnimation

local function ToggleAllAnimations( vehicle )
    if not SERVER then return end
    if not IsValid( vehicle ) then return end

    local config = GetCachedConfig( vehicle )
    if not config then return end

    -- Global cooldown gate (slot 0 = "all" toggle)
    local now = CurTime()
    local cooldowns = vehicle._bcaCooldown
    if not cooldowns then
        cooldowns = {}
        vehicle._bcaCooldown = cooldowns
    end
    if ( now - ( cooldowns[0] or 0 ) ) < ANIM_COOLDOWN then return end
    cooldowns[0] = now

    local low, high = GetAnimBits( vehicle )

    -- Open all if any is closed; close all if all are open.
    -- Animations with isDoor == false are excluded from this toggle.
    local shouldOpen = false
    for i = 1, config.count do
        local animName = config.names[i]
        if GetAnimParam( config, animName, "isDoor" ) ~= false
            and not IsOpenIn( i, low, high ) then
            shouldOpen = true
            break
        end
    end

    for i = 1, config.count do
        local animName = config.names[i]
        if GetAnimParam( config, animName, "isDoor" ) ~= false then
            local bits, mask = AnimBit( i, low, high )
            if shouldOpen then
                bits = bit_bor( bits, mask )
            elseif bit_band( bits, mask ) ~= 0 then
                bits = bit_bxor( bits, mask )
            end

            if i > 32 then high = bits else low = bits end
        end
    end

    SetAnimBits( vehicle, low, high )
end

--[[----------------------------------------
    Public API
------------------------------------------]]

-- Returns whether an animation is currently open (works on both realms).
function BlackterioCustomAnims.GetAnimationState( vehicle, animIndex )
    if not IsValid( vehicle ) then return false end
    return IsOpenIn( animIndex, GetAnimBits( vehicle ) )
end

-- The sound of a toggle this client has just seen (the server only flips the bit). One
-- animation sounds from its own part; several at once ("open all") share one sound from
-- the origin of the vehicle
local function PlayToggleSound( vehicle, config, index, count, open )
    if count == 0 then return end

    local animName = count == 1 and config.names[index]
    local override = animName and config.animOverrides and config.animOverrides[animName]

    local snd
    if open then
        snd = ( override and override.customInitialSound ) or config.initialSound
    elseif not GetAnimParam( config, animName, "soundFollowsDuration" ) then
        snd = ( override and override.customFinishSound ) or config.finishSound
    end

    EmitAnimSound( vehicle, animName and index, snd )
end

function BlackterioCustomAnims.UpdateAnimations( vehicle )
    if not IsValid( vehicle ) then return end

    local config = GetCachedConfig( vehicle )
    if not config then return end

    local low, high = GetAnimBits( vehicle )
    local data = vehicle._bcaLerp

    if not data then
        -- First frame for this entity on this client: snap straight to the
        -- networked state, so late joiners / full updates / PVS re-entries
        -- see doors already in their real position instead of closed.
        data = { poseValues = {}, targetValues = {}, startValues = {}, startTimes = {}, durations = {}, lastLow = low, lastHigh = high,
            settleUntil = CurTime() + BONE_SETTLE, nextBoneWrite = 0 }

        for i = 1, MAX_ANIMATIONS do
            local v = IsOpenIn( i, low, high ) and 1 or 0
            local animName = config.names[i]
            data.poseValues[i]   = v
            data.targetValues[i] = v
            data.startValues[i]  = v
            data.startTimes[i]   = 0
            data.durations[i]    = GetAnimParam( config, animName, "duration" ) or 2.0
        end

        vehicle._bcaLerp = data

    elseif low ~= data.lastLow or high ~= data.lastHigh then
        -- Server toggled something: update targets for the changed bits only.
        -- The animation is TIME-based (start value + start time + duration):
        -- easing is applied to the overall progress, so it takes exactly
        -- `duration` seconds on every client regardless of frame rate.
        -- (The old code applied the easing to a per-frame fraction, which
        -- made doors move faster at LOWER frame rates.)
        local changedCount, changedIndex, changedOpen = 0, nil, false

        for i = 1, config.count do
            local open = IsOpenIn( i, low, high )
            if open ~= IsOpenIn( i, data.lastLow, data.lastHigh ) then
                changedCount = changedCount + 1
                changedIndex, changedOpen = i, open

                local animName = config.names[i]
                data.targetValues[i] = open and 1 or 0
                data.startValues[i]  = data.poseValues[i]
                data.startTimes[i]   = CurTime()
                data.durations[i]    = GetAnimParam( config, animName, "duration" ) or 2.0
            end
        end

        data.lastLow, data.lastHigh = low, high
        data.settleUntil = CurTime() + BONE_SETTLE

        PlayToggleSound( vehicle, config, changedIndex, changedCount, changedOpen )
    end

    local now               = CurTime()
    local finishSoundsFired = {}

    -- All the bones are written while something moves (one can turn another's axes)
    local writeStillBones = now < ( data.settleUntil or 0 ) or now >= ( data.nextBoneWrite or 0 )   -- nil after autorefresh
    if writeStillBones then data.nextBoneWrite = now + BONE_REFRESH end

    for i = 1, config.count do
        local paramName = config.names[i]
        if paramName then
            local currentValue = data.poseValues[i]
            local targetValue  = data.targetValues[i]

            if currentValue ~= targetValue then
                local startValue = data.startValues[i]
                local travel     = math.abs( targetValue - startValue )

                -- Scale the duration by the distance to travel, so a door
                -- re-toggled mid-swing moves at the same speed instead of
                -- taking the full duration for a partial travel.
                local effDuration = data.durations[i] * ( travel > 0 and travel or 1 )
                local progress    = effDuration > 0 and math.min( ( now - data.startTimes[i] ) / effDuration, 1 ) or 1

                local lerpType = GetAnimParam( config, paramName, "lerpType" ) or "smooth"
                local t

                if lerpType == "smooth" then
                    -- Ease in-out
                    t = progress * progress * ( 3 - 2 * progress )
                elseif lerpType == "fast_start" then
                    -- Fast start, slow end
                    t = 1 - ( 1 - progress ) ^ 2
                elseif lerpType == "slow_start" then
                    -- Slow start, fast end
                    t = progress ^ 2
                else
                    -- Linear
                    t = progress
                end

                local newValue = startValue + ( targetValue - startValue ) * t

                if progress >= 1 then
                    newValue = targetValue

                    local soundFollowsDuration = GetAnimParam( config, paramName, "soundFollowsDuration" )
                    local override = config.animOverrides and config.animOverrides[paramName]
                    local snd = ( override and override.customFinishSound ) or config.finishSound

                    if soundFollowsDuration and startValue > 0.001 and snd and snd ~= "" and not finishSoundsFired[snd] then
                        EmitAnimSound( vehicle, i, snd )
                        finishSoundsFired[snd] = true
                    end
                end

                data.poseValues[i] = newValue
                data.settleUntil = now + BONE_SETTLE
                SetAnimationValue( vehicle, config, paramName, newValue )

            -- Pose parameters have to be written every frame
            elseif writeStillBones or not GetAnimBones( config, paramName ) then
                SetAnimationValue( vehicle, config, paramName, targetValue )
            end
        end
    end

    -- Find where each animation sounds from before the first toggle (builds the part maps,
    -- a few tries at most: a model whose bones never get ready shouldn't be rebuilt forever)
    if not vehicle._bcaCenters and ( data.centerTries or 0 ) < CENTER_TRIES and now >= ( data.nextCenterTry or 0 ) then
        data.centerTries   = ( data.centerTries or 0 ) + 1
        data.nextCenterTry = now + CENTER_RETRY

        if BlackterioCustomAnims.GetPartCenter then BlackterioCustomAnims.GetPartCenter( vehicle ) end
    end
end

--[[----------------------------------------
    Global input handler (called by vehicles)
------------------------------------------]]

function HandleVehicleAnimationInput( vehicle, seatIndex, action, pressed )
    if not pressed then return false end
    if not IsValid( vehicle ) then return false end
    if seatIndex ~= 1 then return false end
    if not string.find( action, "animation_", 1, true ) then return false end

    local idx = tonumber( action:match( "^animation_(%d+)$" ) )
    if idx then
        ToggleAnimation( vehicle, idx )
        return true
    end

    if action == "animation_all" then
        ToggleAllAnimations( vehicle )
        return true
    end

    return false
end


local function InjectIntoVehicle( ent )
    if not IsValid( ent ) then return end
    if not ent.IsGlideVehicle then return end
    if not ent.GetAnimationConfig then return end

    local origGetInputGroups = ent.GetInputGroups
    ent.GetInputGroups = function( self, seatIndex )
        local groups = origGetInputGroups and origGetInputGroups( self, seatIndex ) or {}
        if not table.HasValue( groups, "door_animations" ) then
            table.insert( groups, "door_animations" )
        end
        return groups
    end

    local origOnSeatInput = ent.OnSeatInput
    ent.OnSeatInput = function( self, seatIndex, action, pressed )
        -- The click belongs to the part the seated player is aiming at, not to Glide
        -- (click-to-interact, Blackterio_Custom_Anims_Aim.lua)
        if pressed and BlackterioCustomAnims.IsClickBlocking and BlackterioCustomAnims.IsClickBlocking( self, seatIndex, action ) then
            return true
        end

        if string.find( action, "animation_", 1, true ) then
            return HandleVehicleAnimationInput( self, seatIndex, action, pressed )
        end
        if origOnSeatInput then
            return origOnSeatInput( self, seatIndex, action, pressed )
        end
        return false
    end
end

-- SERVER only: Glide consumes the per-entity GetInputGroups/OnSeatInput
-- exclusively on the server realm (glide/server/input.lua), so injecting
-- on the client was dead work.
if SERVER then
    hook.Add( "OnEntityCreated", "BlackterioCustomAnimAutoInject", function( ent )
        if not ent.GetAnimationConfig then return end

        -- Defer one tick: Initialize() needs to run first so ent.IsGlideVehicle is set
        timer.Simple( 0, function()
            InjectIntoVehicle( ent )
        end )
    end )
end
