-- StandaloneNavigation.lua
-- Roblox Studio navigation module.
-- Clean standalone adaptation of the hub's obstacle-detection/steering concepts.
-- This module does NOT depend on an executor, hub globals, farming logic, noclip,
-- teleportation, anti-cheat bypasses, or external movement APIs.
--
-- Usage:
--   local Navigation = require(path.To.StandaloneNavigation)
--   local navigator = Navigation.new()
--   local ok, reason = navigator:Navigate(character, destination, {
--       AgentRadius = 3,
--       AgentHeight = 6,
--       WaypointSpacing = 4,
--       ArrivalDistance = 4,
--       MaxReplans = 5,
--   })
--   navigator:Stop()
--
-- Navigation is performed with PathfindingService + Humanoid:MoveTo().
-- Run this from a server Script for NPCs, or adapt ownership/permissions
-- appropriately for a player character in a game you own.

local PathfindingService = game:GetService("PathfindingService")
local Workspace = game:GetService("Workspace")

local Navigation = {}
Navigation.__index = Navigation

local DEFAULTS = {
    AgentRadius = 3,
    AgentHeight = 6,
    AgentCanJump = true,
    AgentCanClimb = true,
    WaypointSpacing = 4,
    ArrivalDistance = 4,
    MoveTimeout = 8,
    MaxReplans = 5,
    ReplanDelay = 0.15,
    ObstacleCheckDistance = 10,
    SpherecastRadius = 2.5,
}

local function mergeOptions(options)
    local result = {}
    for key, value in pairs(DEFAULTS) do
        result[key] = value
    end
    for key, value in pairs(options or {}) do
        result[key] = value
    end
    return result
end

local function getCharacterParts(character)
    if not character then
        return nil, nil
    end

    local humanoid = character:FindFirstChildOfClass("Humanoid")
    local root = character:FindFirstChild("HumanoidRootPart")

    if not humanoid or not root or humanoid.Health <= 0 then
        return nil, nil
    end

    return humanoid, root
end

function Navigation.new()
    return setmetatable({
        _stopped = false,
        _activePath = nil,
        _blockedConnection = nil,
    }, Navigation)
end

function Navigation:Stop()
    self._stopped = true

    if self._blockedConnection then
        self._blockedConnection:Disconnect()
        self._blockedConnection = nil
    end

    if self._activePath then
        self._activePath:Destroy()
        self._activePath = nil
    end
end

function Navigation:_makeRaycastParams(character)
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = { character }
    params.IgnoreWater = true
    params.RespectCanCollide = true
    return params
end

-- Returns true when the swept volume between two points is unobstructed.
function Navigation:IsSegmentClear(character, fromPosition, toPosition, radius)
    local offset = toPosition - fromPosition
    local distance = offset.Magnitude

    if distance <= 0.05 then
        return true, nil
    end

    local params = self:_makeRaycastParams(character)
    local castRadius = radius or DEFAULTS.SpherecastRadius

    local ok, result = pcall(function()
        return Workspace:Spherecast(
            fromPosition,
            castRadius,
            offset,
            params
        )
    end)

    if not ok then
        result = Workspace:Raycast(fromPosition, offset, params)
    end

    return result == nil, result
end

-- Tests several directions around the desired heading. This is a diagnostic/
-- local steering helper; the main Navigate() routine uses PathfindingService.
function Navigation:FindClearDirection(character, origin, desiredDirection, distance, radius)
    if desiredDirection.Magnitude <= 0.001 then
        return nil, false, nil
    end

    local desired = desiredDirection.Unit
    local params = self:_makeRaycastParams(character)
    local castRadius = radius or DEFAULTS.SpherecastRadius
    local scanDistance = distance or DEFAULTS.ObstacleCheckDistance

    local angles = {
        0,
        25, -25,
        45, -45,
        70, -70,
        100, -100,
        135, -135,
        180,
    }

    local up = Vector3.new(0, 1, 0)
    local base = Vector3.new(desired.X, 0, desired.Z)

    if base.Magnitude <= 0.001 then
        base = Vector3.new(0, 0, -1)
    else
        base = base.Unit
    end

    for _, angle in ipairs(angles) do
        local candidate = CFrame.fromAxisAngle(up, math.rad(angle)):VectorToWorldSpace(base)
        local clear, hit = false, nil

        local ok, result = pcall(function()
            return Workspace:Spherecast(
                origin,
                castRadius,
                candidate * scanDistance,
                params
            )
        end)

        if ok then
            hit = result
            clear = result == nil
        else
            local ray = Workspace:Raycast(origin, candidate * scanDistance, params)
            hit = ray
            clear = ray == nil
        end

        if clear then
            return candidate.Unit, true, nil
        end
    end

    return nil, false, nil
end

function Navigation:_computePath(startPosition, destination, options)
    local path = PathfindingService:CreatePath({
        AgentRadius = options.AgentRadius,
        AgentHeight = options.AgentHeight,
        AgentCanJump = options.AgentCanJump,
        AgentCanClimb = options.AgentCanClimb,
        WaypointSpacing = options.WaypointSpacing,
    })

    local ok, err = pcall(function()
        path:ComputeAsync(startPosition, destination)
    end)

    if not ok or path.Status ~= Enum.PathStatus.Success then
        path:Destroy()
        return nil, err or ("Path status: " .. tostring(path.Status))
    end

    return path, nil
end

function Navigation:Navigate(character, destination, suppliedOptions)
    self:Stop()
    self._stopped = false

    local options = mergeOptions(suppliedOptions)
    local humanoid, root = getCharacterParts(character)

    if not humanoid then
        return false, "Character is missing a living Humanoid or HumanoidRootPart"
    end

    if typeof(destination) ~= "Vector3" then
        return false, "Destination must be a Vector3"
    end

    local replans = 0

    while not self._stopped and humanoid.Health > 0 do
        if (root.Position - destination).Magnitude <= options.ArrivalDistance then
            humanoid:MoveTo(root.Position)
            return true, "Arrived"
        end

        local path, pathError = self:_computePath(root.Position, destination, options)

        if not path then
            replans += 1
            if replans > options.MaxReplans then
                return false, "Unable to compute a clear path: " .. tostring(pathError)
            end
            task.wait(options.ReplanDelay)
            continue
        end

        self._activePath = path
        local waypoints = path:GetWaypoints()
        local blocked = false
        local blockedConnection = path.Blocked:Connect(function(blockedIndex)
            -- Replan only if the blocked waypoint is still ahead of the agent.
            if blockedIndex >= 1 then
                blocked = true
            end
        end)
        self._blockedConnection = blockedConnection

        local pathSucceeded = true

        for index, waypoint in ipairs(waypoints) do
            if self._stopped or humanoid.Health <= 0 then
                pathSucceeded = false
                break
            end

            if blocked then
                pathSucceeded = false
                break
            end

            if waypoint.Action == Enum.PathWaypointAction.Jump then
                humanoid.Jump = true
            end

            -- If the segment is unexpectedly obstructed, stop and re-plan
            -- instead of pushing the character into the obstruction.
            local clear = self:IsSegmentClear(
                character,
                root.Position,
                waypoint.Position,
                options.SpherecastRadius
            )

            if not clear and index > 1 then
                pathSucceeded = false
                break
            end

            humanoid:MoveTo(waypoint.Position)

            local reached = false
            local finishedConnection
            finishedConnection = humanoid.MoveToFinished:Connect(function(success)
                reached = success
            end)

            local deadline = os.clock() + options.MoveTimeout

            while not self._stopped
                and humanoid.Health > 0
                and not blocked
                and not reached
                and os.clock() < deadline do

                if (root.Position - waypoint.Position).Magnitude <= options.ArrivalDistance then
                    reached = true
                    break
                end

                task.wait(0.05)
            end

            finishedConnection:Disconnect()

            if not reached or blocked then
                humanoid:MoveTo(root.Position)
                pathSucceeded = false
                break
            end
        end

        blockedConnection:Disconnect()
        self._blockedConnection = nil
        path:Destroy()
        self._activePath = nil

        if self._stopped then
            return false, "Stopped"
        end

        if pathSucceeded
            and (root.Position - destination).Magnitude <= options.ArrivalDistance then
            humanoid:MoveTo(root.Position)
            return true, "Arrived"
        end

        replans += 1
        if replans > options.MaxReplans then
            return false, "Maximum path recalculations reached"
        end

        task.wait(options.ReplanDelay)
    end

    humanoid:MoveTo(root.Position)
    return false, self._stopped and "Stopped" or "Character died"
end

return Navigation
