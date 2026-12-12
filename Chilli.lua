--[[
============================================================================
    Indo Hub — Auto Fish (Indo Hangout, placeId 9788848685)
    Script baru untuk akun alt/tumbal. PRD ringkas ada di riwayat desain;
    aturan keras anti-bug casting & adaptasi stats rod diterapkan di bawah.

    Aturan keras (dari pengalaman Solova):
    1. Verifikasi cast = tunggu sinyal nyata (minigame muncul) dengan
       timeout adaptif hasil kalibrasi; gagal -> retry 1 detik, tidak
       pernah menunggu delay panjang "merasa sudah cast".
    2. Keberhasilan tangkapan DIBUKTIKAN dari delta isi backpack,
       bukan notifikasi (server bisa menolak diam-diam).
    3. Input cast/steer = input asli (Tool Activated via klik VIM /
       Space). Tanpa spoof remote "Catch", tanpa debug hook.
    4. Cooldown Throw: script rod game sendiri mengunci 1s setelah
       Activated; rethrow terlalu cepat diabaikan game -> retry cepat
       menangani, bukan menunggu lama.
    ============================================================================
]]

print("[IndoHub] memuat ...")

-- ===== 0. Cleanup instance lama ============================================
local genv = getgenv and getgenv() or _G
if genv.__INDO_HUB and type(genv.__INDO_HUB.Unload) == "function" then
    pcall(function() genv.__INDO_HUB.Unload() end)
end
pcall(function()
    local cg = (gethui and gethui()) or game:GetService("CoreGui")
    local old = cg:FindFirstChild("IndoHub_ToggleGui")
    if old then old:Destroy() end
end)

-- ===== 1. Services & state =================================================
local Players        = game:GetService("Players")
local RunService     = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")

local lp = Players.LocalPlayer

local S = {
    version = "1.0.0",
    -- fishing
    running = false,
    mode = "Full",            -- "Full" (auto cast + steer) | "Assist" (steer saja)
    steerEnabled = true,
    autoEquip = true,
    postMinigameDelay = 1.5,  -- jeda cast setelah minigame (detik), V1 default
    biteTimeout = 60,         -- maks tunggu gigitan sebelum throw ulang (adaptif)
    fishMode = "V1",          -- "V1" | "V2" | "V3"
    steerDeadband = 0.02,
    -- hasil sesi
    catches = 0,
    misses = 0,
    lastFish = "-",
    lastCycle = 0,
    -- kalibrasi rod
    calibrating = false,
    calibDone = false,
    calibBiteAvg = nil,
    calibMgAvg = nil,
    calibBite = {},
    calibMg = {},
    -- mining
    autoMine = false,
    mineMode = "fast",        -- "normal" (Good) | "fast" (Perfect)
    mineAutoPerfect = true,   -- ON: bidik Perfect; OFF: bidik Good (lebih aman)
    mineAutoEquip = true,
    walkSpeedMine = 16,
    mineCrystals = 0,
    mineSwings = 0,
    _mineBusy = false,
    _mineStatusPara = nil,
    _crystalCooldown = {},
    -- player tab
    antiAfk = false,
    espOn = false,
    -- internal
    _conn = {},
    _alive = true,
    _phase = "idle",          -- idle | waitingBite | reeling | postMG
    _throwAt = 0,
    _throwDeadline = 0,
    _nextSoftAt = 0,
    _biteAvg = nil,
    _nextThrowAt = 0,
    _mgStart = 0,
    _bagAtStart = 0,
    _resultCheckAt = 0,
    _throwFails = 0,
    _softCount = 0,
    _held = false,
    _rodName = nil,
    _whiteRef = nil,
    _redRef = nil,
    _whiteVel = 0,
    _whiteLast = nil,
    _whiteT = 0,
    _statusPara = nil,
    _specStatus = nil,
    _specInitDone = false,    -- guard callback dropdown saat UI dibuat
    Unload = nil,
}

local function addConn(c)
    if c then table.insert(S._conn, c) end
    return c
end

local function setStatus(t)
    pcall(function()
        if S._statusPara and S._statusPara.SetDesc then S._statusPara:SetDesc(t) end
    end)
end

-- ===== 2. Deteksi dasar ====================================================
local function playerGui()
    return lp:FindFirstChildOfClass("PlayerGui")
end

local function getReeling()
    local pg = playerGui()
    return pg and pg:FindFirstChild("Reeling") or nil
end

local function reelingOn()
    local r = getReeling()
    return (r and r.Enabled) and true or false
end

local function bagCount()
    local bp = lp:FindFirstChildOfClass("Backpack")
    local n = 0
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") then n = n + 1 end
        end
    end
    return n
end

local function newFishName(beforeMap)
    local bp = lp:FindFirstChildOfClass("Backpack")
    if not bp then return nil end
    for _, t in ipairs(bp:GetChildren()) do
        if t:IsA("Tool") then
            local c = beforeMap[t.Name] or 0
            if c == 0 then return t.Name end
            beforeMap[t.Name] = c - 1
        end
    end
    return nil
end

local function bagMap()
    local bp = lp:FindFirstChildOfClass("Backpack")
    local m = {}
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") then m[t.Name] = (m[t.Name] or 0) + 1 end
        end
    end
    return m
end

local function isRod(tool)
    if not tool or not tool:IsA("Tool") then return false end
    local ok, tagged = pcall(function()
        return CollectionService:HasTag(tool, "FishingKitRod")
    end)
    if ok and tagged then return true end
    local n = string.lower(tostring(tool.Name))
    return string.find(n, "rod", 1, true) ~= nil or string.find(n, "pancing", 1, true) ~= nil
end

local function rodScore(t)
    -- skor sederhana memilih rod "terbaik" yang dimiliki
    local score = 0
    for _, v in pairs(t:GetAttributes()) do
        local num = tonumber(v)
        if num then score = score + num end
    end
    local n = string.lower(tostring(t.Name))
    if string.find(n, "basic", 1, true) then score = score - 100 end
    return score
end

local function bestRod()
    local bp = lp:FindFirstChildOfClass("Backpack")
    local best, bestScore = nil, -math.huge
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if isRod(t) then
                local s = rodScore(t)
                if s > bestScore then best, bestScore = t, s end
            end
        end
    end
    return best
end

local function equippedRodName()
    local ch = lp.Character
    local cur = ch and ch:FindFirstChildOfClass("Tool")
    if cur and isRod(cur) then return cur.Name end
    return nil
end

local function ensureRodEquipped()
    local ch = lp.Character
    local cur = ch and ch:FindFirstChildOfClass("Tool")
    if isRod(cur) then return true end
    local best = bestRod()
    if not best then return false end
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    if not hum then return false end
    pcall(function() hum:EquipTool(best) end)
    local deadline = os.clock() + 2
    while os.clock() < deadline do
        local t2 = lp.Character and lp.Character:FindFirstChildOfClass("Tool")
        if isRod(t2) then return true end
        task.wait(0.15)
    end
    return false
end

-- ===== 3. Mode mancing ======================================================
-- Indo Hangout tidak punya modul Config seperti Solova; keuntungan mode
-- di sini datang dari delay yang benar-benar longgar + steer yang rapat.
-- V3 hanya aktif penuh setelah kalibrasi rod lulus (S.calibDone).
local FISH_MODES = {
    { id = "V1", label = "V1 Normal",      desc = "Nilai asli game. Paling aman." },
    { id = "V2", label = "V2 Fast Safe",   desc = "Rethrow cepat + jeda pasca-minigame pendek. Aman." },
    { id = "V3", label = "V3 Fast Adaptif", desc = "V2 + steer rapat prediktif. Perlu kalibrasi rod." },
}

local function applyFishMode(id)
    S.fishMode = id
    if id == "V1" then
        S.postMinigameDelay = 1.5
        S.steerDeadband = 0.02
    elseif id == "V2" then
        S.postMinigameDelay = 1.2
        S.steerDeadband = 0.02
    elseif id == "V3" then
        S.postMinigameDelay = 1.2
        S.steerDeadband = 0.006
    end
    return true
end
S.applyFishMode = applyFishMode

-- ===== 4. Input: hold Space (steer) & klik VIM (cast fallback) =============
local vim = nil
pcall(function() vim = game:GetService("VirtualInputManager") end)

local function setHold(on)
    if S._held == on then return true end
    local ok = false
    local kp, kr = genv.key_press, genv.key_release
    if type(kp) == "function" and type(kr) == "function" then
        if on then ok = pcall(kp, Enum.KeyCode.Space) else ok = pcall(kr, Enum.KeyCode.Space) end
    end
    if not ok and vim then
        ok = pcall(function() vim:SendKeyEvent(on, Enum.KeyCode.Space, false, game) end)
    end
    if not ok then
        ok = pcall(function()
            if on then mouse1press() else mouse1release() end
        end)
    end
    if ok then S._held = on end
    return ok
end

local function releaseHold()
    if S._held then
        setHold(false)
        S._held = false
    end
end

local function viewportPoint()
    local cam = workspace.CurrentCamera
    local ok, v = pcall(function() return cam and cam.ViewportSize or Vector2.new(960, 540) end)
    return v.X * 0.5, v.Y * 0.55
end

local function castClickVim()
    local ok = pcall(function()
        local x, y = viewportPoint()
        vim:SendMouseButtonEvent(x, y, 0, true, game, 0)
    end)
    task.wait(0.04)
    pcall(function()
        local x, y = viewportPoint()
        vim:SendMouseButtonEvent(x, y, 0, false, game, 0)
    end)
    return ok
end

local function throwRod()
    local ch = lp.Character
    local rod = ch and ch:FindFirstChildOfClass("Tool")
    if not (rod and isRod(rod)) then return false end
    -- Activate() lokal: imun terhadap fokus/OS-click dan tidak tertahan UI hub
    -- di tengah layar (klik VIM di titik tengah bisa mengenai jendela hub).
    return pcall(function() rod:Activate() end)
end

-- ===== 5. Spectate helpers ==================================================
local spectate = {}
spectate.target = nil

local function setSpectate(target)
    if spectate.target == target then return end
    spectate.target = target
    local cam = workspace.CurrentCamera
    if target and target.Parent then
        cam.CameraSubject = target.Character and target.Character:FindFirstChild("HumanoidRootPart")
    else
        cam.CameraSubject = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    end
end

local function othersList()
    local t = {}
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= lp then table.insert(t, p) end
    end
    return t
end

local function spectateStep(delta)
    if not spectate.target then return nil end
    local players = othersList()
    if #players == 0 then return nil end
    local currentIndex = 0
    for i, p in ipairs(players) do
        if p == spectate.target then currentIndex = i break end
    end
    local nextIndex = currentIndex + delta
    if nextIndex < 1 then nextIndex = #players end
    if nextIndex > #players then nextIndex = 1 end
    local nextPlayer = players[nextIndex]
    if nextPlayer then
        setSpectate(nextPlayer)
        return nextPlayer.Name
    end
    return nil
end

S.spectate = spectate
S.setSpectate = setSpectate
S.spectateStep = spectateStep
S.othersList = othersList

-- ===== 6. ESP (Highlight, sama seperti native game) ========================
local function espCleanup()
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= lp and p.Character then
            local h = p.Character:FindFirstChild("IndoHubESP")
            if h then h:Destroy() end
        end
    end
end

local function espRefresh()
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= lp and p.Character then
            local ch = p.Character
            local h = ch:FindFirstChild("IndoHubESP")
            if S.espOn and not h then
                h = Instance.new("Highlight")
                h.Name = "IndoHubESP"
                h.FillColor = Color3.fromHex("#38bdf8")
                h.FillTransparency = 0.55
                h.OutlineColor = Color3.fromHex("#ffffff")
                h.OutlineTransparency = 0.1
                h.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
                h.Parent = ch
            elseif not S.espOn and h then
                h:Destroy()
            end
        end
    end
end

task.spawn(function()
    while S._alive do
        if S.espOn then pcall(espRefresh) end
        task.wait(1)
    end
end)

-- ===== 7. Auto-steer minigame (Heartbeat) ===================================
local function centerOf(bar)
    local l = bar.Position.X.Scale - bar.Size.X.Scale * bar.AnchorPoint.X
    return l + bar.Size.X.Scale * 0.5
end

local function getBars()
    local r = getReeling()
    if not r then return nil, nil end
    local main = r:FindFirstChild("MainFrame")
    local frame = main and main:FindFirstChild("Frame")
    local white = frame and frame:FindFirstChild("WhiteBar")
    local red = frame and frame:FindFirstChild("RedBar")
    return white, red
end

local steerLast = 0
addConn(RunService.Heartbeat:Connect(function()
    if not S._alive then return end
    local now = os.clock()
    if (now - steerLast) < 0.02 then return end
    steerLast = now

    if not reelingOn() or not S.steerEnabled then
        releaseHold()
        S._whiteLast = nil
        S._whiteVel = 0
        return
    end

    local white, red = getBars()
    if not (white and red) then
        releaseHold()
        return
    end

    local wc = centerOf(white)
    if S._whiteLast then
        S._whiteVel = (wc - S._whiteLast) / math.max(0.02, now - (S._whiteT or now))
    end
    S._whiteLast = wc
    S._whiteT = now

    local d = centerOf(red) - wc
    if S.fishMode == "V3" then
        d = d - S._whiteVel * 0.12  -- antisipasi inertia bar (prediktif)
    end
    local dead = tonumber(S.steerDeadband) or 0.02
    if d > dead then
        setHold(true)
    elseif d < -dead then
        setHold(false)
    end
end))

-- ===== 8. Kalibrasi rod =====================================================
local function finishCalibration()
    local function avg(t)
        if #t == 0 then return nil end
        local s = 0
        for _, v in ipairs(t) do s = s + v end
        return s / #t
    end
    local biteAvg, mgAvg = avg(S.calibBite), avg(S.calibMg)
    S.calibrating = false
    if biteAvg then
        S.biteTimeout = math.clamp(biteAvg * 2.2, 30, 120)
    end
    S.calibDone = true
    S.calibBiteAvg = biteAvg
    S.calibMgAvg = mgAvg
    setStatus(string.format(
        "Kalibrasi selesai (%s): tunggu gigitan ~%.1fs, minigame ~%.1fs, timeout %.0fs",
        tostring(S._rodName), biteAvg or -1, mgAvg or -1, S.biteTimeout))
    print(string.format("[IndoHub] kalibrasi rod=%s bite=%.2f mg=%.2f timeout=%.1f",
        tostring(S._rodName), biteAvg or -1, mgAvg or -1, S.biteTimeout))
end
S.finishCalibration = finishCalibration

local function startCalibration()
    S.calibBite = {}
    S.calibMg = {}
    S.calibrating = true
    S.calibDone = false
    S.running = true
    setStatus("Kalibrasi rod: menjalankan siklus nilai asli ...")
    print("[IndoHub] kalibrasi mulai (3 siklus)")
end
S.startCalibration = startCalibration

-- ===== 9. Loop utama mancing (state machine) ================================
local function fishingStep()
    local ch = lp.Character
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    if not (ch and hum and ch:FindFirstChild("HumanoidRootPart")) then
        setStatus("Menunggu karakter...")
        return 1
    end

    -- deteksi ganti rod -> kalibrasi tidak berlaku lagi
    local eqName = equippedRodName()
    if eqName and S._rodName and eqName ~= S._rodName then
        S.calibDone = false
        S.calibrating = false
        S.biteTimeout = 60
        setStatus("Rod berubah (" .. eqName .. ") — kalibrasi ulang sebelum V3")
    end
    if eqName then S._rodName = eqName end

    local now = os.clock()

    if reelingOn() then
        if S._phase ~= "reeling" then
            S._phase = "reeling"
            S._mgStart = now
            S._bagAtStart = bagCount()
            S._bagMapAtStart = bagMap()
            S._throwFails = 0
            S._softCount = 0
            if S._throwAt > 0 then
                local bite = now - S._throwAt
                S._biteAvg = S._biteAvg and (S._biteAvg * 0.7 + bite * 0.3) or bite
                if S.calibrating then
                    table.insert(S.calibBite, bite)
                end
            end
            S._throwAt = 0
        end
        setStatus(S.steerEnabled and "Minigame: auto-steer aktif" or "Minigame berjalan (steer OFF)")
        return 0.1
    end

    if S._phase == "reeling" then
        S._phase = "postMG"
        local dur = now - S._mgStart
        S.lastCycle = dur
        if S.calibrating then
            table.insert(S.calibMg, dur)
        end
        S._resultCheckAt = now + 0.8
        S._nextThrowAt = now + (tonumber(S.postMinigameDelay) or 1.5)
        if S.calibrating and #S.calibMg >= 3 then
            finishCalibration()
        end
        return 0.15
    end

    -- cek hasil tangkapan dari delta backpack
    if S._resultCheckAt > 0 and now >= S._resultCheckAt then
        S._resultCheckAt = 0
        local gained = bagCount() - (S._bagAtStart or 0)
        if gained > 0 then
            S.catches = S.catches + gained
            S.lastFish = newFishName(S._bagMapAtStart or {}) or "?"
        else
            S.misses = S.misses + 1
        end
        setStatus(string.format("Sesi: +%d ikan (miss %d) terakhir: %s",
            S.catches, S.misses, tostring(S.lastFish)))
    end

    if S._phase == "waitingBite" then
        -- Retry lunak: bila gigitan tak kunjung datang melewati 75% estimasi
        -- gigitan normal, throw pertama kemungkinan diabaikan game (mis.
        -- dilempar saat server masih memproses tangkapan sebelumnya).
        -- Throw ulang sekarang, JANGAN menunggu timeout penuh.
        -- Retry lunak: bila gigitan tak kunjung datang melewati 140% estimasi
        -- gigitan normal, throw kemungkinan diabaikan game (mis. dilempar saat
        -- server masih memproses tangkapan sebelumnya) -> re-equip + throw ulang.
        -- PENTING: interval HARUS di atas waktu gigitan normal; throw ulang
        -- sebelum gigitan waktunya tiba me-reset jadwal gigitan server dan
        -- membuat bot macet selamanya (terbukti di uji: 75% = stall abadi).
        local softInterval = math.max(10, (S._biteAvg or 20) * 1.4)
        if now >= S._throwAt + softInterval then
            S._throwFails = S._throwFails + 1
            S._softCount = S._softCount + 1
            local hum2 = ch:FindFirstChildOfClass("Humanoid")
            if hum2 then pcall(function() hum2:UnequipTools() end) end
            task.wait(0.8)
            ensureRodEquipped()
            task.wait(0.5)
            setStatus("Throw ulang (soft #" .. S._softCount .. ") — re-equip + throw")
            throwRod()
            S._throwAt = os.clock()
            S._throwDeadline = S._throwAt + (tonumber(S.biteTimeout) or 60)
            return 0.2
        end
        if now >= S._throwDeadline then
            -- tidak ada gigitan: cast pertama kemungkinan diabaikan game.
            -- Retry CEPAT (1s) — jangan menunggu lama merasa sudah cast.
            S._throwFails = S._throwFails + 1
            S._phase = "idle"
            S._nextThrowAt = now + 1.0
            setStatus("Tidak ada gigitan, throw ulang ...")
            return 0.2
        end
        setStatus(string.format("Menunggu gigitan ... (%.0fs)",
            math.max(0, S._throwDeadline - now)))
        return 0.3
    end

    if S.mode ~= "Full" then
        setStatus("Assist: tunggu minigame (cast manual)")
        return 0.3
    end

    if now < (S._nextThrowAt or 0) then
        setStatus(string.format("Tunggu %.1fs", S._nextThrowAt - now))
        return 0.2
    end

    if S.autoEquip and not ensureRodEquipped() then
        setStatus("Rod tidak ditemukan (taruh rod di backpack)")
        S._nextThrowAt = now + 2
        return 1
    end

    setStatus("Throw ...")
    if not throwRod() then
        S._nextThrowAt = now + 1.0
        return 0.4
    end
    S._phase = "waitingBite"
    S._throwAt = now
    S._throwDeadline = now + (tonumber(S.biteTimeout) or 60)
    return 0.2
end

task.spawn(function()
    while S._alive do
        local waitT = 0.3
        if S.running then
            local ok, ret = pcall(fishingStep)
            if not ok then
                warn("[IndoHub] loop error:", ret)
                waitT = 1
            else
                waitT = tonumber(ret) or 0.3
            end
        end
        task.wait(waitT)
    end
end)

-- ===== 9b. Menambang (auto mining, input E asli) =============================
-- Mekanik game (terverifikasi live): kristal di Workspace.MapContent.Crystals,
-- prompt "Mine" tombol E (maks 10 studs). Sesi: jarum berputar 0,85 putaran/dtk,
-- zona Good selebar 45 derajat, Perfect 9,4 derajat di ujung zona. Pencet E saat
-- jarum di zona -> bar naik; bar penuh -> kristal pecah & masuk tas. Server
-- menerima trace sampel jarum dari GUI game, jadi WAJIB input E asli (VIM),
-- bukan spoof remote. Offset terukur: pencet saat prediksi jarum menyentuh
-- -25 derajat dari pusat GoodArc = GOOD konsisten; Perfect = -25 + 18 derajat.
local function setMineStatus(t)
    pcall(function()
        if S._mineStatusPara and S._mineStatusPara.SetDesc then S._mineStatusPara:SetDesc(t) end
    end)
end

local function isPickaxe(t)
    return t and t:IsA("Tool") and string.find(string.lower(t.Name), "pickaxe", 1, true) ~= nil
end

local function bestPickaxe()
    local bp = lp:FindFirstChildOfClass("Backpack")
    local best, bestScore = nil, -math.huge
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if isPickaxe(t) then
                local score = 0
                for _, v in pairs(t:GetAttributes()) do
                    local num = tonumber(v)
                    if num then score = score + num end
                end
                if string.find(string.lower(t.Name), "basic", 1, true) then score = score - 100 end
                if score > bestScore then best, bestScore = t, score end
            end
        end
    end
    return best
end

local function ensurePickaxeEquipped()
    local ch = lp.Character
    local cur = ch and ch:FindFirstChildOfClass("Tool")
    if isPickaxe(cur) then return true end
    local best = bestPickaxe()
    if not best then return false end
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    if not hum then return false end
    pcall(function() hum:EquipTool(best) end)
    local deadline = os.clock() + 2
    while os.clock() < deadline do
        local t2 = lp.Character and lp.Character:FindFirstChildOfClass("Tool")
        if isPickaxe(t2) then return true end
        task.wait(0.15)
    end
    return false
end

local function firePrompt(prompt)
    if not prompt then return false end
    local fpp = genv.fireproximityprompt
    if type(fpp) == "function" then
        return pcall(fpp, prompt)
    end
    return false
end

local function pressEKey()
    pcall(function() vim:SendKeyEvent(true, Enum.KeyCode.E, false, game) end)
    task.wait(0.04)
    pcall(function() vim:SendKeyEvent(false, Enum.KeyCode.E, false, game) end)
end

local function pressMouseClick()
    -- Klik di area bawah layar: klik di tengah ketelan GUI minigame
    -- (event dianggap sudah diproses UI sehingga Swing tidak terpanggil).
    -- Di HP/tablet (sentuh, tanpa mouse): pakai SendTouchEvent supaya tidak
    -- memunculkan kursor mouse virtual VIM yang terlihat & tidak wajar
    -- untuk perangkat sentuh. Di PC: mouse biasa.
    local cam = workspace.CurrentCamera
    local x, y = cam.ViewportSize.X * 0.5, cam.ViewportSize.Y * 0.85
    local uis = game:GetService("UserInputService")
    if uis.TouchEnabled and not uis.MouseEnabled then
        local pt = Vector2.new(x, y)
        pcall(function() vim:SendTouchEvent(pt, true) end)
        task.wait(0.05)
        pcall(function() vim:SendTouchEvent(pt, false) end)
    else
        pcall(function() vim:SendMouseButtonEvent(x, y, 0, true, game, 0) end)
        task.wait(0.04)
        pcall(function() vim:SendMouseButtonEvent(x, y, 0, false, game, 0) end)
    end
end

local function bagCrystals()
    local bp = lp:FindFirstChildOfClass("Backpack")
    local n = 0
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") and string.find(string.lower(t.Name), "crystal", 1, true) then
                n = n + 1
            end
        end
    end
    return n
end

local function nearestCrystal()
    local mc = workspace:FindFirstChild("MapContent")
    local folder = mc and mc:FindFirstChild("Crystals")
    local hrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
    if not (folder and hrp) then return nil end
    local best, bestDist = nil, math.huge
    for _, c in ipairs(folder:GetChildren()) do
        if c:IsA("BasePart") then
            local prompt = c:FindFirstChild("MinePrompt")
            -- Kristal yang baru pecah prompt-nya dimatikan game selama regrow
            -- (~2,7 dtk). Hanya ambil yang prompt-nya sudah nyala lagi, supaya
            -- tidak buang waktu jalan ke kristal yang belum bisa ditambang.
            if prompt and prompt:IsA("ProximityPrompt") and prompt.Enabled then
                local key = c:GetFullName()
                local cd = S._crystalCooldown[key] or 0
                if os.clock() >= cd then
                    local d = (c.Position - hrp.Position).Magnitude
                    if d < bestDist then best, bestDist = c, d end
                end
            end
        end
    end
    return best
end

local function walkToCrystal(crystal, timeout)
    local ch = lp.Character
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
    if not (hum and hrp) then return false end
    hum.WalkSpeed = math.clamp(tonumber(S.walkSpeedMine) or 16, 16, 24)
    local deadline = os.clock() + (timeout or 25)
    hum:MoveTo(crystal.Position)
    while os.clock() < deadline do
        if not S._alive then break end
        if (crystal.Position - hrp.Position).Magnitude < 6 then
            hum:MoveTo(hrp.Position)
            return true
        end
        task.wait(0.25)
    end
    return (crystal.Position - hrp.Position).Magnitude < 8
end

local function mineOneCrystal()
    if S._mineBusy then return end
    S._mineBusy = true
    local crystal = nearestCrystal()
    if not crystal then
        setMineStatus("Tidak ada kristal tersedia (cooldown/regrow)")
        S._mineBusy = false
        task.wait(2)
        return
    end
    local ckey = crystal:GetFullName()
    local ok, err = pcall(function()
        if S.mineAutoEquip and not ensurePickaxeEquipped() then
            setMineStatus("Pickaxe tidak ditemukan (taruh di backpack)")
            return
        end
        setMineStatus("Jalan ke kristal ...")
        if not walkToCrystal(crystal, 25) then
            S._crystalCooldown[ckey] = os.clock() + 10
            setMineStatus("Gagal mencapai kristal")
            return
        end

        local pg = playerGui()
        local mining = pg and pg:FindFirstChild("Mining")
        local holder = mining and mining:FindFirstChild("Holder")
        local needle = holder and holder:FindFirstChild("Needle")
        local zone = holder and holder:FindFirstChild("Zone")
        local goodArc = zone and zone:FindFirstChild("GoodArc")
        if not (holder and needle and goodArc) then
            setMineStatus("GUI Mining tidak ditemukan")
            return
        end

        local bagBefore = bagCrystals()
        setMineStatus("Mulai sesi (E) ...")
        -- Mulai sesi: fireprompt bila ada (semua platform, tanpa kursor mouse
        -- virtual di HP), fallback tombol E asli khusus PC.
        local minePrompt = crystal:FindFirstChild("MinePrompt")
        local fired = minePrompt and firePrompt(minePrompt) or false
        if not fired then
            pressEKey()
        end
        local t0 = os.clock()
        while os.clock() - t0 < 3 and not holder.Visible do
            task.wait(0.15)
        end
        if not holder.Visible then
            S._crystalCooldown[ckey] = os.clock() + 10
            setMineStatus("Sesi tidak mulai (prompt Mine gagal?)")
            return
        end

        -- Klik VIM register nyaris instan: JANGAN beri lead besar (jarum harus
        -- SUDAH masuk zona saat klik). Good: masuk zona di -22,5° -> picu -20°.
        -- Perfect: zona di +13..+22,5° dari pusat Good -> picu +11° (lead 20ms).
        local aimBase = S.mineAutoPerfect and 11 or -20
        local jitterAmp = S.mineAutoPerfect and 1 or 5
        local aimJitter = math.random(-jitterAmp, jitterAmp)
        local lastPress = 0
        local prevAng, prevT, prevPred = nil, nil, nil
        local vel = 306
        local t1 = os.clock()
        local swings = 0
        while holder.Visible and os.clock() - t1 < 60 and S._alive do
            local now = os.clock()
            local ang = needle.Rotation
            if prevAng and prevT then
                local dt = now - prevT
                if dt > 0.001 then
                    vel = (((ang - prevAng + 540) % 360) - 180) / dt
                end
            end
            prevAng, prevT = ang, now
            local diff = ((ang - goodArc.Rotation + 540) % 360) - 180
            local pred = diff + vel * 0.015
            local aim = aimBase + aimJitter
            if prevPred ~= nil and vel > 50 and prevPred < aim and pred >= aim
                and now - lastPress > 0.61 then
                pressMouseClick()  -- ayunan pakai KLIK; E hanya untuk prompt mulai
                swings = swings + 1
                S.mineSwings = S.mineSwings + 1
                lastPress = os.clock()
                aimJitter = math.random(-jitterAmp, jitterAmp)
            end
            prevPred = pred
            task.wait()
        end
        task.wait(0.3)
        local gained = bagCrystals() - bagBefore
        if gained > 0 then
            S.mineCrystals = S.mineCrystals + gained
            S._crystalCooldown[ckey] = os.clock() + 0.5  -- prompt filter yang mengatur; ini cuma pengaman
            setMineStatus(string.format("Kristal dapat +%d (total sesi %d)", gained, S.mineCrystals))
        else
            S._crystalCooldown[ckey] = os.clock() + 10
            setMineStatus("Sesi gagal/berakhir tanpa kristal")
        end
        print(string.format("[IndoHub] mine done gained=%d swings=%d mode=%s",
            gained, swings, tostring(S.mineMode)))
    end)
    if not ok then
        warn("[IndoHub] mine error:", err)
        setMineStatus("Error: " .. tostring(err))
    end
    S._mineBusy = false
end

task.spawn(function()
    while S._alive do
        if S.autoMine and not S.running and not S._mineBusy then
            mineOneCrystal()
        end
        task.wait(0.15)
    end
end)

S.mineOneCrystal = mineOneCrystal

-- ===== 10. Anti-AFK =========================================================
local afkConn = nil
local function setAntiAfk(on)
    S.antiAfk = on and true or false
    if afkConn then pcall(function() afkConn:Disconnect() end) afkConn = nil end
    if not on then return end
    afkConn = addConn(lp.Idled:Connect(function()
        if not S.antiAfk then return end
        pcall(function()
            local vu = game:GetService("VirtualUser")
            vu:CaptureController()
            vu:ClickButton2(Vector2.new())
        end)
    end))
end
S.setAntiAfk = setAntiAfk

-- ===== 11. UI (WindUI, tema biru langit) ====================================
local WindUIOK, WindUI = pcall(function()
    return loadstring(game:HttpGet("https://raw.githubusercontent.com/Footagesus/WindUI/main/dist/main.lua"))()
end)
if not WindUIOK or type(WindUI) ~= "table" then
    warn("[IndoHub] Gagal memuat WindUI:", tostring(WindUI))
    S._alive = false
    return
end

pcall(function()
    WindUI:AddTheme({
        Name = "CloudsSky",
        Accent = Color3.fromHex("#38bdf8"),
        Dialog = Color3.fromHex("#bae6fd"),
        Outline = Color3.fromHex("#7dd3fc"),
        Text = Color3.fromHex("#f0f9ff"),
        Placeholder = Color3.fromHex("#7ba7cc"),
        Background = Color3.fromHex("#0b1526"),
        Button = Color3.fromHex("#0ea5e9"),
        Icon = Color3.fromHex("#38bdf8"),
    })
    WindUI:SetTheme("CloudsSky")
    WindUI.TransparencyValue = 0.06
end)

local Window = WindUI:CreateWindow({
    Title = "Clouds Hub",
    SubTitle = "Indo Hangout",
    Icon = "anchor",
    Author = "Clouds Hub",
    Folder = "IndoHub",
    Size = UDim2.fromOffset(440, 390),
    Transparent = true,
    Theme = "CloudsSky",
    SideBarWidth = 170,
    HasOutline = true,
    Resizable = true,
    HideSearchBar = true,
    AutoScale = true,
    User = { Enabled = true, Anonymous = false, Callback = function() end },
    OpenButton = { Enabled = false },
})

local function applyToggleKey(win, v)
    local keyName = v
    if typeof(v) == "EnumItem" then keyName = v.Name end
    if type(v) ~= "string" then keyName = tostring(v) end
    if not keyName or keyName == "" then keyName = "F" end
    S.uiToggleKey = keyName
    pcall(function() win:SetToggleKey(Enum.KeyCode[keyName]) end)
end
pcall(function() applyToggleKey(Window, "F") end)

local TabMemancing  = Window:Tab({ Title = "Memancing",  Icon = "anchor" })
local TabMenambang  = Window:Tab({ Title = "Menambang",  Icon = "hammer" })
local TabPlayer     = Window:Tab({ Title = "Player",     Icon = "users" })
local TabPengaturan = Window:Tab({ Title = "Pengaturan", Icon = "settings" })

S._statusPara = TabMemancing:Paragraph({
    Title = "Status",
    Desc = "Siap. Nyalakan Auto Fishing atau Kalibrasi Rod.",
})

-- Memancing ------------------------------------------------------------------
TabMemancing:Dropdown({
    Title = "Kecepatan Mancing",
    Desc = "V2/V3 memangkas delay & merapatkan steer. V3 butuh kalibrasi rod.",
    Values = (function()
        local t = {}
        for _, m in ipairs(FISH_MODES) do t[#t + 1] = m.label end
        return t
    end)(),
    Value = "V1 Normal",
    Callback = function(opt)
        local v = opt
        if type(opt) == "table" then v = opt.Title or opt.Value or opt[1] or tostring(opt) end
        v = tostring(v)
        local id = "V1"
        if string.find(v, "V3", 1, true) then id = "V3"
        elseif string.find(v, "V2", 1, true) then id = "V2" end
        if id == "V3" and not S.calibDone then
            setStatus("V3 butuh Kalibrasi Rod dulu (tombol di bawah)")
            print("[IndoHub] V3 ditolak: kalibrasi rod belum dilakukan")
            return
        end
        applyFishMode(id)
        setStatus("Mode mancing: " .. id .. " (jeda cast " .. tostring(S.postMinigameDelay) .. "s)")
        print("[IndoHub] fishMode=" .. id)
    end,
})

TabMemancing:Dropdown({
    Title = "Mode Auto Fishing",
    Desc = "Full = throw + steer otomatis",
    Values = { "Full Auto", "Assist (Cast Manual)" },
    Value = "Full Auto",
    Callback = function(opt)
        local v = opt
        if type(opt) == "table" then v = opt.Title or opt.Value or opt[1] or tostring(opt) end
        v = tostring(v)
        S.mode = (string.find(v, "Assist") and "Assist") or "Full"
        setStatus("Mode: " .. S.mode)
    end,
})

TabMemancing:Toggle({
    Title = "Auto Fishing",
    Desc = "Siklus otomatis (throw -> tunggu gigitan -> minigame -> throw).",
    Value = false,
    Callback = function(state)
        S.running = state
        if state then
            S._phase = "idle"
            S._nextThrowAt = os.clock() + 1
            setStatus("Mode: " .. S.mode .. " | Berjalan")
        else
            releaseHold()
            S._phase = "idle"
            setStatus("Mode: " .. S.mode .. " | Mati")
        end
        print("[IndoHub] auto-fishing " .. (state and "ON" or "OFF"))
    end,
})

TabMemancing:Toggle({
    Title = "Auto Steer Minigame",
    Desc = "Tahan/lepas Space otomatis mengikuti RedBar.",
    Value = S.steerEnabled,
    Callback = function(state)
        S.steerEnabled = state
        if not state then releaseHold() end
    end,
})

TabMemancing:Button({
    Title = "Kalibrasi Rod",
    Desc = "Ukur waktu gigitan & minigame rod terpasang (3 siklus, nilai mode saat ini).",
    Callback = function()
        if not ensureRodEquipped() then
            setStatus("Rod tidak ditemukan untuk kalibrasi")
            return
        end
        startCalibration()
    end,
})

local okSlider, sliderDelay = pcall(function()
    return TabMemancing:Slider({
        Title = "Delay Cast Setelah Minigame",
        Desc = "Jeda sebelum throw ulang (detik). Mode V1/V2/V3 menyetel ulang nilai ini.",
        Step = 0.1,
        Value = { Min = 0, Max = 10, Default = S.postMinigameDelay },
        Callback = function(v)
            local n = tonumber(v) or 1.5
            if n < 0 then n = 0 end
            S.postMinigameDelay = n
        end,
    })
end)
if not okSlider then
    warn("[IndoHub] Slider delay gagal dibuat: " .. tostring(sliderDelay))
end

TabMemancing:Toggle({
    Title = "Auto Equip Rod",
    Desc = "Equip rod terbaik otomatis sebelum throw.",
    Value = true,
    Callback = function(state) S.autoEquip = state end,
})

TabMemancing:Button({
    Title = "Equip Rod Terbaik Sekarang",
    Desc = "Equip rod dengan skor tertinggi dari backpack",
    Callback = function()
        local ok = ensureRodEquipped()
        setStatus(ok and "Rod ter-equip" or "Rod tidak ditemukan")
    end,
})

-- Menambang -------------------------------------------------------------------
S._mineStatusPara = TabMenambang:Paragraph({
    Title = "Status Menambang",
    Desc = "Siap. Nyalakan Auto Menambang (jangan bersamaan dengan auto fishing).",
})

TabMenambang:Toggle({
    Title = "Auto Menambang",
    Desc = "Loop: jalan ke kristal terdekat -> E mulai -> ayun pas jarum di zona -> kristal berikutnya.",
    Value = false,
    Callback = function(state)
        S.autoMine = state
        setMineStatus(state and "Auto Menambang ON" or "Auto Menambang OFF")
        print("[IndoHub] auto-mine " .. (state and "ON" or "OFF"))
    end,
})

TabMenambang:Toggle({
    Title = "Auto Perfect",
    Desc = "ON: ayunan dibidik ke zona Perfect (klik mouse). OFF: bidik zona Good yang lebar (lebih sabar).",
    Value = true,
    Callback = function(state)
        S.mineAutoPerfect = state
        S.mineMode = state and "fast" or "normal"
        setMineStatus("Auto Perfect: " .. (state and "ON" or "OFF"))
    end,
})

TabMenambang:Toggle({
    Title = "Auto Equip Pickaxe Terbaik",
    Desc = "Equip pickaxe skor tertinggi dari backpack sebelum mulai.",
    Value = true,
    Callback = function(state) S.mineAutoEquip = state end,
})

local okWalkMine, sliderWalkMine = pcall(function()
    return TabMenambang:Slider({
        Title = "WalkSpeed Menambang",
        Desc = "16 = normal. Maks 24 supaya tidak terlihat nge-cheat. Tanpa teleport.",
        Step = 1,
        Value = { Min = 16, Max = 24, Default = 16 },
        Callback = function(v)
            S.walkSpeedMine = math.clamp(tonumber(v) or 16, 16, 24)
        end,
    })
end)
if not okWalkMine then
    warn("[IndoHub] Slider menambang gagal: " .. tostring(sliderWalkMine))
end

TabMenambang:Button({
    Title = "Tambang Satu Kristal Sekarang",
    Desc = "Jalankan satu siklus menambang penuh sekali",
    Callback = function()
        task.spawn(mineOneCrystal)
    end,
})

TabMenambang:Button({
    Title = "Equip Pickaxe Terbaik Sekarang",
    Desc = "Equip pickaxe dari backpack langsung",
    Callback = function()
        local ok = ensurePickaxeEquipped()
        setMineStatus(ok and "Pickaxe ter-equip" or "Pickaxe tidak ditemukan")
    end,
})

-- Player ---------------------------------------------------------------------
local function targetName(p)
    local t = Players:FindFirstChild(tostring(p))
    return (t and (t.DisplayName or t.Name)) or tostring(p)
end

local okPlayer, errPlayer = pcall(function()
    TabPlayer:Toggle({
        Title = "Anti-AFK",
        Desc = "Mencegah kick idle saat AFK mancing.",
        Value = true,
        Callback = function(state) setAntiAfk(state) end,
    })

    TabPlayer:Toggle({
        Title = "ESP Pemain",
        Desc = "Highlight pemain lain (tidak terlihat pemain lain).",
        Value = false,
        Callback = function(state)
            S.espOn = state
            if not state then pcall(espCleanup) else pcall(espRefresh) end
        end,
    })

    S._specStatus = TabPlayer:Paragraph({ Title = "Spectate", Desc = "Target: -" })

    local specPlayers = {}
    for _, p in ipairs(othersList()) do table.insert(specPlayers, p.Name) end
    if #specPlayers == 0 then specPlayers = { "-" } end

    local ddSpectate = TabPlayer:Dropdown({
        Title = "Select Player",
        Desc = "Pilih pemain untuk di-spectate (hanya berubah saat diklik)",
        Values = specPlayers,
        Value = specPlayers[1],
        Callback = function(opt)
            -- Callback dropdown WindUI kepanggil otomatis saat UI dibuat;
            -- abaikan sampai inisialisasi selesai (cegah auto-spectate random)
            if not S._specInitDone then return end
            local name = opt
            if type(opt) == "table" then name = opt.Title or opt.Value or opt[1] end
            name = tostring(name)
            if name == "-" then return end
            local target = Players:FindFirstChild(name)
            if target and target ~= lp then
                setSpectate(target)
                pcall(function()
                    S._specStatus:SetDesc("Target: " .. (target.DisplayName or target.Name))
                end)
            end
        end,
    })

    TabPlayer:Button({
        Title = "Refresh Daftar Player",
        Desc = "Muat ulang daftar pemain",
        Callback = function()
            local names = {}
            for _, p in ipairs(othersList()) do table.insert(names, p.Name) end
            if #names == 0 then names = { "-" } end
            pcall(function() ddSpectate:Refresh(names) end)
            pcall(function() S._specStatus:SetDesc("Daftar diperbarui (" .. #names .. ")") end)
        end,
    })

    TabPlayer:Button({
        Title = "Next Player",
        Desc = "Spectate pemain berikutnya",
        Callback = function()
            local p = spectateStep(1)
            pcall(function()
                S._specStatus:SetDesc(p and ("Target: " .. (targetName(p))) or "Tidak ada player lain")
            end)
        end,
    })

    TabPlayer:Button({
        Title = "Previous Player",
        Desc = "Spectate pemain sebelumnya",
        Callback = function()
            local p = spectateStep(-1)
            pcall(function()
                S._specStatus:SetDesc(p and ("Target: " .. (targetName(p))) or "Tidak ada player lain")
            end)
        end,
    })

    TabPlayer:Button({
        Title = "Stop Spectate",
        Desc = "Kembali ke kamera sendiri",
        Callback = function()
            setSpectate(nil)
            pcall(function() S._specStatus:SetDesc("Target: -") end)
        end,
    })
end)
if not okPlayer then
    warn("[IndoHub] Tab Player gagal dibuat: " .. tostring(errPlayer))
end

-- Pengaturan -----------------------------------------------------------------
local okSettings, errSettings = pcall(function()
    TabPengaturan:Paragraph({
        Title = "UI",
        Desc = "Keybind F (PC) atau tombol pill.",
    })

    TabPengaturan:Keybind({
        Title = "Keybind Buka/Tutup UI",
        Desc = "Default: F (PC)",
        Value = "F",
        Callback = function(v) applyToggleKey(Window, v) end,
    })

    TabPengaturan:Toggle({
        Title = "Tampilkan Tombol Clouds Hub",
        Desc = "Tombol pill di sisi layar.",
        Value = true,
        Callback = function(state)
            local cg = (gethui and gethui()) or game:GetService("CoreGui")
            local gui = cg:FindFirstChild("IndoHub_ToggleGui")
            if gui then gui.Enabled = state end
        end,
    })

    TabPengaturan:Button({
        Title = "Unload Clouds Hub",
        Desc = "Matikan semua fitur & hapus UI",
        Callback = function()
            pcall(function() S.Unload() end)
        end,
    })
end)
if not okSettings then
    warn("[IndoHub] Tab Pengaturan gagal dibuat: " .. tostring(errSettings))
end

-- ===== 12. Pill toggle (draggable) ==========================================
pcall(function()
    local host = (gethui and gethui()) or game:GetService("CoreGui")
    local gui = Instance.new("ScreenGui")
    gui.Name = "IndoHub_ToggleGui"
    gui.ResetOnSpawn = false
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.Parent = host

    local btn = Instance.new("TextButton")
    btn.Name = "ToggleIndoHub"
    btn.Size = UDim2.fromOffset(118, 36)
    btn.Position = UDim2.new(0, 14, 0.5, -18)
    btn.BackgroundColor3 = Color3.fromHex("#38bdf8")
    btn.BackgroundTransparency = 0.08
    btn.Text = "☁ Clouds Hub"
    btn.TextColor3 = Color3.fromHex("#ffffff")
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 13
    btn.AutoButtonColor = true
    btn.Active = true
    btn.Draggable = true
    btn.Parent = gui

    Instance.new("UICorner", btn).CornerRadius = UDim.new(1, 0)
    local stroke = Instance.new("UIStroke", btn)
    stroke.Thickness = 1.2
    stroke.Color = Color3.fromHex("#bae6fd")
    stroke.Transparency = 0.25

    btn.MouseButton1Click:Connect(function()
        pcall(function()
            if Window and Window.Toggle then Window:Toggle() end
        end)
    end)
end)

-- ===== 13. Unload ============================================================
S.Unload = function()
    S._alive = false
    S.running = false
    pcall(function() releaseHold() end)
    setAntiAfk(false)
    pcall(espCleanup)
    setSpectate(nil)
    for _, c in ipairs(S._conn) do
        pcall(function() c:Disconnect() end)
    end
    S._conn = {}
    if afkConn then pcall(function() afkConn:Disconnect() end) afkConn = nil end
    pcall(function()
        if Window then
            if Window.Destroy then Window:Destroy() end
        end
    end)
    pcall(function()
        local host = (gethui and gethui()) or game:GetService("CoreGui")
        local gui = host:FindFirstChild("IndoHub_ToggleGui")
        if gui then gui:Destroy() end
    end)
    genv.__INDO_HUB = nil
    print("[IndoHub] unloaded")
end
genv.__INDO_HUB = S

-- Default Anti-AFK ON (toggle UI di Player tab disinkronkan)
setAntiAfk(true)

S._specInitDone = true

print("[IndoHub] loaded — input-only auto fishing Indo Hangout")
