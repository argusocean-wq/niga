--[[
=============================================================
  W1lteGameYT Hub  |  Best Rivals  |  v3
-------------------------------------------------------------
  Original: W1lteGameYT (aimbot skeleton only)
  Base build adds:
    * ESP  - box / skeleton / name / distance / health / tracer
    * Aimbot part select (Head / UpperTorso / LowerTorso / Root / Nearest)
    * Visible-only targeting (raycast line of sight)
    * Second pass re-acquire (auto swap to nearest visible hitbox)
    * Velocity prediction (lead the target)
    * Target lock memory (does not jitter between players)
    * P toggles the whole menu

  v2 optimization pass:
    1  shared bone pool (3 slots x 16 lines) instead of 23 objects/player
    2  every connection tracked, Unload really unloads, re-run is clean
    3  UI library cached on disk with a version tag + network fallback
    4  per-character part cache (no more FindFirstChild every frame)
    5  one reused RaycastParams instead of allocating per raycast
    6  hitbox list only (5 parts) instead of every BasePart
    7  two-stage target pick: screen distance first, <=3 raycasts after
    8  anti-spectate is event driven (5 Hz catch-up)
    9  render priority Camera-1 (same-frame mouse update)
    10 aim smoothing: deadzone + min step + frame-rate normalised
    11 prediction with gravity compensation while airborne
    12 three-point visibility check on the locked target
    13 0.3 s target switch guard (no flip-flopping between two people)
    14 off-screen boxes culled before any Drawing write
    +  R6 dead bone pair removed, tick() -> os.clock()
    +  config persists to disk, rejoin keeps your settings
    +  ESP visible check skips targets beyond a range gate

  v3 pass:
    A  aim point switchable: mouse cursor (default) / screen center
       - FOV, target pick, nearest-hitbox pick and the aim step all use
         the same aim point, so games that shoot at the cursor work
    B  second-stage lock (fine re-locate): after the coarse lock settles
       the hub re-rays the hitboxes, settles on the best visible part and
       re-aims with sharper smoothing
    C  wider lock-part list: Head / UpperTorso / LowerTorso / Torso /
       LeftArm / RightArm / LeftLeg / RightLeg / HumanoidRootPart / Nearest
       (R15 + R6 names both resolved, arm/leg falls back to the R6 name)
    D  fixes: anti-spectate no longer hides your own avatar while disabled,
       player/character connections and part cache are really released,
       ESP "Visible Only" no longer draws far targets through walls,
       Reset Settings also restores the in-memory config
=============================================================
]]

if not Drawing then
    return warn("[Hub] This executor has no Drawing API. Use a supported one.")
end

---------------------------------------------------------------
-- Services
---------------------------------------------------------------
local Players     = game:GetService("Players")
local RunService  = game:GetService("RunService")
local UIS         = game:GetService("UserInputService")
local Workspace   = game:GetService("Workspace")
local GuiService  = game:GetService("GuiService")

local LP = Players.LocalPlayer

local function cam()
    return Workspace.CurrentCamera
end

-- gravity is a constant for the whole session, read it once
local GRAVITY = 196.2
pcall(function()
    local g = Workspace.Gravity
    if type(g) == "number" and g > 0 then GRAVITY = g end
end)

---------------------------------------------------------------
-- Re-run guard: kill any previous instance of this hub first
---------------------------------------------------------------
if _G.__W1lteHub_Unload then
    pcall(_G.__W1lteHub_Unload)
end

---------------------------------------------------------------
-- Connection tracking (fix #2)
---------------------------------------------------------------
local Conns = {}

local function hook(sig, fn)
    if not sig or not sig.Connect then return nil end
    local c = sig:Connect(fn)
    Conns[#Conns + 1] = c
    return c
end

local function disconnectAll()
    for i = #Conns, 1, -1 do
        local c = Conns[i]
        if c and c.Disconnect then
            pcall(function() c:Disconnect() end)
        end
        Conns[i] = nil
    end
end

---------------------------------------------------------------
-- UI library: pinned version, disk cache, network fallback (fix #3)
---------------------------------------------------------------
local LIB_URL  = "https://raw.githubusercontent.com/dawid-scripts/UI-Libs/main/Vape.txt"
local LIB_TAG  = "--zaka-pinned-vape-v1"
local LIB_FILE = "zaka_hub_uilb_v1.lua"

local function hasFileApi()
    return type(readfile) == "function" and type(writefile) == "function"
end

local function tryBuild(src)
    if type(src) ~= "string" or #src < 64 then return nil end
    local ok, fn = pcall(loadstring, src)
    if not ok or type(fn) ~= "function" then return nil end
    local ok2, res = pcall(fn)
    if ok2 and type(res) == "table" then return res end
    return nil
end

local function loadUiLib()
    -- 1) cached copy on disk first: instant, and immune to upstream edits
    if hasFileApi() and type(isfile) == "function" then
        local ok, exists = pcall(isfile, LIB_FILE)
        if ok and exists then
            local ok2, data = pcall(readfile, LIB_FILE)
            if ok2 and type(data) == "string" and data:sub(1, #LIB_TAG) == LIB_TAG then
                local lib = tryBuild(data:sub(#LIB_TAG + 1))
                if lib then return lib, "cache" end
            end
        end
    end

    -- 2) network fetch, then freeze it to disk for next time
    local ok, src = pcall(function() return game:HttpGet(LIB_URL) end)
    if ok and type(src) == "string" then
        local lib = tryBuild(src)
        if lib then
            if hasFileApi() then
                pcall(writefile, LIB_FILE, LIB_TAG .. "\n" .. src)
            end
            return lib, "network"
        end
    end

    return nil, "fail"
end

local lib, libSource = loadUiLib()
if not lib then
    return warn("[Hub] UI library failed to load (no cache, network blocked).")
end

-- third argument = menu toggle key (P)
local win = lib:Window("W1lteGameYT Hub", Color3.fromRGB(44, 120, 224), Enum.KeyCode.P)

---------------------------------------------------------------
-- Config
---------------------------------------------------------------
local Cfg = {
    Esp = {
        Enabled = true,
        Box = true,
        Skeleton = true,
        Name = true,
        Distance = true,
        Health = true,
        Tracer = false,
        VisibleOnly = false,
        TeamCheck = false,
        MaxDistance = 1500,
        TextSize = 13,
        VisibleRange = 300,      -- beyond this, skip the visibility ray entirely
    },
    Aimbot = {
        Enabled = true,
        FOV = 120,
        Smoothing = 8,
        Delay = 0.07,
        Part = "Head",
        AimOrigin = "Mouse",     -- "Mouse" = cursor position, "Center" = screen center
        SecondLock = true,       -- v3: fine re-locate pass after the lock settles
        SecondLockDelay = 0.12,  -- s: run the fine pass after this long on target
        SecondLockRadius = 14,   -- px: run it earlier if the aim is already this close
        SecondLockGain = 2,      -- fine pass smoothing divisor (higher = snappier)
        VisibleOnly = true,
        TeamCheck = "FFA",
        Prediction = 0.12,
        SecondPass = true,
        FOVCircle = true,
        TargetLine = true,
        RayBudget = 3,           -- max raycasts per re-pick
        SwitchGuard = 0.3,       -- seconds before a lock may be dropped
        Deadzone = 1.5,          -- px; below this we stop nudging
        MinStep = 1,             -- px; minimum nudge per frame
        GravityComp = true,
        MaxCheckDistance = 2500, -- ignore targets further than this when picking
    },
    Privacy = {
        AntiSpectate = false,
    },
}

local function deepCopy(t)
    local out = {}
    for k, v in pairs(t) do
        if type(v) == "table" then
            out[k] = deepCopy(v)
        else
            out[k] = v
        end
    end
    return out
end

local CfgDefaults = deepCopy(Cfg)

local ColorEnemy  = Color3.fromRGB(255, 70, 70)
local ColorAlly   = Color3.fromRGB(80, 220, 120)
local ColorTracer = Color3.fromRGB(255, 255, 255)

---------------------------------------------------------------
-- Config persistence (small fix: settings survive a rejoin)
---------------------------------------------------------------
local CFG_FILE = "zaka_hub_cfg.json"
local HttpService = nil
pcall(function() HttpService = game:GetService("HttpService") end)

local CfgDirty = false
local LastSave = 0

local function markDirty()
    CfgDirty = true
end

-- only overwrite keys that already exist and keep the same type,
-- so a corrupted / hand-edited file can never break the script
local function mergeCfg(dst, src)
    if type(src) ~= "table" then return end
    for k, v in pairs(src) do
        local cur = dst[k]
        if type(cur) == "table" and type(v) == "table" then
            mergeCfg(cur, v)
        elseif cur ~= nil and type(cur) == type(v) then
            if type(v) == "number" then
                if v == v and v ~= math.huge and v ~= -math.huge then
                    dst[k] = v
                end
            else
                dst[k] = v
            end
        end
    end
end

local function saveCfg()
    if not HttpService or not hasFileApi() then return end
    pcall(function()
        writefile(CFG_FILE, HttpService:JSONEncode(Cfg))
    end)
end

local function loadCfg()
    if not HttpService or not hasFileApi() or type(isfile) ~= "function" then return end
    pcall(function()
        if not isfile(CFG_FILE) then return end
        local raw = readfile(CFG_FILE)
        if type(raw) ~= "string" or #raw < 2 then return end
        local data = HttpService:JSONDecode(raw)
        mergeCfg(Cfg, data)
    end)
end

loadCfg()

---------------------------------------------------------------
-- Helpers
---------------------------------------------------------------
local insetY = 0
pcall(function()
    local a = GuiService:GetGuiInset()
    if a then insetY = a.Y end
end)

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function getMouse()
    local m = UIS:GetMouseLocation()
    return Vector2.new(m.X, m.Y - insetY)
end

-- camera is fetched once per frame and handed down (fix: no repeated lookups)
local FrameCam = nil

local function w2s(pos)
    local c = FrameCam or cam()
    if not c then return Vector2.new(0, 0), false end
    local sp, onScreen = c:WorldToViewportPoint(pos)
    return Vector2.new(sp.X, sp.Y), (onScreen and sp.Z > 0)
end

-- v3: the point the aimbot measures from / moves toward.
-- "Mouse"   -> the real cursor position (games whose crosshair is the cursor)
-- "Center"  -> viewport center (games that lock the cursor and shoot center)
local function getAimOrigin()
    if Cfg.Aimbot.AimOrigin == "Center" then
        local c = FrameCam or cam()
        local vp = (c and c.ViewportSize) or Vector2.new(1920, 1080)
        return Vector2.new(vp.X * 0.5, vp.Y * 0.5)
    end
    return getMouse()
end

---------------------------------------------------------------
-- Part cache (fix #4)
---------------------------------------------------------------
local CharParts = {}   -- [char] = { char, parts{}, head, root, hum, rig }
local CharDirty = {}   -- [char] = true  -> rebuild on next use

local function indexChar(char)
    local t = {
        char  = char,
        parts = {},
        hum   = char:FindFirstChildOfClass("Humanoid"),
        head  = char:FindFirstChild("Head"),
        root  = char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso"),
    }
    t.rig = char:FindFirstChild("UpperTorso") and "R15" or "R6"

    for _, p in ipairs(char:GetChildren()) do
        if p:IsA("BasePart") then
            t.parts[p.Name] = p
        end
    end

    CharParts[char] = t
    CharDirty[char] = nil
    return t
end

local function getCharParts(char)
    if not char then return nil end
    if CharDirty[char] then
        return indexChar(char)
    end
    local t = CharParts[char]
    if t and t.char == char then
        return t
    end
    return indexChar(char)
end

local CharConns = {}

local function dropChar(char)
    if not char then return end
    CharParts[char] = nil
    CharDirty[char] = nil
    local list = CharConns[char]
    if list then
        for i = 1, #list do
            local c = list[i]
            if c then pcall(function() c:Disconnect() end) end
        end
    end
    CharConns[char] = nil
end

local function watchChar(char)
    if not char or CharParts[char] then return end
    indexChar(char)
    local list = {}
    CharConns[char] = list

    -- accessories / tools add parts lazily; rebuild once when that happens
    local c1 = hook(char.ChildAdded, function()
        CharDirty[char] = true
    end)
    local c2 = hook(char.ChildRemoved, function()
        CharDirty[char] = true
    end)
    if c1 then list[#list + 1] = c1 end
    if c2 then list[#list + 1] = c2 end
end

---------------------------------------------------------------
-- Raycast: one shared params object (fix #5)
---------------------------------------------------------------
local RAY_EXCLUDE = Enum.RaycastFilterType.Exclude or Enum.RaycastFilterType.Blacklist

local RayParams = RaycastParams.new()
RayParams.FilterType = RAY_EXCLUDE
RayParams.IgnoreWater = true

local FilterBuf = { nil, nil }

-- single point visibility test
local function canSee(cp, worldPos)
    local c = FrameCam or cam()
    if not c or not cp then return false end
    local char = cp.char

    FilterBuf[1] = char
    FilterBuf[2] = LP.Character or nil
    RayParams.FilterDescendantsInstances = FilterBuf

    local origin = c.CFrame.Position
    local res = Workspace:Raycast(origin, worldPos - origin, RayParams)
    if not res then return true end
    if res.Instance and char and res.Instance:IsDescendantOf(char) then
        return true
    end
    return false
end

-- three point test, only used on the locked target
local function canSeeBody(cp, mainPart)
    if not cp then return false end
    if mainPart and canSee(cp, mainPart.Position) then return true end
    local head = cp.parts.Head
    if head and canSee(cp, head.Position) then return true end
    local root = cp.root
    if root and canSee(cp, root.Position) then return true end
    return false
end

local function isEnemy(plr)
    if not plr or plr == LP then return false end
    local mode = Cfg.Aimbot.TeamCheck
    if mode == "FFA" then return true end
    if LP.Team and plr.Team then return plr.Team ~= LP.Team end
    return true
end

local function espColor(plr)
    if Cfg.Esp.TeamCheck and LP.Team and plr.Team and plr.Team == LP.Team then
        return ColorAlly
    end
    return ColorEnemy
end

---------------------------------------------------------------
-- Drawing helpers
---------------------------------------------------------------
local function mk(class, props)
    local ok, obj = pcall(function()
        return Drawing.new(class)
    end)
    if not ok or not obj then return nil end
    if props then
        for k, v in pairs(props) do
            pcall(function() obj[k] = v end)
        end
    end
    return obj
end

local SKEL_R15 = {
    { "Head", "UpperTorso" },
    { "UpperTorso", "LowerTorso" },
    { "UpperTorso", "LeftUpperArm" },
    { "LeftUpperArm", "LeftLowerArm" },
    { "LeftLowerArm", "LeftHand" },
    { "UpperTorso", "RightUpperArm" },
    { "RightUpperArm", "RightLowerArm" },
    { "RightLowerArm", "RightHand" },
    { "LowerTorso", "LeftUpperLeg" },
    { "LeftUpperLeg", "LeftLowerLeg" },
    { "LeftLowerLeg", "LeftFoot" },
    { "LowerTorso", "RightUpperLeg" },
    { "RightUpperLeg", "RightLowerLeg" },
    { "RightLowerLeg", "RightFoot" },
}

-- R6: the old build carried a dead { "Left Arm", "Left Arm" } pair, removed
local SKEL_R6 = {
    { "Head", "Torso" },
    { "Torso", "Left Arm" },
    { "Torso", "Right Arm" },
    { "Torso", "Left Leg" },
    { "Torso", "Right Leg" },
}

local HITBOX_R15 = { "Head", "UpperTorso", "LowerTorso", "HumanoidRootPart" }
local HITBOX_R6  = { "Head", "Torso", "HumanoidRootPart" }

---------------------------------------------------------------
-- Shared bone pool (fix #1)
-- 3 slots x 16 lines = 48 objects total, no matter how many players.
-- The three closest on-screen targets get the slots, everyone else
-- just draws a box.
---------------------------------------------------------------
local BONE_SLOTS = 3
local MAX_BONES  = 16

local BoneSlots = {}

for i = 1, BONE_SLOTS do
    local lines = {}
    for j = 1, MAX_BONES do
        lines[j] = mk("Line", { Thickness = 1, Transparency = 1, Visible = false })
    end
    BoneSlots[i] = { lines = lines }
end

local function resetBoneSlots()
    for i = 1, BONE_SLOTS do
        local lines = BoneSlots[i].lines
        for j = 1, MAX_BONES do
            local l = lines[j]
            if l then l.Visible = false end
        end
    end
end

---------------------------------------------------------------
-- Per-player drawing set (box is always there, the rest is lazy)
---------------------------------------------------------------
local SET_KEYS = { "box", "box2", "name", "dist", "hpBg", "hp", "tracer" }

local LAZY_SPEC = {
    name   = { "Text",   { Size = 13, Center = true, Outline = true, Transparency = 1, Visible = false } },
    dist   = { "Text",   { Size = 12, Center = true, Outline = true, Transparency = 1, Visible = false } },
    hpBg   = { "Square", { Thickness = 0, Filled = true, Transparency = 0.4, Visible = false } },
    hp     = { "Square", { Thickness = 0, Filled = true, Transparency = 0.1, Visible = false } },
    tracer = { "Line",   { Thickness = 1, Transparency = 0.8, Visible = false } },
}

local function ensure(d, key)
    local o = d[key]
    if o then return o end
    local spec = LAZY_SPEC[key]
    if not spec then return nil end
    o = mk(spec[1], spec[2])
    d[key] = o
    return o
end

local function createSet()
    local d = {}
    d.box  = mk("Square", { Thickness = 1, Filled = false, Transparency = 1, Visible = false })
    d.box2 = mk("Square", { Thickness = 1, Filled = false, Transparency = 0.5, Visible = false })
    return d
end

local function hideSet(d)
    for i = 1, #SET_KEYS do
        local o = d[SET_KEYS[i]]
        if o then o.Visible = false end
    end
end

local function destroySet(d)
    for i = 1, #SET_KEYS do
        local o = d[SET_KEYS[i]]
        if o then pcall(function() o:Remove() end) end
    end
    d.box = nil
    d.box2 = nil
end

local Sets = {}

local function getSet(plr)
    local d = Sets[plr]
    if not d then
        d = createSet()
        Sets[plr] = d
    end
    return d
end

local SeenStamp = {}
local Stamp = 0

---------------------------------------------------------------
-- ESP draw (takes the cached character, camera and bone slot)
---------------------------------------------------------------
local function drawPlayer(plr, d, cp, dist, c, boneSlot)
    local char = cp.char
    local hum = cp.hum

    if not char or not hum or hum.Health <= 0 then
        hideSet(d)
        return false
    end

    local root, head = cp.root, cp.head
    if not root or not head then
        hideSet(d)
        return false
    end

    -- range gate on the visibility ray: visible-only means far targets
    -- are NOT drawn (they used to slip through and draw through walls)
    if Cfg.Esp.VisibleOnly then
        if dist > Cfg.Esp.VisibleRange or not canSeeBody(cp, head) then
            hideSet(d)
            return false
        end
    end

    local col = espColor(plr)

    local topPos = head.Position + Vector3.new(0, head.Size.Y * 0.5, 0)
    local botPos = root.Position - Vector3.new(0, 2.9, 0)
    local top, onTop = w2s(topPos)
    local bot, onBot = w2s(botPos)
    if not onTop or not onBot then
        hideSet(d)
        return false
    end

    local h = bot.Y - top.Y
    if h <= 3 then
        hideSet(d)
        return false
    end
    local w = h * 0.52
    local cx = (top.X + bot.X) * 0.5
    local x = cx - w * 0.5
    local y = top.Y

    -- off-screen cull before touching any Drawing property (fix #14)
    local vp = c.ViewportSize
    if (x + w) < -50 or x > (vp.X + 50) or (y + h) < -50 or y > (vp.Y + 50) then
        hideSet(d)
        return false
    end

    -- box
    if Cfg.Esp.Box then
        if d.box2 then
            d.box2.Color = Color3.fromRGB(0, 0, 0)
            d.box2.Position = Vector2.new(x - 1, y - 1)
            d.box2.Size = Vector2.new(w + 2, h + 2)
            d.box2.Visible = true
        end
        if d.box then
            d.box.Color = col
            d.box.Position = Vector2.new(x, y)
            d.box.Size = Vector2.new(w, h)
            d.box.Visible = true
        end
    else
        if d.box then d.box.Visible = false end
        if d.box2 then d.box2.Visible = false end
    end

    -- health bar
    if Cfg.Esp.Health then
        local frac = clamp(hum.Health / math.max(hum.MaxHealth, 1), 0, 1)
        local bx = x - 6
        local bg = ensure(d, "hpBg")
        if bg then
            bg.Color = Color3.fromRGB(0, 0, 0)
            bg.Position = Vector2.new(bx, y)
            bg.Size = Vector2.new(3, h)
            bg.Visible = true
        end
        local hp = ensure(d, "hp")
        if hp then
            hp.Color = Color3.fromRGB(255 * (1 - frac), 255 * frac, 40)
            hp.Position = Vector2.new(bx, y + h * (1 - frac))
            hp.Size = Vector2.new(3, math.max(h * frac, frac > 0 and 1 or 0))
            hp.Visible = true
        end
    else
        if d.hpBg then d.hpBg.Visible = false end
        if d.hp then d.hp.Visible = false end
    end

    -- name
    if Cfg.Esp.Name then
        local nm = ensure(d, "name")
        if nm then
            nm.Text = plr.Name
            nm.Size = Cfg.Esp.TextSize
            nm.Color = col
            nm.Position = Vector2.new(cx, y - Cfg.Esp.TextSize - 4)
            nm.Visible = true
        end
    elseif d.name then
        d.name.Visible = false
    end

    -- distance
    if Cfg.Esp.Distance then
        local dt = ensure(d, "dist")
        if dt then
            dt.Text = string.format("[%d m]", math.floor(dist))
            dt.Size = Cfg.Esp.TextSize - 2
            dt.Color = col
            dt.Position = Vector2.new(cx, y + h + 3)
            dt.Visible = true
        end
    elseif d.dist then
        d.dist.Visible = false
    end

    -- tracer
    if Cfg.Esp.Tracer then
        local tr = ensure(d, "tracer")
        if tr then
            tr.Color = ColorTracer
            tr.From = Vector2.new(vp.X * 0.5, vp.Y)
            tr.To = Vector2.new(cx, y + h)
            tr.Visible = true
        end
    elseif d.tracer then
        d.tracer.Visible = false
    end

    -- skeleton, drawn into the shared slot (nothing allocated per player)
    if boneSlot then
        local rig = (cp.rig == "R15") and SKEL_R15 or SKEL_R6
        local lines = boneSlot.lines
        local n = 0
        for i = 1, #rig do
            local pair = rig[i]
            local a = cp.parts[pair[1]]
            local b = cp.parts[pair[2]]
            if a and b then
                local p1, o1 = w2s(a.Position)
                local p2, o2 = w2s(b.Position)
                if o1 and o2 and n < MAX_BONES then
                    n = n + 1
                    local line = lines[n]
                    if line then
                        line.Color = col
                        line.From = p1
                        line.To = p2
                        line.Visible = true
                    end
                end
            end
        end
    end

    return true
end

---------------------------------------------------------------
-- Aimbot
---------------------------------------------------------------
local Aim = {
    Down = false,
    DownAt = 0,
    Locked = nil,
    LockedAt = 0,
    -- v3 second-stage lock state
    FineTarget = nil,
    FineAt = 0,
    Fine = false,
    FinePart = nil,
}

-- v3: every selectable part, with the names it may carry per rig
local PART_ALIAS = {
    Head             = { "Head" },
    UpperTorso       = { "UpperTorso" },
    LowerTorso       = { "LowerTorso" },
    Torso            = { "UpperTorso", "LowerTorso", "Torso" },
    LeftArm          = { "LeftUpperArm", "Left Arm" },
    RightArm         = { "RightUpperArm", "Right Arm" },
    LeftLeg          = { "LeftUpperLeg", "Left Leg" },
    RightLeg         = { "RightUpperLeg", "Right Leg" },
    HumanoidRootPart = { "HumanoidRootPart", "Torso" },
}

local function configuredPart(cp)
    local names = PART_ALIAS[Cfg.Aimbot.Part]
    if not names then return nil end
    for i = 1, #names do
        local p = cp.parts[names[i]]
        if p then return p end
    end
    return nil
end

-- only the real hitboxes are raycast (fix #6)
local function nearestVisiblePart(cp)
    local mp = getAimOrigin()
    local best, bestD = nil, math.huge
    local list = (cp.rig == "R15") and HITBOX_R15 or HITBOX_R6

    for i = 1, #list do
        local p = cp.parts[list[i]]
        if p then
            local sp, on = w2s(p.Position)
            if on then
                local dd = (sp - mp).Magnitude
                if dd < bestD and canSee(cp, p.Position) then
                    best, bestD = p, dd
                end
            end
        end
    end
    return best
end

local function aimPartOf(cp)
    if Cfg.Aimbot.Part == "Nearest" then
        return nearestVisiblePart(cp) or cp.parts.Head or cp.root
    end
    return configuredPart(cp) or cp.parts.Head or cp.root
end

-- prediction: velocity lead plus gravity drop while the target is airborne (fix #11)
local function predictPos(part, cp)
    local t = Cfg.Aimbot.Prediction
    if t <= 0 then return part.Position end

    local v = part.AssemblyLinearVelocity or part.Velocity
    if not v then return part.Position end

    local pos = part.Position + v * t

    if Cfg.Aimbot.GravityComp then
        local airborne
        if cp and cp.hum and cp.hum.FloorMaterial ~= nil then
            airborne = (cp.hum.FloorMaterial == Enum.Material.Air)
        else
            airborne = math.abs(v.Y) > 10
        end
        if airborne then
            pos = pos + Vector3.new(0, -0.5 * GRAVITY * t * t, 0)
        end
    end

    return pos
end

local function resolveAimPart(plr, allowSecond)
    local char = plr.Character
    if not char then return nil, nil end

    local cp = getCharParts(char)
    if not cp then return nil, nil end

    local part
    if Cfg.Aimbot.Part == "Nearest" and allowSecond then
        part = nearestVisiblePart(cp) or aimPartOf(cp)
    else
        part = aimPartOf(cp)
    end
    if not part then return nil, cp end

    -- second pass: locked part is blocked -> hop to the nearest visible hitbox
    if allowSecond and Cfg.Aimbot.SecondPass then
        if not canSee(cp, part.Position) then
            local alt = nearestVisiblePart(cp)
            if alt then part = alt end
        end
    end

    return part, cp
end

local function validTarget(plr)
    if not plr or not plr.Parent then return false end
    local char = plr.Character
    if not char then return false end
    local cp = getCharParts(char)
    if not cp or not cp.hum then return false end
    return cp.hum.Health > 0
end

local function inFov(plr, tolerance)
    local char = plr.Character
    if not char then return false end
    local cp = getCharParts(char)
    if not cp then return false end
    local part = aimPartOf(cp)
    if not part then return false end
    local sp, on = w2s(predictPos(part, cp))
    if not on then return false end
    return (sp - getAimOrigin()).Magnitude <= Cfg.Aimbot.FOV * (tolerance or 1)
end

-- two stage pick: cheap screen distance pass, then a few raycasts (fix #7)
local function pickTarget()
    local c = FrameCam or cam()
    if not c then return nil end
    local mp = getAimOrigin()
    local camPos = c.CFrame.Position

    local cand = {}

    local players = Players:GetPlayers()
    for i = 1, #players do
        local plr = players[i]
        if plr ~= LP and isEnemy(plr) and validTarget(plr) then
            local cp = getCharParts(plr.Character)
            if cp and cp.root then
                local dist = (cp.root.Position - camPos).Magnitude
                if dist <= Cfg.Aimbot.MaxCheckDistance then
                    local part = aimPartOf(cp)
                    if part then
                        local sp, on = w2s(predictPos(part, cp))
                        if on then
                            local d = (sp - mp).Magnitude
                            if d < Cfg.Aimbot.FOV then
                                cand[#cand + 1] = { plr = plr, cp = cp, part = part, d = d }
                            end
                        end
                    end
                end
            end
        end
    end

    if #cand == 0 then return nil end

    table.sort(cand, function(a, b) return a.d < b.d end)

    if not Cfg.Aimbot.VisibleOnly then
        return cand[1].plr
    end

    -- candidates are checked with a single ray (cheap); the 3-point body
    -- check is reserved for holding a lock, see the main loop
    local budget = math.min(#cand, math.max(1, math.floor(Cfg.Aimbot.RayBudget)))
    for i = 1, budget do
        local e = cand[i]
        if canSee(e.cp, e.part.Position) then
            return e.plr
        end
    end

    return nil
end

-- v3 second-stage locate: once the coarse lock has settled, re-test the
-- hitboxes and settle on the best visible one (configured part first)
local function pickFinePart(cp)
    if not cp then return nil end
    local cfgPart = configuredPart(cp)
    if cfgPart and canSee(cp, cfgPart.Position) then
        return cfgPart
    end
    return nearestVisiblePart(cp) or cfgPart or cp.parts.Head or cp.root
end

local function resetFineLock()
    Aim.FineTarget = nil
    Aim.FineAt = 0
    Aim.Fine = false
    Aim.FinePart = nil
end

---------------------------------------------------------------
-- FOV circle / target line
---------------------------------------------------------------
local fovCircle = mk("Circle", {
    Thickness = 1,
    Filled = false,
    NumSides = 64,
    Color = Color3.fromRGB(255, 255, 255),
    Transparency = 0.6,
    Visible = false,
})

local lockLine = mk("Line", {
    Thickness = 1,
    Color = Color3.fromRGB(255, 60, 60),
    Transparency = 0.8,
    Visible = false,
})

---------------------------------------------------------------
-- Input (all tracked -> Unload really unloads)
---------------------------------------------------------------
hook(UIS.InputBegan, function(input, gpe)
    if gpe then return end
    if input.UserInputType == Enum.UserInputType.MouseButton2 then
        Aim.Down = true
        Aim.DownAt = os.clock()
    end
end)

hook(UIS.InputEnded, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton2 then
        Aim.Down = false
        Aim.Locked = nil
        resetFineLock()
    end
end)

hook(LP.CharacterRemoving, function()
    Aim.Locked = nil
    resetFineLock()
    FrameCam = nil
end)

---------------------------------------------------------------
-- Privacy / anti spectate (event driven, 5 Hz catch-up) (fix #8)
---------------------------------------------------------------
local OriginalTransparency = {}
local InvisWatched = {}

local function applyInvisChar(char)
    if not char then return end
    for _, d in ipairs(char:GetDescendants()) do
        local ok, isPart = pcall(function() return d:IsA("BasePart") end)
        local ok2, isDecal = pcall(function() return d:IsA("Decal") end)
        if (ok and isPart) or (ok2 and isDecal) then
            if OriginalTransparency[d] == nil then
                OriginalTransparency[d] = d.LocalTransparencyModifier
            end
            pcall(function() d.LocalTransparencyModifier = 1 end)
        end
    end
end

local function watchInvis(char)
    if not char or InvisWatched[char] then return end
    InvisWatched[char] = true
    if Cfg.Privacy.AntiSpectate then
        applyInvisChar(char)
    end
    hook(char.DescendantAdded, function(d)
        if not Cfg.Privacy.AntiSpectate then return end
        local ok, isPart = pcall(function() return d:IsA("BasePart") end)
        local ok2, isDecal = pcall(function() return d:IsA("Decal") end)
        if (ok and isPart) or (ok2 and isDecal) then
            if OriginalTransparency[d] == nil then
                OriginalTransparency[d] = d.LocalTransparencyModifier
            end
            pcall(function() d.LocalTransparencyModifier = 1 end)
        end
    end)
end

local function restoreInvis()
    for part, t in pairs(OriginalTransparency) do
        if part and part.Parent then
            pcall(function() part.LocalTransparencyModifier = t end)
        end
    end
    OriginalTransparency = {}
end

hook(LP.CharacterAdded, function(char)
    if Cfg.Privacy.AntiSpectate then
        watchInvis(char)
    end
end)

if LP.Character and Cfg.Privacy.AntiSpectate then
    watchInvis(LP.Character)
end

---------------------------------------------------------------
-- Player / character bookkeeping
---------------------------------------------------------------
local PlayerConns = {}
local PlayerLastChar = {}

local function watchPlayer(plr)
    if not plr or plr == LP then return end
    local list = PlayerConns[plr]
    if not list then
        list = {}
        PlayerConns[plr] = list
    end
    local c = hook(plr.CharacterAdded, function(char)
        local prev = PlayerLastChar[plr]
        if prev and prev ~= char then
            dropChar(prev)
        end
        PlayerLastChar[plr] = char
        watchChar(char)
        local d = Sets[plr]
        if d then hideSet(d) end
        if Aim.Locked == plr then
            Aim.Locked = nil
            resetFineLock()
        end
    end)
    if c then list[#list + 1] = c end

    if plr.Character then
        watchChar(plr.Character)
    end
end

hook(Players.PlayerAdded, function(plr)
    watchPlayer(plr)
end)

hook(Players.PlayerRemoving, function(plr)
    local d = Sets[plr]
    if d then
        destroySet(d)
        Sets[plr] = nil
    end

    local list = PlayerConns[plr]
    if list then
        for i = 1, #list do
            local c = list[i]
            if c then pcall(function() c:Disconnect() end) end
        end
    end
    PlayerConns[plr] = nil
    PlayerLastChar[plr] = nil

    dropChar(plr.Character)
    SeenStamp[plr] = nil

    if Aim.Locked == plr then
        Aim.Locked = nil
        resetFineLock()
    end
end)

-- prime the cache for whoever is already here
do
    local list = Players:GetPlayers()
    for i = 1, #list do
        if list[i] ~= LP then
            watchPlayer(list[i])
        end
    end
end

---------------------------------------------------------------
-- Main loop
---------------------------------------------------------------
local LastClock = os.clock()
local Frame = 0

local function onRender()
    Frame = Frame + 1

    local now = os.clock()
    local dt = now - LastClock
    LastClock = now
    if dt <= 0 or dt > 0.25 then
        dt = 1 / 60
    end

    FrameCam = cam()
    local c = FrameCam

    -- ESP
    if Cfg.Esp.Enabled and c then
        if Frame % 2 == 0 then
            local camPos = c.CFrame.Position
            local list = {}

            local players = Players:GetPlayers()
            for i = 1, #players do
                local plr = players[i]
                if plr ~= LP then
                    local char = plr.Character
                    if char then
                        local cp = getCharParts(char)
                        if cp and cp.root then
                            local dist = (cp.root.Position - camPos).Magnitude
                            if dist <= Cfg.Esp.MaxDistance then
                                list[#list + 1] = { plr = plr, cp = cp, dist = dist }
                            end
                        end
                    end
                end
            end

            -- closest targets first, they are the ones that get bone slots
            table.sort(list, function(a, b) return a.dist < b.dist end)

            resetBoneSlots()
            Stamp = Stamp + 1
            local slotIdx = 0

            for i = 1, #list do
                local e = list[i]
                local d = getSet(e.plr)
                SeenStamp[e.plr] = Stamp

                -- peek the next free slot; only claim it if the draw succeeds,
                -- so an invisible / dead target cannot eat a skeleton slot
                local slot = nil
                if Cfg.Esp.Skeleton and slotIdx < BONE_SLOTS then
                    slot = BoneSlots[slotIdx + 1]
                end

                if drawPlayer(e.plr, d, e.cp, e.dist, c, slot) then
                    if slot then slotIdx = slotIdx + 1 end
                end
            end

            -- anyone not visited this frame (left, died, out of range) gets hidden
            for plr, d in pairs(Sets) do
                if SeenStamp[plr] ~= Stamp then
                    hideSet(d)
                end
            end
        end
    else
        if Frame % 2 == 0 then
            -- no ESP: the shared bone pool would otherwise keep the last pose
            resetBoneSlots()
            for _, d in pairs(Sets) do
                hideSet(d)
            end
        end
    end

    -- privacy catch-up at 5 Hz (the event hooks do the real work)
    if Cfg.Privacy.AntiSpectate then
        if Frame % 12 == 0 then
            local ch = LP.Character
            if ch then
                watchInvis(ch)
                applyInvisChar(ch)
            end
        end
    end

    -- FOV circle
    if fovCircle then
        local showCircle = Cfg.Aimbot.Enabled and Cfg.Aimbot.FOVCircle and Aim.Down
        fovCircle.Visible = showCircle
        if showCircle then
            fovCircle.Position = getAimOrigin()
            fovCircle.Radius = Cfg.Aimbot.FOV
        end
    end

    -- aimbot
    local aiming = Cfg.Aimbot.Enabled and Aim.Down and (now - Aim.DownAt > Cfg.Aimbot.Delay)

    if aiming then
        local target = Aim.Locked
        local keep = false

        if target and validTarget(target) then
            -- switch guard: never bounce between two targets inside this window
            if now - Aim.LockedAt < Cfg.Aimbot.SwitchGuard then
                keep = true
            elseif inFov(target, 1.35) then
                keep = true
            end

            if keep and Cfg.Aimbot.VisibleOnly then
                local part, cp = resolveAimPart(target, true)
                if not (cp and part and canSeeBody(cp, part)) then
                    keep = false
                end
            end
        end

        if not keep then
            local newTarget = pickTarget()
            if newTarget ~= Aim.Locked then
                resetFineLock()
            end
            if newTarget then
                Aim.Locked = newTarget
                Aim.LockedAt = now
            else
                Aim.Locked = nil
            end
            target = newTarget
        end

        if target then
            local part, cp = resolveAimPart(target, true)
            if part then
                local mp = getAimOrigin()
                local useFine = false

                -- v3 second-stage locate: wait until the coarse lock has
                -- settled (or the delay elapsed), then re-ray the hitboxes and
                -- settle on the best visible part with a sharper aim step
                if Cfg.Aimbot.SecondLock and cp then
                    if Aim.FineTarget ~= target then
                        Aim.FineTarget = target
                        Aim.FineAt = now
                        Aim.Fine = false
                        Aim.FinePart = nil
                    end

                    local sp0, on0 = w2s(predictPos(part, cp))
                    local converged = on0 and ((sp0 - mp).Magnitude <= Cfg.Aimbot.SecondLockRadius)

                    if not Aim.Fine then
                        if converged or (now - Aim.FineAt) >= Cfg.Aimbot.SecondLockDelay then
                            Aim.Fine = true
                            Aim.FineAt = now
                            Aim.FinePart = pickFinePart(cp)
                        end
                    else
                        local fp = Aim.FinePart
                        if (not fp) or fp.Parent == nil
                            or (Cfg.Aimbot.VisibleOnly and not canSee(cp, fp.Position)) then
                            Aim.FinePart = pickFinePart(cp)
                        end
                    end

                    if Aim.Fine and Aim.FinePart then
                        part = Aim.FinePart
                        useFine = true
                    end
                end

                local sp, on = w2s(predictPos(part, cp))
                if on then
                    local dx = sp.X - mp.X
                    local dy = sp.Y - mp.Y
                    local dd = math.sqrt(dx * dx + dy * dy)

                    local deadzone = Cfg.Aimbot.Deadzone
                    local smooth = math.max(Cfg.Aimbot.Smoothing, 1)
                    if useFine then
                        deadzone = deadzone * 0.5
                        smooth = math.max(1, smooth / math.max(1, Cfg.Aimbot.SecondLockGain))
                    end

                    if dd > deadzone then
                        -- frame-rate normalised so 144 fps locks the same speed as 60
                        local dtScale = clamp(dt * 60, 0.5, 2)
                        local step = math.max(dd / smooth, Cfg.Aimbot.MinStep) * dtScale
                        local k = math.min(step / dd, 1)  -- never overshoot
                        if mousemoverel then
                            pcall(mousemoverel, dx * k, dy * k)
                        end
                    end

                    if lockLine then
                        lockLine.Visible = Cfg.Aimbot.TargetLine
                        lockLine.From = mp
                        lockLine.To = sp
                    end
                else
                    if lockLine then lockLine.Visible = false end
                end
            else
                if lockLine then lockLine.Visible = false end
            end
        else
            if lockLine then lockLine.Visible = false end
        end
    else
        Aim.Locked = nil
        resetFineLock()
        if lockLine then lockLine.Visible = false end
    end

    -- throttled config save
    if CfgDirty and (now - LastSave) > 1 then
        CfgDirty = false
        LastSave = now
        saveCfg()
    end
end

-- same-frame mouse update (fix #9)
RunService:BindToRenderStep("W1lteGameYT_Hub", Enum.RenderPriority.Camera.Value - 1, onRender)

---------------------------------------------------------------
-- Teardown
---------------------------------------------------------------
local function cleanup()
    pcall(function()
        RunService:UnbindFromRenderStep("W1lteGameYT_Hub")
    end)

    disconnectAll()

    for plr, d in pairs(Sets) do
        destroySet(d)
        Sets[plr] = nil
    end

    for i = 1, BONE_SLOTS do
        local lines = BoneSlots[i].lines
        for j = 1, MAX_BONES do
            local l = lines[j]
            if l then
                pcall(function() l:Remove() end)
                lines[j] = nil
            end
        end
    end

    if fovCircle then pcall(function() fovCircle:Remove() end) end
    if lockLine then pcall(function() lockLine:Remove() end) end

    restoreInvis()

    CharParts = {}
    CharDirty = {}
    CharConns = {}
    PlayerConns = {}
    PlayerLastChar = {}
    InvisWatched = {}
    SeenStamp = {}

    pcall(function()
        local cg = game:GetService("CoreGui")
        local g = cg:FindFirstChild("ui")
        if g and g.Destroy then g:Destroy() end
    end)
end

_G.__W1lteHub_Unload = cleanup

---------------------------------------------------------------
-- UI
---------------------------------------------------------------
local aimTab = win:Tab("Aimbot")
aimTab:Label("Hold Right-Click to aim.")
aimTab:Toggle("Enable Aimbot", Cfg.Aimbot.Enabled, function(v)
    Cfg.Aimbot.Enabled = v
    markDirty()
end)
aimTab:Slider("FOV Radius", 10, 800, Cfg.Aimbot.FOV, function(v)
    Cfg.Aimbot.FOV = v
    markDirty()
end)
aimTab:Slider("Smoothing", 1, 30, Cfg.Aimbot.Smoothing, function(v)
    Cfg.Aimbot.Smoothing = v
    markDirty()
end)
aimTab:Slider("Activation Delay (ms)", 0, 50, math.floor(Cfg.Aimbot.Delay * 100), function(v)
    Cfg.Aimbot.Delay = v / 100
    markDirty()
end)
aimTab:Slider("Deadzone (px)", 0, 10, math.floor(Cfg.Aimbot.Deadzone), function(v)
    Cfg.Aimbot.Deadzone = v
    markDirty()
end)
aimTab:Slider("Min Step (px)", 0, 5, math.floor(Cfg.Aimbot.MinStep), function(v)
    Cfg.Aimbot.MinStep = v
    markDirty()
end)
aimTab:Dropdown("Lock Part", {
    "Head", "UpperTorso", "LowerTorso", "Torso",
    "LeftArm", "RightArm", "LeftLeg", "RightLeg",
    "HumanoidRootPart", "Nearest",
}, function(v)
    Cfg.Aimbot.Part = v
    resetFineLock()
    markDirty()
end)
aimTab:Dropdown("Aim Point", { "Mouse Cursor", "Screen Center" }, function(v)
    Cfg.Aimbot.AimOrigin = (v == "Screen Center") and "Center" or "Mouse"
    markDirty()
end)
aimTab:Toggle("Second Lock (fine re-locate)", Cfg.Aimbot.SecondLock, function(v)
    Cfg.Aimbot.SecondLock = v
    if not v then resetFineLock() end
    markDirty()
end)
aimTab:Slider("Second Lock Delay (ms)", 0, 1000, math.floor(Cfg.Aimbot.SecondLockDelay * 1000), function(v)
    Cfg.Aimbot.SecondLockDelay = v / 1000
    markDirty()
end)
aimTab:Slider("Second Lock Radius (px)", 2, 60, math.floor(Cfg.Aimbot.SecondLockRadius), function(v)
    Cfg.Aimbot.SecondLockRadius = v
    markDirty()
end)
aimTab:Slider("Second Lock Speed x", 1, 5, math.floor(Cfg.Aimbot.SecondLockGain), function(v)
    Cfg.Aimbot.SecondLockGain = v
    markDirty()
end)
aimTab:Toggle("Visible Only (see = lock)", Cfg.Aimbot.VisibleOnly, function(v)
    Cfg.Aimbot.VisibleOnly = v
    markDirty()
end)
aimTab:Toggle("Team Check", Cfg.Aimbot.TeamCheck == "Team", function(v)
    Cfg.Aimbot.TeamCheck = v and "Team" or "FFA"
    markDirty()
end)
aimTab:Slider("Prediction (ms)", 0, 50, math.floor(Cfg.Aimbot.Prediction * 100), function(v)
    Cfg.Aimbot.Prediction = v / 100
    markDirty()
end)
aimTab:Toggle("Gravity Compensation", Cfg.Aimbot.GravityComp, function(v)
    Cfg.Aimbot.GravityComp = v
    markDirty()
end)
aimTab:Toggle("Second Pass (re-locate)", Cfg.Aimbot.SecondPass, function(v)
    Cfg.Aimbot.SecondPass = v
    markDirty()
end)
aimTab:Slider("Ray Budget (per pick)", 1, 8, math.floor(Cfg.Aimbot.RayBudget), function(v)
    Cfg.Aimbot.RayBudget = math.floor(v)
    markDirty()
end)
aimTab:Slider("Switch Guard (x0.01s)", 0, 100, math.floor(Cfg.Aimbot.SwitchGuard * 100), function(v)
    Cfg.Aimbot.SwitchGuard = v / 100
    markDirty()
end)
aimTab:Toggle("Show FOV Circle", Cfg.Aimbot.FOVCircle, function(v)
    Cfg.Aimbot.FOVCircle = v
    markDirty()
end)
aimTab:Toggle("Show Target Line", Cfg.Aimbot.TargetLine, function(v)
    Cfg.Aimbot.TargetLine = v
    markDirty()
end)
aimTab:Label("P = hide / show menu")

local visTab = win:Tab("Visuals")
visTab:Toggle("Enable ESP", Cfg.Esp.Enabled, function(v)
    Cfg.Esp.Enabled = v
    markDirty()
end)
visTab:Toggle("Box", Cfg.Esp.Box, function(v)
    Cfg.Esp.Box = v
    markDirty()
end)
visTab:Toggle("Skeleton", Cfg.Esp.Skeleton, function(v)
    Cfg.Esp.Skeleton = v
    markDirty()
end)
visTab:Toggle("Name", Cfg.Esp.Name, function(v)
    Cfg.Esp.Name = v
    markDirty()
end)
visTab:Toggle("Distance", Cfg.Esp.Distance, function(v)
    Cfg.Esp.Distance = v
    markDirty()
end)
visTab:Toggle("Health Bar", Cfg.Esp.Health, function(v)
    Cfg.Esp.Health = v
    markDirty()
end)
visTab:Toggle("Tracer", Cfg.Esp.Tracer, function(v)
    Cfg.Esp.Tracer = v
    markDirty()
end)
visTab:Toggle("Visible Only", Cfg.Esp.VisibleOnly, function(v)
    Cfg.Esp.VisibleOnly = v
    markDirty()
end)
visTab:Slider("Visible Check Range", 50, 1000, Cfg.Esp.VisibleRange, function(v)
    Cfg.Esp.VisibleRange = v
    markDirty()
end)
visTab:Toggle("Team Colors", Cfg.Esp.TeamCheck, function(v)
    Cfg.Esp.TeamCheck = v
    markDirty()
end)
visTab:Slider("Max Distance", 100, 5000, Cfg.Esp.MaxDistance, function(v)
    Cfg.Esp.MaxDistance = v
    markDirty()
end)
visTab:Slider("Text Size", 9, 20, Cfg.Esp.TextSize, function(v)
    Cfg.Esp.TextSize = v
    markDirty()
end)

local setTab = win:Tab("Settings")
setTab:Toggle("Anti Spectate", Cfg.Privacy.AntiSpectate, function(v)
    Cfg.Privacy.AntiSpectate = v
    if v then
        local ch = LP.Character
        if ch then
            watchInvis(ch)
            applyInvisChar(ch)
        end
    else
        restoreInvis()
    end
    markDirty()
end)
setTab:Label("P toggles this menu.")
setTab:Button("Save Settings", function()
    markDirty()
end)
setTab:Button("Reset Settings", function()
    pcall(function()
        if hasFileApi() and type(delfile) == "function" then
            pcall(delfile, CFG_FILE)
        end
    end)
    local function apply(src, dst)
        for k, v in pairs(src) do
            if type(v) == "table" and type(dst[k]) == "table" then
                apply(v, dst[k])
            else
                dst[k] = v
            end
        end
    end
    pcall(apply, CfgDefaults, Cfg)
    if not Cfg.Privacy.AntiSpectate then restoreInvis() end
    resetFineLock()
    markDirty()
end)
setTab:Button("Unload", function()
    pcall(cleanup)
end)

lib:Notification("W1lteGameYT Hub", "Loaded. P = menu\nesp + aimbot ready.", "OK")
