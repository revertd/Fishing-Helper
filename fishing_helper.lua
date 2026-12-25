-- Fishing Helper V14 - menu UI, random timing ranges, rarity catch timing, auto-sell, learn-your-cast
-- Builds the panel immediately; finds the fishing UI only when it exists.
print("[FishHelper] starting...")

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local RunService = game:GetService("RunService")

local Player = Players.LocalPlayer
local PlayerGui = Player:WaitForChild("PlayerGui")

-- clean up a previous copy if you re-run the script
if getgenv and getgenv().__FishHelperCleanup then
    pcall(getgenv().__FishHelperCleanup)
end

---------------------------------------------------------------- SETTINGS
local PRESETS = {
    { name = "Normal",  clearance = 8,  path = 6,  redMin = 14, speed = 45 },
    { name = "Careful", clearance = 14, path = 10, redMin = 20, speed = 35 },
    { name = "Max",     clearance = 22, path = 16, redMin = 26, speed = 28 },
}
local presetIndex = 2
local MIN_SAFE_RADIUS = 10
local REVISIT_COOLDOWN = 0.4
local recastRange = { min = 5, max = 15 }   -- seconds to wait after a catch before casting again (random in range)
local CAST_HOLD = 0.12        -- seconds to hold the button when casting (overridden by what you teach it)
local BITE_TIMEOUT = 40       -- recast if no minigame this many seconds after a cast (0 = never)
local OFFSET = Vector2.new(0, 0)
local WATER_Y_LIFT = 2.2      -- aim at ice surface level above the water part

local hitMode = "Direct"      -- "Direct" (no cursor) or "Cursor"
local SPEEDS = {1, 2, 4}      -- circles hit per frame in Direct mode
local speedIndex = 2
local hitCount = 0

local RARITIES = { "Rainbow", "Fabled", "Legendary", "Rare", "Non-common", "Common" }
local RARITY_COLORS = {
    ["Rainbow"] = Color3.fromRGB(255, 120, 255),
    ["Fabled"] = Color3.fromRGB(235, 70, 70),
    ["Legendary"] = Color3.fromRGB(245, 205, 60),
    ["Rare"] = Color3.fromRGB(80, 140, 255),
    ["Non-common"] = Color3.fromRGB(245, 245, 245),
    ["Common"] = Color3.fromRGB(110, 112, 118),
}
local catchRange = {                       -- seconds a catch should take (random in range per fish)
    ["Rainbow"] = { min = 15, max = 25 },
    ["Fabled"] = { min = 15, max = 25 },
    ["Legendary"] = { min = 12, max = 18 },
    ["Rare"] = { min = 8, max = 12 },
    ["Non-common"] = { min = 4, max = 8 },
    ["Common"] = { min = 3, max = 5 },
}
local function rnd(r)
    return r.min + math.random() * (r.max - r.min)
end
local STALL_GUARD = 1.0          -- never sit idle longer than this while circles are available
local mgStart, mgRarity, lastFire = nil, nil, 0
local mgTarget = nil
local hueSeen = {}              -- hues the fish icon showed in the first second (rainbow check)
local alertOn = true
local presetName = nil
local lastRarity, lastProgress = nil, nil
local checkOpen = false
local recastEta = nil

-- auto-sell
local sellEnabled = false
local sellInterval = 120          -- seconds between bag checks (30-300, step 15)
local sellQuota = 10              -- minimum fish in the bag before a sell run
local sellDueAt = nil
local selling = false
local sellMsg = ""
local lastBagCount = nil
local sellOnFull = true         -- sell right away when the game says the bag is full
local bagFullAt = nil
local bagFullCooldown = 0

-- lake roam (idle-kick guard)
local roamEnabled = false
local roamEvery = 180             -- seconds between roams (60-600, step 15)
local roamFor = 45                -- seconds each roam lasts (15-120, step 15)
local roamDueAt = nil
local roaming = false
local roamMsg = ""

local binds = { toggle = Enum.KeyCode.F, hide = Enum.KeyCode.H }

local Running, runId = false, 0
local state = "Idle"
local pondMode = "Auto"      -- "Auto" or "Saved"
local PondSaved = nil
local learnedWorld = nil        -- world position under your cast click (camera independent)
local visited, currentObj, blockedSince = {}, nil, nil
local posX, posY = nil, nil
local conns = {}

local function track(c) conns[#conns + 1] = c return c end
local function P() return PRESETS[presetIndex] end

local focused = true
local function isFocused()
    if isrbxactive then
        local ok, v = pcall(isrbxactive)
        if ok then return v end
    end
    return focused
end
track(UIS.WindowFocused:Connect(function() focused = true end))
track(UIS.WindowFocusReleased:Connect(function() focused = false end))

---------------------------------------------------------------- CORE
local function getCircles()
    local g = PlayerGui:FindFirstChild("FishingGui")
    local c = g and g:FindFirstChild("Circles")
    return g, c
end

local function inset(g)
    if g and not g.IgnoreGuiInset then
        return GuiService:GetGuiInset()
    end
    return Vector2.new(0, 0)
end

local function isRed(obj)
    if obj:FindFirstChild("Mark", true) then return true end
    local c = obj.BackgroundColor3
    return c.R > 0.55 and (c.R - c.G) > 0.25 and (c.R - c.B) > 0.25
end

local function scan(circles)
    local safe, reds = {}, {}
    for _, obj in ipairs(circles:GetDescendants()) do
        if obj.Name == "Circle" and obj:IsA("Frame") and obj.Visible then
            local size = obj.AbsoluteSize
            local c = obj.AbsolutePosition + size / 2
            local r = math.min(size.X, size.Y) / 2
            if isRed(obj) then
                reds[#reds + 1] = { x = c.X, y = c.Y, r = math.max(r, P().redMin), obj = obj }
            elseif r >= MIN_SAFE_RADIUS then
                safe[#safe + 1] = { x = c.X, y = c.Y, r = r, obj = obj }
            end
        end
    end
    return safe, reds
end

local function clearance(px, py, reds)
    local best = math.huge
    for _, red in ipairs(reds) do
        local d = math.sqrt((px - red.x)^2 + (py - red.y)^2) - red.r
        if d < best then best = d end
    end
    return best
end

local function bestSpot(t, reds)
    local k = t.r * 0.5
    local pts = {
        {t.x, t.y}, {t.x + k, t.y}, {t.x - k, t.y},
        {t.x, t.y + k}, {t.x, t.y - k},
    }
    local bx, by, bc = nil, nil, -math.huge
    for _, p in ipairs(pts) do
        local c = clearance(p[1], p[2], reds)
        if c > bc then bx, by, bc = p[1], p[2], c end
    end
    return bx, by, bc
end

local function segDist(px, py, ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    local len2 = dx * dx + dy * dy
    local t = 0
    if len2 > 0 then
        t = math.clamp(((px - ax) * dx + (py - ay) * dy) / len2, 0, 1)
    end
    local cx, cy = ax + t * dx, ay + t * dy
    return math.sqrt((px - cx)^2 + (py - cy)^2)
end

local function pathClear(ax, ay, bx, by, reds)
    local m = P().path
    for _, red in ipairs(reds) do
        local startDist = math.sqrt((ax - red.x)^2 + (ay - red.y)^2)
        if startDist >= red.r + m then
            if segDist(red.x, red.y, ax, ay, bx, by) < red.r + m then
                return false
            end
        end
    end
    return true
end

local function moveTo(gx, gy, g)
    local ins = inset(g)
    posX, posY = gx, gy
    mousemoveabs(
        math.floor(gx + ins.X + OFFSET.X),
        math.floor(gy + ins.Y + OFFSET.Y)
    )
end

-- returns (gui, circles) while the minigame is on screen, else nil
local function activeCircles()
    local g, c = getCircles()
    if not g or not c then return nil end
    if not g.Enabled or not c.Visible then return nil end
    for _, obj in ipairs(c:GetDescendants()) do
        if obj.Name == "Circle" and obj:IsA("Frame") and obj.Visible then
            return g, c
        end
    end
    return nil
end

local function minigameActive()
    return activeCircles() ~= nil
end

local function resetMove()
    visited, currentObj, blockedSince = {}, nil, nil
    posX, posY = nil, nil
    mgStart, mgRarity, mgTarget = nil, nil, nil
    hueSeen = {}
end

local function stepOnce(g, circles)
    local cfg = P()
    local safe, reds = scan(circles)
    local now = os.clock()

    if not posX then
        local loc, ins = UIS:GetMouseLocation(), inset(g)
        posX, posY = loc.X - ins.X - OFFSET.X, loc.Y - ins.Y - OFFSET.Y
    end

    local target, tx, ty

    if currentObj then
        for _, t in ipairs(safe) do
            if t.obj == currentObj then
                local x, y, c = bestSpot(t, reds)
                if c >= cfg.clearance and pathClear(posX, posY, x, y, reds) then
                    target, tx, ty = t, x, y
                end
                break
            end
        end
        if not target then currentObj = nil end
    end

    if not target then
        local bestD, fbD = math.huge, math.huge
        local fbT, fbX, fbY
        for _, t in ipairs(safe) do
            if now - (visited[t.obj] or 0) > REVISIT_COOLDOWN then
                local x, y, c = bestSpot(t, reds)
                if c >= cfg.clearance then
                    local d = math.sqrt((x - posX)^2 + (y - posY)^2)
                    if pathClear(posX, posY, x, y, reds) then
                        if d < bestD then bestD, target, tx, ty = d, t, x, y end
                    elseif d < fbD then
                        fbD, fbT, fbX, fbY = d, t, x, y
                    end
                end
            end
        end

        if target then
            blockedSince = nil
            currentObj = target.obj
        elseif fbT then
            blockedSince = blockedSince or now
            if now - blockedSince > 0.25 then
                moveTo(fbX, fbY, g)
                visited[fbT.obj] = now
                blockedSince = nil
            end
        end
    end

    if target then
        local dx, dy = tx - posX, ty - posY
        local dist = math.sqrt(dx * dx + dy * dy)
        if dist <= cfg.speed then
            moveTo(tx, ty, g)
            visited[target.obj] = now
            currentObj = nil
        else
            moveTo(posX + dx / dist * cfg.speed, posY + dy / dist * cfg.speed, g)
        end
    end

    RunService.Heartbeat:Wait()
end

local function onScreen(cam, worldPos)
    local sp = cam:WorldToViewportPoint(worldPos)
    local vs = cam.ViewportSize
    if sp.Z > 0 and sp.X > 0 and sp.Y > 0 and sp.X < vs.X and sp.Y < vs.Y then
        return Vector2.new(sp.X, sp.Y)
    end
    return nil
end

-- nearest FishingWater part that is on screen
local function waterPoint(cam)
    local pond = workspace:FindFirstChild("FishPond")
    local fw = pond and pond:FindFirstChild("FishingWater", true)
    if not fw then return nil end
    local char = Player.Character
    local root = char and char:FindFirstChild("HumanoidRootPart")
    local best, bestD
    for _, w in ipairs(fw:GetChildren()) do
        if w:IsA("BasePart") then
            local pt = onScreen(cam, w.Position + Vector3.new(0, WATER_Y_LIFT, 0))
            if pt then
                local d = root and (root.Position - w.Position).Magnitude or 0
                if not bestD or d < bestD then best, bestD = pt, d end
            end
        end
    end
    return best
end

local function getPondPoint()
    if pondMode == "Auto" then
        local cam = workspace.CurrentCamera
        if cam then
            local pt = waterPoint(cam)
            if pt then return pt end
            local pond = workspace:FindFirstChild("FishPond")
            local fx = pond and pond:FindFirstChild("WaterStars", true)
            if fx then
                pt = onScreen(cam, fx.Position)
                if pt then return pt end
            end
        end
    end
    if learnedWorld then
        local cam = workspace.CurrentCamera
        if cam then
            local pt = onScreen(cam, learnedWorld)
            if pt then return pt end
        end
    end
    return PondSaved
end

---------------------------------------------------------------- RARITY + PACING
-- The fish icon at the end of the progress bar is tinted by rarity.
local function findFishIcon(g)
    local reel = g and g:FindFirstChild("Reel")
    if not reel then return nil end
    local fallback
    for _, o in ipairs(reel:GetDescendants()) do
        if o:IsA("GuiObject") and o.Visible
            and (o:IsA("ImageLabel") or o:IsA("ImageButton") or o:IsA("TextLabel")) then
            if o.Name:lower():find("fish", 1, true) then return o end
            if not fallback and (o:IsA("ImageLabel") or o:IsA("ImageButton")) then
                fallback = o
            end
        end
    end
    return fallback
end

local function iconColor(o)
    if o:IsA("TextLabel") then return o.TextColor3 end
    return o.ImageColor3
end

local function hueDist(a, b)
    local d = math.abs(a - b)
    return math.min(d, 1 - d)
end

local function classifyColor(c)
    local h, s, v = c:ToHSV()
    if s < 0.2 then
        if v >= 0.75 then return "Non-common" end   -- white
        return "Common"                              -- grey / black
    end
    local best, bd = "Fabled", hueDist(h, 0.0)       -- red
    local dy = hueDist(h, 0.14)                      -- yellow
    if dy < bd then best, bd = "Legendary", dy end
    local db = hueDist(h, 0.60)                      -- blue
    if db < bd then best, bd = "Rare", db end
    return best
end

local function hasRainbowGradient(icon)
    local gr = icon:FindFirstChildOfClass("UIGradient")
    if not gr then return false end
    local kps = gr.Color.Keypoints
    if #kps < 3 then return false end
    local buckets, n = {}, 0
    for _, kp in ipairs(kps) do
        local h, sat = kp.Value:ToHSV()
        if sat > 0.35 then
            local b = math.floor(h * 8)
            if not buckets[b] then
                buckets[b] = true
                n = n + 1
            end
        end
    end
    return n >= 3
end

local function detectRarity(g)
    local icon = findFishIcon(g)
    if not icon then return nil, nil end
    if hasRainbowGradient(icon) then return "Rainbow", icon end
    return classifyColor(iconColor(icon)), icon
end

-- 0..1 progress of the catch bar (uses the fish icon sitting at the end of the fill)
local function readProgress(g)
    local reel = g and g:FindFirstChild("Reel")
    local meter = reel and reel:FindFirstChild("Meter", true)
    if not meter then return nil end
    local mw = meter.AbsoluteSize.X
    if mw <= 0 then return nil end
    local icon = findFishIcon(g)
    if icon then
        local cx = icon.AbsolutePosition.X + icon.AbsoluteSize.X * 0.5
        return math.clamp((cx - meter.AbsolutePosition.X) / mw, 0, 1)
    end
    local best
    for _, o in ipairs(meter:GetDescendants()) do
        if o:IsA("Frame") and o.Visible and o.AbsoluteSize.X > 0 then
            if not best or o.AbsoluteSize.X > best.AbsoluteSize.X then best = o end
        end
    end
    if best then return math.clamp(best.AbsoluteSize.X / mw, 0, 1) end
    return nil
end

-- Direct hover with pacing: the catch is spread over the time you chose for that rarity.
local function stepDirect(g, circles)
    local safe = scan(circles)
    local now = os.clock()
    if not mgStart then
        mgStart, mgRarity, mgTarget, lastFire = now, nil, nil, now
    end
    if not mgRarity or now - mgStart < 1.2 then
        local r, icon = detectRarity(g)
        if icon and r ~= "Rainbow" then
            local h, sat = iconColor(icon):ToHSV()
            if sat > 0.4 then hueSeen[math.floor(h * 8)] = true end
            local cnt = 0
            for _ in pairs(hueSeen) do cnt = cnt + 1 end
            if cnt >= 4 then r = "Rainbow" end      -- the icon cycled through several hues
        end
        if mgRarity == "Rainbow" then r = "Rainbow" end
        if r then
            if r ~= mgRarity then mgTarget = nil end
            mgRarity = r
        end
    end
    local rarity = mgRarity or "Common"
    lastRarity = mgRarity
    if not mgTarget then mgTarget = rnd(catchRange[rarity]) end
    local T = mgTarget
    local progress = readProgress(g)
    lastProgress = progress
    local elapsed = now - mgStart
    local finishing = elapsed >= T * 0.85          -- final push: stop pacing, finish the bar
    local allowed = math.min(1, elapsed / (T * 0.85))

    local go
    if T <= 1 or finishing then
        go = true
    elseif progress then
        go = progress + 0.015 < allowed
    else
        go = (now - lastFire) >= (T / 35)
    end
    if not go and now - lastFire > STALL_GUARD then go = true end

    if go then
        local fired = 0
        local limit = (T <= 1 or finishing) and 4 or 1
        local cd = finishing and 0.15 or REVISIT_COOLDOWN
        for _, t in ipairs(safe) do
            if fired >= limit then break end
            if now - (visited[t.obj] or 0) > cd then
                visited[t.obj] = now
                local ok = pcall(firesignal, t.obj.MouseEnter, math.floor(t.x), math.floor(t.y))
                if ok then
                    fired = fired + 1
                    hitCount = hitCount + 1
                else
                    warn("[FishHelper] firesignal failed, switching to Cursor mode")
                    hitMode = "Cursor"
                    break
                end
            end
        end
        if fired > 0 then lastFire = now end
    end
    RunService.Heartbeat:Wait()
end

---------------------------------------------------------------- CAST
-- Three ways to cast:
--   Click    : moves the mouse to the pond spot, then presses / holds / releases the button
--              the same way you did while teaching it (needs Roblox focus)
--   Activate : fires the equipped rod's Activated event (can work alt-tabbed)
--   Replay   : re-sends the remote packets you made. Experimental: it skips the game's own
--              client-side cast code, so the server can see a cast while the client never
--              starts the minigame.
local castMode = "Click"
local learned = nil           -- recorded remote packets
local learnedClick = nil      -- { x, y, hold } from your real cast
local learnedTool = false     -- rod.Activated fired when you cast
local learning = false
local learnTmp, learnFirst = {}, nil
local castMsg = ""
local hookInstalled = false

local function snapshot(v, depth)
    local t = typeof(v)
    if t == "buffer" then
        return { __buf = buffer.tostring(v) }
    elseif t == "table" then
        if depth > 4 then return nil end
        local c = {}
        for k, x in pairs(v) do c[k] = snapshot(x, depth + 1) end
        return { __tbl = c }
    end
    return v
end

local function restore(sn)
    if type(sn) == "table" then
        if sn.__buf ~= nil then return buffer.fromstring(sn.__buf) end
        if sn.__tbl ~= nil then
            local c = {}
            for k, x in pairs(sn.__tbl) do c[k] = restore(x) end
            return c
        end
    end
    return sn
end

local function ensureHook()
    if hookInstalled then return true end
    if not (hookmetamethod and getnamecallmethod and buffer) then return false end
    hookInstalled = true
    local old
    local function hook(self, ...)
        local m = getnamecallmethod()
        if learning and (m == "FireServer" or m == "InvokeServer")
            and not (checkcaller and checkcaller()) then
            local packed = table.pack(...)
            pcall(function()
                local now = os.clock()
                if not learnFirst then learnFirst = now end
                if now - learnFirst <= 1.2 then
                    local args = {}
                    for i = 1, packed.n do args[i] = snapshot(packed[i], 0) end
                    learnTmp[#learnTmp + 1] = {
                        remote = self, method = m, args = args,
                        n = packed.n, t = now - learnFirst,
                    }
                end
            end)
        end
        return old(self, ...)
    end
    old = hookmetamethod(game, "__namecall", newcclosure and newcclosure(hook) or hook)
    return true
end

local function startLearning()
    if learning then return end
    if Running then
        castMsg = "Stop the bot first, then learn the cast"
        return
    end
    local hooked = ensureHook()
    learnTmp, learnFirst, learning = {}, nil, true
    castMsg = "Learning: cast once now, exactly how you normally do"

    local lc = {}
    local downAt, downPos, downWorld, clickRec, clickEnd, toolFired = nil, nil, nil, nil, nil, false
    lc[#lc + 1] = UIS.InputBegan:Connect(function(input, processed)
        if not processed and not downAt and not clickRec
            and input.UserInputType == Enum.UserInputType.MouseButton1 then
            downAt, downPos = os.clock(), UIS:GetMouseLocation()
            pcall(function() downWorld = Player:GetMouse().Hit.Position end)
        end
    end)
    lc[#lc + 1] = UIS.InputEnded:Connect(function(input)
        if downAt and not clickRec and input.UserInputType == Enum.UserInputType.MouseButton1 then
            clickRec = { x = downPos.X, y = downPos.Y, hold = os.clock() - downAt, world = downWorld }
            clickEnd = os.clock() + 1.5
        end
    end)
    local char = Player.Character
    local tool = char and char:FindFirstChildOfClass("Tool")
    if tool then
        lc[#lc + 1] = tool.Activated:Connect(function() toolFired = true end)
    end

    local t0 = os.clock()
    while learning do
        task.wait(0.1)
        local now = os.clock()
        if clickRec and now > clickEnd then break end
        if not downAt and learnFirst and now - learnFirst > 1.5 then break end
        if now - t0 > 30 then break end
    end
    learning = false
    for _, c in ipairs(lc) do pcall(function() c:Disconnect() end) end

    local parts = {}
    if clickRec then
        learnedClick = clickRec
        learnedWorld = clickRec.world
        PondSaved = Vector2.new(clickRec.x, clickRec.y)
        pondMode = "Saved"
        castMode = "Click"
        parts[#parts + 1] = string.format("click (%d,%d) hold %.2fs",
            clickRec.x, clickRec.y, clickRec.hold)
    end
    if toolFired then
        learnedTool = true
        parts[#parts + 1] = "rod Activated"
        if not clickRec then castMode = "Activate" end
    end
    if #learnTmp > 0 then
        learned = learnTmp
        parts[#parts + 1] = #learned .. " packet(s)"
        if not clickRec and not toolFired then castMode = "Replay" end
        for i, c in ipairs(learned) do
            print("[learn]", i, c.remote:GetFullName(), c.method, c.n .. " arg(s)",
                string.format("+%.2fs", c.t))
        end
    elseif not hooked then
        parts[#parts + 1] = "(packet capture unsupported)"
    end
    if clickRec or toolFired or #learnTmp > 0 then
        castMsg = "Learned: " .. table.concat(parts, ", ") .. ". Mode: " .. castMode
    else
        castMsg = "Nothing captured. Click Learn, then cast with the mouse."
    end
    print("[FishHelper] " .. castMsg)
end

local function castByReplay()
    if not learned then return false end
    local prev = 0
    for _, c in ipairs(learned) do
        if c.t > prev then task.wait(c.t - prev) end
        prev = c.t
        local args = {}
        for i = 1, c.n do args[i] = restore(c.args[i]) end
        local ok, err = pcall(function()
            if c.method == "InvokeServer" then
                c.remote:InvokeServer(table.unpack(args, 1, c.n))
            else
                c.remote:FireServer(table.unpack(args, 1, c.n))
            end
        end)
        if not ok then
            warn("[FishHelper] replay error:", err)
            return false
        end
    end
    return true
end

-- background input: works while the Roblox window is not in front
local VIM = nil
pcall(function() VIM = game:GetService("VirtualInputManager") end)

local function virtualClick(x, y, hold)
    if not VIM then return false end
    local ok = pcall(function()
        VIM:SendMouseMoveEvent(x, y, game)
        task.wait(0.05)
        VIM:SendMouseButtonEvent(x, y, 0, true, game, 1)
        task.wait(hold or 0.1)
        VIM:SendMouseButtonEvent(x, y, 0, false, game, 1)
    end)
    return ok
end

local function virtualKey(code, hold)
    if not VIM then return false end
    local ok = pcall(function()
        VIM:SendKeyEvent(true, code, false, game)
        task.wait(hold or 0.1)
        VIM:SendKeyEvent(false, code, false, game)
    end)
    return ok
end

local function castByTool()
    local char = Player.Character
    local tool = char and char:FindFirstChildOfClass("Tool")
    if not tool then
        state = "No rod equipped"
        return false
    end
    local ok, err = pcall(function() tool:Activate() end)
    if not ok then warn("[FishHelper] Activate failed:", err) end
    return ok
end

local function castByClick()
    local focused = isFocused()
    if not focused and not VIM then
        state = "Need Roblox focus to click-cast"
        return false
    end
    if focused and not mousemoveabs then
        state = "Executor has no mousemoveabs"
        return false
    end
    local p = getPondPoint()
    if not p then
        state = "No pond point! Use 'Learn cast' or 'Set pond'"
        warn("[FishHelper] No pond target saved.")
        return false
    end
    local hold = math.clamp(learnedClick and learnedClick.hold or CAST_HOLD, 0, 3)
    if focused then
        mousemoveabs(math.floor(p.X), math.floor(p.Y))
        task.wait(0.15)
        if hold > 0.05 and mouse1press and mouse1release then
            mouse1press()
            task.wait(hold)
            mouse1release()
        else
            mouse1click()
        end
        print(string.format("[FishHelper] click-cast at (%d, %d), hold %.2fs", p.X, p.Y, hold))
        return true
    end
    -- Roblox is in the background: send the click straight into the game
    local ok = virtualClick(math.floor(p.X), math.floor(p.Y), math.max(hold, 0.08))
    print(string.format("[FishHelper] background click-cast at (%d, %d), hold %.2fs", p.X, p.Y, hold))
    return ok
end

local function cast()
    if castMode == "Replay" and learned then
        if castByReplay() then return true end
        warn("[FishHelper] cast replay failed, falling back to click")
    elseif castMode == "Activate" then
        if castByTool() then return true end
        warn("[FishHelper] rod Activate failed, falling back to click")
    end
    return castByClick()
end

---------------------------------------------------------------- AUTO-SELL
-- Everything for selling lives in one function so it does not use up top-level locals.
local Sell = (function()
    local S = {}
    local PathfindingService = game:GetService("PathfindingService")

    local BAG_TITLE = { "bolsa de peces", "fish bag" }
    local BAG_NAMES = { "fish%s*bag", "fishbag", "bolsa", "peces" }
    local BACKPACK_NAMES = { "backpack", "inventory", "mochila", "inventario" }
    local OPT1 = { "sell all my fish", "vender todos mis peces", "vender todo" }
    local OPT2 = { "yes, sell them all", "sell them all", "si, vender" }
    local OPT3 = { "that.-s it", "thank you", "eso es todo", "gracias" }

    -------------------------------------------------------------- text helpers
    local function norm(s)
        s = tostring(s or ""):lower()
        s = (s:gsub("<[^>]*>", ""))
        s = (s:gsub("\195\161", "a"))
        s = (s:gsub("\195\169", "e"))
        s = (s:gsub("\195\173", "i"))
        s = (s:gsub("\195\179", "o"))
        s = (s:gsub("\195\186", "u"))
        s = (s:gsub("\195\177", "n"))
        return s
    end

    function S.fmtDur(s)
        s = math.floor(s + 0.5)
        if s >= 60 then
            local m, r = math.floor(s / 60), s % 60
            if r == 0 then return m .. " min" end
            return m .. " min " .. r .. " s"
        end
        return s .. " s"
    end

    local function shown(o)
        local p = o
        while p and p ~= PlayerGui do
            if p:IsA("GuiObject") and not p.Visible then return false end
            if p:IsA("ScreenGui") and (not p.Enabled or p.Name == "FishHelperGui") then
                return false
            end
            p = p.Parent
        end
        return p == PlayerGui
    end

    local function conCount(inst, sig)
        local ok, n = pcall(function() return #getconnections(inst[sig]) end)
        if ok then return n end
        return 0
    end

    local function findGuiText(patterns, buttonsOnly, rootInst)
        for _, o in ipairs((rootInst or PlayerGui):GetDescendants()) do
            if o:IsA("TextButton") or (not buttonsOnly and o:IsA("TextLabel")) then
                local ok, txt = pcall(function() return o.Text end)
                if ok and type(txt) == "string" and txt ~= "" then
                    local t = norm(txt)
                    for _, p in ipairs(patterns) do
                        if t:find(p) and shown(o) then return o end
                    end
                end
            end
        end
        return nil
    end

    local function findButtonByName(patterns)
        for _, o in ipairs(PlayerGui:GetDescendants()) do
            if o:IsA("GuiButton") and shown(o) then
                local n = norm(o.Name)
                for _, p in ipairs(patterns) do
                    if n:find(p) then return o end
                end
                for _, c in ipairs(o:GetChildren()) do
                    if c:IsA("TextLabel") then
                        local t = norm(c.Text)
                        for _, p in ipairs(patterns) do
                            if t:find(p) then return o end
                        end
                    end
                end
            end
        end
        return nil
    end

    -------------------------------------------------------------- clicking GUI
    local function clickTarget(o)
        local p = o
        for _ = 1, 5 do
            if p and p:IsA("GuiButton") then return p end
            p = p and p.Parent
            if not p or p == PlayerGui then break end
        end
        return o
    end

    local function fakeInput(x, y)
        return {
            UserInputType = Enum.UserInputType.MouseButton1,
            UserInputState = Enum.UserInputState.Begin,
            KeyCode = Enum.KeyCode.Unknown,
            Position = Vector3.new(x, y, 0),
            Delta = Vector3.new(0, 0, 0),
        }
    end

    -- fires the game's own listeners first (works without focus); real click as a last resort
    local function clickGui(o)
        local t = clickTarget(o)
        local c = t.AbsolutePosition + t.AbsoluteSize / 2
        if firesignal and getconnections then
            if t:IsA("GuiButton") then
                for _, sig in ipairs({ "Activated", "MouseButton1Click", "MouseButton1Down", "MouseButton1Up" }) do
                    if conCount(t, sig) > 0 and pcall(firesignal, t[sig]) then
                        return true, sig
                    end
                end
            end
            local obj = t
            for _ = 1, 2 do
                if obj and obj:IsA("GuiObject") then
                    if conCount(obj, "InputBegan") > 0
                        and pcall(firesignal, obj.InputBegan, fakeInput(c.X, c.Y)) then
                        return true, "InputBegan"
                    end
                    obj = obj.Parent
                end
            end
        end
        if mousemoveabs and mouse1click and isFocused() then
            local ins = inset(t:FindFirstAncestorOfClass("ScreenGui"))
            mousemoveabs(math.floor(c.X + ins.X), math.floor(c.Y + ins.Y))
            task.wait(0.15)
            mouse1click()
            return true, "mouse"
        end
        if VIM then
            local ins = inset(t:FindFirstAncestorOfClass("ScreenGui"))
            if virtualClick(c.X + ins.X, c.Y + ins.Y, 0.08) then return true, "virtual" end
        end
        return false
    end

    -- the game runs slower while Roblox is in the background, so wait longer for its UI
    local function patience(x)
        if isFocused() then return x end
        return x * 3
    end

    local function slog(msg)
        print("[sell] " .. msg)
    end

    local function waitFor(fn, timeout, alive)
        local t0 = os.clock()
        while os.clock() - t0 < timeout and (not alive or alive()) do
            local r = fn()
            if r then return r end
            task.wait(0.15)
        end
        return fn()
    end

    local function waitClickText(patterns, timeout, alive)
        local t0 = os.clock()
        while os.clock() - t0 < timeout and alive() do
            local o = findGuiText(patterns, false)
            if o then
                local clicked, how = clickGui(o)
                if clicked then return true, how end
            end
            task.wait(0.25)
        end
        return false
    end

    -------------------------------------------------------------- walking
    local function getChar()
        local ch = Player.Character
        local hum = ch and ch:FindFirstChildOfClass("Humanoid")
        local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
        return ch, hum, hrp
    end
    S.getChar = getChar

    local function flat(a, b)
        return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
    end

    local function computePoints(from, to)
        local path = PathfindingService:CreatePath({ AgentRadius = 2, AgentHeight = 5, AgentCanJump = true })
        local ok = pcall(function() path:ComputeAsync(from, to) end)
        if ok and path.Status == Enum.PathStatus.Success then
            return path:GetWaypoints()
        end
        return nil
    end

    -- walking into a bench seat sits the character down: jump back out of it
    local function standUp(hum)
        if not hum then return true end
        for _ = 1, 5 do
            if not (hum.SeatPart or hum.Sit) then return true end
            hum.Sit = false
            hum.Jump = true
            pcall(function() hum:ChangeState(Enum.HumanoidStateType.Jumping) end)
            task.wait(0.4)
        end
        return not (hum.SeatPart or hum.Sit)
    end

    -- true when a straight line between two points is free of obstacles
    local function rayClear(from, to)
        local ok, hit = pcall(function()
            local params = RaycastParams.new()
            params.FilterType = Enum.RaycastFilterType.Exclude
            local ch = Player.Character
            params.FilterDescendantsInstances = ch and { ch } or {}
            return workspace:Raycast(from, to - from, params)
        end)
        return ok and hit == nil
    end

    -- walking into a bench would sit the character down: switch the Seated state off while we walk
    local function setSit(hum, enabled)
        if hum then
            pcall(function() hum:SetStateEnabled(Enum.HumanoidStateType.Seated, enabled) end)
        end
    end
    S.setSit = setSit

    -- strict = never fall back to a straight line (used where walking off the island is possible)
    local function planFrom(pos, target, strict)
        local pts = computePoints(pos, target)
        if not pts and not strict then
            local offs = {
                Vector3.new(4, 0, 0), Vector3.new(-4, 0, 0),
                Vector3.new(0, 0, 4), Vector3.new(0, 0, -4),
            }
            for _, off in ipairs(offs) do
                pts = computePoints(pos, target + off)
                if pts then break end
            end
        end
        if pts then return pts end
        if strict then return nil end
        return { { Position = target, Action = Enum.PathWaypointAction.Walk } }
    end

    -- walks a list of waypoints without stopping at each one: skips waypoints that can be reached in a
    -- straight line, jumps when stuck and asks replan() for a fresh path if still stuck
    local function followRoute(points, target, stopDist, timeout, alive, replan, lapMode)
        local _, hum, hrp = getChar()
        if not (hum and hrp) or hum.Health <= 0 then return false end
        local t0 = os.clock()
        local idx, replans = 1, 0
        local lastPos, lastCheck, stuck, lastMove = hrp.Position, os.clock(), 0, 0
        local lift = Vector3.new(0, 2, 0)

        while alive() and os.clock() - t0 < timeout do
            if not lapMode and flat(hrp.Position, target) <= stopDist then return true end
            if hum.SeatPart or hum.Sit then
                standUp(hum)
                lastMove = 0
            end
            local n = #points
            if idx > n then break end

            local feetY = hrp.Position.Y - (hum.HipHeight + hrp.Size.Y / 2)
            local pick = idx
            for j = idx + 1, math.min(idx + (lapMode and 0 or 6), n) do
                local wj, wprev = points[j], points[j - 1]
                if wj.Action == Enum.PathWaypointAction.Jump
                    or wprev.Action == Enum.PathWaypointAction.Jump then break end
                if math.abs(wj.Position.Y - feetY) > 1.5 then break end
                if not rayClear(hrp.Position + lift, wj.Position + lift) then break end
                pick = j
            end

            local wp = points[pick]
            if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
            if os.clock() - lastMove > 0.25 then
                hum:MoveTo(wp.Position)
                lastMove = os.clock()
            end
            task.wait(0.05)
            local reach = (pick == n) and math.max(stopDist, 2) or 3.5
            if flat(hrp.Position, wp.Position) < reach then idx = pick + 1 end

            if os.clock() - lastCheck > 0.7 then
                if (hrp.Position - lastPos).Magnitude < 0.8 then
                    stuck = stuck + 1
                    hum.Jump = true
                    if stuck >= 2 and replan and replans < 3 then
                        replans = replans + 1
                        local np = replan()
                        if np then points = np end
                        idx, stuck = 1, 0
                    end
                else
                    stuck = 0
                end
                lastPos, lastCheck = hrp.Position, os.clock()
            end
        end
        return flat(hrp.Position, target) <= stopDist + 2.5
    end

    local function walkTo(target, stopDist, timeout, alive, strict)
        local _, hum, hrp = getChar()
        if not (hum and hrp) or hum.Health <= 0 then return false, "no character" end
        standUp(hum)
        local points = planFrom(hrp.Position, target, strict)
        if not points then return false, "no path" end
        return followRoute(points, target, stopDist, timeout, alive,
            function() return planFrom(hrp.Position, target, strict) end)
    end
    S.walkTo = walkTo

    local function restoreFacing(savedCF, savedCam, camType)
        local _, _, hrp = getChar()
        if hrp and savedCF then
            hrp.CFrame = CFrame.new(hrp.Position) * (savedCF - savedCF.Position)
        end
        local cam = workspace.CurrentCamera
        if cam and savedCam then
            cam.CameraType = Enum.CameraType.Scriptable
            cam.CFrame = savedCam
            task.wait(0.2)
            cam.CameraType = camType or Enum.CameraType.Custom
        elseif cam and camType then
            cam.CameraType = camType
        end
    end

    -- puts the camera where the fisherman and the dialogue are in clear view
    local function frameNpc(target, hrp)
        local cam = workspace.CurrentCamera
        if not cam or not hrp then return false end
        local focus = target + Vector3.new(0, 2.5, 0)
        local away = Vector3.new(hrp.Position.X - target.X, 0, hrp.Position.Z - target.Z)
        if away.Magnitude < 0.5 then away = Vector3.new(0, 0, 1) end
        away = away.Unit
        for _, deg in ipairs({ 0, 25, -25, 50, -50, 80, -80, 120, -120 }) do
            local dir = CFrame.Angles(0, math.rad(deg), 0) * away
            local camPos = focus + dir * 11 + Vector3.new(0, 3.5, 0)
            if rayClear(focus + dir * 2.5, camPos) then
                cam.CameraType = Enum.CameraType.Scriptable
                cam.CFrame = CFrame.lookAt(camPos, focus)
                return true
            end
        end
        cam.CameraType = Enum.CameraType.Scriptable
        cam.CFrame = CFrame.lookAt(focus + away * 9 + Vector3.new(0, 4, 0), focus)
        return true
    end

    local function equipTool(tool)
        local _, hum = getChar()
        if hum and tool and tool.Parent then
            pcall(function() hum:EquipTool(tool) end)
        end
    end

    -------------------------------------------------------------- fish bag
    local function findBagTitle() return findGuiText(BAG_TITLE, false) end
    S.findBagTitle = findBagTitle

    local function findBagTool()
        local containers = { Player.Character, Player:FindFirstChildOfClass("Backpack") }
        for _, c in ipairs(containers) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") then
                        local n = norm(t.Name)
                        for _, p in ipairs(BAG_NAMES) do
                            if n:find(p) then return t end
                        end
                    end
                end
            end
        end
        return nil
    end

    function S.openBag(alive)
        if findBagTitle() then return true, "already open" end
        local _, hum = getChar()
        local tool = findBagTool()
        if tool and hum then
            pcall(function() hum:EquipTool(tool) end)
            if waitFor(findBagTitle, patience(1.2), alive) then return true, "tool equipped" end
            pcall(function() tool:Activate() end)
            if waitFor(findBagTitle, patience(1.5), alive) then return true, "tool activated" end
        end
        local btn = findButtonByName(BAG_NAMES)
        if btn then
            clickGui(btn)
            if waitFor(findBagTitle, patience(1.5), alive) then return true, "hotbar button" end
        end
        local bp = findButtonByName(BACKPACK_NAMES)
        if bp then
            clickGui(bp)
            task.wait(0.6)
            local item = findGuiText(BAG_NAMES, false)
            if item then
                clickGui(item)
                if waitFor(findBagTitle, patience(1.5), alive) then return true, "backpack panel" end
            end
        end
        return false, "bag not found, use Scan hotbar in the Test tab"
    end

    function S.readBagCount()
        local title = findBagTitle()
        if not title then return nil end
        local c = title.Parent
        for _ = 1, 6 do
            if not c or c == PlayerGui then break end
            for _, o in ipairs(c:GetDescendants()) do
                if o:IsA("TextLabel") and shown(o) then
                    local a, b = norm(o.Text):match("^%s*(%d+)%s*/%s*(%d+)%s*$")
                    if a then return tonumber(a), tonumber(b) end
                end
            end
            if c:IsA("ScreenGui") then break end
            c = c.Parent
        end
        return nil
    end

    function S.closeBag()
        local _, hum = getChar()
        local patsList = { { "^atras$", "^back$" }, { "^%-$" } }
        for _, pats in ipairs(patsList) do
            local title = findBagTitle()
            if not title then break end
            local box = title
            for _ = 1, 3 do
                if box.Parent and box.Parent ~= PlayerGui and not box.Parent:IsA("ScreenGui") then
                    box = box.Parent
                end
            end
            local b = findGuiText(pats, false, box)
            if b then
                clickGui(b)
                task.wait(0.5)
            end
        end
        if findBagTitle() and hum then
            pcall(function() hum:UnequipTools() end)
            task.wait(0.4)
        end
        return not findBagTitle()
    end

    -------------------------------------------------------------- fisherman
    function S.findNpcPrompt()
        local best, bestScore
        for _, o in ipairs(workspace:GetDescendants()) do
            if o:IsA("ProximityPrompt") then
                local at, ot = norm(o.ActionText), norm(o.ObjectText)
                local full = norm(o:GetFullName())
                local score = 0
                if at:find("hablar") or at:find("talk") then score = score + 2 end
                if ot:find("pescador") or ot:find("fisherman") or full:find("pescador")
                    or full:find("fisherman") then
                    score = score + 3
                end
                if full:find("npc") then score = score + 1 end
                if score > 0 and (not bestScore or score > bestScore) then
                    best, bestScore = o, score
                end
            end
        end
        return best
    end

    function S.findRod()
        local containers = { Player.Character, Player:FindFirstChildOfClass("Backpack") }
        for _, c in ipairs(containers) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") then
                        local n = norm(t.Name)
                        if n:find("rod") or n:find("cana") or n:find("fishing") or n:find("pesca") then
                            return t
                        end
                    end
                end
            end
        end
        return nil
    end

    function S.promptPos(prompt)
        local p = prompt.Parent
        if p and p:IsA("BasePart") then return p.Position end
        if p and p:IsA("Attachment") then return p.WorldPosition end
        local m = p and p:FindFirstAncestorOfClass("Model")
        if m then return m:GetPivot().Position end
        return nil
    end

    local function triggerPrompt(prompt)
        if fireproximityprompt then
            if pcall(fireproximityprompt, prompt) then return true end
        end
        if keypress and keyrelease and isFocused() then
            keypress(0x45)
            task.wait((prompt.HoldDuration or 0) + 0.35)
            keyrelease(0x45)
            return true
        end
        if VIM and virtualKey(Enum.KeyCode.E, (prompt.HoldDuration or 0) + 0.35) then return true end
        return false
    end

    -------------------------------------------------------------- bag-full notification
    local FULL_RULES = {
        { "full", { "bag", "fish", "inventory", "backpack" } },
        { "llen", { "bolsa", "peces", "mochila", "inventario" } },
    }
    local function looksFull(t)
        for _, rule in ipairs(FULL_RULES) do
            if t:find(rule[1], 1, true) then
                for _, w in ipairs(rule[2]) do
                    if t:find(w, 1, true) then return true end
                end
            end
        end
        return false
    end

    -- the "bag is full" text that pops up in the lower part of the screen, just above the hotbar
    function S.findFullText()
        local cam = workspace.CurrentCamera
        local vs = cam and cam.ViewportSize or Vector2.new(1920, 1080)
        for _, o in ipairs(PlayerGui:GetDescendants()) do
            if o:IsA("TextLabel") and o.Text ~= "" and o.AbsolutePosition.Y > vs.Y * 0.6 then
                local t = norm(o.Text)
                if #t < 100 and looksFull(t) and shown(o) then return o end
            end
        end
        return nil
    end

    -- prints every visible text in the lower part of the screen, to see what the game really says
    function S.scanBottomText()
        local cam = workspace.CurrentCamera
        local vs = cam and cam.ViewportSize or Vector2.new(1920, 1080)
        local n = 0
        for _, o in ipairs(PlayerGui:GetDescendants()) do
            if o:IsA("TextLabel") and o.Text ~= "" and o.AbsolutePosition.Y > vs.Y * 0.6 and shown(o) then
                n = n + 1
                print("[text]", o:GetFullName(), "|", o.Text, "| y=" .. math.floor(o.AbsolutePosition.Y))
            end
        end
        return n
    end

    -------------------------------------------------------------- diagnostics
    function S.scanHotbar()
        local n = 0
        for _, c in ipairs({ Player.Character, Player:FindFirstChildOfClass("Backpack") }) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") then print("[hotbar] tool in", c.Name, ":", t.Name) end
                end
            end
        end
        local cam = workspace.CurrentCamera
        local vs = cam and cam.ViewportSize or Vector2.new(1920, 1080)
        for _, o in ipairs(PlayerGui:GetDescendants()) do
            if o:IsA("GuiButton") and shown(o) and o.AbsolutePosition.Y > vs.Y * 0.8 then
                n = n + 1
                local txt = o:IsA("TextButton") and o.Text or ""
                local img = o:IsA("ImageButton") and o.Image or ""
                print("[hotbar]", o:GetFullName(), o.ClassName, "text=" .. tostring(txt),
                    "img=" .. tostring(img),
                    math.floor(o.AbsolutePosition.X) .. "," .. math.floor(o.AbsolutePosition.Y))
            end
        end
        return n
    end

    -- walks to the fisherman and back without selling (for testing the path)
    function S.walkTrip(alive)
        local _, hum, hrp = getChar()
        if not hrp then return false, "no character" end
        local savedCF = hrp.CFrame
        local cam = workspace.CurrentCamera
        local savedCam = cam and cam.CFrame
        local savedCamType = cam and cam.CameraType
        local prompt = S.findNpcPrompt()
        if not prompt then return false, "fisherman prompt not found" end
        local pos = S.promptPos(prompt)
        if not pos then return false, "could not locate the fisherman" end
        local stop = math.clamp((prompt.MaxActivationDistance or 10) - 3, 3, 9)
        setSit(hum, false)
        local ok = walkTo(pos, stop, 40, alive)
        if ok then frameNpc(pos, hrp) end
        task.wait(1)
        walkTo(savedCF.Position, 2.5, 45, function() return true end)
        restoreFacing(savedCF, savedCam, savedCamType)
        setSit(hum, true)
        return ok, ok and "trip done" or "could not reach the fisherman"
    end

    -------------------------------------------------------------- the sell cycle
    -------------------------------------------------------------- lake roam
    local ROAM_MARGIN = 14           -- studs between the water and the loop (clears the benches and trees)

    local function groundAt(x, z, refY)
        local ok, hit = pcall(function()
            local params = RaycastParams.new()
            params.FilterType = Enum.RaycastFilterType.Exclude
            local ch = Player.Character
            params.FilterDescendantsInstances = ch and { ch } or {}
            return workspace:Raycast(Vector3.new(x, refY + 40, z), Vector3.new(0, -120, 0), params)
        end)
        if not ok or not hit then return nil end
        if hit.Material == Enum.Material.Water then return nil end
        if math.abs(hit.Position.Y - refY) > 6 then return nil end
        return hit.Position.Y
    end

    local function nearSeat(seats, x, z, d)
        for _, p in ipairs(seats) do
            if (p.X - x) ^ 2 + (p.Z - z) ^ 2 < d * d then return true end
        end
        return false
    end

    -- points of one closed loop around the pond, built from the invisible fishing-water discs
    local function pondRing(hrp, hum)
        local circles, cx, cz = {}, 0, 0
        local pond = workspace:FindFirstChild("FishPond")
        local fw = pond and pond:FindFirstChild("FishingWater", true)
        if fw then
            for _, w in ipairs(fw:GetChildren()) do
                if w:IsA("BasePart") then
                    circles[#circles + 1] = {
                        x = w.Position.X, z = w.Position.Z,
                        r = math.max(w.Size.X, w.Size.Y, w.Size.Z) / 2,
                    }
                    cx = cx + w.Position.X
                    cz = cz + w.Position.Z
                end
            end
        end
        if #circles == 0 then return nil end
        cx, cz = cx / #circles, cz / #circles

        local seats = {}
        for _, o in ipairs(workspace:GetDescendants()) do
            if o:IsA("Seat") or o:IsA("VehicleSeat") then
                local sp = o.Position
                if (sp.X - cx) ^ 2 + (sp.Z - cz) ^ 2 < 70 * 70 then seats[#seats + 1] = sp end
            end
        end

        local refY = hrp.Position.Y - (hum.HipHeight + hrp.Size.Y / 2)
        local ring = {}
        local N = 36
        for k = 0, N - 1 do
            local ang = k * 2 * math.pi / N
            local dx, dz = math.cos(ang), math.sin(ang)
            local reach = 0
            for _, c in ipairs(circles) do
                local ox, oz = cx - c.x, cz - c.z
                local b = ox * dx + oz * dz
                local disc = b * b - (ox * ox + oz * oz - c.r * c.r)
                if disc >= 0 then
                    local t = -b + math.sqrt(disc)
                    if t > reach then reach = t end
                end
            end
            -- same loop distance everywhere; nearer/farther only where the spot is not solid ground or is on a seat
            for _, margin in ipairs({ ROAM_MARGIN, ROAM_MARGIN - 3, ROAM_MARGIN + 4, ROAM_MARGIN - 6 }) do
                local px, pz = cx + dx * (reach + margin), cz + dz * (reach + margin)
                local gy = groundAt(px, pz, refY)
                if gy and not nearSeat(seats, px, pz, 5) then
                    ring[#ring + 1] = Vector3.new(px, gy, pz)
                    break
                end
            end
        end
        return ring
    end

    -- one path to the nearest ring point plus one closed lap. Every leg needs a real navmesh path,
    -- so the route never cuts across edges or water.
    local function buildLap(ring, startPos)
        local n = #ring
        if n < 12 then return nil end
        local startIdx, bd = 1, math.huge
        for i, pt in ipairs(ring) do
            local d = flat(startPos, pt)
            if d < bd then startIdx, bd = i, d end
        end
        local order = {}
        for k = 0, n - 1 do order[#order + 1] = ring[(startIdx - 1 + k) % n + 1] end

        local approach = computePoints(startPos, order[1])
        if not approach then return nil end

        local lap, cur, used = {}, order[1], 1
        for k = 2, #order do
            local pts = computePoints(cur, order[k])
            if pts then
                for i = 2, #pts do lap[#lap + 1] = pts[i] end
                cur = order[k]
                used = used + 1
            end
        end
        local back = computePoints(cur, order[1])
        if back then
            for i = 2, #back do lap[#lap + 1] = back[i] end
        end
        if used < math.floor(n * 0.6) or #lap < 20 then return nil end
        return approach, lap, order[1]
    end

    -- runs laps around the pond for a while (rod unequipped), then walks back and re-equips it
    function S.roam(alive, seconds)
        if roaming or selling then return end
        roaming = true
        roamMsg = ""
        local ch, hum, hrp = getChar()
        local prevTool = ch and ch:FindFirstChildOfClass("Tool")
        local savedCF = hrp and hrp.CFrame
        local cam = workspace.CurrentCamera
        local savedCam = cam and cam.CFrame
        local savedCamType = cam and cam.CameraType
        local moved = false

        local ok, err = pcall(function()
            if not (hum and hrp) then roamMsg = "Roam: no character" return end
            state = "Roaming around the pond"
            pcall(function() hum:UnequipTools() end)
            setSit(hum, false)
            task.wait(0.3)

            local tEnd = os.clock() + seconds
            local aliveLap = function() return alive() and os.clock() < tEnd end
            local ring = pondRing(hrp, hum)
            local approach, lap, firstPt
            if ring then approach, lap, firstPt = buildLap(ring, hrp.Position) end

            if not approach then
                roamMsg = "Roam skipped: could not build a safe loop around the pond"
                return
            end
            moved = true
            followRoute(approach, firstPt, 3, 40, aliveLap, nil, false)
            local lastPt = lap[#lap].Position
            local laps = 0
            while aliveLap() do
                local before = os.clock()
                followRoute(lap, lastPt, 3, 180, aliveLap, nil, true)
                laps = laps + 1
                if os.clock() - before < 1 then break end        -- blocked: do not spin
            end
            roamMsg = "Roam finished (" .. laps .. " lap(s), " .. seconds .. " s)"
        end)
        if not ok then roamMsg = "Roam error: " .. tostring(err) end

        if moved and savedCF then
            state = "Roaming: walking back"
            pcall(function()
                walkTo(savedCF.Position, 2.5, 45, function() return true end, true)
                restoreFacing(savedCF, savedCam, savedCamType)
            end)
        end
        setSit(hum, true)
        equipTool(S.findRod() or prevTool)
        task.wait(0.8)
        roamDueAt = os.clock() + roamEvery
        roaming = false
    end

    function S.run(alive, force)
        if selling or roaming then return end
        selling = true
        sellMsg = ""
        local ch, hum, hrp = getChar()
        local prevTool = ch and ch:FindFirstChildOfClass("Tool")
        local savedCF = hrp and hrp.CFrame
        local cam = workspace.CurrentCamera
        local savedCam = cam and cam.CFrame
        local savedCamType = cam and cam.CameraType
        local moved = false
        slog("start" .. (force and " (forced)" or "") .. (isFocused() and "" or ", Roblox is in the background"))

        local ok, err = pcall(function()
            if not hrp then sellMsg = "Sell: no character" return end
            setSit(hum, false)

            state = "Selling: opening the fish bag"
            local opened, how = S.openBag(alive)
            slog("open bag: " .. tostring(opened) .. " (" .. tostring(how) .. ")")
            local count, max
            if opened then
                count, max = S.readBagCount()
                slog("bag count: " .. tostring(count) .. "/" .. tostring(max))
                S.closeBag()
            end
            -- a forced run (bag-full text) sells even if the bag could not be read
            if not opened and not force then
                sellMsg = "Sell: could not open the fish bag (" .. tostring(how) .. ")"
                return
            end
            if not count and not force then
                sellMsg = "Sell: could not read the bag count"
                return
            end
            if count then lastBagCount = count end
            if not force and count < sellQuota then
                sellMsg = "Bag " .. count .. "/" .. tostring(max or 50) .. ": below the quota of "
                    .. sellQuota .. ", back to fishing"
                slog(sellMsg)
                return
            end
            if not alive() then return end

            local prompt = S.findNpcPrompt()
            if not prompt then sellMsg = "Sell: fisherman prompt not found" return end
            local npcPos = S.promptPos(prompt)
            if not npcPos then sellMsg = "Sell: could not locate the fisherman" return end

            state = "Selling: walking to the fisherman"
            moved = true
            local stop = math.clamp((prompt.MaxActivationDistance or 10) - 3, 3, 9)
            if not walkTo(npcPos, stop, patience(40), alive) then
                sellMsg = "Sell: could not reach the fisherman"
                slog(sellMsg)
                return
            end
            slog("arrived at the fisherman")
            frameNpc(npcPos, hrp)               -- camera on the NPC, dialogue unobstructed
            task.wait(0.3)

            state = "Selling: talking to the fisherman"
            task.wait(0.4)
            if not triggerPrompt(prompt) then sellMsg = "Sell: could not use the Talk prompt" return end
            slog("talk prompt triggered")

            state = "Selling: dialogue 1/3"
            local first, how1 = waitClickText(OPT1, patience(5), alive)
            if not first and keypress and keyrelease and isFocused() then
                keypress(0x45)
                task.wait((prompt.HoldDuration or 0) + 0.35)
                keyrelease(0x45)
                first, how1 = waitClickText(OPT1, patience(6), alive)
            end
            if not first then sellMsg = "Sell: dialogue option 1 not found" slog(sellMsg) return end
            slog("option 1 clicked via " .. tostring(how1))
            task.wait(patience(0.7))

            state = "Selling: dialogue 2/3"
            local second, how2 = waitClickText(OPT2, patience(7), alive)
            if not second then sellMsg = "Sell: dialogue option 2 not found" slog(sellMsg) return end
            slog("option 2 clicked via " .. tostring(how2))
            task.wait(patience(0.7))

            state = "Selling: dialogue 3/3"
            local third, how3 = waitClickText(OPT3, patience(7), alive)
            if not third then sellMsg = "Sell: dialogue option 3 not found" slog(sellMsg) return end
            slog("option 3 clicked via " .. tostring(how3))
            task.wait(patience(0.7))
            sellMsg = count and ("Sold " .. count .. " fish") or "Sold the fish"
            slog(sellMsg)
        end)
        if not ok then
            sellMsg = "Sell error: " .. tostring(err)
            slog(sellMsg)
        end

        if moved and savedCF then
            state = "Selling: walking back"
            pcall(function()
                walkTo(savedCF.Position, 2.5, patience(45), function() return true end)
                restoreFacing(savedCF, savedCam, savedCamType)
            end)
            slog("back at the fishing spot")
        end
        setSit(hum, true)
        equipTool(S.findRod() or prevTool)
        task.wait(0.8)
        sellDueAt = os.clock() + sellInterval
        bagFullAt = nil
        bagFullCooldown = os.clock() + 25
        selling = false
        task.wait(0.3)
    end

    return S
end)()

local function loop(id)
    local wasActive = false
    local needCast = false
    local castAt = os.clock()
    while Running and runId == id do
        local g, circles = activeCircles()
        if selling or roaming then
            task.wait(0.2)
        elseif checkOpen then
            state = "Fishing Check is open: answer it yourself"
            task.wait(0.3)
        elseif g then
            wasActive = true
            needCast = false
            castAt = nil
            if hitMode == "Direct" then
                state = "Fishing minigame (direct)"
                stepDirect(g, circles)
            elseif isFocused() then
                state = "Fishing minigame (cursor)"
                stepOnce(g, circles)
            else
                state = "Paused: click back into Roblox"
                task.wait(0.2)
            end
        else
            if wasActive then
                wasActive = false
                resetMove()
                state = "Minigame done, recasting soon"
                local untilT = os.clock() + rnd(recastRange)
                while Running and runId == id and os.clock() < untilT do
                    recastEta = untilT - os.clock()
                    task.wait(0.1)
                end
                recastEta = nil
                needCast = true
            elseif not needCast and castAt and BITE_TIMEOUT > 0
                and os.clock() - castAt > BITE_TIMEOUT then
                state = "No bite, recasting"
                castAt = nil
                needCast = true
            end

            local dueTimer = sellEnabled and sellDueAt and os.clock() >= sellDueAt
            local dueFull = sellEnabled and sellOnFull and bagFullAt and os.clock() - bagFullAt < 180
                and os.clock() >= bagFullCooldown
            if Running and runId == id and (dueTimer or dueFull) and not selling and not roaming
                and not minigameActive() then
                Sell.run(function() return Running and runId == id end, (not dueTimer) and dueFull and true or false)
                needCast = true
                castAt = nil
            end

            if Running and runId == id and roamEnabled and roamDueAt and os.clock() >= roamDueAt
                and not selling and not roaming and not minigameActive() then
                Sell.roam(function() return Running and runId == id and not checkOpen end, roamFor)
                needCast = true
                castAt = nil
            end

            if needCast and Running and runId == id and not minigameActive() then
                if castMode == "Click" and not isFocused() and not VIM then
                    state = "Click back into Roblox to recast"
                else
                    state = "Casting"
                    if cast() then
                        needCast = false
                        castAt = os.clock()
                        state = "Waiting for a bite"
                    else
                        task.wait(1)
                    end
                end
            elseif not needCast and (state == "Idle" or state:sub(1, 7) == "Fishing"
                or state:sub(1, 6) == "Paused") then
                state = "Waiting for a bite"
            end
            task.wait(0.1)
        end
    end
end

print("[FishHelper] core ready")

---------------------------------------------------------------- THEME + SAVED SETTINGS
local THEME_KEYS = { "Border", "Buttons", "Highlight", "Background" }
local THEME_LABELS = {
    Border = "Border", Buttons = "Buttons", Highlight = "Highlighted buttons", Background = "Menu background",
}
local THEME_DEFAULT = {
    Border = { color = Color3.fromRGB(202, 203, 205), rainbow = false, bri = 100, sat = 100, op = 100 },
    Buttons = { color = Color3.fromRGB(176, 185, 198), rainbow = false, bri = 100, sat = 100, op = 100 },
    Highlight = { color = Color3.fromRGB(181, 184, 190), rainbow = false, bri = 100, sat = 100, op = 100 },
    Background = { color = Color3.fromRGB(107, 110, 115), rainbow = false, bri = 100, sat = 100, op = 100 },
}
local theme = {}
for _, key in ipairs(THEME_KEYS) do
    local d = THEME_DEFAULT[key]
    theme[key] = { color = d.color, rainbow = d.rainbow, bri = d.bri, sat = d.sat, op = d.op }
end

-- settings are written to FishingHelper/settings.json in the executor workspace
local Persist = (function()
    local P = {}
    local HttpService = game:GetService("HttpService")
    local PATH = "FishingHelper/settings.json"
    local lastSaved = nil

    function P.toHex(c)
        return string.format("#%02X%02X%02X", math.floor(c.R * 255 + 0.5),
            math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
    end

    function P.fromHex(str)
        str = (tostring(str or ""):gsub("%s", ""))
        local h = str:match("^#?(%x%x%x%x%x%x)$")
        if not h then return nil end
        return Color3.fromRGB(tonumber(h:sub(1, 2), 16), tonumber(h:sub(3, 4), 16), tonumber(h:sub(5, 6), 16))
    end

    local function keyOf(name)
        local ok, kc = pcall(function() return Enum.KeyCode[name] end)
        if ok then return kc end
        return nil
    end

    local function num(v, lo, hi, default)
        if type(v) == "number" then return math.clamp(v, lo, hi) end
        return default
    end

    local function snapshot()
        local t = {
            version = 1,
            keys = { toggle = binds.toggle.Name, hide = binds.hide.Name },
            recast = { min = recastRange.min, max = recastRange.max },
            catch = {},
            sell = { enabled = sellEnabled, interval = sellInterval, quota = sellQuota, onFull = sellOnFull },
            roam = { enabled = roamEnabled, every = roamEvery, length = roamFor },
            preset = presetName,
            hitMode = hitMode,
            safety = presetIndex,
            pondMode = pondMode,
            alert = alertOn,
            theme = {},
        }
        for r, v in pairs(catchRange) do t.catch[r] = { min = v.min, max = v.max } end
        if PondSaved then t.pond = { x = PondSaved.X, y = PondSaved.Y } end
        if learnedWorld then t.world = { x = learnedWorld.X, y = learnedWorld.Y, z = learnedWorld.Z } end
        if learnedClick and learnedClick.hold then t.hold = learnedClick.hold end
        for _, key in ipairs(THEME_KEYS) do
            local e = theme[key]
            t.theme[key] = { color = P.toHex(e.color), rainbow = e.rainbow, bri = e.bri, sat = e.sat, op = e.op }
        end
        return t
    end

    function P.load()
        if not (isfile and readfile) then return false end
        local ok, data = pcall(function()
            if not isfile(PATH) then return nil end
            return HttpService:JSONDecode(readfile(PATH))
        end)
        if not ok or type(data) ~= "table" then return false end
        local applied = pcall(function()
            if type(data.keys) == "table" then
                local kt, kh = keyOf(data.keys.toggle), keyOf(data.keys.hide)
                if kt then binds.toggle = kt end
                if kh then binds.hide = kh end
            end
            if type(data.recast) == "table" then
                recastRange.min = num(data.recast.min, 5, 30, recastRange.min)
                recastRange.max = num(data.recast.max, 5, 30, recastRange.max)
            end
            if type(data.catch) == "table" then
                for r, v in pairs(catchRange) do
                    local sv = data.catch[r]
                    if type(sv) == "table" then
                        v.min = num(sv.min, 1, 50, v.min)
                        v.max = num(sv.max, 1, 50, v.max)
                    end
                end
            end
            if type(data.sell) == "table" then
                if type(data.sell.enabled) == "boolean" then sellEnabled = data.sell.enabled end
                if type(data.sell.onFull) == "boolean" then sellOnFull = data.sell.onFull end
                sellInterval = num(data.sell.interval, 30, 300, sellInterval)
                sellQuota = num(data.sell.quota, 1, 50, sellQuota)
            end
            if type(data.roam) == "table" then
                if type(data.roam.enabled) == "boolean" then roamEnabled = data.roam.enabled end
                roamEvery = num(data.roam.every, 60, 600, roamEvery)
                roamFor = num(data.roam.length, 15, 120, roamFor)
            end
            if type(data.preset) == "string" then presetName = data.preset end
            if data.hitMode == "Direct" or data.hitMode == "Cursor" then hitMode = data.hitMode end
            if type(data.safety) == "number" and PRESETS[data.safety] then presetIndex = data.safety end
            if data.pondMode == "Auto" or data.pondMode == "Saved" then pondMode = data.pondMode end
            if type(data.alert) == "boolean" then alertOn = data.alert end
            if type(data.pond) == "table" and type(data.pond.x) == "number" and type(data.pond.y) == "number" then
                PondSaved = Vector2.new(data.pond.x, data.pond.y)
            end
            if type(data.world) == "table" and type(data.world.x) == "number" then
                learnedWorld = Vector3.new(data.world.x, data.world.y or 0, data.world.z or 0)
            end
            if type(data.hold) == "number" and not learnedClick then
                learnedClick = { x = PondSaved and PondSaved.X or 0, y = PondSaved and PondSaved.Y or 0, hold = data.hold }
            end
            if type(data.theme) == "table" then
                for _, key in ipairs(THEME_KEYS) do
                    local sv, e = data.theme[key], theme[key]
                    if type(sv) == "table" then
                        e.color = P.fromHex(sv.color) or e.color
                        if type(sv.rainbow) == "boolean" then e.rainbow = sv.rainbow end
                        e.bri = num(sv.bri, 0, 200, e.bri)
                        e.sat = num(sv.sat, 0, 200, e.sat)
                        e.op = num(sv.op, 10, 100, e.op)
                    end
                end
            end
        end)
        return applied
    end

    function P.save(force)
        if not writefile then return end
        local ok, json = pcall(function() return HttpService:JSONEncode(snapshot()) end)
        if not ok then return end
        if json == lastSaved and not force then return end
        local wrote = pcall(function()
            if makefolder and isfolder and not isfolder("FishingHelper") then makefolder("FishingHelper") end
            writefile(PATH, json)
        end)
        if wrote then lastSaved = json end
    end

    function P.clear()
        if delfile and isfile and isfile(PATH) then
            pcall(delfile, PATH)
            lastSaved = nil
            return true
        end
        return false
    end

    return P
end)()
print("[FishHelper] saved settings:", Persist.load() and "loaded" or "none yet")

---------------------------------------------------------------- ASSETS
local ICON_B64 = { home = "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", rod = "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", flask = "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", gear = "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" }
local TITLE_B64 = "iVBORw0KGgoAAAANSUhEUgAAA8AAAAC8CAMAAACAADeOAAADAFBMVEUAAAAAAAABAQEDAwMEBAQFBQUGBgYICAgJCQkKCgoMDAwNDQ0ODg4PDw8RERESEhITExMVFRUWFhYXFxcYGBgaGhobGxscHBweHh4fHx8gICAhISEjIyMkJCQlJSUnJycoKCgpKSkqKiosLCwtLS0uLi4wMDAxMTEyMjI0NDQ1NTU2NjY3Nzc5OTk6Ojo7Ozs9PT0+Pj4/Pz9AQEBCQkJDQ0NERERGRkZHR0dISEhJSUlLS0tMTExNTU1PT09QUFBRUVFSUlJUVFRVVVVWVlZYWFhZWVlaWlpbW1tdXV1eXl5fX19hYWFiYmJjY2NkZGRmZmZnZ2doaGhqampra2tsbGxtbW1vb29wcHBxcXFzc3N0dHR1dXV2dnZ4eHh5eXl6enp8fHx9fX1+fn6AgICBgYGCgoKDg4OFhYWGhoaHh4eJiYmKioqLi4uMjIyOjo6Pj4+QkJCSkpKTk5OUlJSVlZWXl5eYmJiZmZmbm5ucnJydnZ2enp6goKChoaGioqKkpKSlpaWmpqanp6epqamqqqqrq6utra2urq6vr6+wsLCysrKzs7O0tLS2tra3t7e4uLi5ubm7u7u8vLy9vb2/v7/AwMDBwcHCwsLExMTFxcXGxsbIyMjJycnKysrLy8vNzc3Ozs7Pz8/R0dHS0tLT09PU1NTW1tbX19fY2Nja2trb29vc3Nze3t7f39/g4ODh4eHj4+Pk5OTl5eXn5+fo6Ojp6enq6urs7Ozt7e3u7u7w8PDx8fHy8vLz8/P19fX29vb39/f5+fn6+vr7+/v8/Pz+/v7///8AAAAAAAAAAAAAAAAAAAAAAAAAAAAkJCQkJCQkJCQkJCQkJCQkJCQkJCRISEhISEhISEhISEhISEhISEhISEhsbGxsbGxsbGxsbGxsbGxsbGxsbGyRkZGRkZGRkZGRkZGRkZGRkZGRkZG1tbW1tbW1tbW1tbW1tbW1tbW1tbXa2tra2tra2tra2tra2tra2tra2tr////////////////////////////Cu5XFAAABAHRSTlMA/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////yBAYICgwOAgQGCAoMDgIEBggKDA4CBAYICgwOAgQGCAoMDgIEBggKDA4CBAYICgwOAgQGCAoMDg3zPyWAAApz5JREFUeNrt/XtUlFe2LwxnjO+v77+zzznve/Z3eu+d7vTO7k530jExiYqKoKIoKCoKinIVQSm5FRQXRQFREVSggIICCgooKCiguMilgIICCgqK4ozBpccL6hgksodpyWs6QBKpx0R9vrXWc6lnPVUgKtqJm9mdRGE96zLn/K0511xrzfXOO2u0Rmu0Rm83GY3GNSas0Rr9SsHL0Boz1miNfr34XYPwGq3Rrxm+awh+y4X8X2fEj/n0dg7eaFxD8Goxkqcvay7WPxC6toZpfAtxTAt1ehLS9BqCXx65Vmwz/kIw/F9pgjYy0EUi+QnQz5DgHywyMv6iZtfVkO3k5ChFk2sAfonZ3sj+idWYn6HCQFX5xzLTaJveXlkYETyBEJ48ffr02bNnJE3gj8/AT54AwVAwRoWNv/bZisHv6OjY1NjY8NTU6Oj0GoJfdLanNeYJ0phnrMYAbfnJ+M7jfyA3jTwIP3789iKYQi/4N8QuEoLBYBjiEvi7RTCP7xt/7ZYYihF6Fd9PT0+OAfTCf4bHRkdfWsD/tdxvKHw45u/RZE/BFtcYoC7Pnvz0D0MwI9+HD+8/nJyenv766ymj8f702ykkCN933nlIg9fARS2NXUwuQDIQxQ8BH153sAJ17HWt24DVgJ7G06eLi4tIBX8cnqK96JeZ//7LxMBYX42Z7Qe4uOX+h1z8mfJz/hHr8nd+esrSIhTxs6fG6bcQwXCswPg+/hnKYoAF7uDgEE7gByyQDTSIEXhfF4apSR7W/3rG/DO7QgCEhvVseGrsxU0wihe883Z7aNa29zEF3oEhjsYgYvUFgpg0/0MQTHnMT0mMQFefGB+/bWskCr6Pf3ryjFJiKIih5WiQnWQRiIE7bXwdzjTlFBjvU3P9KnOcips+JfEVgqadNI2NUSb4BX0EWN+k0fj2I5heagH0PmNmPUZjBq31ZtAAEPzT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"

local SHADOW_B64 = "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"

local RAINBOW_B64 = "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"

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64MAP = {}
for i = 1, 64 do B64MAP[string.byte(B64, i)] = i - 1 end

local function b64decode(s)
    local out, n = {}, 0
    local buf, bits = 0, 0
    for i = 1, #s do
        local v = B64MAP[string.byte(s, i)]
        if v then
            buf = buf * 64 + v
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                local p = 2 ^ bits
                local byte = math.floor(buf / p)
                buf = buf - byte * p
                n = n + 1
                out[n] = string.char(byte)
            end
        end
    end
    return table.concat(out)
end

-- writes the embedded picture to the executor workspace and returns a usable asset id
local function loadAsset(name, b64)
    if not (writefile and getcustomasset) then return nil end
    local ok, res = pcall(function()
        if makefolder and isfolder and not isfolder("FishingHelper") then
            makefolder("FishingHelper")
        end
        local path = "FishingHelper/" .. name
        writefile(path, b64decode(b64))
        return getcustomasset(path)
    end)
    if ok and type(res) == "string" and res ~= "" then return res end
    return nil
end

local assets = {}
for k, v in pairs(ICON_B64) do assets[k] = loadAsset("icon_" .. k .. ".png", v) end
local titleAsset = loadAsset("title.png", TITLE_B64)
local shadowAsset = loadAsset("shadow.png", SHADOW_B64)
local rainbowAsset = loadAsset("rainbow.png", RAINBOW_B64)
print("[FishHelper] assets:", titleAsset and "title ok" or "no title", assets.home and "icons ok" or "no icons")

---------------------------------------------------------------- GUI
local function guiParent()
    if gethui then
        local ok, h = pcall(gethui)
        if ok and h then return h end
    end
    local ok = pcall(function() return game:GetService("CoreGui"):GetChildren() end)
    if ok then return game:GetService("CoreGui") end
    return PlayerGui
end

local gui = Instance.new("ScreenGui")
gui.Name = "FishHelperGui"
gui.ResetOnSpawn = false
gui.DisplayOrder = 999
gui.IgnoreGuiInset = true
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = guiParent()
if not gui.Parent then gui.Parent = PlayerGui end
print("[FishHelper] GUI parent:", gui.Parent and gui.Parent:GetFullName() or "nil")

local C = {
    white = Color3.fromRGB(255, 255, 255),
    content = Color3.fromRGB(107, 110, 115),
    sidebar = Color3.fromRGB(159, 167, 180),
    tile = Color3.fromRGB(176, 185, 198),
    tileSel = Color3.fromRGB(181, 184, 190),
    sub = Color3.fromRGB(226, 230, 236),
    track = Color3.fromRGB(84, 87, 92),
}

local function corner(o, r)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, r)
    c.Parent = o
end

local uiReady = false
local currentPage = "Home"
local testMsg = ""
local listening, settingPond = nil, false

local holder = Instance.new("Frame")      -- moves, scales and hides as one unit
holder.Name = "Window"
holder.Size = UDim2.fromOffset(640, 440)
holder.AnchorPoint = Vector2.new(0.5, 0.5)
holder.Position = UDim2.fromScale(0.5, 0.5)
holder.BackgroundTransparency = 1
holder.BorderSizePixel = 0
holder.Visible = false
holder.Parent = gui
local uiScale = Instance.new("UIScale")
uiScale.Parent = holder

local root = Instance.new("Frame")
root.Size = UDim2.fromScale(1, 1)
root.BackgroundColor3 = C.white
root.BorderSizePixel = 0
root.ZIndex = 1
root.Parent = holder

-- border colours sampled from the UI concept: white on top, soft grey on the sides, darker at the bottom
local borderGrad = Instance.new("UIGradient")
borderGrad.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 255, 255)),
    ColorSequenceKeypoint.new(0.5, Color3.fromRGB(202, 203, 205)),
    ColorSequenceKeypoint.new(1, Color3.fromRGB(113, 116, 121)),
})
borderGrad.Rotation = 90
borderGrad.Parent = root
track(RunService.Heartbeat:Connect(function()
    if holder.Visible then
        local t = os.clock()
        borderGrad.Rotation = 90 + math.sin(t * 0.7) * 32
        borderGrad.Offset = Vector2.new(0, math.sin(t * 0.5) * 0.12)
    end
end))

if shadowAsset then
    -- soft, blurred black halo around the menu (lighter than the old hard border)
    local shadow = Instance.new("ImageLabel")
    shadow.BackgroundTransparency = 1
    shadow.Position = UDim2.fromOffset(-36, -36)
    shadow.Size = UDim2.new(1, 72, 1, 72)
    shadow.Image = shadowAsset
    shadow.ImageTransparency = 0.35
    shadow.ScaleType = Enum.ScaleType.Slice
    shadow.SliceCenter = Rect.new(40, 40, 64, 64)
    shadow.ZIndex = 0
    shadow.Parent = holder
else
    local rootStroke = Instance.new("UIStroke")
    rootStroke.Color = Color3.new(0, 0, 0)
    rootStroke.Transparency = 0.8
    rootStroke.Thickness = 6
    rootStroke.Parent = root
end
-- the whole window is one scaled unit: the scale follows the viewport, and the window is kept on screen
local function viewport()
    local cam = workspace.CurrentCamera
    return cam and cam.ViewportSize or Vector2.new(1920, 1080)
end
local function clampWindow()
    local vs = viewport()
    local size, pos = holder.AbsoluteSize, holder.AbsolutePosition
    local dx, dy = 0, 0
    if pos.X < 0 then dx = -pos.X elseif pos.X + size.X > vs.X then dx = vs.X - (pos.X + size.X) end
    if pos.Y < 0 then dy = -pos.Y elseif pos.Y + size.Y > vs.Y then dy = vs.Y - (pos.Y + size.Y) end
    if dx ~= 0 or dy ~= 0 then
        holder.Position = UDim2.new(holder.Position.X.Scale, holder.Position.X.Offset + dx,
            holder.Position.Y.Scale, holder.Position.Y.Offset + dy)
    end
end
local function rescale()
    local vs = viewport()
    local sc = math.clamp(math.min(vs.Y / 880, vs.X / 1500), 0.5, 1.8)
    sc = math.min(sc, vs.X * 0.95 / 640, vs.Y * 0.95 / 440)   -- never larger than the screen
    uiScale.Scale = sc
    clampWindow()
end
rescale()
if workspace.CurrentCamera then
    track(workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(rescale))
end

local inner = Instance.new("Frame")
inner.Position = UDim2.fromOffset(5, 5)
inner.Size = UDim2.new(1, -10, 1, -10)
inner.BackgroundColor3 = C.content
inner.BorderSizePixel = 0
inner.ClipsDescendants = true
inner.Parent = root

local side = Instance.new("Frame")
side.Size = UDim2.new(0, 90, 1, 0)
side.BackgroundColor3 = C.sidebar
side.BorderSizePixel = 0
side.Parent = inner

local header = Instance.new("TextButton")
header.Position = UDim2.fromOffset(90, 0)
header.Size = UDim2.new(1, -90, 0, 34)
header.BackgroundTransparency = 1
header.Text = ""
header.AutoButtonColor = false
header.Parent = inner
local headerTitle = Instance.new("TextLabel")
headerTitle.Position = UDim2.fromOffset(16, 0)
headerTitle.Size = UDim2.new(1, -16, 1, 0)
headerTitle.BackgroundTransparency = 1
headerTitle.Text = "Home"
headerTitle.TextColor3 = C.white
headerTitle.Font = Enum.Font.GothamBold
headerTitle.TextSize = 17
headerTitle.TextXAlignment = Enum.TextXAlignment.Left
headerTitle.Parent = header

local pagesHolder = Instance.new("Frame")
pagesHolder.Position = UDim2.fromOffset(90, 34)
pagesHolder.Size = UDim2.new(1, -90, 1, -34)
pagesHolder.BackgroundTransparency = 1
pagesHolder.Parent = inner

-- dragging by the header
local dragging, dragStart, startPos
track(header.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging, dragStart, startPos = true, input.Position, holder.Position
    end
end))
track(UIS.InputChanged:Connect(function(input)
    if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
        local d = input.Position - dragStart
        holder.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
                                  startPos.Y.Scale, startPos.Y.Offset + d.Y)
    end
end))
track(UIS.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
end))

---------------------------------------------------------------- widgets
local dynButtons = {}
local themedFills = {}
local checks = {}
local applyTheme

local function styleButton(b, stroke, active)
    b.BackgroundColor3 = active and C.tileSel or C.tile
    b.BackgroundTransparency = 1 - (active and theme.Highlight.op or theme.Buttons.op) / 100
    stroke.Enabled = active
end

local function refreshAll()
    for _, d in ipairs(dynButtons) do
        local t = d.text
        if type(t) == "function" then t = t() end
        d.b.Text = t
        local a = false
        if d.active then a = d.active() and true or false end
        d.activeNow = a
        styleButton(d.b, d.stroke, a)
    end
end

local ord = 0
local function nextOrd() ord = ord + 1 return ord end

local function newPage()
    local sf = Instance.new("ScrollingFrame")
    sf.Size = UDim2.fromScale(1, 1)
    sf.BackgroundTransparency = 1
    sf.BorderSizePixel = 0
    sf.ScrollBarThickness = 4
    sf.ScrollBarImageColor3 = C.sub
    sf.CanvasSize = UDim2.new(0, 0, 0, 0)
    sf.AutomaticCanvasSize = Enum.AutomaticSize.Y
    sf.Visible = false
    sf.Parent = pagesHolder
    local l = Instance.new("UIListLayout")
    l.Padding = UDim.new(0, 8)
    l.SortOrder = Enum.SortOrder.LayoutOrder
    l.Parent = sf
    local p = Instance.new("UIPadding")
    p.PaddingTop = UDim.new(0, 4)
    p.PaddingBottom = UDim.new(0, 14)
    p.PaddingLeft = UDim.new(0, 14)
    p.PaddingRight = UDim.new(0, 18)
    p.Parent = sf
    return sf
end

local function section(page, text)
    local f = Instance.new("Frame")
    f.Size = UDim2.new(1, 0, 0, 26)
    f.BackgroundTransparency = 1
    f.LayoutOrder = nextOrd()
    f.Parent = page
    local t = Instance.new("TextLabel")
    t.Size = UDim2.new(1, 0, 0, 22)
    t.BackgroundTransparency = 1
    t.Text = text
    t.TextColor3 = C.white
    t.Font = Enum.Font.GothamBold
    t.TextSize = 14
    t.TextXAlignment = Enum.TextXAlignment.Left
    t.Parent = f
    local line = Instance.new("Frame")
    line.Size = UDim2.new(1, 0, 0, 1)
    line.Position = UDim2.new(0, 0, 1, -2)
    line.BackgroundColor3 = C.white
    line.BackgroundTransparency = 0.7
    line.BorderSizePixel = 0
    line.Parent = f
end

local function label(page, text, size, bold, rich)
    local t = Instance.new("TextLabel")
    t.Size = UDim2.new(1, 0, 0, 0)
    t.AutomaticSize = Enum.AutomaticSize.Y
    t.BackgroundTransparency = 1
    t.Text = text
    t.RichText = rich and true or false
    t.TextWrapped = true
    t.TextColor3 = bold and C.white or C.sub
    t.Font = bold and Enum.Font.GothamBold or Enum.Font.Gotham
    t.TextSize = size or 13
    t.TextXAlignment = Enum.TextXAlignment.Left
    t.TextYAlignment = Enum.TextYAlignment.Top
    t.LayoutOrder = nextOrd()
    t.Parent = page
    return t
end

local function button(page, text, onClick, isActive)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(1, 0, 0, 34)
    b.BackgroundColor3 = C.tile
    b.TextColor3 = C.white
    b.Font = Enum.Font.GothamBold
    b.TextSize = 13
    b.AutoButtonColor = true
    b.LayoutOrder = nextOrd()
    b.Parent = page
    corner(b, 4)
    local stroke = Instance.new("UIStroke")
    stroke.Color = C.white
    stroke.Thickness = 2
    stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    stroke.Enabled = false
    stroke.Parent = b
    dynButtons[#dynButtons + 1] = { b = b, stroke = stroke, text = text, active = isActive }
    track(b.MouseButton1Click:Connect(function()
        onClick()
        refreshAll()
    end))
    refreshAll()
    return b
end

local function slider(page, cfg)
    -- cfg: name, dot (Color3), rainbow, min, max, step, range (bool), a (value or low), b (high),
    --      fmt(v) -> text, onChange(a [, b])
    local minV, maxV = cfg.min, cfg.max
    local step = cfg.step or 1
    local isRange = cfg.range and true or false
    local fmt = cfg.fmt or function(v) return v .. " s" end
    local va, vb = cfg.a, cfg.b or cfg.a
    local dotColor = cfg.dot
    local hasDot = (dotColor ~= nil) or (cfg.rainbow and true or false)

    local holderF = Instance.new("Frame")
    holderF.Size = UDim2.new(1, 0, 0, 34)
    holderF.BackgroundTransparency = 1
    holderF.LayoutOrder = nextOrd()
    holderF.Parent = page

    local dot
    if cfg.rainbow and rainbowAsset then
        dot = Instance.new("ImageLabel")          -- smooth rainbow disc from your reference image
        dot.BackgroundTransparency = 1
        dot.Image = rainbowAsset
    else
        dot = Instance.new("Frame")
        dot.BorderSizePixel = 0
        if dotColor then dot.BackgroundColor3 = dotColor end
        if cfg.rainbow then
            dot.BackgroundColor3 = Color3.new(1, 1, 1)
            local rg = Instance.new("UIGradient")
            rg.Color = ColorSequence.new({
                ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 40, 40)),
                ColorSequenceKeypoint.new(0.2, Color3.fromRGB(255, 160, 0)),
                ColorSequenceKeypoint.new(0.4, Color3.fromRGB(255, 240, 0)),
                ColorSequenceKeypoint.new(0.6, Color3.fromRGB(60, 220, 60)),
                ColorSequenceKeypoint.new(0.8, Color3.fromRGB(40, 120, 255)),
                ColorSequenceKeypoint.new(1, Color3.fromRGB(170, 50, 255)),
            })
            rg.Rotation = 45
            rg.Parent = dot
        end
    end
    dot.Size = UDim2.fromOffset(12, 12)
    dot.Position = UDim2.fromOffset(0, 3)
    dot.Visible = hasDot
    dot.Parent = holderF
    corner(dot, 6)
    local dotStroke = Instance.new("UIStroke")
    dotStroke.Color = Color3.fromRGB(60, 62, 66)
    dotStroke.Thickness = 1
    dotStroke.Parent = dot

    local title = Instance.new("TextLabel")
    title.Position = UDim2.fromOffset(hasDot and 18 or 0, 0)
    title.Size = UDim2.new(0.6, hasDot and -18 or 0, 0, 18)
    title.BackgroundTransparency = 1
    title.Text = cfg.name
    title.TextColor3 = C.sub
    title.Font = Enum.Font.GothamMedium
    title.TextSize = 13
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.Parent = holderF

    local valueLbl = Instance.new("TextLabel")       -- right-aligned numeric readout
    valueLbl.AnchorPoint = Vector2.new(1, 0)
    valueLbl.Position = UDim2.new(1, 0, 0, 0)
    valueLbl.Size = UDim2.new(0.4, 0, 0, 18)
    valueLbl.BackgroundTransparency = 1
    valueLbl.TextColor3 = C.white
    valueLbl.Font = Enum.Font.GothamBold
    valueLbl.TextSize = 12
    valueLbl.TextXAlignment = Enum.TextXAlignment.Right
    valueLbl.Parent = holderF

    local trackF = Instance.new("Frame")
    trackF.Position = UDim2.new(0, 0, 0, 25)
    trackF.Size = UDim2.new(1, 0, 0, 4)
    trackF.BackgroundColor3 = C.track
    trackF.BorderSizePixel = 0
    trackF.Parent = holderF
    corner(trackF, 2)
    local fill = Instance.new("Frame")
    fill.BackgroundColor3 = C.tile
    themedFills[#themedFills + 1] = fill
    fill.BorderSizePixel = 0
    fill.Parent = trackF
    corner(fill, 2)

    local function makeKnob()
        local k = Instance.new("Frame")
        k.Size = UDim2.fromOffset(10, 10)
        k.AnchorPoint = Vector2.new(0.5, 0.5)
        k.BackgroundColor3 = C.white
        k.BorderSizePixel = 0
        k.Parent = trackF
        corner(k, 5)
        return k
    end
    local knob1 = makeKnob()
    local knob2 = isRange and makeKnob() or nil

    local hit = Instance.new("TextButton")
    hit.Position = UDim2.new(0, -5, 0, 17)
    hit.Size = UDim2.new(1, 10, 0, 20)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.AutoButtonColor = false
    hit.Parent = holderF

    local function snap(v)
        v = minV + math.floor((v - minV) / step + 0.5) * step
        return math.clamp(v, minV, maxV)
    end
    local function render()
        local f1 = (va - minV) / (maxV - minV)
        if isRange then
            local f2 = (vb - minV) / (maxV - minV)
            fill.Position = UDim2.new(f1, 0, 0, 0)
            fill.Size = UDim2.new(f2 - f1, 0, 1, 0)
            knob2.Position = UDim2.new(f2, 0, 0.5, 0)
            valueLbl.Text = fmt(va) .. " - " .. fmt(vb)
        else
            fill.Position = UDim2.new(0, 0, 0, 0)
            fill.Size = UDim2.new(f1, 0, 1, 0)
            valueLbl.Text = fmt(va)
        end
        knob1.Position = UDim2.new(f1, 0, 0.5, 0)
    end
    local function valueAtMouse()
        local x = UIS:GetMouseLocation().X
        local rel = math.clamp((x - trackF.AbsolutePosition.X) / math.max(1, trackF.AbsoluteSize.X), 0, 1)
        return snap(minV + rel * (maxV - minV))
    end
    local active = 1
    local function apply()
        local v = valueAtMouse()
        if isRange then
            if active == 1 then va = math.min(v, vb) else vb = math.max(v, va) end
        else
            va = v
        end
        render()
        if isRange then cfg.onChange(va, vb) else cfg.onChange(va) end
    end

    local sliding = false
    track(hit.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then
            sliding = true
            if isRange then
                local v = valueAtMouse()
                local da, db = math.abs(v - va), math.abs(v - vb)
                if da < db then
                    active = 1
                elseif db < da then
                    active = 2
                else
                    active = (v < va) and 1 or 2
                end
            end
            apply()
        end
    end))
    track(UIS.InputChanged:Connect(function(input)
        if sliding and input.UserInputType == Enum.UserInputType.MouseMovement then apply() end
    end))
    track(UIS.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then sliding = false end
    end))
    render()
    local handle = {}
    function handle.set(x, y)
        va = math.clamp(x, minV, maxV)
        vb = math.clamp(y or x, minV, maxV)
        if isRange and vb < va then va, vb = vb, va end
        render()
        if isRange then cfg.onChange(va, vb) else cfg.onChange(va) end
    end
    return handle
end

-- compact checkbox (optionally with a keybind badge on the right)
local function checkbox(page, labelText, onClick, isOn, badgeFn)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 24)
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrd()
    row.Parent = page

    local box = Instance.new("Frame")
    box.Size = UDim2.fromOffset(15, 15)
    box.Position = UDim2.fromOffset(0, 4)
    box.BackgroundColor3 = C.track
    box.BorderSizePixel = 0
    box.Parent = row
    corner(box, 3)
    local bs = Instance.new("UIStroke")
    bs.Color = Color3.fromRGB(150, 154, 160)
    bs.Thickness = 1
    bs.Parent = box
    local tick = Instance.new("Frame")
    tick.AnchorPoint = Vector2.new(0.5, 0.5)
    tick.Position = UDim2.fromScale(0.5, 0.5)
    tick.Size = UDim2.fromOffset(7, 7)
    tick.BackgroundColor3 = C.white
    tick.BorderSizePixel = 0
    tick.Visible = false
    tick.Parent = box
    corner(tick, 2)

    local lbl = Instance.new("TextLabel")
    lbl.Position = UDim2.fromOffset(23, 0)
    lbl.Size = UDim2.new(1, -23, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.TextColor3 = C.white
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 13
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local badge
    if badgeFn then
        badge = Instance.new("TextLabel")
        badge.AnchorPoint = Vector2.new(1, 0.5)
        badge.Position = UDim2.new(1, 0, 0.5, 0)
        badge.Size = UDim2.fromOffset(0, 18)
        badge.AutomaticSize = Enum.AutomaticSize.X
        badge.BackgroundColor3 = C.track
        badge.TextColor3 = C.sub
        badge.Font = Enum.Font.GothamBold
        badge.TextSize = 11
        badge.Text = badgeFn()
        badge.Parent = row
        corner(badge, 3)
        local bp = Instance.new("UIPadding")
        bp.PaddingLeft = UDim.new(0, 6)
        bp.PaddingRight = UDim.new(0, 6)
        bp.Parent = badge
    end

    local hit = Instance.new("TextButton")
    hit.Size = UDim2.fromScale(1, 1)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.AutoButtonColor = false
    hit.ZIndex = 3
    hit.Parent = row
    track(hit.MouseButton1Click:Connect(function()
        onClick()
        refreshAll()
    end))
    checks[#checks + 1] = { box = box, tick = tick, isOn = isOn, badge = badge, badgeFn = badgeFn }
end

-- label on the left, key badge on the right (click the badge, then press the new key)
local function keyRow(page, labelText, which)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 26)
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrd()
    row.Parent = page

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -90, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.TextColor3 = C.white
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 13
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local b = Instance.new("TextButton")
    b.AnchorPoint = Vector2.new(1, 0.5)
    b.Position = UDim2.new(1, 0, 0.5, 0)
    b.Size = UDim2.fromOffset(0, 22)
    b.AutomaticSize = Enum.AutomaticSize.X
    b.BackgroundColor3 = C.tile
    b.TextColor3 = C.white
    b.Font = Enum.Font.GothamBold
    b.TextSize = 12
    b.AutoButtonColor = true
    b.Parent = row
    corner(b, 4)
    local bpad = Instance.new("UIPadding")
    bpad.PaddingLeft = UDim.new(0, 10)
    bpad.PaddingRight = UDim.new(0, 10)
    bpad.Parent = b
    local stroke = Instance.new("UIStroke")
    stroke.Color = C.white
    stroke.Thickness = 2
    stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    stroke.Enabled = false
    stroke.Parent = b
    dynButtons[#dynButtons + 1] = {
        b = b, stroke = stroke,
        text = function()
            if listening == which then return "press a key..." end
            return binds[which].Name
        end,
        active = function() return listening == which end,
    }
    track(b.MouseButton1Click:Connect(function()
        listening = which
        refreshAll()
    end))
    refreshAll()
end

---------------------------------------------------------------- pages and menu tiles
local pages = {
    Home = newPage(),
    Fishing = newPage(),
    Test = newPage(),
    Settings = newPage(),
}
local tiles = {}

local function showPage(name)
    currentPage = name
    for k, p in pairs(pages) do p.Visible = (k == name) end
    headerTitle.Text = name
    for k, t in pairs(tiles) do
        t.BackgroundColor3 = (k == name) and C.tileSel or C.tile
    end
    if applyTheme then applyTheme() end
end

local tileDefs = {
    { key = "Home", icon = "home", fb = "Home" },
    { key = "Fishing", icon = "rod", fb = "Fish" },
    { key = "Test", icon = "flask", fb = "Test" },
    { key = "Settings", icon = "gear", fb = "Set" },
}
for i, d in ipairs(tileDefs) do
    local t = Instance.new("TextButton")
    t.Size = UDim2.fromOffset(80, 80)
    t.Position = UDim2.fromOffset(5, 4 + (i - 1) * 90)
    t.BackgroundColor3 = C.tile
    t.BorderSizePixel = 0
    t.Text = ""
    t.AutoButtonColor = false
    t.Parent = side
    if assets[d.icon] then
        local img = Instance.new("ImageLabel")
        img.AnchorPoint = Vector2.new(0.5, 0.5)
        img.Position = UDim2.fromScale(0.5, 0.5)
        img.Size = UDim2.fromOffset(54, 54)
        img.BackgroundTransparency = 1
        img.Image = assets[d.icon]
        img.Parent = t
    else
        local lb = Instance.new("TextLabel")
        lb.Size = UDim2.fromScale(1, 1)
        lb.BackgroundTransparency = 1
        lb.Text = d.fb
        lb.TextColor3 = C.white
        lb.Font = Enum.Font.GothamBold
        lb.TextSize = 15
        lb.Parent = t
    end
    tiles[d.key] = t
    track(t.MouseButton1Click:Connect(function() showPage(d.key) end))
end

---------------------------------------------------------------- theme
do
local THEME_PHASE = { Border = 0.0, Buttons = 0.25, Highlight = 0.5, Background = 0.75 }

local function themed(key)
    local e = theme[key]
    local h, sat, v = e.color:ToHSV()
    if e.rainbow then
        h = (os.clock() * 0.12 + THEME_PHASE[key]) % 1
        sat = math.max(sat, 0.75)
        v = math.max(v, 0.85)
    end
    sat = math.clamp(sat * e.sat / 100, 0, 1)
    v = math.clamp(v * e.bri / 100, 0, 1)
    return Color3.fromHSV(h, sat, v)
end

applyTheme = function()
    local tile, sel = themed("Buttons"), themed("Highlight")
    local bg, bd = themed("Background"), themed("Border")
    C.tile, C.tileSel, C.content = tile, sel, bg
    C.sidebar = Color3.new(math.clamp(bg.R + 52 / 255, 0, 1), math.clamp(bg.G + 57 / 255, 0, 1),
        math.clamp(bg.B + 65 / 255, 0, 1))
    local bgT = 1 - theme.Background.op / 100
    inner.BackgroundColor3 = bg
    inner.BackgroundTransparency = bgT
    side.BackgroundColor3 = C.sidebar
    side.BackgroundTransparency = bgT
    borderGrad.Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, bd:Lerp(Color3.new(1, 1, 1), 0.85)),
        ColorSequenceKeypoint.new(0.5, bd),
        ColorSequenceKeypoint.new(1, bd:Lerp(Color3.new(0, 0, 0), 0.45)),
    })
    root.BackgroundTransparency = 1 - theme.Border.op / 100
    for _, d in ipairs(dynButtons) do
        local a = d.activeNow
        d.b.BackgroundColor3 = a and sel or tile
        d.b.BackgroundTransparency = 1 - (a and theme.Highlight.op or theme.Buttons.op) / 100
    end
    for k, t in pairs(tiles) do
        local a = (k == currentPage)
        t.BackgroundColor3 = a and sel or tile
        t.BackgroundTransparency = 1 - (a and theme.Highlight.op or theme.Buttons.op) / 100
    end
    for _, cb in ipairs(checks) do
        local on = cb.isOn() and true or false
        cb.box.BackgroundColor3 = on and sel or C.track
        cb.tick.Visible = on
        if cb.badgeFn then cb.badge.Text = cb.badgeFn() end
    end
    for _, f in ipairs(themedFills) do f.BackgroundColor3 = tile end
end

local lastThemeTick = 0
track(RunService.Heartbeat:Connect(function()
    local t = os.clock()
    if holder.Visible and t - lastThemeTick > 0.04 then
        lastThemeTick = t
        applyTheme()
        clampWindow()
    end
end))
end -- theme

---------------------------------------------------------------- shared actions
local function toggleRunning()
    Running = not Running
    runId = runId + 1
    if Running then
        resetMove()
        sellDueAt = os.clock() + sellInterval
        roamDueAt = os.clock() + roamEvery
        state = "Waiting for a bite"
        task.spawn(loop, runId)
    else
        state = "Idle"
        recastEta = nil
    end
    refreshAll()
end

local function doTestCast()
    task.spawn(function()
        for i = 3, 1, -1 do
            state = "Test cast in " .. i .. "s (click into Roblox)"
            task.wait(1)
        end
        state = "Test casting..."
        local ok = cast()
        castMsg = ok and ("Test cast sent (" .. castMode .. ")") or "Test cast failed, see status"
        if ok then state = "Test cast sent" end
    end)
end

local findCheckWindow
local playAlert

local function colorHex(c)
    return string.format("#%02x%02x%02x",
        math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
end

---------------------------------------------------------------- HOME
local pHome = pages.Home
section(pHome, "Fishing status")
local bigStatus = label(pHome, "Idle", 18, true)
local infoLbl = label(pHome, "", 13, false, true)
checkbox(pHome, "Auto fishing", toggleRunning, function() return Running end,
    function() return binds.toggle.Name end)

---------------------------------------------------------------- FISHING
local pFish = pages.Fishing
local applyingPreset = false
local sliderRefs = {}

section(pFish, "Auto fishing")
checkbox(pFish, "Auto fishing (casts + completes the minigame)", toggleRunning, function() return Running end,
    function() return binds.toggle.Name end)
button(pFish, "Learn cast (click, then cast once)", function() task.spawn(startLearning) end)

section(pFish, "Time between catching and casting again")
label(pFish, "A random time inside this range is used before every recast.", 12, false)
sliderRefs.recast = slider(pFish, { name = "Wait before casting", min = 5, max = 30, step = 1, range = true,
    a = recastRange.min, b = recastRange.max,
    onChange = function(lo, hi)
        recastRange.min = lo; recastRange.max = hi
        if not applyingPreset then presetName = nil end
    end })

section(pFish, "Catch time by rarity")
label(pFish, "A random catch time inside each range is picked for every fish. The rarity comes from the fish icon on the bar.", 12, false)
for _, r in ipairs(RARITIES) do
    sliderRefs[r] = slider(pFish, { name = r, dot = RARITY_COLORS[r], rainbow = (r == "Rainbow"), min = 1, max = 50, step = 1, range = true,
        a = catchRange[r].min, b = catchRange[r].max,
        onChange = function(lo, hi)
            catchRange[r].min = lo; catchRange[r].max = hi
            if not applyingPreset then presetName = nil end
        end })
end

section(pFish, "Auto-sell")
checkbox(pFish, "Auto-sell", function()
    sellEnabled = not sellEnabled
    sellDueAt = os.clock() + sellInterval
end, function() return sellEnabled end)
sliderRefs.sellInterval = slider(pFish, { name = "Check interval", min = 30, max = 300, step = 15, a = sellInterval,
    fmt = Sell.fmtDur,
    onChange = function(v) sellInterval = v; sellDueAt = os.clock() + v end })
sliderRefs.sellQuota = slider(pFish, { name = "Fish quota", min = 1, max = 50, step = 1, a = sellQuota,
    fmt = function(v) return v .. " fish" end,
    onChange = function(v) sellQuota = v end })
checkbox(pFish, "Sell at once on the bag-full text", function()
    sellOnFull = not sellOnFull
end, function() return sellOnFull end)
label(pFish, "When the timer runs out the bot opens the Fish Bag. If it holds at least the quota, it walks to the fisherman, sells everything, walks back and carries on fishing.", 12, false)

section(pFish, "Lake roam (idle-kick guard)")
checkbox(pFish, "Lake roam", function()
    roamEnabled = not roamEnabled
    roamDueAt = os.clock() + roamEvery
    presetName = nil
end, function() return roamEnabled end)
sliderRefs.roamEvery = slider(pFish, { name = "Roam every", min = 60, max = 600, step = 15, a = roamEvery,
    fmt = Sell.fmtDur,
    onChange = function(v)
        roamEvery = v; roamDueAt = os.clock() + v
        if not applyingPreset then presetName = nil end
    end })
sliderRefs.roamFor = slider(pFish, { name = "Roam for", min = 15, max = 120, step = 15, a = roamFor,
    fmt = Sell.fmtDur,
    onChange = function(v) roamFor = v end })
label(pFish, "On the timer the bot stops fishing, puts the rod away, runs laps around the pond, then walks back, re-equips the rod and recasts. It keeps the game from seeing you as idle. It does not touch the Fishing Check: if that window opens, the bot still pauses and plays the alert.", 12, false)

---------------------------------------------------------------- TEST
local pTest = pages.Test
section(pTest, "Casting setup")
button(pTest, function() return "Pond target: " .. pondMode .. "  (click to switch)" end, function()
    pondMode = (pondMode == "Auto") and "Saved" or "Auto"
end)
button(pTest, function()
    return "Cast mode: " .. castMode .. (castMode == "Click" and " (needs focus)" or " (may work unfocused)")
end, function()
    local modes = { "Click" }
    if learnedTool then modes[#modes + 1] = "Activate" end
    if learned then modes[#modes + 1] = "Replay" end
    local idx = 1
    for i, m in ipairs(modes) do if m == castMode then idx = i end end
    castMode = modes[idx % #modes + 1]
    if #modes == 1 then castMsg = "Only Click is available: use Learn cast to unlock others" end
end)
button(pTest, function()
    return settingPond and "Click the water now..." or "Set pond (then click the water)"
end, function() settingPond = true end, function() return settingPond end)

section(pTest, "Cast")
button(pTest, "Test cast now (3s delay)", doTestCast)
button(pTest, "Test pond target (moves the mouse)", function()
    local p = getPondPoint()
    if p and mousemoveabs then
        mousemoveabs(math.floor(p.X), math.floor(p.Y))
        testMsg = "Moved to pond target"
    else
        testMsg = "No pond point: use Set pond or Learn cast"
    end
end)

section(pTest, "Minigame")
button(pTest, function()
    return "Hit mode: " .. hitMode .. (hitMode == "Direct" and " (no cursor)" or " (uses cursor)")
end, function() hitMode = (hitMode == "Direct") and "Cursor" or "Direct" end)
button(pTest, function() return "Cursor safety: " .. P().name .. "  (click to change)" end, function()
    presetIndex = presetIndex % #PRESETS + 1
end)
button(pTest, "Detect rarity now (during a minigame)", function()
    local g = getCircles()
    if not g then testMsg = "Fishing UI not loaded yet: start a minigame first" return end
    local r, icon = detectRarity(g)
    if icon then
        local c = iconColor(icon)
        testMsg = "Rarity: " .. tostring(r) .. "  |  icon colour " .. colorHex(c)
        print("[rarity]", r, icon:GetFullName(), icon.ClassName, colorHex(c))
    else
        testMsg = "No fish icon found under FishingGui.Reel"
    end
end)
button(pTest, "Inspect fishing bar (prints to console)", function()
    local g = getCircles()
    local reel = g and g:FindFirstChild("Reel")
    if not reel then testMsg = "No Reel UI right now: start a minigame first" return end
    for _, o in ipairs(reel:GetDescendants()) do
        if o:IsA("GuiObject") then
            local extra = ""
            if o:IsA("ImageLabel") or o:IsA("ImageButton") then
                extra = " img=" .. tostring(o.Image) .. " tint=" .. colorHex(o.ImageColor3)
            elseif o:IsA("TextLabel") then
                extra = " text=" .. tostring(o.Text) .. " tint=" .. colorHex(o.TextColor3)
            else
                extra = " bg=" .. colorHex(o.BackgroundColor3)
            end
            print("[bar]", o:GetFullName(), o.ClassName, "vis=" .. tostring(o.Visible),
                "size=" .. math.floor(o.AbsoluteSize.X) .. "x" .. math.floor(o.AbsoluteSize.Y), extra)
        end
    end
    testMsg = "Bar details printed to the console"
end)

section(pTest, "Auto-sell steps")
local function sellAlive() return true end
button(pTest, "Open fish bag and read the count", function()
    task.spawn(function()
        local ok, how = Sell.openBag(sellAlive)
        if not ok then testMsg = "Could not open the bag: " .. tostring(how) return end
        local c, m = Sell.readBagCount()
        testMsg = "Bag opened (" .. tostring(how) .. "), count " .. tostring(c) .. "/" .. tostring(m)
    end)
end)
button(pTest, "Close fish bag", function()
    task.spawn(function()
        Sell.closeBag()
        testMsg = Sell.findBagTitle() and "Bag is still showing" or "Bag closed"
    end)
end)
button(pTest, "Find the fisherman prompt", function()
    task.spawn(function()
        local p = Sell.findNpcPrompt()
        if p then
            testMsg = "Prompt: " .. p:GetFullName()
            print("[sell]", p:GetFullName(), p.ActionText, p.ObjectText, p.MaxActivationDistance)
        else
            testMsg = "No fisherman prompt found"
        end
    end)
end)
button(pTest, "Walk to the fisherman and back (no selling)", function()
    task.spawn(function()
        local ok, msg = Sell.walkTrip(sellAlive)
        testMsg = tostring(msg)
    end)
end)
button(pTest, "Run a full sell cycle now (ignores quota)", function()
    task.spawn(function()
        Sell.run(sellAlive, true)
        testMsg = sellMsg ~= "" and sellMsg or "Sell cycle finished"
    end)
end)
button(pTest, "Scan hotbar and tools (prints to console)", function()
    local n = Sell.scanHotbar()
    testMsg = "Hotbar scan printed (" .. n .. " buttons)"
end)

button(pTest, "Check for the bag-full text now", function()
    local o = Sell.findFullText()
    testMsg = o and ("Bag-full text found: " .. o.Text) or "No bag-full text on screen right now"
end)
button(pTest, "Print all text in the lower screen (console)", function()
    testMsg = "Printed " .. Sell.scanBottomText() .. " text line(s) to the console"
end)

section(pTest, "Lake roam")
button(pTest, "Run a 15 second roam now", function()
    task.spawn(function()
        Sell.roam(function() return not checkOpen end, 15)
        testMsg = roamMsg ~= "" and roamMsg or "Roam finished"
    end)
end)

section(pTest, "Fishing Check window")
local checkLbl = label(pTest, "", 13, false, true)
label(pTest, "The script never answers this check. While it is open the bot pauses and plays an alert sound, so you can answer it yourself; it carries on afterwards.", 12, false)
checkbox(pTest, "Alert sound when the Fishing Check opens", function()
    alertOn = not alertOn
    if alertOn then playAlert() end
end, function() return alertOn end)
button(pTest, "Scan for the check window now", function()
    local o = findCheckWindow()
    if o then
        testMsg = "Check window found: " .. o:GetFullName()
        print("[check]", o:GetFullName())
    else
        testMsg = "No check window is open right now"
    end
end)

section(pTest, "Result")
local testLbl = label(pTest, "", 13, false)

---------------------------------------------------------------- SETTINGS
do
local pSet = pages.Settings
section(pSet, "Keybinds")
keyRow(pSet, "Start/Stop autofish", "toggle")
keyRow(pSet, "Show/Hide menu", "hide")
label(pSet, "Avoid F9, F10, F11, F12 and Escape: Roblox uses them itself. Escape cancels a rebind.", 12, false)

section(pSet, "Presets")
label(pSet, "A preset sets the cast wait and all six catch times, turns auto-sell on (bag check every 30 s, quota 50 fish) and sets the lake roam to every 2 min 30 s for 2 min (switched on by the AFK farm preset only).", 12, false)
local presetLbl = label(pSet, "", 12, false)
local function same(lo, hi)
    return { lo, hi or lo }
end
local FISH_PRESETS = {
    { name = "safe_afk", label = "Safe fishing (AFK farm)", cast = { 10, 15 }, roamOn = true,
      catch = { Rainbow = same(1, 5), Fabled = same(1, 5), Legendary = same(1, 5), Rare = same(1, 5),
                ["Non-common"] = same(1, 5), Common = same(1, 5) } },
    { name = "safe_active", label = "Safe fishing (not AFK)", cast = { 10, 15 }, roamOn = false,
      catch = { Rainbow = same(10, 15), Fabled = same(10, 15), Legendary = same(10, 15), Rare = same(6),
                ["Non-common"] = same(4), Common = same(2) } },
    { name = "normal", label = "Normal", cast = { 8, 10 }, roamOn = false,
      catch = { Rainbow = same(8), Fabled = same(8), Legendary = same(8), Rare = same(4),
                ["Non-common"] = same(2), Common = same(1) } },
    { name = "blatant", label = "BLATANT (never on the public pond)", cast = { 8, 10 }, roamOn = false,
      catch = { Rainbow = same(1), Fabled = same(1), Legendary = same(1), Rare = same(1),
                ["Non-common"] = same(1), Common = same(1) } },
}
local function applyPreset(pr)
    applyingPreset = true
    sellEnabled = true
    sliderRefs.sellInterval.set(30)            -- bag check every 30 seconds
    sliderRefs.sellQuota.set(50)               -- sell only when the bag is full
    sellDueAt = os.clock() + sellInterval
    sliderRefs.roamEvery.set(150)              -- lake roam every 2 min 30 s ...
    sliderRefs.roamFor.set(120)                -- ... for 2 min
    roamEnabled = pr.roamOn
    roamDueAt = os.clock() + roamEvery
    sliderRefs.recast.set(pr.cast[1], pr.cast[2])
    for _, r in ipairs(RARITIES) do
        local v = pr.catch[r]
        sliderRefs[r].set(v[1], v[2])
    end
    applyingPreset = false
    presetName = pr.name
    presetLbl.Text = "Applied: " .. pr.label
end
for _, pr in ipairs(FISH_PRESETS) do
    button(pSet, pr.label, function() applyPreset(pr) end, function() return presetName == pr.name end)
end

section(pSet, "UI customization")
label(pSet, "Pick a colour (hex) or switch an element to Rainbow. Brightness and saturation scale the colour, opacity fades it.", 12, false)
local themeRefs = {}

local function colorRow(page, key)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 30)
    row.BackgroundTransparency = 1
    row.LayoutOrder = nextOrd()
    row.Parent = page
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0, 120, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = "Colour (hex)"
    lbl.TextColor3 = C.sub
    lbl.Font = Enum.Font.Gotham
    lbl.TextSize = 13
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row
    local prev = Instance.new("Frame")
    prev.Size = UDim2.fromOffset(20, 20)
    prev.Position = UDim2.fromOffset(124, 5)
    prev.BackgroundColor3 = theme[key].color
    prev.BorderSizePixel = 0
    prev.Parent = row
    corner(prev, 4)
    local box = Instance.new("TextBox")
    box.Size = UDim2.fromOffset(100, 26)
    box.Position = UDim2.fromOffset(152, 2)
    box.BackgroundColor3 = C.track
    box.TextColor3 = C.white
    box.Font = Enum.Font.GothamMedium
    box.TextSize = 13
    box.ClearTextOnFocus = false
    box.Text = Persist.toHex(theme[key].color)
    box.Parent = row
    corner(box, 4)
    track(box.FocusLost:Connect(function()
        local c = Persist.fromHex(box.Text)
        if c then theme[key].color = c end
        box.Text = Persist.toHex(theme[key].color)
        prev.BackgroundColor3 = theme[key].color
    end))
    return box, prev
end

local function pct(v) return v .. "%" end
for _, key in ipairs(THEME_KEYS) do
    label(pSet, THEME_LABELS[key], 13, true)
    local refs = {}
    refs.box, refs.prev = colorRow(pSet, key)
    checkbox(pSet, "Rainbow", function() theme[key].rainbow = not theme[key].rainbow end,
        function() return theme[key].rainbow end)
    refs.bri = slider(pSet, { name = "Brightness", min = 0, max = 200, step = 5, a = theme[key].bri, fmt = pct,
        onChange = function(v) theme[key].bri = v end })
    refs.sat = slider(pSet, { name = "Saturation", min = 0, max = 200, step = 5, a = theme[key].sat, fmt = pct,
        onChange = function(v) theme[key].sat = v end })
    refs.op = slider(pSet, { name = "Opacity", min = 10, max = 100, step = 5, a = theme[key].op, fmt = pct,
        onChange = function(v) theme[key].op = v end })
    themeRefs[key] = refs
end
button(pSet, "Reset UI customization", function()
    for _, key in ipairs(THEME_KEYS) do
        local d, e, r = THEME_DEFAULT[key], theme[key], themeRefs[key]
        e.color, e.rainbow = d.color, false
        r.bri.set(d.bri)
        r.sat.set(d.sat)
        r.op.set(d.op)
        r.box.Text = Persist.toHex(e.color)
        r.prev.BackgroundColor3 = e.color
    end
end)

section(pSet, "Saved settings")
label(pSet, "Keybinds, sliders, toggles, presets and the UI theme are saved automatically and loaded the next time you run the script.", 12, false)
button(pSet, "Delete saved settings (defaults next launch)", function()
    testMsg = Persist.clear() and "Saved settings deleted" or "No saved settings file found"
end)

section(pSet, "Script")
local unloadArmed = false
button(pSet, function() return unloadArmed and "Click again to unload" or "Unload script" end, function()
    if unloadArmed then
        if getgenv and getgenv().__FishHelperCleanup then
            getgenv().__FishHelperCleanup()
        end
    else
        unloadArmed = true
        task.delay(3, function() unloadArmed = false end)
    end
end, function() return unloadArmed end)

end -- settings page

---------------------------------------------------------------- fishing check detector (pause only)
local function checkVisible(o)
    local p = o
    while p and p ~= PlayerGui do
        if p:IsA("GuiObject") and not p.Visible then return false end
        if p:IsA("ScreenGui") and not p.Enabled then return false end
        p = p.Parent
    end
    return true
end

findCheckWindow = function()
    for _, o in ipairs(PlayerGui:GetDescendants()) do
        if o:IsA("TextLabel") and not o:IsDescendantOf(gui) then
            local ok, txt = pcall(function() return o.Text end)
            if ok and type(txt) == "string" and txt:lower():find("fishing check", 1, true)
                and checkVisible(o) then
                return o
            end
        end
    end
    return nil
end

task.spawn(function()
    while gui.Parent do
        if sellEnabled and sellOnFull and not selling then
            local o = Sell.findFullText()
            if o then bagFullAt = os.clock() end
        end
        task.wait(0.5)
    end
end)

playAlert = function()
    pcall(function()
        local snd = Instance.new("Sound")
        snd.SoundId = "rbxasset://sounds/electronicpingshort.wav"
        snd.Volume = 1
        snd.Parent = workspace
        snd:Play()
        task.delay(3, function() snd:Destroy() end)
    end)
end

task.spawn(function()
    local lastAlert = 0
    while gui.Parent do
        local open = findCheckWindow() ~= nil
        checkOpen = open
        if open and alertOn and os.clock() - lastAlert > 4 then
            lastAlert = os.clock()
            playAlert()
        end
        task.wait(1)
    end
end)

---------------------------------------------------------------- status refresh
task.spawn(function()
    while gui.Parent do
        local pondTxt = "none saved"
        if PondSaved then
            pondTxt = "saved (" .. math.floor(PondSaved.X) .. ", " .. math.floor(PondSaved.Y) .. ")"
        end
        local g = getCircles()
        bigStatus.Text = state

        local rarityTxt = "-"
        if lastRarity and mgStart then
            rarityTxt = string.format("<font color='%s'>%s</font> (target %.0f s)",
                colorHex(RARITY_COLORS[lastRarity]), lastRarity, mgTarget or 0)
        elseif mgStart then
            rarityTxt = "not detected (using Common)"
        end
        local barTxt = (mgStart and lastProgress) and (math.floor(lastProgress * 100 + 0.5) .. "%") or "-"
        local nextTxt = recastEta and (math.ceil(recastEta) .. " s") or "-"
        local sellEtaTxt = (sellDueAt and Running) and Sell.fmtDur(math.max(0, sellDueAt - os.clock())) or "-"
        local bagTxt = lastBagCount and tostring(lastBagCount) or "-"
        local roamEtaTxt = (roamDueAt and Running) and Sell.fmtDur(math.max(0, roamDueAt - os.clock())) or "-"
        local lines = {
            "Bot: " .. (Running and "<font color='#a8f0b8'>running</font>" or "<font color='#ffb8b8'>stopped</font>")
                .. "  (" .. binds.toggle.Name .. " to toggle)",
            "Fish: " .. rarityTxt,
            "Catch bar: " .. barTxt,
            "Hits fired: " .. hitCount,
            "Next cast in: " .. nextTxt,
            "Auto-sell: " .. (sellEnabled and ("on, next bag check in " .. sellEtaTxt .. ", last count " .. bagTxt) or "off"),
            "Lake roam: " .. (roamEnabled and ("on, next in " .. roamEtaTxt) or "off"),
            "Cast: " .. castMode .. "  |  Pond: " .. pondMode .. " / " .. pondTxt,
            "Fishing UI: " .. (g and "found" or "not loaded yet"),
        }
        if checkOpen then
            lines[#lines + 1] = "<font color='#ffb8b8'>Fishing Check is open: answer it yourself</font>"
        end
        if bagFullAt and os.clock() - bagFullAt < 180 then
            lines[#lines + 1] = "<font color='#ffd27a'>Bag-full text seen: selling at the next chance</font>"
        end
        if castMsg ~= "" then lines[#lines + 1] = castMsg end
        if sellMsg ~= "" then lines[#lines + 1] = sellMsg end
        if roamMsg ~= "" then lines[#lines + 1] = roamMsg end
        infoLbl.Text = table.concat(lines, "\n")

        checkLbl.Text = "Check window: " .. (checkOpen
            and "<font color='#ffb8b8'>OPEN (bot paused)</font>" or "not showing")
        testLbl.Text = testMsg ~= "" and testMsg or "-"
        refreshAll()
        task.wait(0.2)
    end
end)

---------------------------------------------------------------- keys + pond capture
track(UIS.InputBegan:Connect(function(input, processed)
    if listening and input.UserInputType == Enum.UserInputType.Keyboard then
        if input.KeyCode ~= Enum.KeyCode.Escape then
            binds[listening] = input.KeyCode
        end
        listening = nil
        refreshAll()
        return
    end
    if settingPond and input.UserInputType == Enum.UserInputType.MouseButton1 and not processed then
        PondSaved = UIS:GetMouseLocation()
        learnedWorld = nil
        pcall(function() learnedWorld = Player:GetMouse().Hit.Position end)
        pondMode = "Saved"
        settingPond = false
        refreshAll()
        return
    end
    if processed then return end
    if input.KeyCode == binds.toggle then
        toggleRunning()
    elseif input.KeyCode == binds.hide and uiReady then
        holder.Visible = not holder.Visible
    end
end))

---------------------------------------------------------------- intro
local INTRO_TIME = 5

local function playIntro(done)
    local overlay = Instance.new("Frame")
    overlay.Size = UDim2.fromScale(1, 1)
    overlay.BackgroundColor3 = Color3.new(0, 0, 0)
    overlay.BackgroundTransparency = 1
    overlay.BorderSizePixel = 0
    overlay.ZIndex = 50
    overlay.Parent = gui

    local cam = workspace.CurrentCamera
    local vs = cam and cam.ViewportSize or Vector2.new(1280, 720)
    local W = math.floor(math.clamp(vs.X * 0.5, 320, 1100) + 0.5)
    local H = math.floor(W * 188 / 960 + 0.5)
    local cx, cy = math.floor(vs.X / 2), math.floor(vs.Y / 2)
    local items = {}

    if titleAsset then
        local N = 96                       -- 96 slices of 10 source pixels each
        local sw = W / N
        local drawW = (sw == math.floor(sw)) and sw or (sw + 1)
        for i = 0, N - 1 do
            local sl = Instance.new("ImageLabel")
            sl.BackgroundTransparency = 1
            sl.BorderSizePixel = 0
            sl.Image = titleAsset
            sl.ImageRectOffset = Vector2.new(i * 10, 0)
            sl.ImageRectSize = Vector2.new(10, 188)
            sl.Size = UDim2.fromOffset(drawW, H)
            sl.ImageTransparency = 1
            sl.ZIndex = 51
            sl.Parent = overlay
            items[#items + 1] = {
                obj = sl, x = math.floor(-W / 2 + i * sw + 0.5), base = -math.floor(H / 2),
                phase = i, img = true,
            }
        end
    else
        local text = "Fishing Helper"
        local font = Enum.Font.GothamBold
        pcall(function() font = Enum.Font.Fondamento end)
        local cw = W / #text
        for i = 1, #text do
            local l = Instance.new("TextLabel")
            l.BackgroundTransparency = 1
            l.Text = text:sub(i, i)
            l.Font = font
            l.TextSize = math.floor(H * 0.8)
            l.TextColor3 = Color3.new(1, 1, 1)
            l.TextStrokeColor3 = Color3.fromRGB(70, 70, 70)
            l.TextStrokeTransparency = 1
            l.TextTransparency = 1
            l.Size = UDim2.fromOffset(cw, H)
            l.ZIndex = 51
            l.Parent = overlay
            items[#items + 1] = { obj = l, x = math.floor(-W / 2 + (i - 1) * cw + 0.5), base = -math.floor(H / 2), phase = i * 4, img = false }
        end
    end

    local t0 = os.clock()
    local conn
    conn = RunService.RenderStepped:Connect(function()
        local t = os.clock() - t0
        if t >= INTRO_TIME then
            conn:Disconnect()
            overlay:Destroy()
            done()
            return
        end
        local alpha
        if t < 0.6 then
            alpha = t / 0.6
        elseif t > INTRO_TIME - 0.9 then
            alpha = (INTRO_TIME - t) / 0.9
        else
            alpha = 1
        end
        local amp = H * 0.04
        overlay.BackgroundTransparency = 1 - 0.25 * alpha
        for _, it in ipairs(items) do
            local dy = math.floor(math.sin(t * 3.2 + it.phase * 0.09) * amp + 0.5)
            it.obj.Position = UDim2.fromOffset(cx + it.x, cy + it.base + dy)
            if it.img then
                it.obj.ImageTransparency = 1 - alpha
            else
                it.obj.TextTransparency = 1 - alpha
                it.obj.TextStrokeTransparency = 1 - alpha
            end
        end
    end)
    track(conn)
end

---------------------------------------------------------------- unload
if getgenv then
    getgenv().__FishHelperCleanup = function()
        pcall(Persist.save, true)
        Running = false
        runId = runId + 1
        for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
        gui:Destroy()
        getgenv().__FishHelperCleanup = nil
        print("[FishHelper] unloaded")
    end
end

task.spawn(function()
    while gui.Parent do
        task.wait(2)
        Persist.save()
    end
end)

showPage("Home")
refreshAll()
applyTheme()
playIntro(function()
    holder.Visible = true
    uiReady = true
end)
print("[FishHelper] GUI built. Open Fishing > Learn cast, cast once, try Test > Test cast, then Start.")
