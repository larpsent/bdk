--!nocheck
-- Bed Duels suite on Rayfield Gen2: Killaura, Projectile aim, Bed breaker.
-- Game calls come from the user's decompiles of BuildClient, RangedClient and AdminClient plus the Building dump.
--   Killaura:   Swing:FireServer(); Attack:FireServer(victim, Building.beat(prev, cooldown, now, dt))
--               victim filter copied from BuildClient.findVictim (aimOff vs rad(Combat.TrackingAngle))
--               reach rule: Combat.Reach normally, Reach + CursorReachBonus when the cursor is on the target
--   ProjAim:    wraps AimKit.cursor, which RangedClient.aimPoints() calls
--   BedBreaker: opens a line of sight with HitBlock:FireServer(slot, cell), then HitBed:FireServer(slot, bed)
-- Config is saved to a JSON file, and the script re-queues itself with queue_on_teleport.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local LocalPlayer = Players.LocalPlayer

local env = (getgenv and getgenv()) or _G
local LOBBY_PLACE_ID = 125774468852309 -- from AdminClient: any other PlaceId is the match place

-- Persistence: saved config and queue_on_teleport ---------------------------------------------------------------------
local Persist = {
    ConfigFile = "BedDuelsSuite.json",
    SourceFile = "BedDuelsSuite.lua", -- save this script in the executor's workspace folder under this name
    SourceUrl = "https://raw.githubusercontent.com/h4llstar/bdK/refs/heads/main/bdK.lua",                  -- or a raw URL to the script; takes priority over SourceFile. UNSET.
    AutoQueue = true,
    Saved = nil,
}

if isfile and readfile and isfile(Persist.ConfigFile) then
    local ok, decoded = pcall(function() return HttpService:JSONDecode(readfile(Persist.ConfigFile)) end)
    if ok and type(decoded) == "table" then
        Persist.Saved = decoded
        if type(decoded.Persist) == "table" and type(decoded.Persist.AutoQueue) == "boolean" then
            Persist.AutoQueue = decoded.Persist.AutoQueue
        end
    else
        warn("[Suite] saved config could not be read, using defaults")
    end
end

local queueFn = queue_on_teleport or queueonteleport
    or (syn and syn.queue_on_teleport) or (fluxus and fluxus.queue_on_teleport)
local queued = false

local function queueReload()
    if queued or not Persist.AutoQueue then return end
    if not queueFn then warn("[Suite] queue_on_teleport is not available in this executor") return end
    local loader
    if Persist.SourceUrl then
        loader = ("loadstring(game:HttpGet(%q))()"):format(Persist.SourceUrl)
    elseif isfile and readfile and isfile(Persist.SourceFile) then
        loader = ("loadstring(readfile(%q))()"):format(Persist.SourceFile)
    else
        warn("[Suite] nothing to queue: save the script as '" .. Persist.SourceFile .. "' in the workspace folder, or set Persist.SourceUrl")
        return
    end
    local code = "local ok, err = pcall(function() " .. loader .. " end) if not ok then warn('[Suite] reload failed:', err) end"
    local ok, err = pcall(queueFn, code)
    if ok then
        queued = true
        print("[Suite] reload queued for the next teleport")
    else
        warn("[Suite] queue_on_teleport failed:", err)
    end
end
queueReload()
LocalPlayer.OnTeleport:Connect(function(state)
    if state == Enum.TeleportState.Started then queueReload() end
end)

-- The lobby place may not have the Building module (AdminClient only requires it in the match place),
-- so in the lobby the script only queues itself and stops here.
if game.PlaceId == LOBBY_PLACE_ID then
    print("[Suite] lobby place: nothing loaded except the teleport queue")
    return
end

-- Re-execution guard: stop every previous instance, including the earlier standalone scripts.
for _, key in ipairs({ "__BedDuelsSuite", "__BedDuelsKillaura", "__BedDuelsProjAim", "__BedDuelsBedBreaker" }) do
    if type(env[key]) == "function" then pcall(env[key]) end
end

local Building = require(ReplicatedStorage:WaitForChild("Building"))
local InventorySync = require(ReplicatedStorage:WaitForChild("InventorySync"))
local AimKit = require(ReplicatedStorage:WaitForChild("AimKit"))
local Projectiles = require(ReplicatedStorage:WaitForChild("Projectiles"))
local Combat = Building.Combat
local remotes = ReplicatedStorage:WaitForChild("Remotes")
local attackRemote, swingRemote = remotes:WaitForChild("Attack"), remotes:WaitForChild("Swing")
local hitBed, hitBlock = remotes:WaitForChild("HitBed"), remotes:WaitForChild("HitBlock")
local Bases = workspace:WaitForChild("Bases")
local BlocksFolder = workspace:WaitForChild("Blocks")
local buildInput = LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("BuildClient"):WaitForChild("BuildInput")
local poseOk, SwordPose = pcall(function() return require(ReplicatedStorage:WaitForChild("SwordPose", 5)) end)

-- Validate every dependency before doing anything.
for _, name in ipairs({ "beat", "bodyDistance", "canHit", "isMelee", "aimOff", "shotStats", "toCell", "canMine" }) do
    assert(type(Building[name]) == "function", "Building." .. name .. " missing")
end
for _, name in ipairs({ "Reach", "CursorReachBonus", "HitCooldown", "SwingCooldown", "TrackingAngle" }) do
    assert(type(Combat[name]) == "number", "Combat." .. name .. " missing")
end
assert(attackRemote:IsA("RemoteEvent") and swingRemote:IsA("RemoteEvent")
    and hitBed:IsA("RemoteEvent") and hitBlock:IsA("RemoteEvent"), "remote type mismatch")
assert(type(AimKit.cursor) == "function", "AimKit.cursor missing")
assert(type(Projectiles.arrow) == "function" and type(Projectiles.advance) == "function", "Projectiles.arrow/advance missing")
assert(type(Building.MINE_REACH) == "number" and type(InventorySync.listen) == "function", "mining dependencies missing")

local Config = {
    UIHideKey = Enum.KeyCode.RightShift,
    Killaura = {
        Enabled = false, Key = Enum.KeyCode.K,
        Reach = Combat.Reach,             -- bodyDistance units; the cursor-on-target bonus is applied automatically
        ReachMargin = 0.5,                -- studs kept below the server limit. A guess, not measured.
        LagMargin = true,                 -- widen the margin with ping and movement speed
        MaxLagMargin = 4,                 -- studs. A guess, not measured.
        AngleEnabled = true,
        Angle = Combat.TrackingAngle,     -- degrees around the cursor ray, default = the game's own 50
        SwingOnly = false,                -- only attack while the attack button is held
        TargetPlayers = true, TargetDummies = true, TargetBots = true,
        PlaySwingPose = true,
        Debug = true,                     -- prints a detail line for every server rejection
    },
    ProjAim = {
        Enabled = false, Key = Enum.KeyCode.L,
        AngleEnabled = true,
        Angle = 40,                       -- degrees between the cursor ray and the target
        MaxDistance = 250, AimHeight = 0.5, PredictVertical = false,
        Iterations = 3,
        AcceptMiss = 2.5,                 -- studs. UNCALIBRATED hit radius.
        MaxSteps = 90,
        TargetPlayers = true, TargetDummies = true, TargetBots = true,
        Debug = true,
    },
    BedBreaker = {
        Enabled = false, Key = Enum.KeyCode.J,
        Reach = Building.MINE_REACH,      -- the server flags block and bed hits beyond this (20)
        ReachMargin = 0.5,                -- studs kept below the server limit. A guess, not measured.
        LagMargin = true,
        MaxLagMargin = 4,
        SkipShielded = true,
        BreakCover = true,                -- open a line of sight to the bed before hitting it
    },
}

local connections, cleanups, refreshers = {}, {}, {}
local function track(conn) table.insert(connections, conn) return conn end
local function refreshUI() for _, fn in ipairs(refreshers) do fn() end end

-- Config saving. Saves every number and boolean in Config except 'Enabled'; hotkeys are not saved.
local function snapshot()
    local data = { Version = 1, Persist = { AutoQueue = Persist.AutoQueue } }
    for sectionName, values in pairs(Config) do
        if type(values) == "table" then
            local out = {}
            for k, v in pairs(values) do
                local t = type(v)
                if k ~= "Enabled" and (t == "boolean" or (t == "number" and v == v and math.abs(v) < math.huge)) then
                    out[k] = v
                end
            end
            data[sectionName] = out
        end
    end
    return data
end

function Persist.save(): boolean
    if not writefile then return false end
    local ok, err = pcall(function() writefile(Persist.ConfigFile, HttpService:JSONEncode(snapshot())) end)
    if not ok then warn("[Suite] config save failed:", err) end
    return ok
end

local saveToken = 0
function Persist.touch() -- debounced: saves 0.5 s after the last change
    saveToken += 1
    local mine = saveToken
    task.delay(0.5, function()
        if mine == saveToken then Persist.save() end
    end)
end

-- Apply saved values. A key is only applied if it exists in Config with the same type, so removed or renamed
-- settings in older files are ignored. Slider values are clamped into the slider range when the UI is built.
if type(Persist.Saved) == "table" then
    for sectionName, values in pairs(Config) do
        local src = type(values) == "table" and Persist.Saved[sectionName]
        if type(src) == "table" then
            for k, v in pairs(src) do
                local current = values[k]
                if k ~= "Enabled" and current ~= nil and type(v) == type(current)
                    and (type(v) ~= "number" or (v == v and math.abs(v) < math.huge)) then
                    values[k] = v
                end
            end
        end
    end
    print("[Suite] saved config loaded")
end

-- Shared helpers --------------------------------------------------------------------------------------------------
-- Same cursor ray the game's aim() produces: screen center in first person or on touch, mouse location otherwise.
local function aimRay(): Ray
    local camera = workspace.CurrentCamera
    local firstPerson = (camera.CFrame.Position - camera.Focus.Position).Magnitude < 1.5
    local touchOnly = UserInputService.TouchEnabled and not UserInputService.MouseEnabled
    local point = (touchOnly or firstPerson) and (camera.ViewportSize / 2) or UserInputService:GetMouseLocation()
    return camera:ViewportPointToRay(point.X, point.Y)
end

local function aliveRoot(model: Instance): BasePart?
    local humanoid = model:FindFirstChildOfClass("Humanoid")
    local root = model:FindFirstChild("HumanoidRootPart")
    if humanoid and humanoid.Health > 0 and root and root:IsA("BasePart") then return root end
    return nil
end

local function collectTargets(opts): { Model }
    local result = {}
    local team = LocalPlayer.Team
    if opts.TargetPlayers then
        for _, player in ipairs(Players:GetPlayers()) do
            if player ~= LocalPlayer and player.Character and (not team or player.Team ~= team) then
                table.insert(result, player.Character)
            end
        end
    end
    if opts.TargetDummies then
        local dummies = workspace:FindFirstChild("Dummies")
        for _, m in ipairs(dummies and dummies:GetChildren() or {}) do
            if m:IsA("Model") then table.insert(result, m) end
        end
    end
    if opts.TargetBots then
        local bots = workspace:FindFirstChild("Bots")
        for _, m in ipairs(bots and bots:GetChildren() or {}) do
            if m:IsA("Model") and (not team or m:GetAttribute("Team") ~= team.Name) then table.insert(result, m) end
        end
    end
    return result
end

local function heldItemId(): string?
    local character = LocalPlayer.Character
    local held = character and character:FindFirstChild("HeldItem")
    local id = held and held:GetAttribute("ItemId")
    return type(id) == "string" and id or nil
end

local function matchAllowsCombat(): boolean
    local state = workspace:GetAttribute("MatchState")
    return state == nil or state == "Playing"
end

-- Extra studs to keep below the server's limit: relative speed times the time a request and the server's view of the
-- target can disagree (round trip plus ~0.1 s interpolation). UNCALIBRATED.
local function lagMargin(cfg, myRoot: BasePart, other: BasePart?): number
    if not cfg.LagMargin then return 0 end
    local ping = math.min(LocalPlayer:GetNetworkPing(), 0.5)
    local mv = myRoot.AssemblyLinearVelocity
    local mine = Vector3.new(mv.X, 0, mv.Z).Magnitude
    local theirs = 0
    if other then
        local v = other.AssemblyLinearVelocity
        theirs = Vector3.new(v.X, 0, v.Z).Magnitude
    end
    return math.min((mine + theirs) * (2 * ping + 0.1), cfg.MaxLagMargin)
end

-- Killaura ----------------------------------------------------------------------------------------------------------
local beats = setmetatable({}, { __mode = "k" })
local sent = setmetatable({}, { __mode = "k" })
local lastSwing, attacks, rejects = 0, 0, 0

-- BuildClient writes the held state of the attack button to BuildInput.Using every frame (ignores clicks on UI).
local function isSwinging(): boolean
    local using = buildInput:GetAttribute("Using")
    if using == nil then
        return UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1)
    end
    return using == true
end

local function killauraStep(dt: number)
    local K = Config.Killaura
    if not K.Enabled then return end
    local character = LocalPlayer.Character
    local myRoot = character and character:FindFirstChild("HumanoidRootPart")
    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    if not (myRoot and humanoid) or humanoid.Health <= 0 or character:GetAttribute("Ethereal") then return end
    if not matchAllowsCombat() then return end

    local id = heldItemId()
    local tool = id and Building.Tools[id]
    if not tool or not Building.isMelee(tool) then return end
    if K.SwingOnly and not isSwinging() then return end

    local now = os.clock()
    if now - lastSwing < Combat.SwingCooldown then return end

    local hitCooldown = tool.hitCooldown or Combat.HitCooldown
    local hardCap = Combat.Reach + Combat.CursorReachBonus      -- the limit the server flags at (shown as 11.8)
    local baseReach = math.min(K.Reach, Combat.Reach)           -- normal reach when the cursor is not on the target
    local ray = aimRay()
    local angleLimit = K.AngleEnabled and math.rad(K.Angle) or math.huge

    local victim, victimOff, victimDist, bestScore = nil, 0, 0, math.huge
    for _, model in ipairs(collectTargets(K)) do
        local root = aliveRoot(model)
        if root and not model:GetAttribute("Ethereal") and (beats[model] or 0) + hitCooldown - now <= 0 then
            local distance = Building.bodyDistance(myRoot.Position, root.Position)
            local lag = lagMargin(K, myRoot, root)
            if distance <= hardCap - lag then
                local off = Building.aimOff(ray.Origin, ray.Direction, root.Position)
                -- the game's rule: aimOff == 0 (cursor on the target) allows the full cap, otherwise the base reach
                local limit = (off == 0) and (hardCap - K.ReachMargin) or (baseReach - K.ReachMargin)
                if distance <= limit - lag and (off == 0 or off < angleLimit) then
                    local score = K.AngleEnabled and (off * 100 + distance) or distance -- the game's own ordering
                    if score < bestScore and Building.canHit(myRoot.Position, root.Position) then
                        victim, victimOff, victimDist, bestScore = model, off, distance, score
                    end
                end
            end
        end
    end
    if not victim then return end

    lastSwing = Building.beat(lastSwing, Combat.SwingCooldown, now, dt)
    if K.PlaySwingPose and poseOk and SwordPose and SwordPose.swing then pcall(SwordPose.swing, character) end
    swingRemote:FireServer()

    local previous = sent[victim]
    beats[victim] = Building.beat(beats[victim] or 0, hitCooldown, now, dt)
    sent[victim] = { dist = victimDist, aim = math.deg(victimOff), gap = previous and (now - previous.at) or -1, at = now }
    attacks += 1
    attackRemote:FireServer(victim, beats[victim])
end
track(RunService.RenderStepped:Connect(killauraStep))

track(attackRemote.OnClientEvent:Connect(function(instance, value)
    if typeof(instance) == "Instance" and beats[instance] == value then
        beats[instance] = nil
        rejects += 1
        if Config.Killaura.Debug then
            local s = sent[instance]
            print(("[Killaura] REJECT %s dist=%.2f aim=%.1f gap=%.3f | %d/%d rejected"):format(
                instance.Name, s and s.dist or -1, s and s.aim or -1, s and s.gap or -1, rejects, attacks))
        end
    end
end))

-- Projectile aim ----------------------------------------------------------------------------------------------------
local STEP = 1 / 45

local function solveLinearIntercept(origin: Vector3, pos: Vector3, vel: Vector3, speed: number): number?
    local d = pos - origin
    local a = vel:Dot(vel) - speed * speed
    local b = 2 * d:Dot(vel)
    local c = d:Dot(d)
    if math.abs(a) < 1e-6 then
        if b < 0 then return -c / b end
        return nil
    end
    local disc = b * b - 4 * a * c
    if disc < 0 then return nil end
    local sq = math.sqrt(disc)
    local best = nil
    for _, t in ipairs({ (-b - sq) / (2 * a), (-b + sq) / (2 * a) }) do
        if t > 0 and (not best or t < best) then best = t end
    end
    return best
end

local function simulate(origin: Vector3, direction: Vector3, stats, maxSteps: number): { Vector3 }
    local path = Projectiles.arrow(LocalPlayer, origin, direction * stats.speed, stats.gravity)
    local points = {}
    for i = 1, maxSteps do
        local result = Projectiles.advance(path, STEP)
        points[i] = path.pos
        if result then break end
    end
    return points
end

local function solveBow(from: Vector3, base: Vector3, vel: Vector3, stats): Vector3?
    local P = Config.ProjAim
    local aim, lastMiss = base, math.huge
    for round = 1, P.Iterations + 1 do
        local dir = (aim - from).Unit
        local points = simulate(from + dir * 1.5, dir, stats, P.MaxSteps)
        local bestMiss, bestVec = math.huge, Vector3.zero
        for i, p in ipairs(points) do
            local m = (base + vel * (i * STEP)) - p
            if m.Magnitude < bestMiss then bestMiss, bestVec = m.Magnitude, m end
        end
        lastMiss = bestMiss
        if round == P.Iterations + 1 or bestMiss < 0.3 then break end
        aim += bestVec
    end
    if lastMiss > P.AcceptMiss then return nil end
    return aim
end

local function computeAim(from: Vector3): Vector3?
    local P = Config.ProjAim
    local held = buildInput:GetAttribute("HeldId")
    if held ~= "Bow" and held ~= "Crossbow" then return nil end
    local character = LocalPlayer.Character
    if not character or character:GetAttribute("Ethereal") or not matchAllowsCombat() then return nil end

    local stats
    if held == "Bow" then
        local minC = Building.Ranged.Bow.minCharge / Building.Ranged.Bow.fullCharge
        stats = Building.shotStats("Bow", math.clamp(buildInput:GetAttribute("Draw") or 0, minC, 1))
    else
        stats = Building.shotStats("Crossbow", 1)
    end
    if type(stats) ~= "table" or type(stats.speed) ~= "number" or stats.speed <= 0 then return nil end

    local ray = aimRay()
    local targetRoot, bestAngle = nil, math.huge
    for _, model in ipairs(collectTargets(P)) do
        local root = aliveRoot(model)
        if root and not model:GetAttribute("Ethereal") then
            local distance = (root.Position - from).Magnitude
            if distance <= P.MaxDistance and distance > 3 then
                local toTarget = root.Position - ray.Origin
                local angle = math.deg(math.acos(math.clamp(ray.Direction:Dot(toTarget.Unit), -1, 1)))
                if (not P.AngleEnabled or angle <= P.Angle) and angle < bestAngle then
                    targetRoot, bestAngle = root, angle
                end
            end
        end
    end
    if not targetRoot then return nil end

    local vel = targetRoot.AssemblyLinearVelocity
    if not P.PredictVertical then vel = Vector3.new(vel.X, 0, vel.Z) end
    local base = targetRoot.Position + Vector3.new(0, P.AimHeight, 0)

    if held == "Crossbow" then
        if stats.gravity ~= 0 then return nil end -- AimKit.lob would compensate drop; not handled
        local t = solveLinearIntercept(from, base, vel, stats.speed)
        return t and (base + vel * t) or nil
    end
    return solveBow(from, base, vel, stats)
end

local originalCursor = AimKit.cursor
local lastLog = 0
local function patchedCursor(...)
    local results = table.pack(originalCursor(...))
    local P = Config.ProjAim
    if not P.Enabled then return table.unpack(results, 1, results.n) end

    local held = buildInput:GetAttribute("HeldId")
    if held ~= "Bow" and held ~= "Crossbow" then return table.unpack(results, 1, results.n) end

    -- If the executor can tell which script is calling, only touch RangedClient's calls.
    if getcallingscript then
        local okc, caller = pcall(getcallingscript)
        if okc and typeof(caller) == "Instance" and caller.Name ~= "RangedClient" then
            return table.unpack(results, 1, results.n)
        end
    end

    local from = select(2, ...)
    if typeof(from) ~= "Vector3" then return table.unpack(results, 1, results.n) end

    local ok, aim = pcall(computeAim, from)
    if not ok then
        if P.Debug then warn("[ProjAim] error:", aim) end
        return table.unpack(results, 1, results.n)
    end
    if not aim then return table.unpack(results, 1, results.n) end

    if P.Debug and os.clock() - lastLog > 1 then
        lastLog = os.clock()
        print(("[ProjAim] aim moved by %.2f studs"):format((aim - results[1]).Magnitude))
    end
    results[1] = aim
    return table.unpack(results, 1, results.n)
end

local function setCursor(fn): boolean
    if pcall(function() AimKit.cursor = fn end) then return true end
    if setreadonly then
        pcall(setreadonly, AimKit, false)
        return pcall(function() AimKit.cursor = fn end)
    end
    return false
end
assert(setCursor(patchedCursor), "AimKit table is read-only and setreadonly is unavailable; a hookfunction version is needed")
table.insert(cleanups, function() setCursor(originalCursor) end)

-- Bed breaker -------------------------------------------------------------------------------------------------------
local items, alive = nil, true
InventorySync.listen(function(newItems) if alive then items = newItems end end)
table.insert(cleanups, function() alive = false end)

local lastHit, lastBedHealth = -10, setmetatable({}, { __mode = "k" })

local function heldMiningTool()
    local id = heldItemId()
    local tool = id and Building.Tools[id]
    if not tool or Building.isMelee(tool) or tool.ranged or tool.kind == "staff" or type(tool.swingCooldown) ~= "number" then return nil end
    if not items then return nil end
    for slot = 1, 9 do
        local item = items[slot]
        if item and item.id == id then return tool, slot end -- first match; identical duplicates are ambiguous
    end
    return nil
end

local function isEnemyBed(bed: Instance): boolean
    if not bed:IsA("Model") or not bed.Parent or bed.Parent.Parent ~= Bases then return false end
    local team = LocalPlayer.Team
    return not (team and team.Name == bed:GetAttribute("Team"))
end

local MAX_LAYERS = 6 -- how many stacked blocks to count along one ray

local losParams = RaycastParams.new()
losParams.FilterType = Enum.RaycastFilterType.Include
losParams.FilterDescendantsInstances = { workspace:WaitForChild("Map"), BlocksFolder } -- the bed (in Bases) is not listed, so rays pass through it

local function eyePosition(character: Model, root: BasePart): Vector3
    local head = character:FindFirstChild("Head")
    return head and head.Position or (root.Position + Vector3.new(0, 1.5, 0))
end

-- Centre and top-face point of every bed part, capped.
local function bedSamplePoints(bed: Model): { Vector3 }
    local points = {}
    for _, part in ipairs(bed:GetDescendants()) do
        if part:IsA("BasePart") and #points < 24 then
            table.insert(points, part.Position)
            table.insert(points, part.Position + part.CFrame.UpVector * (part.Size.Y / 2 - 0.05))
        end
    end
    return points
end

-- Blocks on the straight line eye -> point, nearest first. mapBlocked = true if unminable map geometry is in the way.
local function blockersBetween(from: Vector3, to: Vector3): ({ BasePart }, boolean)
    local blockers, seen = {}, {}
    local offset = to - from
    local remaining = offset.Magnitude
    if remaining < 0.05 then return blockers, false end
    local unit = offset / remaining
    local origin = from
    for _ = 1, MAX_LAYERS do
        local hit = workspace:Raycast(origin, unit * remaining, losParams)
        if not hit then break end
        local part = hit.Instance
        if seen[part] then break end
        seen[part] = true
        if not part:IsDescendantOf(BlocksFolder) then return blockers, true end
        table.insert(blockers, part)
        local step = hit.Distance + 0.05 -- start just inside the block so the next ray passes through it
        origin += unit * step
        remaining -= step
        if remaining <= 0.05 then break end
    end
    return blockers, false
end

-- "open"    -> some ray from the head reaches the bed with nothing in the way
-- "break"   -> returns the one block to hit (first block on the ray with the fewest blocks in the way)
-- "blocked" -> every ray is blocked by map geometry, or the first block is out of reach / not mineable
local function planOpening(bed: Model, eye: Vector3, root: BasePart, reach: number): (string, BasePart?, number)
    local bestPart, bestCount, bestDistance = nil, math.huge, math.huge
    for _, point in ipairs(bedSamplePoints(bed)) do
        local blockers, mapBlocked = blockersBetween(eye, point)
        if not mapBlocked then
            if #blockers == 0 then return "open", nil, 0 end
            local first = blockers[1]
            local hp = first:GetAttribute("Health")
            local distance = (first.Position - root.Position).Magnitude
            if distance <= reach
                and not first:GetAttribute("Predicted")
                and not (type(hp) == "number" and hp <= 0.01)
                and Building.canMine(first, LocalPlayer)
                and (#blockers < bestCount or (#blockers == bestCount and distance < bestDistance)) then
                bestPart, bestCount, bestDistance = first, #blockers, distance
            end
        end
    end
    if bestPart then return "break", bestPart, bestCount end
    return "blocked", nil, 0
end

local lastState = nil

local function bedStep()
    local B = Config.BedBreaker
    if not B.Enabled then return end
    local character = LocalPlayer.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")
    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    if not (root and humanoid) or humanoid.Health <= 0 or character:GetAttribute("Ethereal") then return end
    local tool, slot = heldMiningTool()
    if not tool then return end
    local now = os.clock()
    local cooldown = tool.swingCooldown
    if now - lastHit < cooldown then return end

    local reach = math.min(B.Reach, Building.MINE_REACH) - B.ReachMargin - lagMargin(B, root, nil)
    local bed, best = nil, math.huge
    for _, base in ipairs(Bases:GetChildren()) do
        local candidate = base:FindFirstChild("Bed")
        if candidate and isEnemyBed(candidate) then
            local shielded = (candidate:GetAttribute("Shield") or 0) > 0
                and workspace:GetServerTimeNow() < (candidate:GetAttribute("ShieldUntil") or 0)
            if not (B.SkipShielded and shielded) then
                local distance = (candidate:GetPivot().Position - root.Position).Magnitude
                if distance <= reach and distance < best then bed, best = candidate, distance end
            end
        end
    end
    if not bed then return end

    -- Same beat alignment as the game's updateMining, shared by block hits and bed hits.
    if now - lastHit < cooldown + 0.06 then now = lastHit + cooldown end

    if B.BreakCover then
        local state, part, layers = planOpening(bed, eyePosition(character, root), root, reach)
        if state ~= lastState then
            lastState = state
            print("[BedBreaker] bed access:", state)
        end
        if state == "break" and part then
            lastHit = now
            hitBlock:FireServer(slot, Building.toCell(part.Position))
            print(("[BedBreaker] opening: hit block, %d in the way"):format(layers))
            return
        end
        -- "open" falls through to the bed hit; "blocked" also hits the bed, as before
    end

    lastHit = now
    hitBed:FireServer(slot, bed)

    local health = bed:GetAttribute("Health")
    if health ~= lastBedHealth[bed] then
        lastBedHealth[bed] = health
        print("[BedBreaker] bed Health:", health, ("dist %.1f"):format(best))
    end
end
track(RunService.Heartbeat:Connect(bedStep))

-- UI: Rayfield Gen2 --------------------------------------------------------------------------------------------------
-- Props follow the Gen2 docs: lowercase keys, range = {min, max}, increment, value, suffix, callback.
local loaded, Rayfield = pcall(function() return loadstring(game:HttpGet("https://sirius.menu/gen2"))() end)
assert(loaded and type(Rayfield) == "table", "Rayfield Gen2 failed to load: " .. tostring(Rayfield))

local window = Rayfield:CreateWindow({
    name = "Bed Duels",
    subtitle = "Rayfield Gen2",
    sidebarLayout = true,
})
table.insert(cleanups, function() pcall(function() window:Unload() end) end)

local FALLBACK_ICON = 93364949241311 -- the icon id from the user's Gen2 example

local function makeTab(label: string)
    local ok, tab = pcall(function() return window:CreateTab({ name = label }) end)
    if ok and tab then return tab end
    return window:CreateTab({ name = label, icon = FALLBACK_ICON })
end

local function section(tab, label: string)
    pcall(function() tab:CreateSection({ name = label }) end) -- unverified for base Gen2, harmless if it fails
end

local function addToggle(tab, label: string, flag: string, get, set)
    local ok, handle = pcall(function()
        return tab:CreateToggle({
            name = label, value = get(), flag = flag, forgetState = true,
            callback = function(v) set(v) Persist.touch() end,
        })
    end)
    assert(ok, "CreateToggle failed for '" .. label .. "': " .. tostring(handle))
    table.insert(refreshers, function()
        pcall(function() handle:Set(get(), true) end) -- skipCallback = true; keeps the UI in sync with hotkeys
    end)
end

local function addSlider(tab, label: string, flag: string, min: number, max: number, step: number, suffix: string, get, set)
    set(math.clamp(get(), min, max)) -- a saved value outside the slider range must not break the UI
    local ok, handle = pcall(function()
        return tab:CreateSlider({
            name = label, range = { min, max }, increment = step, value = get(), suffix = suffix,
            flag = flag, forgetState = true,
            callback = function(v) set(v) Persist.touch() end,
        })
    end)
    assert(ok, "CreateSlider failed for '" .. label .. "': " .. tostring(handle))
end

local K, P, B = Config.Killaura, Config.ProjAim, Config.BedBreaker

local kTab = makeTab("Killaura")
section(kTab, "Killaura  [" .. K.Key.Name .. "]")
addToggle(kTab, "Enabled", "ka_enabled", function() return K.Enabled end, function(v) K.Enabled = v end)
addToggle(kTab, "Swing only", "ka_swingonly", function() return K.SwingOnly end, function(v) K.SwingOnly = v end)
addSlider(kTab, "Reach", "ka_reach", 1, Combat.Reach, 0.25, "", function() return K.Reach end, function(v) K.Reach = v end)
addSlider(kTab, "Safety margin", "ka_margin", 0, 3, 0.25, "studs", function() return K.ReachMargin end, function(v) K.ReachMargin = v end)
addToggle(kTab, "Lag margin", "ka_lag", function() return K.LagMargin end, function(v) K.LagMargin = v end)
addToggle(kTab, "Angle limit", "ka_angle_on", function() return K.AngleEnabled end, function(v) K.AngleEnabled = v end)
addSlider(kTab, "Angle", "ka_angle", 5, 180, 1, "°", function() return K.Angle end, function(v) K.Angle = v end)
addToggle(kTab, "Target players", "ka_players", function() return K.TargetPlayers end, function(v) K.TargetPlayers = v end)
addToggle(kTab, "Target dummies", "ka_dummies", function() return K.TargetDummies end, function(v) K.TargetDummies = v end)
addToggle(kTab, "Target bots", "ka_bots", function() return K.TargetBots end, function(v) K.TargetBots = v end)
addToggle(kTab, "Log rejections", "ka_debug", function() return K.Debug end, function(v) K.Debug = v end)

local pTab = makeTab("Projectile Aim")
section(pTab, "Projectile aim  [" .. P.Key.Name .. "]")
addToggle(pTab, "Enabled", "pa_enabled", function() return P.Enabled end, function(v) P.Enabled = v end)
addToggle(pTab, "Angle limit", "pa_angle_on", function() return P.AngleEnabled end, function(v) P.AngleEnabled = v end)
addSlider(pTab, "Angle", "pa_angle", 5, 180, 1, "°", function() return P.Angle end, function(v) P.Angle = v end)
addSlider(pTab, "Max distance", "pa_dist", 20, 400, 10, "studs", function() return P.MaxDistance end, function(v) P.MaxDistance = v end)
addSlider(pTab, "Aim height", "pa_height", -1, 2, 0.1, "studs", function() return P.AimHeight end, function(v) P.AimHeight = v end)
addToggle(pTab, "Predict vertical", "pa_vertical", function() return P.PredictVertical end, function(v) P.PredictVertical = v end)
addToggle(pTab, "Target players", "pa_players", function() return P.TargetPlayers end, function(v) P.TargetPlayers = v end)
addToggle(pTab, "Target dummies", "pa_dummies", function() return P.TargetDummies end, function(v) P.TargetDummies = v end)
addToggle(pTab, "Target bots", "pa_bots", function() return P.TargetBots end, function(v) P.TargetBots = v end)

local bTab = makeTab("Bed Breaker")
section(bTab, "Bed breaker  [" .. B.Key.Name .. "]")
addToggle(bTab, "Enabled", "bb_enabled", function() return B.Enabled end, function(v) B.Enabled = v end)
addSlider(bTab, "Reach", "bb_reach", 5, Building.MINE_REACH, 1, "studs", function() return B.Reach end, function(v) B.Reach = v end)
addSlider(bTab, "Safety margin", "bb_margin", 0, 3, 0.25, "studs", function() return B.ReachMargin end, function(v) B.ReachMargin = v end)
addToggle(bTab, "Lag margin", "bb_lag", function() return B.LagMargin end, function(v) B.LagMargin = v end)
addToggle(bTab, "Skip shielded beds", "bb_shield", function() return B.SkipShielded end, function(v) B.SkipShielded = v end)
addToggle(bTab, "Open line of sight first", "bb_cover", function() return B.BreakCover end, function(v) B.BreakCover = v end)

local sTab = makeTab("Settings")
section(sTab, "Config and reload")
addToggle(sTab, "Reload after teleport", "st_queue",
    function() return Persist.AutoQueue end,
    function(v) Persist.AutoQueue = v if v then queueReload() end end)
pcall(function()
    sTab:CreateButton({ name = "Save config now", callback = function()
        print("[Suite] config", Persist.save() and "saved to " .. Persist.ConfigFile or "NOT saved (no writefile?)")
    end })
    sTab:CreateButton({ name = "Delete saved config", callback = function()
        if delfile and isfile and isfile(Persist.ConfigFile) then delfile(Persist.ConfigFile) print("[Suite] saved config deleted") end
    end })
end)

-- Hotkeys (feature toggles, plus the window hide key)
track(UserInputService.InputBegan:Connect(function(io, processed)
    if processed then return end
    local key = io.KeyCode
    if key == Config.UIHideKey then
        pcall(function() window:ToggleHide() end)
    elseif key == K.Key then K.Enabled = not K.Enabled refreshUI() print("[Killaura]", K.Enabled and "ON" or "OFF")
    elseif key == P.Key then P.Enabled = not P.Enabled refreshUI() print("[ProjAim]", P.Enabled and "ON" or "OFF")
    elseif key == B.Key then B.Enabled = not B.Enabled refreshUI() print("[BedBreaker]", B.Enabled and "ON" or "OFF")
    end
end))

env.__BedDuelsSuite = function()
    for _, c in ipairs(connections) do pcall(function() c:Disconnect() end) end
    for _, fn in ipairs(cleanups) do pcall(fn) end
    env.__BedDuelsSuite = nil
end

print(("[Suite] loaded. reach %.2f (+%d aimed) | tracking angle %d | hide key %s"):format(
    Combat.Reach, Combat.CursorReachBonus, Combat.TrackingAngle, Config.UIHideKey.Name))
