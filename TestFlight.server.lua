-- TestFlight.server.lua
-- Place this Script in ServerScriptService beside StandaloneNavigation.
-- Set SCENARIO to: open, building, gap, sealed, popup, or cancel.
-- This test creates a temporary R6 NPC and a simple test course in Workspace.

local Players = game:GetService("Players")
local ServerScriptService = game:GetService("ServerScriptService")
local Workspace = game:GetService("Workspace")

local SCENARIO = "building"
local START = Vector3.new(0, 6, 0)
local DESTINATION = Vector3.new(0, 6, -150)

local Navigation = require(ServerScriptService:WaitForChild("StandaloneNavigation"))
local CONFIG = {
    Speed = 12,
    AgentRadius = 2,
    AgentHeight = 5,
    AgentCanJump = true,
    AgentCanClimb = true,
    WaypointSpacing = 4,
    ArrivalDistance = 4,
    MoveTimeout = 12,
    MaxReplans = 6,
    ReplanDelay = 0.4,
    ObstacleDetectionDistance = 12,
    ObstacleCastRadius = 1.5,
}

local old = Workspace:FindFirstChild("NavigationTestScene")
if old then old:Destroy() end
local scene = Instance.new("Folder")
scene.Name = "NavigationTestScene"
scene.Parent = Workspace

local function makePart(name, size, position, color, canCollide)
    local part = Instance.new("Part")
    part.Name = name
    part.Anchored = true
    part.Size = size
    part.Position = position
    part.Color = color or Color3.fromRGB(115, 120, 130)
    part.CanCollide = canCollide ~= false
    part.Parent = scene
    return part
end

-- Large floor keeps the test rig on a predictable navigable surface.
makePart("Ground", Vector3.new(420, 2, 420), Vector3.new(0, -1, -70),
    Color3.fromRGB(80, 125, 80), true)

if SCENARIO == "building" then
    makePart("Building", Vector3.new(52, 30, 20), Vector3.new(0, 14, -75))
elseif SCENARIO == "gap" then
    -- Two walls leave a 12-stud passage between them.
    makePart("LeftWall", Vector3.new(60, 24, 4), Vector3.new(-36, 11, -75))
    makePart("RightWall", Vector3.new(60, 24, 4), Vector3.new(36, 11, -75))
elseif SCENARIO == "sealed" then
    local c = DESTINATION
    makePart("North", Vector3.new(44, 22, 4), c + Vector3.new(0, 5, -24))
    makePart("South", Vector3.new(44, 22, 4), c + Vector3.new(0, 5, 24))
    makePart("East", Vector3.new(4, 22, 44), c + Vector3.new(24, 5, 0))
    makePart("West", Vector3.new(4, 22, 44), c + Vector3.new(-24, 5, 0))
elseif SCENARIO == "popup" then
    -- Inserted while the NPC is already travelling.
elseif SCENARIO == "cancel" then
    -- Navigation is cancelled after a short delay.
elseif SCENARIO ~= "open" then
    error("Unknown SCENARIO: " .. tostring(SCENARIO))
end

local marker = makePart("DestinationMarker", Vector3.new(3, 0.5, 3),
    DESTINATION - Vector3.new(0, 2.5, 0), Color3.fromRGB(255, 220, 0), false)

local description = Instance.new("HumanoidDescription")
local rig
local ok, result = pcall(function()
    return Players:CreateHumanoidModelFromDescriptionAsync(description, Enum.HumanoidRigType.R6)
end)
if ok then
    rig = result
else
    error("Could not create test R6 rig: " .. tostring(result))
end
rig.Name = "NavigationTestNPC"
rig.Parent = scene
rig:PivotTo(CFrame.new(START))

local humanoid = rig:FindFirstChildOfClass("Humanoid")
local root = rig:FindFirstChild("HumanoidRootPart")
assert(humanoid and root and root:IsA("BasePart"),
    "Generated test rig must contain Humanoid and HumanoidRootPart")
root:SetNetworkOwner(nil)

local navigator = Navigation.new(CONFIG)
local started, startReason = navigator:Start(rig, DESTINATION)
assert(started, "Navigation failed to start: " .. tostring(startReason))
print("[NavigationTest] Started scenario:", SCENARIO)

if SCENARIO == "popup" then
    task.delay(3, function()
        if scene.Parent then
            makePart("AppearingWall", Vector3.new(58, 28, 5),
                Vector3.new(0, 13, -90), Color3.fromRGB(180, 70, 70))
            print("[NavigationTest] Obstacle appeared during travel")
        end
    end)
elseif SCENARIO == "cancel" then
    task.delay(2, function()
        navigator:Stop()
        print("[NavigationTest] Cancellation requested")
    end)
end

local deadline = os.clock() + 90
while navigator:IsRunning() and os.clock() < deadline do
    task.wait(0.25)
end
if navigator:IsRunning() then
    navigator:Stop()
    warn("[NavigationTest] Timed out; navigator stopped")
end

local success, reason = navigator:GetLastResult()
print("[NavigationTest] Finished:", success, reason,
    "distance remaining:", (root.Position - DESTINATION).Magnitude)

navigator:Destroy()
-- Keep the scene visible for inspection. Delete NavigationTestScene to reset.
