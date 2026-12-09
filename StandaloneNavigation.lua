--!strict
-- StandaloneNavigation.lua
-- Reusable server-side NPC navigation for Roblox experiences you own.
-- Uses PathfindingService and Humanoid:MoveTo only. No teleportation or noclip.
--
-- API:
--   local navigator = Navigation.new({ Speed = 12 })
--   navigator:SetSpeed(10)
--   navigator:SetObstacleDetectionDistance(12)
--   navigator:SetDestination(Vector3.new(...))
--   navigator:Start(character) -- non-blocking; returns true, or false, reason
--   navigator:Stop()
--   navigator:Destroy()

local PathfindingService = game:GetService("PathfindingService")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")

local Navigation = {}
Navigation.__index = Navigation

local DEFAULTS = {
    Speed = 12,
    AgentRadius = 2.5,
    AgentHeight = 5,
    AgentCanJump = true,
    AgentCanClimb = true,
    WaypointSpacing = 4,
    ArrivalDistance = 3.5,
    MoveTimeout = 10,
    MaxReplans = 6,
    ReplanDelay = 0.35,
    ObstacleDetectionDistance = 10,
    ObstacleCastRadius = 1.75,
    ReplanBackoffMax = 2,
}

local function copyOptions(options)
    local result = {}
    for key, value in pairs(DEFAULTS) do result[key] = value end
    for key, value in pairs(options or {}) do
        if result[key] ~= nil then result[key] = value end
    end
    return result
end

local function getRig(character)
    if typeof(character) ~= "Instance" or not character:IsA("Model") then
        return nil, nil, "Character must be a Model"
    end
    local humanoid = character:FindFirstChildOfClass("Humanoid")
    local root = character:FindFirstChild("HumanoidRootPart")
    if not humanoid or not root or not root:IsA("BasePart") then
        return nil, nil, "Character needs a Humanoid and HumanoidRootPart"
    end
    if humanoid.Health <= 0 then
        return nil, nil, "Character is dead"
    end
    return humanoid, root
end

function Navigation.new(options)
    local self = setmetatable({}, Navigation)
    self.Options = copyOptions(options)
    self._character = nil
    self._humanoid = nil
    self._root = nil
    self._destination = nil
    self._running = false
    self._destroyed = false
    self._generation = 0
    self._thread = nil
    self._activePath = nil
    self._blockedConnection = nil
    self._lastResult = nil
    return self
end

function Navigation:IsRunning()
    return self._running
end

function Navigation:SetSpeed(speed)
    assert(type(speed) == "number" and speed > 0, "Speed must be a positive number")
    self.Options.Speed = speed
    if self._humanoid and self._humanoid.Parent then
        self._humanoid.WalkSpeed = speed
    end
end

function Navigation:SetObstacleDetectionDistance(distance)
    assert(type(distance) == "number" and distance >= 2, "Obstacle detection distance must be at least 2")
    self.Options.ObstacleDetectionDistance = distance
end

function Navigation:SetDestination(destination)
    assert(typeof(destination) == "Vector3", "Destination must be a Vector3")
    self._destination = destination
    if self._running then
        -- Invalidate the current worker. Start a fresh one on the same rig.
        local character = self._character
        self:Stop()
        return self:Start(character, destination)
    end
    return true
end

function Navigation:_disconnectPath()
    if self._blockedConnection then
        self._blockedConnection:Disconnect()
        self._blockedConnection = nil
    end
    if self._activePath then
        self._activePath:Destroy()
        self._activePath = nil
    end
end

function Navigation:Stop()
    self._generation += 1
    self._running = false
    self:_disconnectPath()
    if self._humanoid and self._root and self._humanoid.Parent and self._root.Parent then
        self._humanoid:MoveTo(self._root.Position)
    end
    self._thread = nil
    return true
end

function Navigation:_isCurrent(generation)
    return self._running and self._generation == generation
        and self._humanoid and self._humanoid.Parent
        and self._root and self._root.Parent
        and self._humanoid.Health > 0
end

function Navigation:_raycastParams()
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = { self._character }
    params.IgnoreWater = false
    params.RespectCanCollide = true
    return params
end

function Navigation:_segmentClear(fromPosition, toPosition)
    local offset = toPosition - fromPosition
    if offset.Magnitude <= 0.1 then return true end
    local params = self:_raycastParams()
    local direction = offset.Unit * math.min(offset.Magnitude, self.Options.ObstacleDetectionDistance)
    local ok, result = pcall(function()
        return Workspace:Spherecast(
            fromPosition,
            self.Options.ObstacleCastRadius,
            direction,
            params
        )
    end)
    if not ok then
        result = Workspace:Raycast(fromPosition, direction, params)
    end
    return result == nil
end

function Navigation:_computePath(fromPosition, destination)
    local options = self.Options
    local path = PathfindingService:CreatePath({
        AgentRadius = options.AgentRadius,
        AgentHeight = options.AgentHeight,
        AgentCanJump = options.AgentCanJump,
        AgentCanClimb = options.AgentCanClimb,
        WaypointSpacing = options.WaypointSpacing,
    })
    local ok, err = pcall(function()
        path:ComputeAsync(fromPosition, destination)
    end)
    if not ok or path.Status ~= Enum.PathStatus.Success then
        local status = path.Status
        path:Destroy()
        return nil, err or ("Path status: " .. tostring(status))
    end
    return path
end

function Navigation:_run(generation)
    local replans = 0
    local failedSignatures = {}
    local humanoid, root = self._humanoid, self._root
    local options = self.Options

    while self:_isCurrent(generation) do
        local destination = self._destination
        if not destination then
            self._lastResult = { false, "No destination selected" }
            break
        end
        if (root.Position - destination).Magnitude <= options.ArrivalDistance then
            humanoid:MoveTo(root.Position)
            self._lastResult = { true, "Arrived" }
            break
        end

        local path, pathError = self:_computePath(root.Position, destination)
        if not path then
            replans += 1
            if replans > options.MaxReplans then
                self._lastResult = { false, "Unable to find a route: " .. tostring(pathError) }
                break
            end
            task.wait(math.min(options.ReplanDelay * replans, options.ReplanBackoffMax))
            continue
        end

        self._activePath = path
        local blockedAhead = false
        local waypoints = path:GetWaypoints()
        local blockedConnection = path.Blocked:Connect(function(blockedIndex)
            if blockedIndex >= 1 then blockedAhead = true end
        end)
        self._blockedConnection = blockedConnection
        local routeOkay = true

        for index, waypoint in ipairs(waypoints) do
            if not self:_isCurrent(generation) then
                routeOkay = false
                break
            end
            if blockedAhead then
                routeOkay = false
                break
            end

            local distanceToWaypoint = (root.Position - waypoint.Position).Magnitude
            if distanceToWaypoint > options.ArrivalDistance
                and not self:_segmentClear(root.Position, waypoint.Position) then
                routeOkay = false
                break
            end

            if waypoint.Action == Enum.PathWaypointAction.Jump then
                humanoid.Jump = true
            end

            humanoid:MoveTo(waypoint.Position)
            local deadline = os.clock() + options.MoveTimeout
            local reached = false
            while self:_isCurrent(generation) and not blockedAhead and os.clock() < deadline do
                if (root.Position - waypoint.Position).Magnitude <= options.ArrivalDistance then
                    reached = true
                    break
                end
                -- Recheck the near route at a modest cadence, not every frame.
                if (index == 1 or (os.clock() % 0.25) < 0.05)
                    and not self:_segmentClear(root.Position, waypoint.Position) then
                    blockedAhead = true
                    break
                end
                task.wait(0.05)
            end

            if not reached then
                routeOkay = false
                break
            end
        end

        blockedConnection:Disconnect()
        self._blockedConnection = nil
        path:Destroy()
        self._activePath = nil

        if not self:_isCurrent(generation) then break end
        if routeOkay and (root.Position - destination).Magnitude <= options.ArrivalDistance then
            humanoid:MoveTo(root.Position)
            self._lastResult = { true, "Arrived" }
            break
        end

        -- Avoid hot-looping on an identical failed route. Backoff increases
        -- and the overall replan budget is finite.
        local signature = string.format("%d:%d:%d",
            math.floor(destination.X / 4),
            math.floor(destination.Y / 4),
            math.floor(destination.Z / 4))
        failedSignatures[signature] = (failedSignatures[signature] or 0) + 1
        replans += 1
        if replans > options.MaxReplans then
            self._lastResult = { false, "Route remained blocked after maximum recalculations" }
            break
        end
        task.wait(math.min(options.ReplanDelay * (1 + replans), options.ReplanBackoffMax))
    end

    self:_disconnectPath()
    if self._generation == generation then
        self._running = false
        self._thread = nil
    end
end

function Navigation:Start(character, destination)
    if self._destroyed then return false, "Navigator has been destroyed" end
    if self._running then return false, "Navigation is already running" end
    local humanoid, root, reason = getRig(character)
    if not humanoid then return false, reason end

    if destination ~= nil then
        if typeof(destination) ~= "Vector3" then return false, "Destination must be a Vector3" end
        self._destination = destination
    end
    if not self._destination then return false, "Set a destination before starting" end

    self._character, self._humanoid, self._root = character, humanoid, root
    humanoid.WalkSpeed = self.Options.Speed
    self._generation += 1
    local generation = self._generation
    self._running = true
    self._lastResult = nil
    self._thread = task.spawn(function()
        self:_run(generation)
    end)
    return true, "Navigation started"
end

function Navigation:GetLastResult()
    if not self._lastResult then return nil end
    return self._lastResult[1], self._lastResult[2]
end

function Navigation:Destroy()
    if self._destroyed then return end
    self:Stop()
    self._destroyed = true
    self._character, self._humanoid, self._root = nil, nil, nil
    self._destination = nil
end

return Navigation
