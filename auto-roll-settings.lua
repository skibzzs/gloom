local HttpService = game:GetService("HttpService")
-- Services
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local CoreGui = game:GetService("CoreGui")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local GuiService = game:GetService("GuiService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")

-- Geometry
-- Click at the original throwing spot, then continue five studs forward.
local THROW_AREA = Vector3.new(0, 4, -40)
local MOVEMENT_TARGET = THROW_AREA + Vector3.new(0, 0, -5)
local Z_THRESHOLD = -48 -- At or below this Z, pet-run mode takes over
local STALL_SECONDS = 0.75
local ARRIVE_DISTANCE = 1.5 -- studs (horizontal) counted as "at the throw spot"

-- State
local settingsFile = "auto-roll-settings-v1.json"
local session = type(getgenv) == "function" and getgenv() or nil
local settings = session and session.AutoRollPreferences or {}
if type(settings) ~= "table" then settings = {} end

if type(readfile) == "function" then
    local ok, saved = pcall(function()
        if type(isfile) == "function" and not isfile(settingsFile) then return nil end
        return HttpService:JSONDecode(readfile(settingsFile))
    end)
    if ok and type(saved) == "table" then settings = saved end
end

local function ValidNumber(value, minimum, fallback)
    if type(value) == "number" and value >= minimum and value < math.huge then
        return value
    end
    return fallback
end

local saveWarningShown = false
local function SaveSetting(key, value)
    settings[key] = value
    if session then session.AutoRollPreferences = settings end
    local saved = false
    if type(writefile) == "function" and type(readfile) == "function" then
        saved = pcall(function()
            writefile(settingsFile, HttpService:JSONEncode(settings))
        end)
    end
    if key == "autoEnabled" then
        local state = value and "START" or "STOP"
        print("[Auto Roll] " .. state .. (saved and " saved to file." or " could not be saved to file."))
    end
    if not saved and not saveWarningShown then
        saveWarningShown = true
        warn("[Auto Roll] Could not save settings to a file.")
    end
end

local AutoEnabled = settings.autoEnabled == true
local ClicksPerSecond = math.floor(math.clamp(ValidNumber(settings.clicksPerSecond, 1, 4), 1, 20)) -- dead-spot taps per second during the pet run (1-20)
local InPetRun = false
local ClicksPaused = false
local hasThrownThisCycle = false
local extensionFinished = false
local lastMovementDistance
local lastMovementProgress = 0
local observedRoot

local function ResetThrowCycle()
    hasThrownThisCycle = false
    extensionFinished = false
    lastMovementDistance = nil
    observedRoot = nil
end

-- Potion State
local AutoPotions = settings.autoPotions == true
local PotionInterval = ValidNumber(settings.potionInterval, 1, 3) -- seconds between automatic potion cycles
local UsingPotion = false
local lastPotionTime = 0
local POTION_TYPES = { "flakes", "luck", "size" }

---------------------------------------------------------------------
-- Position & Zone Checks
---------------------------------------------------------------------
local function DistanceToTarget(hrp, target)
    local dx = target.X - hrp.Position.X
    local dz = target.Z - hrp.Position.Z
    return math.sqrt(dx * dx + dz * dz)
end

local function IsNearTarget(hrp, target)
    return DistanceToTarget(hrp, target) <= ARRIVE_DISTANCE
end

local function MovementStalled(distance)
    local now = tick()
    if not lastMovementDistance or distance < lastMovementDistance - 0.05 then
        lastMovementDistance = distance
        lastMovementProgress = now
    end
    return now - lastMovementProgress >= STALL_SECONDS
end

-- Potion attempts use their own toggle and timer in every play phase.
local function CanUsePotionsNow()
    if not AutoPotions then return false end

    local char = LocalPlayer.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    return hum ~= nil and hum.Health > 0
end

---------------------------------------------------------------------
-- Tap / Click Emulation (Works on both PC & Mobile)
---------------------------------------------------------------------
local function GetScreenCenter(guiObject)
    local pos = guiObject.AbsolutePosition
    local size = guiObject.AbsoluteSize
    local screenGui = guiObject:FindFirstAncestorOfClass("ScreenGui")
    local inset = (screenGui and screenGui.IgnoreGuiInset) and Vector2.zero or GuiService:GetGuiInset()
    return Vector2.new(pos.X + size.X * 0.5 + inset.X, pos.Y + size.Y * 0.5 + inset.Y)
end

local function TapCoordinates(x, y)
    VirtualInputManager:SendMouseButtonEvent(x, y, 0, true, game, 1)
    task.wait(0.02)
    VirtualInputManager:SendMouseButtonEvent(x, y, 0, false, game, 1)
end

local function TapElement(element)
    if not element then return false end
    pcall(function()
        if getconnections and element:IsA("GuiButton") then
            for _, c in ipairs(getconnections(element.MouseButton1Click)) do c:Fire() end
            for _, c in ipairs(getconnections(element.Activated)) do c:Fire() end
        end
    end)
    if element.AbsoluteSize.X > 0 and element.AbsoluteSize.Y > 0 then
        local center = GetScreenCenter(element)
        TapCoordinates(center.X, center.Y)
        return true
    end
    return false
end

---------------------------------------------------------------------
-- Auto Potion Helpers (All 3: LUCK, SIZE, FLAKES - PC & Mobile)
---------------------------------------------------------------------
local function MatchesPotionType(text, potionType)
    if not text or text == "" then return false end
    local name = text:lower()
    if potionType == "flakes" then
        local compact = name:gsub("[%s_-]", "")
        return compact:find("snowflake", 1, true) ~= nil
            or name:find("%f[%a]flakes?%f[%A]") ~= nil
    end
    return name:find(potionType, 1, true) ~= nil
end

local function IsDescendantVisible(inst)
    local curr = inst
    while curr and curr ~= PlayerGui do
        if curr:IsA("ScreenGui") and not curr.Enabled then
            return false
        elseif curr:IsA("GuiObject") and not curr.Visible then
            return false
        end
        curr = curr.Parent
    end
    return true
end

local function GetClickableAncestor(obj, stopAt)
    local curr = obj
    while curr and curr ~= stopAt and curr ~= PlayerGui do
        if curr:IsA("GuiButton") then
            return curr
        end
        curr = curr.Parent
    end
    curr = obj
    while curr and curr ~= stopAt and curr ~= PlayerGui do
        if curr:IsA("Frame") and curr.AbsoluteSize.X >= 36 and curr.AbsoluteSize.Y >= 36
            and curr.AbsoluteSize.X <= 160 and curr.AbsoluteSize.Y <= 160 then
            return curr
        end
        curr = curr.Parent
    end
    return obj
end

local function FindOpenInventory()
    for _, gui in ipairs(PlayerGui:GetChildren()) do
        if gui:IsA("ScreenGui") and gui.Enabled and gui.Name ~= "LegitAutoRollGui" then
            for _, item in ipairs(gui:GetDescendants()) do
                if item:IsA("TextLabel") and IsDescendantVisible(item) then
                    local txt = item.Text:lower():gsub("%s+", "")
                    if txt == "inventory" then
                        local win = item.Parent
                        while win and win ~= gui do
                            if win:IsA("GuiObject") and win.AbsoluteSize.X > 250 and win.AbsoluteSize.Y > 180 then
                                return win
                            end
                            win = win.Parent
                        end
                        return gui
                    end
                end
            end
        end
    end
    return nil
end

local function FindHotbarPotion(invWindow, potionType)
    for _, gui in ipairs(PlayerGui:GetChildren()) do
        if gui:IsA("ScreenGui") and gui.Enabled and gui.Name ~= "LegitAutoRollGui" then
            for _, item in ipairs(gui:GetDescendants()) do
                if (item:IsA("TextLabel") or item:IsA("TextButton")) and IsDescendantVisible(item) then
                    if not (invWindow and item:IsDescendantOf(invWindow)) then
                        if MatchesPotionType(item.Text, potionType) then
                            local slot = GetClickableAncestor(item, gui)
                            if slot and slot.AbsoluteSize.Y < 150 then
                                return slot
                            end
                        end
                    end
                end
            end
        end
    end
    return nil
end

local function ToggleBackpack()
    for _, gui in ipairs(PlayerGui:GetChildren()) do
        if gui:IsA("ScreenGui") and gui.Enabled and gui.Name ~= "LegitAutoRollGui" then
            for _, item in ipairs(gui:GetDescendants()) do
                if IsDescendantVisible(item) then
                    if (item:IsA("TextLabel") or item:IsA("TextButton")) then
                        local clean = item.Text:lower():gsub("%s+", "")
                        if clean == "b" or clean == "bag" or clean == "backpack" then
                            local btn = GetClickableAncestor(item, gui)
                            if TapElement(btn) then
                                return true
                            end
                        end
                    elseif item:IsA("GuiButton") then
                        local n = item.Name:lower()
                        if n:find("bag") or n:find("backpack") or n:find("inventory") then
                            if TapElement(item) then
                                return true
                            end
                        end
                    end
                end
            end
        end
    end

    VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.B, false, game)
    task.wait(0.03)
    VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.B, false, game)
    return true
end

local function CloseInventory(invWindow)
    if invWindow then
        for _, item in ipairs(invWindow:GetDescendants()) do
            if (item:IsA("TextLabel") or item:IsA("TextButton")) and IsDescendantVisible(item) then
                local clean = item.Text:lower():gsub("%s+", "")
                if clean == "x" or clean == "close" then
                    local closeBtn = GetClickableAncestor(item, invWindow)
                    if TapElement(closeBtn) then
                        return true
                    end
                end
            end
        end
    end
    return ToggleBackpack()
end

local function FindInventoryPotion(invWindow, potionType)
    if not invWindow then return nil end
    for _, item in ipairs(invWindow:GetDescendants()) do
        if (item:IsA("TextLabel") or item:IsA("TextButton")) and IsDescendantVisible(item) then
            if MatchesPotionType(item.Text, potionType) then
                return GetClickableAncestor(item, invWindow)
            end
        end
    end
    return nil
end

local function DrinkEquippedPotion()
    if not CanUsePotionsNow() then return false end
    local cam = workspace.CurrentCamera
    if not cam then return false end
    local vp = cam.ViewportSize
    TapCoordinates(vp.X * 0.5, vp.Y * 0.38)
    task.wait(0.06)
    if CanUsePotionsNow() then
        TapCoordinates(vp.X * 0.5, vp.Y * 0.38)
    end
    return true
end

-- Uses a single specific potion type ("luck", "size", or "flakes")
local function UseSinglePotion(potionType)
    if not CanUsePotionsNow() then return false end

    -- 1. Standard Roblox Backpack Tools
    local char = LocalPlayer.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    local backpack = LocalPlayer:FindFirstChild("Backpack")
    if hum and backpack then
        for _, tool in ipairs(backpack:GetChildren()) do
            if tool:IsA("Tool") and MatchesPotionType(tool.Name, potionType) then
                hum:EquipTool(tool)
                for _ = 1, 8 do
                    if tool.Parent == char or not CanUsePotionsNow() then break end
                    task.wait(0.05)
                end
                if tool.Parent ~= char then return false end
                local ok = DrinkEquippedPotion()
                task.wait(0.05)
                hum:UnequipTools()
                return ok
            end
        end
    end

    local openInv = FindOpenInventory()

    -- 2. Potion already in Hotbar (slots 1-9)
    local hotbarSlot = FindHotbarPotion(openInv, potionType)
    if hotbarSlot then
        if openInv then
            CloseInventory(openInv)
            task.wait(0.08)
        end
        if not CanUsePotionsNow() then return false end
        TapElement(hotbarSlot)
        task.wait(0.1)
        return DrinkEquippedPotion()
    end

    -- 3. Potion inside Inventory (open bag / press B)
    if not openInv then
        ToggleBackpack()
        for _ = 1, 16 do
            task.wait(0.05)
            openInv = FindOpenInventory()
            if openInv or not CanUsePotionsNow() then break end
        end
    end

    if openInv and CanUsePotionsNow() then
        local invPotion = FindInventoryPotion(openInv, potionType)
        if invPotion then
            TapElement(invPotion)
            task.wait(0.12)

            if not CanUsePotionsNow() then return false end

            local stillOpen = FindOpenInventory()
            if stillOpen then
                CloseInventory(stillOpen)
                task.wait(0.1)
            end

            if not CanUsePotionsNow() then return false end

            local newlySlotted = FindHotbarPotion(nil, potionType)
            if newlySlotted then
                TapElement(newlySlotted)
                task.wait(0.1)
            end

            return DrinkEquippedPotion()
        end
    end

    return false
end

-- Tries snowflakes first, then luck and size each interval.
local function UsePotionRoutine()
    if UsingPotion or not CanUsePotionsNow() then return end
    UsingPotion = true
    lastPotionTime = tick()

    local ok, err = pcall(function()
        for _, pType in ipairs(POTION_TYPES) do
            if not CanUsePotionsNow() then break end
            local ok, attempted = pcall(UseSinglePotion, pType)
            if not ok then
                warn("[Potion] " .. pType .. ": " .. tostring(attempted))
            elseif attempted then
                task.wait(0.08)
            end
        end

        -- Ensure inventory is closed when finished
        if CanUsePotionsNow() then
            local leftoverInv = FindOpenInventory()
            if leftoverInv then
                CloseInventory(leftoverInv)
            end
        end
    end)

    UsingPotion = false
    if not ok then
        warn("[Potion] " .. tostring(err))
    end
end

---------------------------------------------------------------------
-- 1. Skip Handler (ONLY Runs In Front of Line During Pet Mode)
---------------------------------------------------------------------
local function HandlePetRunSkips()
    for _, gui in ipairs(PlayerGui:GetChildren()) do
        if gui:IsA("ScreenGui") and gui.Enabled and gui.Name ~= "LegitAutoRollGui" then
            for _, item in ipairs(gui:GetDescendants()) do
                if item:IsA("TextLabel") or item:IsA("TextButton") then
                    local txt = item.Text:lower()
                    if txt:find("tap to skip") or txt:find("skip") or txt:find("tap to continue") then
                        if item:IsA("TextButton") then
                            TapElement(item)
                        else
                            local vp = workspace.CurrentCamera.ViewportSize
                            TapCoordinates(vp.X * 0.5, vp.Y * 0.75)
                        end
                        return true
                    end
                end
            end
        end
    end

    return false
end

---------------------------------------------------------------------
-- 2. Single-Click Throw
---------------------------------------------------------------------
local function TriggerThrow()
    local cam = workspace.CurrentCamera
    if not cam then return false end
    local vp = cam.ViewportSize
    TapCoordinates(vp.X * 0.5, vp.Y * 0.5)
    return true
end

---------------------------------------------------------------------
-- 3. Walk Back Engine
---------------------------------------------------------------------
local DEBUG = true -- prints a status line once per second in the console (F9)
local lastDebug = 0

local MOVE_MODE = "auto" -- "auto", "keys", "mobile" (direct movement), or "touch" (virtual joystick)
local TOUCH_ID = 7
local STICK_RADIUS = 40
local heldKeys = {}
local touchActive = false
local touchPos = Vector2.zero
local stickCenter = Vector2.zero
local warnedTouch = false
local mobileHumanoid
local walkInputRoot
local walkInputTarget
local walkInputDistance
local walkInputTime
local WALK_INPUT_RETRY_SECONDS = 0.35
local movementModes = { "Walk", "Tween", "TP" }
local movementModeIndex = table.find(movementModes, settings.movementMode) or 1
local movementMode = movementModes[movementModeIndex]
local TweenSpeed = ValidNumber(settings.tweenSpeed, 0.001, 16)
local lastTeleportRoot
local lastTeleportTarget
local nextTeleportTime = 0

local movementTween
local tweenRoot

local function StopMovementTween()
    if movementTween then
        movementTween:Cancel()
        movementTween = nil
        tweenRoot = nil
    end
end

local function UseTouch()
    if MOVE_MODE == "touch" then return true end
    if MOVE_MODE == "keys" then return false end
    return UserInputService.TouchEnabled and not UserInputService.KeyboardEnabled
end

-- Keyboard ---------------------------------------------------------
local function SetKey(keyCode, down)
    if heldKeys[keyCode] == down then return end
    heldKeys[keyCode] = down
    VirtualInputManager:SendKeyEvent(down, keyCode, false, game)
end

local function ReleaseKeys()
    for _, key in ipairs({Enum.KeyCode.W, Enum.KeyCode.A, Enum.KeyCode.S, Enum.KeyCode.D}) do
        if heldKeys[key] then
            heldKeys[key] = false
            VirtualInputManager:SendKeyEvent(false, key, false, game)
        end
    end
end

-- Touch ------------------------------------------------------------
local function SendTouch(state, pos)
    local ok, err = pcall(function()
        VirtualInputManager:SendTouchEvent(TOUCH_ID, state, pos.X, pos.Y)
    end)
    if not ok and not warnedTouch then
        warnedTouch = true
        warn("[Walk] SendTouchEvent failed (executor may not support it): " .. tostring(err))
    end
end

local function GetStickCenter()
    local touchGui = PlayerGui:FindFirstChild("TouchGui")
    local frame = touchGui and (touchGui:FindFirstChild("DynamicThumbstickFrame", true)
        or touchGui:FindFirstChild("ThumbstickFrame", true))
    if frame and frame.AbsoluteSize.X > 0 then
        return GetScreenCenter(frame)
    end
    local vp = workspace.CurrentCamera.ViewportSize
    return Vector2.new(vp.X * 0.15, vp.Y * 0.72)
end

local function ReleaseTouch()
    if touchActive then
        touchActive = false
        SendTouch(2, touchPos) -- End
    end
end

local function StopMobileWalk()
    if mobileHumanoid then
        mobileHumanoid:Move(Vector3.zero, false)
        mobileHumanoid = nil
    end
end

function ReleaseAllKeys()
    ReleaseKeys()
    ReleaseTouch()
    StopMobileWalk()
    StopMovementTween()
    lastTeleportRoot = nil
    lastTeleportTarget = nil
    walkInputRoot = nil
end

-- Walk logic -------------------------------------------------------
local function ProcessWalk()
    if not AutoEnabled then
        ReleaseAllKeys()
        return
    end

    local char = LocalPlayer.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hum or not hrp or hum.Health <= 0 then
        ReleaseAllKeys()
        return
    end

    local target = hasThrownThisCycle and MOVEMENT_TARGET or THROW_AREA
    if extensionFinished or MOVEMENT_TARGET.Z <= Z_THRESHOLD
        or hrp.Position.Z <= Z_THRESHOLD or IsNearTarget(hrp, target) then
        ReleaseAllKeys()
        return
    end

    local offset = target - hrp.Position
    local horizontalOffset = Vector3.new(offset.X, 0, offset.Z)
    if movementMode == "TP" then
        local now = tick()
        if hrp ~= lastTeleportRoot or target ~= lastTeleportTarget or now >= nextTeleportTime then
            lastTeleportRoot = hrp
            lastTeleportTarget = target
            nextTeleportTime = now + STALL_SECONDS
            hrp.CFrame = hrp.CFrame + horizontalOffset
        end
        return
    end

    if movementMode == "Tween" then
        ReleaseKeys()
        ReleaseTouch()
        StopMobileWalk()
        if tweenRoot ~= hrp or movementTween.PlaybackState ~= Enum.PlaybackState.Playing then
            StopMovementTween()
            local duration = horizontalOffset.Magnitude / TweenSpeed
            movementTween = TweenService:Create(hrp, TweenInfo.new(duration, Enum.EasingStyle.Linear), {
                CFrame = hrp.CFrame + horizontalOffset,
            })
            tweenRoot = hrp
            movementTween:Play()
        end
        return
    end

    local direction = horizontalOffset.Unit
    local directMobile = MOVE_MODE == "mobile" or (MOVE_MODE == "auto"
        and UserInputService.TouchEnabled
        and (UserInputService.PreferredInput == Enum.PreferredInput.Touch
            or not UserInputService.KeyboardEnabled))

    if directMobile then
        ReleaseKeys()
        ReleaseTouch()
        if mobileHumanoid ~= hum then
            StopMobileWalk()
        end
        mobileHumanoid = hum
        hum:Move(direction, false)
        return
    end

    StopMobileWalk()
    local cam = workspace.CurrentCamera
    if not cam then
        ReleaseAllKeys()
        return
    end

    -- Use camera yaw only so camera tilt does not change the movement direction.
    local right = cam.CFrame.RightVector
    local flatRight = Vector3.new(right.X, 0, right.Z)
    if flatRight.Magnitude < 0.01 then
        ReleaseAllKeys()
        return
    end
    flatRight = flatRight.Unit
    local flatBack = flatRight:Cross(Vector3.yAxis)
    local rel = Vector3.new(direction:Dot(flatRight), 0, direction:Dot(flatBack))
    local touchMode = UseTouch()

    -- Roblox can discard held input when UI focus changes.
    local now = tick()
    local distance = horizontalOffset.Magnitude
    if walkInputRoot ~= hrp or walkInputTarget ~= target then
        walkInputRoot = hrp
        walkInputTarget = target
        walkInputDistance = distance
        walkInputTime = now
    elseif distance < walkInputDistance - 0.05 then
        walkInputDistance = distance
        walkInputTime = now
    elseif now - walkInputTime >= WALK_INPUT_RETRY_SECONDS then
        ReleaseKeys()
        ReleaseTouch()
        walkInputDistance = distance
        walkInputTime = now
    end

    if DEBUG and tick() - lastDebug >= 1 then
        lastDebug = tick()
        print(string.format(
            "[Walk] mode=%s pos=(%.1f, %.1f, %.1f) target=(%.1f, %.1f, %.1f)",
            touchMode and "touch" or "keys",
            hrp.Position.X, hrp.Position.Y, hrp.Position.Z,
            target.X, target.Y, target.Z
        ))
    end

    if touchMode then
        ReleaseKeys()
        local dir2 = Vector2.new(rel.X, rel.Z)
        dir2 = dir2.Unit

        if not touchActive then
            stickCenter = GetStickCenter()
            touchPos = stickCenter
            SendTouch(0, touchPos)
            touchActive = true
        end
        touchPos = stickCenter + dir2 * STICK_RADIUS
        SendTouch(1, touchPos)
    else
        ReleaseTouch()
        local THRESH = 0.35
        SetKey(Enum.KeyCode.W, rel.Z < -THRESH)
        SetKey(Enum.KeyCode.S, rel.Z > THRESH)
        SetKey(Enum.KeyCode.D, rel.X > THRESH)
        SetKey(Enum.KeyCode.A, rel.X < -THRESH)
    end
end

pcall(function() RunService:UnbindFromRenderStep("AutoWalkBack") end)
RunService:BindToRenderStep("AutoWalkBack", Enum.RenderPriority.Input.Value + 1, ProcessWalk)

-- Run potion attempts independently of movement and click timing.
task.spawn(function()
    while true do
        task.wait(0.03)
        if not UsingPotion and (tick() - lastPotionTime) >= PotionInterval and CanUsePotionsNow() then
            UsePotionRoutine()
        end
    end
end)

---------------------------------------------------------------------
-- Main State-Dependent Loop
---------------------------------------------------------------------
task.spawn(function()
    while true do
        task.wait(0.03)

        if AutoEnabled then
            pcall(function()
                local char = LocalPlayer.Character
                local hrp = char and char:FindFirstChild("HumanoidRootPart")
                if not hrp then
                    InPetRun = false
                    ClicksPaused = false
                    ResetThrowCycle()
                    return
                end

                local myZ = hrp.Position.Z
                local inPetZone = myZ <= Z_THRESHOLD
                if observedRoot ~= hrp or myZ > THROW_AREA.Z + 3 then
                    ResetThrowCycle()
                    observedRoot = hrp
                end

                if hasThrownThisCycle and not extensionFinished then
                    local distance = DistanceToTarget(hrp, MOVEMENT_TARGET)
                    extensionFinished = inPetZone or distance <= ARRIVE_DISTANCE or MovementStalled(distance)
                end

                InPetRun = inPetZone or extensionFinished
                if InPetRun and not ClicksPaused then
                    HandlePetRunSkips()
                elseif not InPetRun and not hasThrownThisCycle then
                    local distance = DistanceToTarget(hrp, THROW_AREA)
                    local stalled = MovementStalled(distance)
                    if distance <= ARRIVE_DISTANCE or (stalled and distance <= 3) then
                        ClicksPaused = true
                        if TriggerThrow() then
                            hasThrownThisCycle = true
                            lastMovementDistance = nil
                            StopMovementTween()
                        end
                        ClicksPaused = false
                    end
                end
            end)
        elseif not AutoEnabled then
            ClicksPaused = false
            ResetThrowCycle()
        end
    end
end)

---------------------------------------------------------------------
-- Fast Click Loop (dead-spot taps while catching / running with the pet)
---------------------------------------------------------------------
task.spawn(function()
    while true do
        task.wait(1 / math.clamp(ClicksPerSecond, 1, 20))
        if AutoEnabled and InPetRun and not ClicksPaused then
            pcall(function()
                local vp = workspace.CurrentCamera.ViewportSize
                TapCoordinates(vp.X * 0.5, vp.Y * 0.8)
            end)
        end
    end
end)

---------------------------------------------------------------------
-- Protected UI (DisplayOrder 999999 + CoreGui/gethui fallback)
---------------------------------------------------------------------
local function GetSafeGuiParent()
    if gethui then
        return gethui()
    elseif syn and syn.protect_gui then
        local folder = Instance.new("Folder")
        syn.protect_gui(folder)
        folder.Parent = CoreGui
        return folder
    else
        local success = pcall(function() local _ = CoreGui.Name end)
        if success then return CoreGui end
    end
    return PlayerGui
end

local GuiParent = GetSafeGuiParent()

if GuiParent:FindFirstChild("LegitAutoRollGui") then
    GuiParent:FindFirstChild("LegitAutoRollGui"):Destroy()
end

-- Theme
local C = {
    Bg      = Color3.fromRGB(17, 24, 39),
    Bar     = Color3.fromRGB(26, 36, 55),
    Btn     = Color3.fromRGB(34, 47, 69),
    BtnHot  = Color3.fromRGB(48, 65, 91),
    Text    = Color3.fromRGB(240, 242, 250),
    Muted   = Color3.fromRGB(181, 194, 215),
    Red     = Color3.fromRGB(179, 55, 75),
    Green   = Color3.fromRGB(26, 113, 90),
    Stroke  = Color3.fromRGB(60, 77, 104),
}

local function Tween(obj, props, t)
    TweenService:Create(obj, TweenInfo.new(t or 0.15, Enum.EasingStyle.Quad), props):Play()
end

local function New(class, props, parent)
    local inst = Instance.new(class)
    for k, v in pairs(props) do inst[k] = v end
    inst.Parent = parent
    return inst
end

local function Round(inst, radius)
    New("UICorner", {CornerRadius = UDim.new(0, radius)}, inst)
end

local function Hover(btn, normal, hot)
    btn.MouseEnter:Connect(function() Tween(btn, {BackgroundColor3 = hot}) end)
    btn.MouseLeave:Connect(function() Tween(btn, {BackgroundColor3 = normal}) end)
end

local ScreenGui = New("ScreenGui", {
    Name = "LegitAutoRollGui",
    ResetOnSpawn = false,
    DisplayOrder = 999999,
    IgnoreGuiInset = true,
}, GuiParent)

ScreenGui:GetPropertyChangedSignal("Enabled"):Connect(function()
    if not ScreenGui.Enabled then
        ScreenGui.Enabled = true
    end
end)

local PANEL_WIDTH, FULL_H, MINI_H = 280, 402, 50

local Panel = New("Frame", {
    Name = "Panel",
    Size = UDim2.fromOffset(PANEL_WIDTH, FULL_H),
    Position = UDim2.new(0.04, 0, 0.5, 0),
    BackgroundColor3 = C.Bg,
    BorderSizePixel = 0,
    AnchorPoint = Vector2.new(0, 0.5),
    ClipsDescendants = true,
    ZIndex = 999999,
}, ScreenGui)
Round(Panel, 16)
New("UIStroke", {Thickness = 1, Color = C.Stroke}, Panel)

local PanelScale = New("UIScale", {Scale = 1}, Panel)
local function FitPanel()
    local space = ScreenGui.AbsoluteSize
    if space.X > 0 and space.Y > 16 then
        PanelScale.Scale = math.min(1, space.X * 0.92 / PANEL_WIDTH, (space.Y - 16) / FULL_H)
    end
end
ScreenGui:GetPropertyChangedSignal("AbsoluteSize"):Connect(FitPanel)
FitPanel()

-- Title bar (drag handle)
local TitleBar = New("Frame", {
    Name = "TitleBar",
    Size = UDim2.new(1, 0, 0, MINI_H),
    BackgroundColor3 = C.Bar,
    BorderSizePixel = 0,
    ZIndex = 999999,
}, Panel)

local Dot = New("Frame", {
    Size = UDim2.fromOffset(14, 12),
    Position = UDim2.new(0, 12, 0.5, -5),
    BackgroundColor3 = C.Red,
    BorderSizePixel = 0,
    ZIndex = 999999,
}, TitleBar)
Round(Dot, 5)

New("TextLabel", {
    Size = UDim2.new(1, -80, 1, 0),
    Position = UDim2.fromOffset(30, 0),
    BackgroundTransparency = 1,
    Text = "Auto Roll",
    TextColor3 = C.Text,
    TextSize = 15,
    Font = Enum.Font.GothamBold,
    TextXAlignment = Enum.TextXAlignment.Left,
    ZIndex = 999999,
}, TitleBar)

local MinBtn = New("TextButton", {
    Size = UDim2.fromOffset(42, 42),
    Position = UDim2.new(1, -48, 0.5, -21),
    BackgroundColor3 = C.Btn,
    Text = "–",
    TextColor3 = C.Text,
    TextSize = 16,
    Font = Enum.Font.GothamBold,
    AutoButtonColor = false,
    ZIndex = 999999,
}, TitleBar)
Round(MinBtn, 8)
Hover(MinBtn, C.Btn, C.BtnHot)

-- Body
local Body = New("Frame", {
    Name = "Body",
    Size = UDim2.new(1, 0, 1, -MINI_H),
    Position = UDim2.fromOffset(0, MINI_H),
    BackgroundTransparency = 1,
    ZIndex = 999999,
}, Panel)

local Btn = New("TextButton", {
    Name = "AutoToggleBtn",
    Size = UDim2.fromOffset(252, 44),
    Position = UDim2.fromOffset(14, 12),
    BackgroundColor3 = C.Red,
    Text = "START",
    TextColor3 = Color3.fromRGB(255, 255, 255),
    TextSize = 15,
    Font = Enum.Font.GothamBold,
    AutoButtonColor = false,
    ZIndex = 999999,
}, Body)
Round(Btn, 10)

local StatusLabel = New("TextLabel", {
    Size = UDim2.fromOffset(252, 26),
    Position = UDim2.fromOffset(14, 63),
    BackgroundColor3 = C.Bar,
    BorderSizePixel = 0,
    Text = "Idle",
    TextColor3 = C.Muted,
    TextSize = 12,
    Font = Enum.Font.Gotham,
    ZIndex = 999999,
}, Body)

Round(StatusLabel, 8)

-- Clicks-per-second stepper
New("TextLabel", {
    Size = UDim2.fromOffset(110, 40),
    Position = UDim2.fromOffset(14, 98),
    BackgroundTransparency = 1,
    Text = "Clicks / sec",
    TextColor3 = C.Muted,
    TextSize = 12,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
    ZIndex = 999999,
}, Body)

local function StepButton(text, x)
    local b = New("TextButton", {
        Size = UDim2.fromOffset(42, 40),
        Position = UDim2.fromOffset(x, 98),
        BackgroundColor3 = C.Btn,
        Text = text,
        TextColor3 = C.Text,
        TextSize = 16,
        Font = Enum.Font.GothamBold,
        AutoButtonColor = false,
        ZIndex = 999999,
    }, Body)
    Round(b, 8)
    Hover(b, C.Btn, C.BtnHot)
    return b
end

local MinusBtn = StepButton("–", 144)
local CpsLabel = New("TextLabel", {
    Size = UDim2.fromOffset(38, 40),
    Position = UDim2.fromOffset(186, 98),
    BackgroundTransparency = 1,
    Text = tostring(ClicksPerSecond),
    TextColor3 = C.Text,
    TextSize = 14,
    Font = Enum.Font.GothamBold,
    ZIndex = 999999,
}, Body)
local PlusBtn = StepButton("+", 224)

local function SetCps(n)
    ClicksPerSecond = math.clamp(n, 1, 20)
    CpsLabel.Text = tostring(ClicksPerSecond)
    SaveSetting("clicksPerSecond", ClicksPerSecond)
end
MinusBtn.Activated:Connect(function() SetCps(ClicksPerSecond - 1) end)
PlusBtn.Activated:Connect(function() SetCps(ClicksPerSecond + 1) end)

-- Divider line before potion controls
New("Frame", {
    Size = UDim2.fromOffset(252, 1),
    Position = UDim2.fromOffset(14, 146),
    BackgroundColor3 = C.Stroke,
    BorderSizePixel = 0,
    ZIndex = 999999,
}, Body)

-- Auto Potions Toggle Row
New("TextLabel", {
    Size = UDim2.fromOffset(148, 40),
    Position = UDim2.fromOffset(14, 154),
    BackgroundTransparency = 1,
    Text = "Auto Potions",
    TextColor3 = C.Muted,
    TextSize = 12,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
    ZIndex = 999999,
}, Body)

local PotionBtn = New("TextButton", {
    Name = "AutoPotionBtn",
    Size = UDim2.fromOffset(80, 40),
    Position = UDim2.fromOffset(186, 154),
    BackgroundColor3 = AutoPotions and C.Green or C.Red,
    Text = AutoPotions and "ON" or "OFF",
    TextColor3 = Color3.fromRGB(255, 255, 255),
    TextSize = 12,
    Font = Enum.Font.GothamBold,
    AutoButtonColor = false,
    ZIndex = 999999,
}, Body)
Round(PotionBtn, 8)

PotionBtn.Activated:Connect(function()
    AutoPotions = not AutoPotions
    SaveSetting("autoPotions", AutoPotions)
    if AutoPotions then
        PotionBtn.Text = "ON"
        Tween(PotionBtn, {BackgroundColor3 = C.Green})
        lastPotionTime = 0
    else
        PotionBtn.Text = "OFF"
        Tween(PotionBtn, {BackgroundColor3 = C.Red})
    end
end)

-- Potion Interval Row
New("TextLabel", {
    Size = UDim2.fromOffset(148, 40),
    Position = UDim2.fromOffset(14, 201),
    BackgroundTransparency = 1,
    Text = "Potion every (s)",
    TextColor3 = C.Muted,
    TextSize = 12,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
    ZIndex = 999999,
}, Body)

local PotionIntervalBox = New("TextBox", {
    Name = "PotionIntervalBox",
    Size = UDim2.fromOffset(80, 40),
    Position = UDim2.fromOffset(186, 201),
    BackgroundColor3 = C.Btn,
    Text = tostring(PotionInterval),
    PlaceholderText = "3",
    PlaceholderColor3 = C.Muted,
    TextColor3 = C.Text,
    TextSize = 13,
    Font = Enum.Font.GothamBold,
    ClearTextOnFocus = false,
    ZIndex = 999999,
}, Body)
Round(PotionIntervalBox, 8)
New("UIStroke", {Thickness = 1, Color = C.Stroke}, PotionIntervalBox)

PotionIntervalBox.FocusLost:Connect(function()
    local parsed = tonumber(PotionIntervalBox.Text)
    if parsed and parsed > -math.huge and parsed < math.huge then
        PotionInterval = math.max(1, parsed)
        SaveSetting("potionInterval", PotionInterval)
    end
    PotionIntervalBox.Text = tostring(PotionInterval)
end)

New("Frame", {
    Size = UDim2.fromOffset(252, 1),
    Position = UDim2.fromOffset(14, 246),
    BackgroundColor3 = C.Stroke,
    BorderSizePixel = 0,
    ZIndex = 999999,
}, Body)

for _, setting in ipairs({
    { y = 252, label = "Movement" },
    { y = 299, label = "Tween speed (studs/s)" },
}) do
    New("TextLabel", {
        Size = UDim2.fromOffset(160, 40),
        Position = UDim2.fromOffset(14, setting.y),
        BackgroundTransparency = 1,
        Text = setting.label,
        TextColor3 = C.Muted,
        TextSize = 12,
        Font = Enum.Font.Gotham,
        TextXAlignment = Enum.TextXAlignment.Left,
        ZIndex = 999999,
    }, Body)
end

local MovementBtn = New("TextButton", {
    Name = "MovementMode",
    Size = UDim2.fromOffset(80, 40),
    Position = UDim2.fromOffset(186, 252),
    BackgroundColor3 = C.Btn,
    Text = movementMode,
    TextColor3 = C.Text,
    TextSize = 12,
    Font = Enum.Font.GothamBold,
    ZIndex = 999999,
}, Body)
Round(MovementBtn, 8)
MovementBtn.Activated:Connect(function()
    ReleaseAllKeys()
    movementModeIndex = movementModeIndex % #movementModes + 1
    movementMode = movementModes[movementModeIndex]
    MovementBtn.Text = movementMode
    SaveSetting("movementMode", movementMode)
end)

local function SpeedBox(name, y, text)
    local box = New("TextBox", {
        Name = name,
        Size = UDim2.fromOffset(80, 40),
        Position = UDim2.fromOffset(186, y),
        BackgroundColor3 = C.Btn,
        Text = text,
        TextColor3 = C.Text,
        TextSize = 13,
        Font = Enum.Font.GothamBold,
        ClearTextOnFocus = false,
        ZIndex = 999999,
    }, Body)
    Round(box, 8)
    New("UIStroke", {Thickness = 1, Color = C.Stroke}, box)
    return box
end

local TweenSpeedBox = SpeedBox("TweenSpeed", 299, tostring(TweenSpeed))
TweenSpeedBox.FocusLost:Connect(function()
    local speed = tonumber(TweenSpeedBox.Text)
    if speed and speed >= 0.001 and speed < math.huge and speed ~= TweenSpeed then
        TweenSpeed = speed
        SaveSetting("tweenSpeed", TweenSpeed)
        StopMovementTween()
    end
    TweenSpeedBox.Text = tostring(TweenSpeed)
end)

-- Toggle
local function Refresh()
    if AutoEnabled then
        Btn.Text = "STOP"
        Tween(Btn, {BackgroundColor3 = C.Green})
        Tween(Dot, {BackgroundColor3 = C.Green})
    else
        Btn.Text = "START"
        Tween(Btn, {BackgroundColor3 = C.Red})
        Tween(Dot, {BackgroundColor3 = C.Red})
        StatusLabel.Text = "Idle"
    end
end

Btn.Activated:Connect(function()
    AutoEnabled = not AutoEnabled
    SaveSetting("autoEnabled", AutoEnabled)
    Refresh()
    if not AutoEnabled then
        ClicksPaused = false
        ResetThrowCycle()
        ReleaseAllKeys()
    end
end)
Refresh()

-- Live status text
task.spawn(function()
    while true do
        task.wait(0.1)
        if UsingPotion then
            StatusLabel.Text = "Using all 3 potions..."
        elseif AutoEnabled then
            if ClicksPaused then
                StatusLabel.Text = "CPS paused: throwing"
            elseif InPetRun then
                StatusLabel.Text = "Pet run: clicking " .. ClicksPerSecond .. "/s"
            else
                if movementMode == "TP" then
                    StatusLabel.Text = "Teleporting to throw area"
                elseif movementMode == "Tween" then
                    StatusLabel.Text = "Tweening to throw area"
                else
                    StatusLabel.Text = "Walking to throw area"
                end
            end
        else
            StatusLabel.Text = "Idle"
        end
    end
end)

-- Minimize
local minimized = false
MinBtn.Activated:Connect(function()
    minimized = not minimized
    MinBtn.Text = minimized and "+" or "–"
    Tween(Panel, {Size = UDim2.fromOffset(PANEL_WIDTH, minimized and MINI_H or FULL_H)}, 0.2)
end)

-- Dragging (mouse + touch)
local dragging, dragStart, startPos = false, nil, nil

TitleBar.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragStart = input.Position
        startPos = Panel.Position
        input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then
                dragging = false
            end
        end)
    end
end)

UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
        or input.UserInputType == Enum.UserInputType.Touch) then
        local d = input.Position - dragStart
        Panel.Position = UDim2.new(
            startPos.X.Scale, startPos.X.Offset + d.X,
            startPos.Y.Scale, startPos.Y.Offset + d.Y
        )
    end
end)
