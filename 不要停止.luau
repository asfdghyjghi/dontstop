local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local Lighting = game:GetService("Lighting")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local LocalPlayer = Players.LocalPlayer
local ClientFolder = LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Client")
local CarController = require(ClientFolder:WaitForChild("CarController"))
local RoadPath = require(ReplicatedStorage.Shared.Rules.RoadPath)
local WorldConfig = require(ReplicatedStorage.Shared.Config.World)

local listenerConfig = nil
local listenerModule = ReplicatedStorage.Shared.Config:FindFirstChild("Listener")
if listenerModule then
    local listenerSuccess, listenerValue = pcall(require, listenerModule)
    if listenerSuccess and type(listenerValue) == "table" then
        listenerConfig = listenerValue
    end
end

local quietSpeed = 46
if listenerConfig and type(listenerConfig.Quiet) == "number" then
    quietSpeed = listenerConfig.Quiet - 2
end
local maximumSpeed = 125
local minimumSpeed = 62
local alertSpeed = quietSpeed
local acceleration = 150
local maximumYawRate = 3.2
local lookAhead = 12
local yawGain = 4.0
local snapDistance = 70
local stallTime = 0.9
local mapWatchInterval = 2
local glowGuardInterval = 0.5

local pathData = nil
local pathSamples = nil
local pathSampleCount = 0
local pathSampleSpacing = 4
local currentSampleIndex = 1
local currentSpeed = 0
local progressPercent = 0
local stallTimer = 0
local stallStage = 0
local offPathTimer = 0
local glowGuardTimer = 0
local promptGuis = {}
local promptRefreshTimer = 0
local holdKeyPressed = false
local holdClickPressed = false
local heldKeyCode = nil
local forcedKeyCode = nil

if not getgenv().__routeNamecallHooked then
    getgenv().__routeNamecallHooked = true
    local rawMetatable = getrawmetatable(game)
    local originalNamecall = rawMetatable.__namecall
    setreadonly(rawMetatable, false)
    rawMetatable.__namecall = newcclosure(function(self, ...)
        if forcedKeyCode ~= nil and getnamecallmethod() == "IsKeyDown" then
            local firstArgument = ...
            if firstArgument == forcedKeyCode then
                return true
            end
        end
        return originalNamecall(self, ...)
    end)
    setreadonly(rawMetatable, true)
end
local isRunning = false
local activeMapSignature = ""
local listenerGui = nil
local listenerLabels = {}
local listenerRefreshTimer = 0
local alertHoldTimer = 0
local caughtScreen = nil
local finishScreen = nil

local function wrapAngle(angle)
    while angle > math.pi do angle = angle - 2 * math.pi end
    while angle < -math.pi do angle = angle + 2 * math.pi end
    return angle
end

local function sampleHeading(sample)
    return math.atan2(sample.fx or 0, -(sample.fz or -1))
end

local function buildRoadPath()
    local success, built = pcall(function()
        return RoadPath.build(WorldConfig)
    end)
    if not success or type(built) ~= "table" or type(built.samples) ~= "table" then
        pathData = nil
        pathSamples = nil
        pathSampleCount = 0
        return false
    end
    if #built.samples <= 50 or (built.length or 0) <= 500 then
        pathData = nil
        pathSamples = nil
        pathSampleCount = 0
        return false
    end
    pathData = built
    pathSamples = built.samples
    pathSampleCount = #pathSamples
    local spacing = pathSampleCount > 1 and (pathSamples[2].s - pathSamples[1].s) or 4
    if spacing <= 0 then spacing = 4 end
    pathSampleSpacing = spacing
    currentSampleIndex = 1
    stallTimer = 0
    offPathTimer = 0
    return true
end

local function computeMapSignature()
    local pieces = { tostring(game.PlaceId) }
    local mapFolder = Workspace:FindFirstChild("Map")
    if mapFolder then
        for _, child in ipairs(mapFolder:GetChildren()) do
            pieces[#pieces + 1] = child.Name
        end
    end
    local roadFloor = Workspace:FindFirstChild("RoadFloor")
    if roadFloor then
        local parts = roadFloor:GetChildren()
        pieces[#pieces + 1] = tostring(#parts)
        local firstPart = parts[1]
        if firstPart and firstPart:IsA("BasePart") then
            pieces[#pieces + 1] = string.format("%.0f,%.0f", firstPart.Position.X, firstPart.Position.Z)
        end
    end
    return table.concat(pieces, "|")
end

local function findNearestSampleIndex(position)
    local bestIndex = currentSampleIndex
    local bestDistance = math.huge
    local lowestIndex = math.max(1, currentSampleIndex - 80)
    local highestIndex = math.min(pathSampleCount, currentSampleIndex + 80)
    for index = lowestIndex, highestIndex do
        local sample = pathSamples[index]
        local offsetX = sample.x - position.X
        local offsetZ = sample.z - position.Z
        local distance = offsetX * offsetX + offsetZ * offsetZ
        if distance < bestDistance then
            bestDistance = distance
            bestIndex = index
        end
    end
    if bestDistance > 6400 then
        for index = 1, pathSampleCount do
            local sample = pathSamples[index]
            local offsetX = sample.x - position.X
            local offsetZ = sample.z - position.Z
            local distance = offsetX * offsetX + offsetZ * offsetZ
            if distance < bestDistance then
                bestDistance = distance
                bestIndex = index
            end
        end
    end
    currentSampleIndex = bestIndex
    return bestIndex, math.sqrt(bestDistance)
end

local function refreshListenerLabels()
    listenerRefreshTimer = 0.4
    listenerLabels = {}
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    if not listenerGui or not listenerGui.Parent then
        listenerGui = playerGui and playerGui:FindFirstChild("Listener")
    end
    if listenerGui then
        for _, descendant in ipairs(listenerGui:GetDescendants()) do
            if descendant:IsA("TextLabel") then
                listenerLabels[#listenerLabels + 1] = descendant
            end
        end
    end
end

local function listenerIsAlerting(deltaTime)
    listenerRefreshTimer = listenerRefreshTimer - deltaTime
    if listenerRefreshTimer <= 0 then
        refreshListenerLabels()
    end
    if not listenerGui or not listenerGui.Enabled then
        alertHoldTimer = 0
        return false
    end
    local alerting = false
    for index = 1, #listenerLabels do
        local label = listenerLabels[index]
        if label.Parent and label.Visible then
            local text = label.Text or ""
            if string.find(text, "HEAR") ~= nil or string.find(text, "LISTEN") ~= nil then
                alerting = true
                break
            end
        end
    end
    if alerting then
        alertHoldTimer = 1.2
    elseif alertHoldTimer > 0 then
        alertHoldTimer = alertHoldTimer - deltaTime
        alerting = alertHoldTimer > 0
    end
    return alerting
end

local function runHasEnded()
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    if not playerGui then return false end
    if not caughtScreen or not caughtScreen.Parent then
        caughtScreen = playerGui:FindFirstChild("Caught")
    end
    if not finishScreen or not finishScreen.Parent then
        finishScreen = playerGui:FindFirstChild("Finish")
    end
    if caughtScreen then
        if caughtScreen:IsA("ScreenGui") then
            if caughtScreen.Enabled then return true end
        elseif caughtScreen.Visible then
            return true
        end
    end
    if finishScreen then
        if finishScreen:IsA("ScreenGui") then
            return finishScreen.Enabled
        end
        return finishScreen.Visible == true
    end
    return false
end

local function guardScreenGlow(deltaTime)
    glowGuardTimer = glowGuardTimer - deltaTime
    if glowGuardTimer > 0 then return end
    glowGuardTimer = glowGuardInterval
    for _, effect in ipairs(Lighting:GetChildren()) do
        if effect:IsA("ColorCorrectionEffect") and effect.Brightness > 0.15 then
            effect.Brightness = 0.15
            effect.Contrast = 0
            effect.Saturation = 0
            effect.TintColor = Color3.fromRGB(255, 255, 255)
        end
    end
end

local function refreshPromptGuis()
    promptRefreshTimer = 0.5
    promptGuis = {}
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    if not playerGui then return end
    for _, name in ipairs({ "WindowCrank", "CrawlerDoor", "Flashlight", "MusicBoxPrompt" }) do
        local gui = playerGui:FindFirstChild(name)
        if gui then
            promptGuis[#promptGuis + 1] = gui
        end
    end
end

local function setHeldKey(keyCode)
    if heldKeyCode == keyCode then
        forcedKeyCode = keyCode
        return
    end
    if heldKeyCode then
        local previousKey = heldKeyCode
        pcall(function()
            VirtualInputManager:SendKeyEvent(false, previousKey, false, game)
        end)
    end
    heldKeyCode = keyCode
    forcedKeyCode = keyCode
    if keyCode then
        pcall(function()
            VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
        end)
    end
end

local function setHeldClick(pressed)
    if holdClickPressed == pressed then return end
    holdClickPressed = pressed
    pcall(function()
        VirtualInputManager:SendMouseButtonEvent(0, 0, 0, pressed, game, 0)
    end)
end

local function findPromptKey(gui)
    for _, descendant in ipairs(gui:GetDescendants()) do
        if descendant:IsA("TextLabel") then
            local text = descendant.Text or ""
            if descendant.Name == "Letter" then
                local singleLetter = string.match(text, "^%s*([A-Z])%s*$")
                if singleLetter and Enum.KeyCode[singleLetter] then
                    return Enum.KeyCode[singleLetter]
                end
            end
            local letter = string.match(text, "HOLD%s*([A-Z])")
            if letter and Enum.KeyCode[letter] then
                return Enum.KeyCode[letter]
            end
        end
    end
    return Enum.KeyCode.G
end

local function updateHoldPrompts(deltaTime)
    promptRefreshTimer = promptRefreshTimer - deltaTime
    if promptRefreshTimer <= 0 then
        refreshPromptGuis()
    end
    local pressedKey = nil
    local needClick = false
    for index = 1, #promptGuis do
        local gui = promptGuis[index]
        local visible = false
        if gui:IsA("ScreenGui") then
            visible = gui.Enabled
        else
            local ok, value = pcall(function() return gui.Visible end)
            visible = ok and value == true
        end
        if visible then
            if gui.Name == "MusicBoxPrompt" then
                needClick = true
            else
                local promptKey = findPromptKey(gui)
                if promptKey then
                    pressedKey = promptKey
                elseif not pressedKey then
                    pressedKey = Enum.KeyCode.G
                end
            end
        end
    end
    setHeldKey(pressedKey)
    setHeldClick(needClick)
end

local function driveFrame(deltaTime)
    local car = CarController.state.car
    if not car then return end
    local chassis = car:FindFirstChild("Chassis") or car.PrimaryPart
    if not chassis then return end

    guardScreenGlow(deltaTime)
    updateHoldPrompts(deltaTime)

    if not pathSamples then return end

    if runHasEnded() then
        chassis.AssemblyLinearVelocity = Vector3.new(0, chassis.AssemblyLinearVelocity.Y, 0)
        chassis.AssemblyAngularVelocity = Vector3.zero
        return
    end

    local position = chassis.Position
    local velocity = chassis.AssemblyLinearVelocity
    local horizontalSpeed = Vector3.new(velocity.X, 0, velocity.Z).Magnitude

    local nearestIndex, lateralDistance = findNearestSampleIndex(position)
    progressPercent = (pathSamples[nearestIndex].s or 0) / pathData.length * 100

    if nearestIndex >= pathSampleCount - 2 then
        local lastSample = pathSamples[pathSampleCount]
        local finalDirection = Vector3.new(lastSample.fx or 0, 0, lastSample.fz or -1)
        finalDirection = finalDirection.Unit
        chassis.AssemblyLinearVelocity = Vector3.new(finalDirection.X * 110, velocity.Y, finalDirection.Z * 110)
        chassis.AssemblyAngularVelocity = Vector3.zero
        return
    end

    if lateralDistance > snapDistance then
        if lateralDistance > 200 then
            offPathTimer = offPathTimer + deltaTime
            if offPathTimer > 4 then
                offPathTimer = 0
                buildRoadPath()
            end
            return
        end
        local nearestSample = pathSamples[nearestIndex]
        chassis.CFrame = CFrame.new(nearestSample.x, nearestSample.y + 3, nearestSample.z)
        return
    end
    offPathTimer = 0

    local aheadIndex = math.min(pathSampleCount, nearestIndex + lookAhead)
    local headingDelta = math.abs(wrapAngle(sampleHeading(pathSamples[aheadIndex]) - sampleHeading(pathSamples[nearestIndex])))
    local arcLength = math.max(pathSampleSpacing * (aheadIndex - nearestIndex), 1)
    local curvature = headingDelta / arcLength

    local speedLimit = maximumSpeed
    if curvature > 0.0001 then
        speedLimit = math.clamp(maximumYawRate / curvature, minimumSpeed, maximumSpeed)
    end
    if listenerIsAlerting(deltaTime) then
        speedLimit = math.min(speedLimit, alertSpeed)
    end

    local speedDelta = math.clamp(speedLimit - horizontalSpeed, -acceleration * deltaTime * 2.5, acceleration * deltaTime)
    currentSpeed = math.max(0, horizontalSpeed + speedDelta)

    local targetSample = pathSamples[aheadIndex]
    local direction = Vector3.new(targetSample.x - position.X, 0, targetSample.z - position.Z)
    if direction.Magnitude < 0.001 then
        direction = Vector3.new(targetSample.fx or 0, 0, targetSample.fz or -1)
    end
    direction = direction.Unit

    chassis.AssemblyLinearVelocity = Vector3.new(direction.X * currentSpeed, velocity.Y, direction.Z * currentSpeed)

    local lookVector = chassis.CFrame.LookVector
    local flatLook = Vector3.new(lookVector.X, 0, lookVector.Z)
    if flatLook.Magnitude > 0.001 then
        flatLook = flatLook.Unit
        local yawError = math.atan2(flatLook:Cross(direction).Y, flatLook:Dot(direction))
        chassis.AssemblyAngularVelocity = Vector3.new(0, yawError * yawGain, 0)
    end

    if horizontalSpeed < 3 then
        stallTimer = stallTimer + deltaTime
        if stallTimer > stallTime then
            stallTimer = 0
            stallStage = math.min(stallStage + 1, 5)
            local skipSamples = 4 + stallStage * 9
            local liftHeight = 4 + stallStage * 3
            local skipIndex = math.min(pathSampleCount, nearestIndex + skipSamples)
            local skipSample = pathSamples[skipIndex]
            chassis.CanCollide = false
            chassis.CFrame = CFrame.new(skipSample.x, skipSample.y + liftHeight, skipSample.z)
            local skipDirection = Vector3.new(skipSample.fx or 0, 0, skipSample.fz or -1)
            chassis.AssemblyLinearVelocity = Vector3.new(skipDirection.X * 110, 0, skipDirection.Z * 110)
            chassis.AssemblyAngularVelocity = Vector3.zero
            task.delay(0.5 + stallStage * 0.25, function()
                if chassis and chassis.Parent then
                    chassis.CanCollide = true
                end
            end)
        end
    else
        stallTimer = 0
        if horizontalSpeed > 25 then
            stallStage = 0
        end
    end
end

local function startDriving()
    isRunning = true
    stallTimer = 0
end

local function stopDriving()
    isRunning = false
    setHeldKey(false)
    setHeldClick(false)
    local car = CarController.state.car
    local chassis = car and car:FindFirstChild("Chassis")
    if chassis then
        chassis.AssemblyLinearVelocity = Vector3.new(0, chassis.AssemblyLinearVelocity.Y, 0)
        chassis.AssemblyAngularVelocity = Vector3.zero
    end
end

RunService.Heartbeat:Connect(function(deltaTime)
    if not isRunning then return end
    local success, message = pcall(driveFrame, deltaTime)
    if not success then
        warn(tostring(message))
    end
end)

UserInputService.InputBegan:Connect(function(input, processed)
    if processed then return end
    if input.KeyCode == Enum.KeyCode.F2 then
        if isRunning then
            stopDriving()
        else
            startDriving()
        end
    end
end)

LocalPlayer.CharacterAdded:Connect(function()
    task.wait(1)
    currentSampleIndex = 1
    stallTimer = 0
    offPathTimer = 0
end)

task.spawn(function()
    local pendingSignature = nil
    while true do
        task.wait(mapWatchInterval)
        local signature = computeMapSignature()
        if signature == activeMapSignature then
            pendingSignature = nil
        elseif pendingSignature == signature then
            pendingSignature = nil
            activeMapSignature = signature
            buildRoadPath()
        else
            pendingSignature = signature
        end
    end
end)

activeMapSignature = computeMapSignature()
buildRoadPath()
refreshListenerLabels()

getgenv().RouteAutoRun = {
    start = startDriving,
    stop = stopDriving,
    status = function()
        local car = CarController.state.car
        local chassis = car and car:FindFirstChild("Chassis")
        local speed = 0
        if chassis then
            local velocity = chassis.AssemblyLinearVelocity
            speed = Vector3.new(velocity.X, 0, velocity.Z).Magnitude
        end
        return string.format("running=%s speed=%.0f target=%.0f progress=%.1f%% samples=%d",
            tostring(isRunning), speed, currentSpeed, progressPercent, pathSampleCount)
    end
}

startDriving()
