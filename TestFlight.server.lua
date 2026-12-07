-- TestFlight (Script, put in ServerScriptService next to FlightNavigation)
-- Press Play. Change SCENARIO to run a different test.

local SCENARIO = "building" -- "open" | "building" | "popup" | "gap" | "sealed"

local ServerScriptService = game:GetService("ServerScriptService")
local Workspace = game:GetService("Workspace")
local Flight = require(ServerScriptService:WaitForChild("FlightNavigation"))

local START = Vector3.new(0, 30, 0)
local DESTINATION = Vector3.new(0, 30, -260)

local function block(name, size, position, color)
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.Size = size
	part.Position = position
	part.Color = color or Color3.fromRGB(120, 120, 130)
	part.Parent = Workspace
	return part
end

if SCENARIO == "building" then
	block("Building", Vector3.new(60, 80, 20), Vector3.new(0, 40, -130))
elseif SCENARIO == "gap" then
	-- 30-stud gap: too narrow for 24 studs of clearance on each side
	block("WallLeft", Vector3.new(60, 80, 4), Vector3.new(-45, 40, -130))
	block("WallRight", Vector3.new(60, 80, 4), Vector3.new(45, 40, -130))
elseif SCENARIO == "sealed" then
	local c = DESTINATION
	block("North", Vector3.new(88, 60, 4), Vector3.new(c.X, 30, c.Z - 42))
	block("South", Vector3.new(88, 60, 4), Vector3.new(c.X, 30, c.Z + 42))
	block("East", Vector3.new(4, 60, 88), Vector3.new(c.X + 42, 30, c.Z))
	block("West", Vector3.new(4, 60, 88), Vector3.new(c.X - 42, 30, c.Z))
	block("Roof", Vector3.new(88, 4, 88), Vector3.new(c.X, 62, c.Z)).Transparency = 0.6
end

local marker = block("DestinationMarker", Vector3.new(2, 2, 2), DESTINATION,
	Color3.fromRGB(255, 220, 0))
marker.CanCollide = false
marker.CanQuery = false

-- A simple test flyer. It is created at the start point and only ever moved by physics.
local drone = Instance.new("Model")
drone.Name = "TestFlyer"
local root = Instance.new("Part")
root.Name = "HumanoidRootPart"
root.Size = Vector3.new(4, 5, 4)
root.Position = START
root.Color = Color3.fromRGB(60, 140, 255)
root.Parent = drone
drone.PrimaryPart = root

local navigator = Flight.new()
drone.Parent = Workspace
navigator:_attach(drone, root) -- hold position while the scene loads

root.Touched:Connect(function(other)
	if other.CanCollide then warn("COLLISION with", other:GetFullName()) end
end)

task.wait(3)

if SCENARIO == "popup" then
	task.delay(2.5, function()
		block("PopupWall", Vector3.new(70, 80, 4), Vector3.new(0, 40, -150))
		print("[Test] wall spawned")
	end)
end

local ok, reason = navigator:flyTo(drone, DESTINATION)
print("[Test]", SCENARIO, ok, reason, "distance left:", (root.Position - DESTINATION).Magnitude)
