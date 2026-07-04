-- ######################################################################
-- StbWiz — Stabilizer Setup Wizard  v1.5
-- key = "StbWiz"   folder = scripts/StbWiz/
-- Pages: Welcome > Expo > Weight > Wait > SL Gain >
--        SL Offset > Rate Gain > Summary
--   Bonus (via Summary's "Channel Direction Control" button):
--        Warning > Radio Channel Directions >
--        Self-Level and Stabilization Directional Control
-- ######################################################################

local VERSION = "StbWiz-1.6"

local toolIcon
if lcd and lcd.loadMask then
    local ok, loaded = pcall(lcd.loadMask, "gfx/icon.png")
    if ok then toolIcon = loaded end
end

-- ======================================================================
-- CONSTANTS
-- ======================================================================
local AC_CONVENTIONAL = 1
local AC_FLYING_WING  = 2
local AC_VTAIL        = 3

local PG_WELCOME   = 1
local PG_EXPO      = 2
local PG_WEIGHT    = 3
local PG_WAIT      = 4
local PG_SL_GAIN   = 5
local PG_SL_OFFSET = 6
local PG_RATE_GAIN = 7
local PG_SUMMARY   = 8
local PG_DIR_WARN  = 9   -- Warning interstitial before direction pages
local PG_RADIO     = 10  -- Radio Channel Directions - moved here (was page
                          -- 2, early in the main flow) per GRM: for
                          -- consistency, ALL direction-control pages now
                          -- sit behind the same warning interstitial,
                          -- reached only via PG_DIR_WARN's Continue button
local PG_SL_DIR    = 11  -- Directional Control page (throttle-gated) —
                          -- covers Self Level AND Stabilization axes,
                          -- including RUD (which has no Self Level
                          -- register but does have a live Stabilization
                          -- one) in a single consolidated page
local PG_MAX       = 8   -- Progress dots only go to summary; dir pages are bonus

-- Declared before any closures that reference them (forward-ref rule)
local wizPage        = PG_WELCOME
local wizPressed     = nil   -- {group=/key=, idx=, dir=} while finger is down
local wizPressTime   = nil   -- os.clock() when finger went down
local wizLastRpt     = nil   -- os.clock() of last auto-repeat fire
local wizInitialized = false
local lastModelName  = nil   -- detects a model switch happening while this
                              -- system tool is still resident (see BUG NOTE
                              -- in resetModelState() below)
local dirEdited       = false -- true once ANY direction has been tapped on
                              -- the Directional Control page this session -
                              -- drives the red pre-flight-check warning

-- Clears all tap/hold press state together (page nav, touch release,
-- tool close) so a stale pressTime/lastRpt can never survive past the
-- press itself.
local function clearPress()
    wizPressed   = nil
    wizPressTime = nil
    wizLastRpt   = nil
end

-- S.Port register addresses
local ADDR_STAB    = 0xAB   -- Rate Gain (AIL/ELE/RUD) — mirrors to stab2 at 0xC6
local ADDR_STAB2   = 0xC6   -- Stab2 Rate Gain mirror (write-only, no read)
local ADDR_AUTOLVL = 0xAC   -- Self Level gain
local ADDR_OFFSET  = 0xAF   -- Self Level offset
local ADDR_INV1    = 0xA9   -- Stab1 AIL/ELE invert
local ADDR_INV2    = 0xAA   -- Stab1 AIL2/ELE2 invert
local ADDR_INV3    = 0xC4   -- Stab2 AIL3/ELE3/RUD2 invert
local ADDR_INV4    = 0xC5   -- Stab2 AIL4/ELE4 invert
local OFFSET_BIAS  = 0x80
local GAIN_MIN, GAIN_MAX     =   0, 200
local OFFSET_MIN, OFFSET_MAX = -20,  20
local THR_DISARMED = -1000
local SG_INVERT_ON  = 0xFF
local SG_INVERT_OFF = 0x00
local SG_APPID      = 0x0C30

-- Arrow tap/hold-to-repeat timing — matches ExpStbSL3's ExpGn-style
-- pattern: single tap = STEP, hold 0.5s to start auto-repeat at 150ms,
-- hold past 2.0s to speed up to 60ms.
local STEP                       = 1
local HOLD_START, HOLD_FAST_AT   = 0.5, 2.0
local REPEAT_NORMAL, REPEAT_FAST = 0.15, 0.06

-- Var names for Expo/Weight - the 6 Vars this tool requires to exist
-- (exact names). See missingRequiredVarNames()/drawSetupRequired().
local WZ_REQUIRED = {
    "AilExpVAR","EleExpVAR","RudExpVAR",
    "AilWeightVAR","EleWeightVAR","RudWeightVAR",
}
local WZ_SCAN_NAMES = {}
for i = 1, 30 do
    WZ_SCAN_NAMES[#WZ_SCAN_NAMES+1] = "Var"..i
    WZ_SCAN_NAMES[#WZ_SCAN_NAMES+1] = "VAR"..i
end
WZ_SCAN_NAMES[#WZ_SCAN_NAMES+1] = "NEWVAR"
WZ_SCAN_NAMES[#WZ_SCAN_NAMES+1] = "NewVar"

-- ======================================================================
-- COLORS — lazy init on first paint()
-- ======================================================================
local C_BG,C_PANEL,C_DIM,C_GRAY,C_WHITE
local C_GREEN,C_RED,C_AMBER,C_CYAN,C_BLUE
local C_PURPLE,C_ORANGE,C_NORM,C_REV,ARROW_RED
local colorsReady = false

local function initColors()
    if colorsReady then return end
    C_BG      = lcd.RGB( 18,  18,  18)
    C_PANEL   = lcd.RGB( 28,  28,  28)
    C_DIM     = lcd.RGB( 70,  70,  70)
    C_GRAY    = lcd.RGB(150, 150, 150)
    C_WHITE   = lcd.RGB(240, 240, 240)
    C_GREEN   = lcd.RGB( 60, 210, 110)
    C_RED     = lcd.RGB(220,  60,  60)
    C_AMBER   = lcd.RGB(255, 170,   0)
    C_CYAN    = lcd.RGB(  0, 190, 220)
    C_BLUE    = lcd.RGB( 60, 150, 255)
    C_PURPLE  = lcd.RGB(190,  90, 230)
    C_ORANGE  = lcd.RGB(255, 165,  40)
    C_NORM    = lcd.RGB( 60, 210, 110)
    C_REV     = lcd.RGB(220,  60,  60)
    ARROW_RED = lcd.RGB(255,  50,  50)
    colorsReady = true
end

-- ======================================================================
-- CONFIG STATE
-- ======================================================================
local cfg = {
    acType  = AC_CONVENTIONAL,
    hasStab = true,
    dualAil = false,
    dualEle = false,
}

-- ======================================================================
-- CHANNEL MAP
-- ======================================================================
local chMap = {}

local function buildChMap()
    chMap = {}
    if cfg.acType == AC_FLYING_WING then
        chMap[#chMap+1]={label="L.ELEVON",chIdx=0,sl={ADDR_INV1,1},st={ADDR_INV3,1}}
        chMap[#chMap+1]={label="R.ELEVON",chIdx=1,sl={ADDR_INV1,2},st={ADDR_INV3,2}}
    elseif cfg.acType == AC_VTAIL then
        chMap[#chMap+1]={label="AIL",  chIdx=0,sl={ADDR_INV1,1},st={ADDR_INV3,1}}
        chMap[#chMap+1]={label="RUD-V",chIdx=1,sl={ADDR_INV1,2},st={ADDR_INV3,2}}
        chMap[#chMap+1]={label="ELE-V",chIdx=3,sl=nil,          st={ADDR_INV3,3}}
        if cfg.dualAil then
            chMap[#chMap+1]={label="AIL2",chIdx=4,sl={ADDR_INV2,1},st={ADDR_INV4,1}}
        end
    else -- CONVENTIONAL
        chMap[#chMap+1]={label="AIL",chIdx=0,sl={ADDR_INV1,1},st={ADDR_INV3,1}}
        chMap[#chMap+1]={label="ELE",chIdx=1,sl={ADDR_INV1,2},st={ADDR_INV3,2}}
        chMap[#chMap+1]={label="RUD",chIdx=3,sl=nil,          st={ADDR_INV3,3}}
        if cfg.dualAil then
            chMap[#chMap+1]={label="AIL2",chIdx=4,sl={ADDR_INV2,1},st={ADDR_INV4,1}}
        end
        if cfg.dualEle then
            chMap[#chMap+1]={label="ELE2",chIdx=5,sl={ADDR_INV2,2},st={ADDR_INV4,2}}
        end
    end
end

-- ======================================================================
-- DIRECTION STATE
-- ======================================================================
local radioDir = {}
local slDir    = {}
local stDir    = {}

local function readRadioDirs()
    local seen = {}
    for _, ch in ipairs(chMap) do
        if not seen[ch.chIdx] then
            seen[ch.chIdx] = true
            local ok, c = pcall(model.getChannel, ch.chIdx)
            if ok and c then
                local dok, dv = pcall(function() return c:direction() end)
                if dok then radioDir[ch.chIdx] = (dv == -1) end
            end
        end
    end
end

local function writeRadioDir(chIdx, reversed)
    local ok, c = pcall(model.getChannel, chIdx)
    if not ok or not c then return end
    pcall(function() c:direction(reversed and -1 or 1) end)
    local dok, dv = pcall(function() return c:direction() end)
    if dok then radioDir[chIdx] = (dv == -1) end
end

-- ======================================================================
-- EXPO / WEIGHT STATE
-- ======================================================================
local egExpo     = {0, 0, 0}
local egWeight   = {100, 100, 100}
local egVarSrcs  = {nil,nil,nil,nil,nil,nil}
local egLoaded   = {false,false,false,false,false,false}
local egLastSent = {nil,nil,nil,nil,nil,nil}

-- Shared tap/hold step for Expo and Weight cells. Called once on
-- TOUCH_START (immediate step) and again from wakeup() on hold-repeat,
-- using the SAME step size both times (ExpStbSL3 pattern). Only
-- changes the value — press-state (pressTime/lastRpt) is managed by
-- the caller so a repeat-fire never resets the hold timer.
local function egApplyStep(group, idx, dir)
    if group == "expo" then
        egExpo[idx] = math.max(0, math.min(100, egExpo[idx] + dir*STEP))
    else
        egWeight[idx] = math.max(0, math.min(100, egWeight[idx] + dir*STEP))
    end
end

-- Called from a cell's TOUCH_START zone: applies the first step and
-- arms the press state so wakeup() can auto-repeat while held.
local function egStep(group, idx, dir)
    egApplyStep(group, idx, dir)
    wizPressed   = {group=group, idx=idx, dir=dir}
    wizPressTime = os.clock()
    wizLastRpt   = nil
end

local allVarsLoaded = false  -- true once all 6 Var sources resolved+seeded

-- =====================================================================
-- REQUIRED-VAR GATE (KB Appendix V, hardware-confirmed) - this tool
-- cannot create a brand-new Var (no Lua API for that, KB W1/V1), but it
-- CAN rename an existing placeholder Var via src:name() - so before
-- blocking, it scans for leftover default-named Vars (Var1..Var30,
-- VAR1..VAR30, NEWVAR, NewVar) and renames whichever are needed. Only
-- if there still aren't enough placeholders to cover all 6 does it
-- fall through to the blocking "exit and create them" screen. Restored
-- per GRM - this is the same SCAN/RENAME mechanism previously tied to
-- the Expo page (page 3), just run automatically as part of the
-- upfront gate now, before PG_WELCOME is ever shown, instead of only
-- once you happened to reach page 3.
-- =====================================================================
local wzLog          = {}
local wzPhase        = "IDLE"   -- IDLE / SCAN / RENAME / DONE
local wzDoWork       = false
local wzScanIdx      = 0
local wzFound        = {}
local wzPlaceholders = {}
local wzAllDone      = false    -- true when all 6 confirmed present

local function wzIsRequired(name)
    for _, n in ipairs(WZ_REQUIRED) do
        if n == name then return true end
    end
    return false
end

local function wzStart()
    wzPhase        = "SCAN"
    wzScanIdx      = 0
    wzFound        = {}
    wzPlaceholders = {}
    wzLog          = {}
    wzAllDone      = false
    wzDoWork       = true
end

-- Phase: SCAN (one required name per tick, then a single placeholder
-- sweep once all 6 required names have been checked)
local function wzDoScan()
    wzScanIdx = wzScanIdx + 1

    if wzScanIdx <= #WZ_REQUIRED then
        local nm = WZ_REQUIRED[wzScanIdx]
        local ok, s = pcall(system.getSource, {name=nm})
        if ok and s then
            wzFound[nm] = s
            wzLog[#wzLog+1] = {text="  FOUND    "..nm, col=C_GREEN}
        else
            wzLog[#wzLog+1] = {text="  MISSING  "..nm, col=C_RED}
        end
        wzPhase  = "SCAN"
        wzDoWork = true
        return
    end

    wzPlaceholders = {}
    for _, nm in ipairs(WZ_SCAN_NAMES) do
        if not wzIsRequired(nm) then
            local ok, s = pcall(system.getSource, {name=nm})
            if ok and s then
                wzPlaceholders[#wzPlaceholders+1] = {name=nm, src=s}
            end
        end
    end

    local missing = 0
    for _, nm in ipairs(WZ_REQUIRED) do
        if not wzFound[nm] then missing=missing+1 end
    end
    if missing == 0 then
        wzLog[#wzLog+1] = {text="All 6 Vars found.", col=C_GREEN}
        wzAllDone=true; wzPhase="DONE"; wzDoWork=false
    else
        wzLog[#wzLog+1] = {
            text=string.format("Found %d/6. %d placeholders available.",
                6-missing, #wzPlaceholders), col=C_AMBER}
        wzPhase="RENAME"; wzDoWork=true
    end
end

-- Phase: RENAME (one per tick)
local function wzDoRename()
    local target = nil
    for _, nm in ipairs(WZ_REQUIRED) do
        if not wzFound[nm] then target=nm; break end
    end
    if not target then
        local allOk = true
        for _, nm in ipairs(WZ_REQUIRED) do
            if not wzFound[nm] then allOk=false; break end
        end
        wzAllDone = allOk
        wzLog[#wzLog+1] = {
            text=allOk and "All Vars ready." or
                "Done (some missing — create more Vars in Ethos).",
            col=allOk and C_GREEN or C_AMBER}
        wzPhase="DONE"; wzDoWork=false; return
    end
    if #wzPlaceholders == 0 then
        wzLog[#wzLog+1] = {text="No placeholders left.", col=C_RED}
        wzAllDone = false
        wzPhase="DONE"; wzDoWork=false; return
    end
    local ph = table.remove(wzPlaceholders, 1)
    local ok, err = pcall(function() ph.src:name(target) end)
    if not ok then
        wzLog[#wzLog+1] = {text="FAIL: "..tostring(err), col=C_RED}
        wzPhase="DONE"; wzDoWork=false; return
    end
    local vok, vs = pcall(system.getSource, {name=target})
    wzFound[target] = (vok and vs) and vs or nil
    wzLog[#wzLog+1] = {text=ph.name.." -> "..target, col=C_GREEN}
    wzPhase="RENAME"; wzDoWork=true
end

local function wzWakeupTick()
    if wzPhase == "IDLE" then
        wzStart()
        return
    end
    if wzDoWork then
        wzDoWork = false
        if     wzPhase=="SCAN"   then wzDoScan()
        elseif wzPhase=="RENAME" then wzDoRename()
        end
    end
end

-- Returns a list of the still-missing required Var names. Empty once
-- wzPhase=="DONE" and wzAllDone==true.
local function missingRequiredVarNames()
    local missing = {}
    for _, nm in ipairs(WZ_REQUIRED) do
        if not wzFound[nm] then missing[#missing+1] = nm end
    end
    return missing
end

-- ======================================================================
-- S.PORT ENGINE
-- ======================================================================
local sgSensor    = nil
local sgTlm       = false
local sgTlmSrc    = nil
local sgPacked    = {}
local sgLoaded    = {}
local invState    = {}
local invMods     = {}   -- pending writes: {addr, value}
local chDirQ      = {}   -- pending radio dir writes: {chIdx, reversed}
local reqState    = "IDLE"
local reqAddr     = nil
local reqDeadline = 0
local sgLastWrite = {}
local SG_REQ_TIMEOUT = 1.0
local SG_WRITE_INT   = 0.25

-- Self Level gain/offset + Rate Gain (AIL/ELE/RUD)
local sgVals = {
    ailA={addr=ADDR_AUTOLVL,sub=1,v=0,min=GAIN_MIN,  max=GAIN_MAX  },
    eleA={addr=ADDR_AUTOLVL,sub=2,v=0,min=GAIN_MIN,  max=GAIN_MAX  },
    ailO={addr=ADDR_OFFSET, sub=1,v=0,min=OFFSET_MIN,max=OFFSET_MAX},
    eleO={addr=ADDR_OFFSET, sub=2,v=0,min=OFFSET_MIN,max=OFFSET_MAX},
    ailR={addr=ADDR_STAB,   sub=1,v=0,min=GAIN_MIN,  max=GAIN_MAX  },
    eleR={addr=ADDR_STAB,   sub=2,v=0,min=GAIN_MIN,  max=GAIN_MAX  },
    rudR={addr=ADDR_STAB,   sub=3,v=0,min=GAIN_MIN,  max=GAIN_MAX  },
}

-- Sub index: 1=low byte, 2=mid byte, 3=high byte (matches ExpStbSL3)
local function sgByteAt(packed, sub)
    if not packed then return 0 end
    return math.floor(packed / (256 ^ (sub-1))) % 256
end

-- Build invert packed value from invState for a register address.
-- Low byte = sub1, mid byte = sub2, high byte = sub3.
-- Values: 0xFF=inverted, 0x00=normal (confirmed TW8SR format)
local function sgBuildInv(addr)
    local s  = invState[addr] or {}
    local D1 = s[1] and SG_INVERT_ON or SG_INVERT_OFF
    local D2 = s[2] and SG_INVERT_ON or SG_INVERT_OFF
    local D3 = s[3] and SG_INVERT_ON or SG_INVERT_OFF
    return D1 + D2*256 + D3*65536
end

-- Build gain/offset packed value from sgVals for a register address.
-- Read-modify-write: starts from last received packed, overlays sgVals.
local function sgBuildGainPacked(addr)
    local packed = sgPacked[addr] or 0
    for _, sv in pairs(sgVals) do
        if sv.addr == addr then
            local raw = sv.v
            if addr == ADDR_OFFSET then raw = raw + OFFSET_BIAS end
            raw = math.max(0, math.min(255, raw))
            -- Place raw into correct byte position
            local lo  = packed % 256
            local mid = math.floor(packed/256) % 256
            local hi  = math.floor(packed/65536) % 256
            if sv.sub == 1 then lo  = raw
            elseif sv.sub == 2 then mid = raw
            else hi = raw end
            packed = lo + mid*256 + hi*65536
        end
    end
    return packed
end

-- Shared tap/hold step for Self Level Gain/Offset and Stabilization Gain
-- cells (all driven off sgVals[key]). Only changes the value and queues
-- the S.Port write — press-state is managed by the caller so a
-- repeat-fire never resets the hold timer.
local function sgApplyStep(key, dir)
    local sv = sgVals[key]
    sv.v = math.max(sv.min, math.min(sv.max, sv.v + dir*STEP))
    invMods[#invMods+1] = {sv.addr, sgBuildGainPacked(sv.addr)}
end

-- Called from a cell's TOUCH_START zone: applies the first step and
-- arms the press state so wakeup() can auto-repeat while held.
local function sgStep(key, dir)
    sgApplyStep(key, dir)
    wizPressed   = {key=key, dir=dir}
    wizPressTime = os.clock()
    wizLastRpt   = nil
end

local function sgApplyLoaded(addr, packed)
    sgPacked[addr] = packed
    sgLoaded[addr] = true
    if addr==ADDR_INV1 or addr==ADDR_INV2 or
       addr==ADDR_INV3 or addr==ADDR_INV4 then
        local s = invState[addr] or {}
        -- Compare against SG_INVERT_ON (0xFF), confirmed TW8SR format
        s[1] = sgByteAt(packed,1) == SG_INVERT_ON
        s[2] = sgByteAt(packed,2) == SG_INVERT_ON
        s[3] = sgByteAt(packed,3) == SG_INVERT_ON
        invState[addr] = s
        for _, ch in ipairs(chMap) do
            if ch.sl and ch.sl[1]==addr then slDir[ch.chIdx]=s[ch.sl[2]] end
            if ch.st and ch.st[1]==addr then stDir[ch.chIdx]=s[ch.st[2]] end
        end
    else
        for _, sv in pairs(sgVals) do
            if sv.addr==addr then
                local raw = sgByteAt(packed, sv.sub)
                sv.v = addr==ADDR_OFFSET and raw-OFFSET_BIAS or raw
            end
        end
    end
end

local function sgEnsureSensor()
    if sgSensor then return sgSensor end
    local ok, s = pcall(sport.getSensor, SG_APPID)
    if ok and s then sgSensor=s end
    return sgSensor
end

local function sgTryRequest(addr)
    if not sgEnsureSensor() then return false end
    local ok, res = pcall(function() return sgSensor:requestParameter(addr) end)
    return ok and res
end

local function sgTryGetParam()
    if not sgEnsureSensor() then return nil end
    local ok, v = pcall(function() return sgSensor:getParameter() end)
    if ok then return v end
    return nil
end

local function sgTryWrite(addr, value)
    if not sgEnsureSensor() then return false end
    local ok, res = pcall(function() return sgSensor:writeParameter(addr, value) end)
    return ok and res
end

local function sgCheckTlm()
    if not sgTlmSrc then
        local ok, src = pcall(system.getSource,
            {category=CATEGORY_SYSTEM_EVENT, member=TELEMETRY_ACTIVE})
        if ok and src then sgTlmSrc=src end
    end
    local active = false
    if sgTlmSrc then
        local ok, v = pcall(function() return sgTlmSrc:value() end)
        active = ok and v ~= nil and v > 0
    end
    if not active and sgTlm then
        sgLoaded={}; sgPacked={}; reqState="IDLE"; sgSensor=nil
    end
    sgTlm = active
end

-- Addresses to poll — stab2 gain removed, only inv and SL gain/offset.
-- 0xFE (handshake) is deliberately NOT in this list - it's gated
-- explicitly in sgPoll() below, not left to incidental ordering.
local ADDR_HANDSHAKE = 0xFE
local POLL_ADDRS = {
    ADDR_INV1, ADDR_INV2, ADDR_INV3, ADDR_INV4,
    ADDR_AUTOLVL, ADDR_OFFSET, ADDR_STAB,
}
local pollIdx = 1

local function sgPoll()
    -- Handle in-flight request (covers the handshake request too - this
    -- branch doesn't care which address is being awaited)
    if reqState=="WAIT" then
        local raw = sgTryGetParam()
        if raw ~= nil then
            local echo = raw % 256
            -- 0xC5 echoes 0xC4 on TW8SR (group base address)
            local match = (echo==reqAddr) or
                          (reqAddr==ADDR_INV4 and echo==ADDR_INV3)
            if match then
                sgApplyLoaded(reqAddr, math.floor(raw/256))
                reqState="IDLE"
                return true   -- new data loaded - repaint needed
            end
        elseif os.clock() >= reqDeadline then
            reqState="IDLE"
        end
        return false
    end
    -- Handshake gate (CONFIRMED, KB Appendix N/T2 + FrSky's own
    -- stab1.lua REMOTE_DEVICE): the 0xFE handshake must complete
    -- before the receiver accepts ANY other read or write. Checked
    -- explicitly here, ahead of both the write-drain and the poll
    -- loop below, so this holds regardless of POLL_ADDRS ordering.
    if not sgLoaded[ADDR_HANDSHAKE] then
        if sgTryRequest(ADDR_HANDSHAKE) then
            reqState    = "WAIT"
            reqAddr     = ADDR_HANDSHAKE
            reqDeadline = os.clock() + SG_REQ_TIMEOUT
        end
        return false
    end
    -- Drain one write (inverts or gain)
    if #invMods > 0 then
        local m = table.remove(invMods, 1)
        local now = os.clock()
        if not sgLastWrite[m[1]] or now-sgLastWrite[m[1]] >= SG_WRITE_INT then
            if sgTryWrite(m[1], m[2]) then
                sgLastWrite[m[1]] = now
                -- Mirror rate gain writes to stab2 (confirmed ExpStbSL3 pattern)
                if m[1] == ADDR_STAB then
                    sgTryWrite(ADDR_STAB2, m[2])
                end
            end
        end
        return false   -- write queued/sent - cells already reflect the
                        -- new value from the tap itself, no repaint needed
    end
    -- Drain one radio dir write
    if #chDirQ > 0 then
        local e = table.remove(chDirQ, 1)
        writeRadioDir(e[1], e[2])
        if #chDirQ==0 then readRadioDirs() end
        return true   -- radioDir cache updated - repaint needed
    end
    -- Poll next unloaded address
    local start = pollIdx
    repeat
        local addr = POLL_ADDRS[pollIdx]
        pollIdx = (pollIdx % #POLL_ADDRS) + 1
        if not sgLoaded[addr] then
            if sgTryRequest(addr) then
                reqState    = "WAIT"
                reqAddr     = addr
                reqDeadline = os.clock() + SG_REQ_TIMEOUT
            end
            return false
        end
    until pollIdx==start
    return false
end

-- ======================================================================
-- THROTTLE
-- ======================================================================
local thrSrc = nil

local function ensureThrottle()
    if thrSrc then return end
    local ok, s = pcall(system.getSource, {name="Throttle"})
    if ok and s then thrSrc=s end
end

-- Returns (disarmed, unknown). Fails CLOSED: if the throttle source
-- can't be resolved or read, this is safety-relevant (gates live
-- servo-direction edits), so "can't verify" must NOT be treated as
-- "safe" - unlike the previous version, which returned true (disarmed)
-- when thrSrc was nil, silently permitting edits with no real throttle
-- check behind them. unknown=true lets callers show an accurate
-- message instead of the misleading "THROTTLE ACTIVE".
local function isDisarmed()
    ensureThrottle()
    if not thrSrc then return false, true end
    local ok, v = pcall(function() return thrSrc:value() end)
    if (not ok) or (type(v)~="number") then return false, true end
    return (v<=THR_DISARMED), false
end

-- ======================================================================
-- TOUCH ZONES
-- ======================================================================
local zones = {}

local function addZone(x, y, w, h, fn)
    zones[#zones+1] = {x=x,y=y,w=w,h=h,fn=fn}
end

-- ======================================================================
-- DRAW PRIMITIVES
-- ======================================================================
local BTN_H = 48
local BTN_W = 200
local NAV_H = 56

local function drawBtn(x, y, w, h, label, col, dim)
    lcd.color(C_PANEL)
    lcd.drawFilledRectangle(x, y, w, h)
    lcd.color(dim and C_DIM or col)
    lcd.drawRectangle(x, y, w, h)
    lcd.font(FONT_STD)
    lcd.color(dim and C_DIM or C_WHITE)
    local tw, th = lcd.getTextSize(label)
    lcd.drawText(x+math.floor((w-tw)/2), y+math.floor((h-th)/2), label)
end

local function drawChoiceBtn(x, y, w, h, label, selected, col)
    lcd.color(selected and col or C_PANEL)
    lcd.drawFilledRectangle(x, y, w, h)
    lcd.color(col)
    lcd.drawRectangle(x, y, w, h)
    lcd.font(FONT_STD)
    lcd.color(selected and C_BG or col)
    local tw, th = lcd.getTextSize(label)
    lcd.drawText(x+math.floor((w-tw)/2), y+math.floor((h-th)/2), label)
end

local function drawDirBtn(x, y, w, h, reversed, editable)
    local label = reversed and "REV" or "NORM"
    local col   = (not editable) and C_DIM or (reversed and C_REV or C_NORM)
    lcd.color(C_PANEL)
    lcd.drawFilledRectangle(x, y, w, h)
    lcd.color(col)
    lcd.drawRectangle(x, y, w, h)
    lcd.font(FONT_STD)
    lcd.color(editable and C_WHITE or C_DIM)
    local tw, th = lcd.getTextSize(label)
    lcd.drawText(x+math.floor((w-tw)/2), y+math.floor((h-th)/2), label)
end

local function drawArrowCell(x, y, w, h, valStr, col, pressDir, loaded)
    lcd.color(lcd.RGB(22,22,22))
    lcd.drawFilledRectangle(x, y, w, h)
    local midY = y + math.floor(h/2)
    lcd.color(C_DIM)
    lcd.drawLine(x+4, midY, x+w-4, midY)
    lcd.color(loaded and col or C_DIM)
    lcd.drawRectangle(x, y, w, h)
    local cax      = x + math.floor(w/2)
    local pad2     = 6
    local arrZoneH = math.floor(h*0.30)
    local headW    = math.floor(w*0.55)
    local stemW    = math.floor(headW*0.40)
    local headH    = math.floor(arrZoneH*0.55)
    local stemH    = arrZoneH - headH
    local headHW   = math.floor(headW/2)
    local stemHW   = math.floor(stemW/2)
    -- Up arrow
    lcd.color(pressDir==1 and ARROW_RED or (loaded and col or C_DIM))
    local uy = y + pad2
    lcd.drawFilledTriangle(cax,uy, cax-headHW,uy+headH, cax+headHW,uy+headH)
    lcd.drawFilledRectangle(cax-stemHW, uy+headH, stemW, stemH)
    -- Down arrow
    lcd.color(pressDir==-1 and ARROW_RED or (loaded and col or C_DIM))
    local dy = y + h - pad2 - arrZoneH
    lcd.drawFilledRectangle(cax-stemHW, dy, stemW, stemH)
    lcd.drawFilledTriangle(cax,dy+stemH+headH, cax-headHW,dy+stemH, cax+headHW,dy+stemH)
    -- Value text
    local numAreaH = h - arrZoneH*2 - pad2*2 - 8
    for _, f in ipairs({FONT_XL,FONT_L,FONT_STD,FONT_S,FONT_XXS}) do
        lcd.font(f)
        local vw, vh = lcd.getTextSize(valStr)
        if vw<=w-12 and vh<=numAreaH then
            lcd.color(loaded and C_WHITE or C_DIM)
            lcd.drawText(x+math.floor((w-vw)/2), midY-math.floor(vh/2), valStr)
            break
        end
    end
end

local function drawNavBar(sw, sh, page)
    -- Direction warning and direction pages have their own controls
    if page == PG_DIR_WARN or page == PG_RADIO or page == PG_SL_DIR then return end

    local y = sh - NAV_H
    lcd.color(C_PANEL)
    lcd.drawFilledRectangle(0, y, sw, NAV_H)
    lcd.color(C_DIM)
    lcd.drawLine(0, y, sw, y)

    -- BACK button
    local canBack = page > PG_WELCOME
    drawBtn(16, y+4, 120, NAV_H-8, "< BACK", C_GRAY, not canBack)
    if canBack then
        addZone(16, y+4, 120, NAV_H-8, function()
            wizPage = wizPage - 1
            while not cfg.hasStab and
                  wizPage>=PG_WAIT and wizPage<=PG_RATE_GAIN do
                wizPage = wizPage - 1
            end
            clearPress()
        end)
    end

    -- Step counter
    lcd.font(FONT_S); lcd.color(C_GRAY)
    local stepStr = string.format("Step %d of %d", page, PG_MAX)
    local ssw, ssh = lcd.getTextSize(stepStr)
    lcd.drawText(math.floor((sw-ssw)/2), y+math.floor((NAV_H-ssh)/2), stepStr)

    -- NEXT or "Press RTN to Exit".
    -- KB note (Y1 vs F3e, reconciled by hardware test): Y1 found
    -- system.exit() lands on the wrong SYS menu item (confirmed on this
    -- radio: it lands on Date & Time) - not acceptable. F3e's proposed
    -- trade-off (accept that landing page in exchange for a guaranteed
    -- close() call) is not worth it here, because the emergency-mode
    -- crash fix no longer depends on close() firing at all - the
    -- model-change guard at the top of wakeup() (see resetModelState())
    -- runs every tick regardless of how the tool is exited, RTN included.
    -- So there's nothing to gain from forcing system.exit() and a real
    -- cost (dumping the user on Date & Time). Back to informational only.
    lcd.font(FONT_S)
    local isLast = page==PG_SUMMARY
    local nextLbl = isLast and "Press RTN to Exit" or "NEXT >"
    local nlw, _  = lcd.getTextSize(nextLbl)
    local btnW    = math.max(140, nlw + 64)
    local nx = sw - 16 - btnW
    local nextCol = isLast and C_GRAY or C_CYAN
    if isLast then
        -- Informational only (see KB note above) - deliberately no
        -- box/border here, unlike a real button. RTN is a physical
        -- button on the radio, not a touchscreen control, so this
        -- should read as a message, not something to tap.
        local tw, th = lcd.getTextSize(nextLbl)
        lcd.color(nextCol)
        lcd.drawText(nx+math.floor((btnW-tw)/2), y+4+math.floor((NAV_H-8-th)/2), nextLbl)
    else
        drawBtn(nx, y+4, btnW, NAV_H-8, nextLbl, nextCol, false)
    end
    addZone(nx, y+4, btnW, NAV_H-8, function()
        if isLast then
            -- No system.exit() - confirmed on hardware to land on the
            -- wrong SYS menu item (Date & Time). User presses RTN on
            -- the radio to exit cleanly instead.
            clearPress()
        else
            wizPage = wizPage + 1
            while not cfg.hasStab and
                  wizPage>=PG_WAIT and wizPage<=PG_RATE_GAIN do
                wizPage = wizPage + 1
            end
            clearPress()
        end
    end)

    -- Progress dots (summary = last dot)
    local dotSz  = 8
    local dotGap = 14
    local dotsW  = PG_MAX*dotGap - (dotGap-dotSz)
    local dx0    = math.floor((sw-dotsW)/2)
    local dotsY  = y - 14
    for i = 1, PG_MAX do
        local skip = not cfg.hasStab and i>=PG_WAIT and i<=PG_RATE_GAIN
        local dcx  = dx0 + (i-1)*dotGap
        if skip then lcd.color(lcd.RGB(35,35,35))
        elseif i==page then lcd.color(C_CYAN)
        elseif i<page then lcd.color(C_GREEN)
        else lcd.color(C_DIM) end
        lcd.drawFilledRectangle(dcx, dotsY, dotSz, dotSz)
    end
end

local function drawPageHeader(title, col, sw)
    local hdrH = 40
    lcd.color(C_PANEL)
    lcd.drawFilledRectangle(0, 0, sw, hdrH)
    lcd.font(FONT_STD)
    lcd.color(col)
    local tw, th = lcd.getTextSize(title)
    lcd.drawText(math.floor((sw-tw)/2), math.floor((hdrH-th)/2), title)
    lcd.color(C_DIM)
    lcd.drawLine(0, hdrH, sw, hdrH)
    return hdrH
end

-- ======================================================================
-- REQUIRED-VAR GATE SCREEN - shown instead of every normal page,
-- including PG_WELCOME, whenever missingRequiredVarNames() is
-- non-empty (see paint()). Purely informational, no touch zones -
-- matches the "Press RTN to Exit" convention elsewhere in this file
-- (no box/border, doesn't look like a tappable button), since there is
-- nothing this tool can do to fix a missing Var itself: creating a new
-- Var requires the Models > Vars menu, which is outside this tool.
-- Same wording/behavior as ExpStb31.lua's drawSetupRequired() per GRM -
-- both tools must react identically to this condition.
-- ======================================================================
local function drawSetupRequired(sw, sh, missing)
    local margin = 24
    local y = 30

    lcd.font(FONT_L); lcd.color(C_RED)
    local title = "SETUP REQUIRED"
    local tw, th = lcd.getTextSize(title)
    lcd.drawText(math.floor((sw - tw) / 2), y, title)
    y = y + th + 24

    lcd.font(FONT_STD); lcd.color(C_WHITE)
    local msg = string.format(
        "This tool checked for spare Vars to reuse and still needs %d more.",
        #missing)
    lcd.drawText(margin, y, msg)
    y = y + 40

    local steps = {
        "To fix:",
        "1. Press RTN to exit this tool.",
        "2. Go to Model > Vars.",
        "3. Tap [+] to add one Var, then long-press it and",
        "   choose Clone - clone it until you have 6 total:",
        "   Var1, Var2, Var3, Var4, Var5, Var6. Leave the",
        "   default names and default settings - do not rename",
        "   anything.",
        "4. Reopen this tool - it finds and renames them",
        "   automatically.",
    }
    for _, line in ipairs(steps) do
        lcd.color(C_WHITE)
        lcd.drawText(margin, y, line)
        y = y + 26
    end

    lcd.font(FONT_XS); lcd.color(C_GRAY)
    lcd.drawText(margin, sh - 30, "v" .. VERSION)
end

-- Lightweight status screen shown while wzPhase is SCAN or RENAME -
-- normally only visible for a handful of ticks (well under a second).
-- Shows the same FOUND/MISSING/RENAMED log the Expo-page auto-scan
-- used to print, just shown upfront now instead of on page 3.
local function drawCheckingVars(sw, sh)
    local margin = 24
    local y = 30
    lcd.font(FONT_L); lcd.color(C_WHITE)
    local title = "Checking Var setup..."
    local tw, th = lcd.getTextSize(title)
    lcd.drawText(math.floor((sw - tw) / 2), y, title)
    y = y + th + 20

    lcd.font(FONT_S)
    local maxLines = math.floor((sh - y - 20) / 22)
    local total = #wzLog
    local si = total > maxLines and (total - maxLines + 1) or 1
    for i = si, total do
        local ln = wzLog[i]
        lcd.color(ln.col)
        lcd.drawText(margin, y, ln.text)
        y = y + 22
    end
end

-- ======================================================================
-- PAGE 1: WELCOME / CONFIG
-- ======================================================================
local function paintWelcome(sw, sh)
    local hdrH  = drawPageHeader("Welcome — Stabilizer Setup Wizard", C_CYAN, sw)
    local cY    = hdrH + 10
    local margin = 20

    lcd.font(FONT_S); lcd.color(C_GRAY)
    lcd.drawText(margin, cY,
        "Configure your aircraft and receiver. Model must already exist in Ethos.")
    cY = cY + 30

    lcd.font(FONT_S); lcd.color(C_WHITE)
    lcd.drawText(margin, cY, "Aircraft Type:")
    cY = cY + 24
    local acLabels = {"CONVENTIONAL","FLYING WING","V-TAIL"}
    local acCols   = {C_BLUE, C_GREEN, C_PURPLE}
    local acBW = math.floor((sw - margin*2 - 16) / 3)
    for i = 1, 3 do
        local bx = margin + (i-1)*(acBW+8)
        drawChoiceBtn(bx, cY, acBW, BTN_H, acLabels[i], cfg.acType==i, acCols[i])
        local bi = i
        addZone(bx, cY, acBW, BTN_H, function()
            cfg.acType=bi; buildChMap(); readRadioDirs()
        end)
    end
    cY = cY + BTN_H + 18

    lcd.font(FONT_S); lcd.color(C_WHITE)
    lcd.drawText(margin, cY, "Does your receiver have Self-Level / Stabilization?")
    cY = cY + 24
    for i, lbl in ipairs({"YES","NO"}) do
        local sel = (i==1)==cfg.hasStab
        local bx  = margin + (i-1)*(BTN_W+12)
        drawChoiceBtn(bx, cY, BTN_W, BTN_H, lbl, sel,
            i==1 and C_GREEN or C_AMBER)
        local iv = (i==1)
        addZone(bx, cY, BTN_W, BTN_H, function() cfg.hasStab=iv end)
    end
    cY = cY + BTN_H + 18

    if cfg.acType ~= AC_FLYING_WING then
        lcd.font(FONT_S); lcd.color(C_WHITE)
        lcd.drawText(margin, cY, "Dual Aileron Servos?")
        cY = cY + 24
        for i, lbl in ipairs({"YES","NO"}) do
            local sel = (i==1)==cfg.dualAil
            local bx  = margin + (i-1)*(BTN_W+12)
            drawChoiceBtn(bx, cY, BTN_W, BTN_H, lbl, sel, C_ORANGE)
            local iv = (i==1)
            addZone(bx, cY, BTN_W, BTN_H, function()
                cfg.dualAil=iv; buildChMap(); readRadioDirs()
            end)
        end
        cY = cY + BTN_H + 18
    end

    if cfg.acType == AC_CONVENTIONAL then
        lcd.font(FONT_S); lcd.color(C_WHITE)
        lcd.drawText(margin, cY, "Dual Elevator Servos?")
        cY = cY + 24
        for i, lbl in ipairs({"YES","NO"}) do
            local sel = (i==1)==cfg.dualEle
            local bx  = margin + (i-1)*(BTN_W+12)
            drawChoiceBtn(bx, cY, BTN_W, BTN_H, lbl, sel, C_PURPLE)
            local iv = (i==1)
            addZone(bx, cY, BTN_W, BTN_H, function()
                cfg.dualEle=iv; buildChMap(); readRadioDirs()
            end)
        end
    end
end

-- ======================================================================
-- PAGE 2: RADIO CHANNEL DIRECTIONS
-- ======================================================================
local function paintRadioDirs(sw, sh)
    local hdrH    = drawPageHeader("Radio Channel Directions", C_BLUE, sw)
    local cY      = hdrH + 10
    local disarmed, thrUnknown = isDisarmed()
    local margin   = 20

    lcd.font(FONT_STD)
    if thrUnknown then
        lcd.color(C_RED)
        lcd.drawText(margin, cY,
            "THROTTLE STATE UNKNOWN — Cannot verify. Editing disabled.")
    elseif disarmed then
        lcd.color(C_GREEN)
        lcd.drawText(margin, cY, "THROTTLE DISARMED — Safe to change direction.")
    else
        lcd.color(C_RED)
        lcd.drawText(margin, cY,
            "THROTTLE ACTIVE — Lower throttle before changing direction.")
    end
    cY = cY + 30
    -- Permanent caution regardless of throttle state
    lcd.font(FONT_S); lcd.color(C_AMBER)
    lcd.drawText(margin, cY,
        "CAUTION: Direction changes affect live servo output. Do not change during flight.")
    cY = cY + 24

    lcd.font(FONT_S); lcd.color(C_GRAY)
    lcd.drawText(margin, cY,
        "Move each control and confirm direction. Tap NORM/REV to reverse.")
    cY = cY + 26
    local n = #chMap
    if n==0 then return end
    local cellW = math.floor((sw - margin*2 - 12*(n-1)) / n)
    local cellH = sh - cY - NAV_H - 30
    local lblH  = 32

    for i, ch in ipairs(chMap) do
        local cx  = margin + (i-1)*(cellW+12)
        local rev = radioDir[ch.chIdx] or false
        lcd.font(FONT_STD); lcd.color(C_BLUE)
        local lw, lh = lcd.getTextSize(ch.label)
        lcd.drawText(cx+math.floor((cellW-lw)/2),
                     cY+math.floor((lblH-lh)/2), ch.label)
        local bh = cellH - lblH - 4
        drawDirBtn(cx, cY+lblH+4, cellW, bh, rev, disarmed)
        if disarmed then
            local ci = ch.chIdx
            addZone(cx, cY+lblH+4, cellW, bh, function()
                local newRev = not (radioDir[ci] or false)
                chDirQ[#chDirQ+1] = {ci, newRev}
                radioDir[ci] = newRev
            end)
        end
    end

    -- Custom nav bar: BACK to warning, NEXT to Self-Level/Stab Directional
    -- Control - this page moved out of the main linear flow (KB per GRM,
    -- consistency: all direction-control pages sit behind the same
    -- warning interstitial now).
    local y = sh - NAV_H
    lcd.color(C_PANEL)
    lcd.drawFilledRectangle(0, y, sw, NAV_H)
    lcd.color(C_DIM)
    lcd.drawLine(0, y, sw, y)
    drawBtn(16, y+4, 120, NAV_H-8, "< BACK", C_GRAY, false)
    addZone(16, y+4, 120, NAV_H-8, function()
        wizPage = PG_DIR_WARN
        clearPress()
    end)
    local nx = sw - 16 - 140
    drawBtn(nx, y+4, 140, NAV_H-8, "NEXT >", C_CYAN, false)
    addZone(nx, y+4, 140, NAV_H-8, function()
        -- Self-Level/Stab Directional Control needs S.Port telemetry
        -- that only runs when cfg.hasStab (see sgPoll gating in
        -- wakeup()) - skip straight to Summary without it, same as the
        -- main flow already skips PG_WAIT..PG_RATE_GAIN in that case.
        wizPage = cfg.hasStab and PG_SL_DIR or PG_SUMMARY
        clearPress()
    end)
end

-- ======================================================================
-- PAGE 3: EXPO
-- ======================================================================
local function paintExpo(sw, sh)
    local hdrH  = drawPageHeader("Expo Setup", C_ORANGE, sw)
    local cY    = hdrH + 10
    local margin = 20

    -- Matched layout: subtitle + label row + full-height cells
    local labels = {"AIL","ELE","RUD"}
    local n      = 3
    local cellW  = math.floor((sw-margin*2-12*(n-1))/n)
    local cellH  = sh - cY - NAV_H - 30
    local lblH   = 22

    lcd.font(FONT_S); lcd.color(C_ORANGE)
    lcd.drawText(margin, cY, "EXPO  (0-100%)")
    cY = cY + 20

    for i = 1, n do
        local cx     = margin + (i-1)*(cellW+12)
        local loaded = egLoaded[i]
        local pDir   = (wizPressed and wizPressed.group=="expo"
                        and wizPressed.idx==i) and wizPressed.dir or 0
        lcd.font(FONT_XXS); lcd.color(C_ORANGE)
        local lw, lh = lcd.getTextSize(labels[i])
        lcd.drawText(cx+math.floor((cellW-lw)/2), cY+2, labels[i])
        local cellY  = cY + lblH + 2
        local cellH2 = cellH - lblH - 2
        drawArrowCell(cx, cellY, cellW, cellH2,
            loaded and (egExpo[i].."%") or "...", C_ORANGE, pDir, loaded)
        if loaded then
            local ii = i
            addZone(cx, cellY, cellW, math.floor(cellH2/2), function()
                egStep("expo", ii, 1)
            end)
            addZone(cx, cellY+math.floor(cellH2/2), cellW,
                cellH2-math.floor(cellH2/2), function()
                    egStep("expo", ii, -1)
                end)
        end
    end
end

-- ======================================================================
-- PAGE 4: WEIGHT
-- ======================================================================
local function paintWeight(sw, sh)
    local hdrH  = drawPageHeader("Weight Setup", C_CYAN, sw)
    local cY    = hdrH + 10
    local margin = 20

    local labels = {"AIL","ELE","RUD"}
    local n      = 3
    local cellW  = math.floor((sw-margin*2-12*(n-1))/n)
    local cellH  = sh - cY - NAV_H - 30
    local lblH   = 22

    lcd.font(FONT_S); lcd.color(C_CYAN)
    lcd.drawText(margin, cY, "WEIGHT  (0-100%)")
    cY = cY + 20

    for i = 1, n do
        local cx     = margin + (i-1)*(cellW+12)
        local loaded = egLoaded[i+3]
        local pDir   = (wizPressed and wizPressed.group=="weight"
                        and wizPressed.idx==i) and wizPressed.dir or 0
        lcd.font(FONT_XXS); lcd.color(C_CYAN)
        local lw, lh = lcd.getTextSize(labels[i])
        lcd.drawText(cx+math.floor((cellW-lw)/2), cY+2, labels[i])
        local cellY  = cY + lblH + 2
        local cellH2 = cellH - lblH - 2
        drawArrowCell(cx, cellY, cellW, cellH2,
            loaded and (egWeight[i].."%") or "...", C_CYAN, pDir, loaded)
        if loaded then
            local ii = i
            addZone(cx, cellY, cellW, math.floor(cellH2/2), function()
                egStep("weight", ii, 1)
            end)
            addZone(cx, cellY+math.floor(cellH2/2), cellW,
                cellH2-math.floor(cellH2/2), function()
                    egStep("weight", ii, -1)
                end)
        end
    end
end

-- ======================================================================
-- PAGE 5: WAIT FOR TELEMETRY
-- ======================================================================
local function paintWait(sw, sh)
    local hdrH = drawPageHeader("Connect Receiver", C_AMBER, sw)
    local cY   = hdrH + 50
    lcd.font(FONT_STD)
    if sgTlm then
        lcd.color(C_GREEN)
        local tw, th = lcd.getTextSize("Receiver Connected!")
        lcd.drawText(math.floor((sw-tw)/2), cY, "Receiver Connected!")
        cY = cY + th + 20
        lcd.font(FONT_S); lcd.color(C_GRAY)
        local msg = "Tap NEXT to continue."
        local mw, _ = lcd.getTextSize(msg)
        lcd.drawText(math.floor((sw-mw)/2), cY, msg)
    else
        lcd.color(C_AMBER)
        local tw, th = lcd.getTextSize("Waiting for receiver telemetry...")
        lcd.drawText(math.floor((sw-tw)/2), cY, "Waiting for receiver telemetry...")
        cY = cY + th + 20
        lcd.font(FONT_S); lcd.color(C_GRAY)
        local tips = {
            "Ensure your receiver is powered and bound.",
            "Check that the correct module is selected in Model Setup.",
        }
        for _, tip in ipairs(tips) do
            local tw2, _ = lcd.getTextSize(tip)
            lcd.drawText(math.floor((sw-tw2)/2), cY, tip)
            cY = cY + 22
        end
    end
end

-- ======================================================================
-- SHARED GAIN/OFFSET CELL HELPER
-- (defined before page functions that call it)
-- ======================================================================
local function paintGainPage(sw, sh, title, col, keys, labels, isOffset)
    local hdrH  = drawPageHeader(title, col, sw)
    local cY    = hdrH + 10
    local margin = 20
    local n      = #keys
    local cellW  = math.floor((sw-margin*2-12*(n-1))/n)
    local cellH  = sh - cY - NAV_H - 30
    local lblH   = 22

    lcd.font(FONT_S); lcd.color(col)
    local subtitle = isOffset and "OFFSET  (-20 to +20%)" or "GAIN  (0-200%)"
    lcd.drawText(margin, cY, subtitle)
    cY = cY + 20

    for i, key in ipairs(keys) do
        local sv    = sgVals[key]
        local cx    = margin + (i-1)*(cellW+12)
        local loaded = sgLoaded[sv.addr]
        local pDir  = (wizPressed and wizPressed.key==key)
                      and wizPressed.dir or 0
        lcd.font(FONT_XXS); lcd.color(col)
        local lw, lh = lcd.getTextSize(labels[i])
        lcd.drawText(cx+math.floor((cellW-lw)/2), cY+2, labels[i])
        local cellY  = cY + lblH + 2
        local cellH2 = cellH - lblH - 2
        local valStr = loaded and (sv.v.."%") or "..."
        drawArrowCell(cx, cellY, cellW, cellH2, valStr, col, pDir, loaded)
        if loaded then
            local k2 = key
            addZone(cx, cellY, cellW, math.floor(cellH2/2), function()
                sgStep(k2, 1)
            end)
            addZone(cx, cellY+math.floor(cellH2/2), cellW,
                cellH2-math.floor(cellH2/2), function()
                    sgStep(k2, -1)
                end)
        end
    end
end

-- ======================================================================
-- PAGE 7: SELF LEVEL GAIN
-- ======================================================================
local function paintSLGain(sw, sh)
    paintGainPage(sw, sh, "Self Level Gain", C_BLUE,
        {"ailA","eleA"}, {"AIL","ELE"}, false)
end

-- ======================================================================
-- PAGE 8: SELF LEVEL OFFSET
-- ======================================================================
local function paintSLOffset(sw, sh)
    paintGainPage(sw, sh, "Self Level Offset", C_PURPLE,
        {"ailO","eleO"}, {"AIL","ELE"}, true)
end

-- ======================================================================
-- PAGE 9: STABILIZATION GAIN (0xAB — AIL/ELE/RUD, mirrors to stab2 at 0xC6)
-- ======================================================================
local function paintRateGain(sw, sh)
    paintGainPage(sw, sh, "Stabilization Gain", C_ORANGE,
        {"ailR","eleR","rudR"}, {"AIL","ELE","RUD"}, false)
end

-- ======================================================================
-- PAGE 9: SUMMARY
-- ======================================================================

-- Draws "NAME = VALUE" with NAME in gray and VALUE in white, advances
-- and returns the x position just past the drawn text.
local function drawDimValPair(x, y, name, value)
    lcd.font(FONT_STD)
    lcd.color(C_GRAY)
    lcd.drawText(x, y, name.." = ")
    local nw, _ = lcd.getTextSize(name.." = ")
    lcd.color(C_WHITE)
    lcd.drawText(x+nw, y, value)
    local vw, _ = lcd.getTextSize(value)
    return x + nw + vw
end

-- Draws a sequence of {name, value} pairs on one line, gray name / white
-- value, separated by gapPx. Useful for "AIL 65%  ELE 70%  RUD 80%" rows.
local function drawDimValRow(x, y, pairs_, gapPx)
    local cx = x
    for i, p in ipairs(pairs_) do
        lcd.font(FONT_STD)
        lcd.color(C_GRAY)
        lcd.drawText(cx, y, p[1].." ")
        local nw, _ = lcd.getTextSize(p[1].." ")
        cx = cx + nw
        lcd.color(C_WHITE)
        lcd.drawText(cx, y, p[2])
        local vw, _ = lcd.getTextSize(p[2])
        cx = cx + vw + gapPx
    end
end

local function paintSummary(sw, sh)
    local hdrH  = drawPageHeader("Setup Summary", C_GREEN, sw)
    local cY    = hdrH + 8
    local margin = 12
    local col2X  = math.floor(sw / 2) + 6

    -- Aircraft info - larger font
    local acNames = {"Conventional","Flying Wing","V-Tail"}
    lcd.font(FONT_STD); lcd.color(C_GRAY)
    lcd.drawText(margin, cY,
        acNames[cfg.acType]..
        (cfg.dualAil and "  Dual Ail" or "")..
        (cfg.dualEle and "  Dual Ele" or "")..
        (cfg.hasStab and "  |  Stabilized Receiver" or "  |  No Stabilization"))
    cY = cY + 30

    -- LEFT COLUMN
    local lcY = cY
    local rowH = 22

    -- Radio Directions - heading in its accent color, each line gray name / white value
    lcd.font(FONT_STD); lcd.color(C_BLUE)
    lcd.drawText(margin, lcY, "Radio Directions")
    lcY = lcY + 26
    for _, ch in ipairs(chMap) do
        drawDimValPair(margin+10, lcY, ch.label,
            radioDir[ch.chIdx] and "REV" or "NORM")
        lcY = lcY + rowH
    end
    lcY = lcY + 14

    -- Expo: heading in accent color, values row gray name / white value
    lcd.font(FONT_STD); lcd.color(C_ORANGE)
    lcd.drawText(margin, lcY, "Expo (Rate)")
    lcY = lcY + 26
    drawDimValRow(margin+10, lcY, {
        {"AIL", egExpo[1].."%"}, {"ELE", egExpo[2].."%"}, {"RUD", egExpo[3].."%"},
    }, 18)
    lcY = lcY + 44

    -- Weight: same treatment
    lcd.font(FONT_STD); lcd.color(C_CYAN)
    lcd.drawText(margin, lcY, "Weight (Rate)")
    lcY = lcY + 26
    drawDimValRow(margin+10, lcY, {
        {"AIL", egWeight[1].."%"}, {"ELE", egWeight[2].."%"}, {"RUD", egWeight[3].."%"},
    }, 18)

    -- RIGHT COLUMN: same pattern as left
    if cfg.hasStab then
        local rcY = cY

        lcd.font(FONT_STD); lcd.color(C_BLUE)
        lcd.drawText(col2X, rcY, "Self Level Gain")
        rcY = rcY + 26
        drawDimValRow(col2X+10, rcY, {
            {"AIL", sgVals.ailA.v.."%"}, {"ELE", sgVals.eleA.v.."%"},
        }, 18)
        rcY = rcY + 32

        lcd.font(FONT_STD); lcd.color(C_PURPLE)
        lcd.drawText(col2X, rcY, "Self Level Offset")
        rcY = rcY + 26
        drawDimValRow(col2X+10, rcY, {
            {"AIL", sgVals.ailO.v.."%"}, {"ELE", sgVals.eleO.v.."%"},
        }, 18)
        rcY = rcY + 32

        lcd.font(FONT_STD); lcd.color(C_ORANGE)
        lcd.drawText(col2X, rcY, "Stabilization Gain")
        rcY = rcY + 26
        drawDimValRow(col2X+10, rcY, {
            {"AIL", sgVals.ailR.v.."%"}, {"ELE", sgVals.eleR.v.."%"},
            {"RUD", sgVals.rudR.v.."%"},
        }, 18)
        rcY = rcY + 32

        -- Self-Level and Stabilization Directions: one merged list,
        -- same channel set as the consolidated edit page. Each channel
        -- reads from whichever register actually backs it (ch.sl if
        -- present, else ch.st for RUD/ELE-V).
        lcd.font(FONT_STD); lcd.color(C_BLUE)
        lcd.drawText(col2X, rcY, "Self-Level / Stabilization Directions")
        rcY = rcY + 26
        local dirPairs = {}
        for _, ch in ipairs(chMap) do
            local usesSL = ch.sl ~= nil
            local cache  = usesSL and slDir or stDir
            dirPairs[#dirPairs+1] = {ch.label, cache[ch.chIdx] and "REV" or "NORM"}
        end
        drawDimValRow(col2X+10, rcY, dirPairs, 18)
    end

    -- Channel Direction Control button — raised above progress dots.
    -- NOT gated by cfg.hasStab: Radio Channel Directions (now inside
    -- this chain, see PG_RADIO) applies to every aircraft regardless of
    -- whether it has a stabilization receiver. Only the Self-Level/Stab
    -- pages within the chain (see paintRadioDirs' NEXT button) are
    -- skipped when there's no stab.
    do
        local btnLabel = "Channel Direction Control →"
        lcd.font(FONT_STD)
        local tw, th = lcd.getTextSize(btnLabel)
        local bw = tw + 40
        local bh = BTN_H + 6
        local bx = math.floor((sw - bw) / 2)
        -- NAV_H (buttons) + 14 (dots gap) + 12 (dot size) + 12 (clearance)
        local by = sh - NAV_H - 14 - 12 - 12 - bh
        drawBtn(bx, by, bw, bh, btnLabel, C_AMBER, false)
        addZone(bx, by, bw, bh, function()
            wizPage = PG_DIR_WARN
            clearPress()
        end)
    end
end

-- ======================================================================
-- PAGE 10: DIRECTION WARNING INTERSTITIAL
-- ======================================================================
local function paintDirWarn(sw, sh)
    drawPageHeader("! Channel Direction Control !", C_RED, sw)
    local cY = 55

    lcd.font(FONT_L); lcd.color(C_RED)
    local w1, h1 = lcd.getTextSize("WARNING")
    lcd.drawText(math.floor((sw-w1)/2), cY, "WARNING")
    cY = cY + h1 + 12

    lcd.font(FONT_STD); lcd.color(C_RED)
    local lines = {
        "DIRECTIONAL CONTROLS AFFECT LIVE SERVO OUTPUT.",
        "DO NOT USE DURING FLIGHT OR WITH MOTOR ARMED.",
        "ENSURE AIRCRAFT IS ON THE GROUND AND DISARMED.",
        "INCORRECT SETTINGS WILL CAUSE LOSS OF CONTROL.",
    }
    for _, line in ipairs(lines) do
        local lw, lh = lcd.getTextSize(line)
        lcd.drawText(math.floor((sw-lw)/2), cY, line)
        cY = cY + lh + 8
    end
    cY = cY + 24

    -- Dynamic button sizing — measure text, add generous padding
    lcd.font(FONT_STD)
    local backLabel     = "< Back to Summary"
    local continueLabel = "Continue >"
    local bw1l, _ = lcd.getTextSize(backLabel)
    local bw2l, _ = lcd.getTextSize(continueLabel)
    local btnH   = BTN_H + 10
    local bw1    = bw1l + 60
    local bw2    = bw2l + 60
    local gap    = 50
    local bx1    = math.floor((sw - bw1 - bw2 - gap) / 2)
    local bx2    = bx1 + bw1 + gap

    -- LEFT: Back to Summary
    drawBtn(bx1, cY, bw1, btnH, backLabel, C_GRAY, false)
    addZone(bx1, cY, bw1, btnH, function()
        wizPage = PG_SUMMARY
        clearPress()
    end)

    -- RIGHT: Continue
    drawBtn(bx2, cY, bw2, btnH, continueLabel, C_AMBER, false)
    addZone(bx2, cY, bw2, btnH, function()
        wizPage = PG_RADIO
        clearPress()
    end)
end

-- ======================================================================
-- PAGE 11: SELF-LEVEL AND STABILIZATION DIRECTIONAL CONTROL
-- (throttle-gated, last optional page)
-- ======================================================================
-- Consolidated per GRM: one page, not two. Self Level and Stabilization
-- directions use the identical tap-to-toggle UI, so every chMap entry
-- is shown here regardless of which register it lives on:
--   - AIL/ELE/AIL2/ELE2 have a Self Level register (ch.sl, ADDR_INV1/2)
--     and that's what's used.
--   - RUD (and ELE-V on V-Tail) has NO Self Level register — ch.sl is
--     nil for those — but DOES have a live Stabilization register
--     (ch.st, ADDR_INV3/4), so it falls back to that. Same toggle
--     button, same behavior, just a different register underneath.
local function paintSLDir(sw, sh)
    local hdrH    = drawPageHeader(
        "Self-Level and Stabilization Directional Control", C_BLUE, sw)
    local cY      = hdrH + 10
    local disarmed, thrUnknown = isDisarmed()
    local margin   = 20

    -- INV3 (Stabilization, Group2) is only required to be loaded if some
    -- channel actually has to fall back to it (ch.sl is nil) - true for
    -- RUD (conventional/vtail) and ELE-V (vtail), false for flying wing.
    local needsST = false
    for _, ch in ipairs(chMap) do
        if not ch.sl and ch.st then needsST = true end
    end
    local allLoaded = sgLoaded[ADDR_INV1] and
                      (not cfg.dualAil or sgLoaded[ADDR_INV2]) and
                      (not needsST or sgLoaded[ADDR_INV3])

    lcd.font(FONT_S)
    if not allLoaded then
        lcd.color(C_AMBER)
        lcd.drawText(margin, cY, "Loading receiver settings...")
    elseif thrUnknown then
        lcd.color(C_RED)
        lcd.drawText(margin, cY,
            "THROTTLE STATE UNKNOWN — Cannot verify. Editing disabled.")
    elseif disarmed then
        lcd.color(C_GREEN)
        lcd.drawText(margin, cY, "THROTTLE DISARMED — Safe to change direction.")
    else
        lcd.color(C_RED)
        lcd.drawText(margin, cY, "THROTTLE ACTIVE — Lower throttle before changing.")
    end
    cY = cY + 26

    -- Red, large-font pre-flight reminder — only shown once a direction
    -- has actually been changed this session (dirEdited), per GRM.
    if dirEdited then
        lcd.font(FONT_L); lcd.color(C_RED)
        local warnLines = {
            "Check your control surfaces in Normal Mode,",
            "Self-Level Mode, and Stabilized Flight Before Flight.",
        }
        for _, line in ipairs(warnLines) do
            local lw, lh = lcd.getTextSize(line)
            lcd.drawText(math.floor((sw-lw)/2), cY, line)
            cY = cY + lh + 4
        end
        cY = cY + 8
    end

    if allLoaded then
        local n = #chMap
        if n > 0 then
            local cellW = math.floor((sw-margin*2-12*(n-1))/n)
            local cellH = sh - cY - NAV_H - 10
            local lblH  = 24
            for i, ch in ipairs(chMap) do
                local cx    = margin + (i-1)*(cellW+12)
                local usesSL = ch.sl ~= nil
                local reg   = usesSL and ch.sl or ch.st
                local cache = usesSL and slDir or stDir
                local rev   = cache[ch.chIdx] or false
                lcd.font(FONT_S); lcd.color(usesSL and C_BLUE or C_ORANGE)
                local lw, lh = lcd.getTextSize(ch.label)
                lcd.drawText(cx+math.floor((cellW-lw)/2),
                             cY+math.floor((lblH-lh)/2), ch.label)
                local bh = cellH - lblH - 4
                drawDirBtn(cx, cY+lblH+4, cellW, bh, rev, disarmed)
                if disarmed then
                    local ci=ch.chIdx; local addr=reg[1]; local sub=reg[2]
                    local cch = cache
                    addZone(cx, cY+lblH+4, cellW, bh, function()
                        local newRev = not (cch[ci] or false)
                        cch[ci]=newRev
                        local s=invState[addr] or {}
                        s[sub]=newRev; invState[addr]=s
                        invMods[#invMods+1]={addr,sgBuildInv(addr)}
                        dirEdited = true
                        -- Radio channel direction write removed per GRM:
                        -- Self Level / Stabilization direction no longer
                        -- mirrors to the radio channel direction.
                    end)
                end
            end
        end
    end

    -- Custom nav bar: BACK to Radio Channel Directions, DONE exits to
    -- Summary. (BACK used to go straight to the warning page - now
    -- Radio Directions sits between the warning and here.)
    local y = sh - NAV_H
    lcd.color(C_PANEL)
    lcd.drawFilledRectangle(0, y, sw, NAV_H)
    lcd.color(C_DIM)
    lcd.drawLine(0, y, sw, y)
    drawBtn(16, y+4, 120, NAV_H-8, "< BACK", C_GRAY, false)
    addZone(16, y+4, 120, NAV_H-8, function()
        wizPage = PG_RADIO
        clearPress()
    end)
    local nx = sw - 16 - 140
    drawBtn(nx, y+4, 140, NAV_H-8, "DONE", C_GREEN, false)
    addZone(nx, y+4, 140, NAV_H-8, function()
        wizPage = PG_SUMMARY
        clearPress()
    end)
end

-- ======================================================================
-- LIFECYCLE
-- ======================================================================
-- BUG NOTE (crash fix): every one of the tables below is a file-scope
-- Lua local, not something stored in the `widget` table Ethos passes
-- in. That means it survives for the entire life of the Lua VM -
-- across close()/create() cycles AND across a model switch performed
-- from elsewhere in the radio UI while this system tool stays resident
-- in the background. Two of those tables hold handles that are only
-- valid for the model they were resolved against:
--   - egVarSrcs[1..6]  - Var source objects from system.getSource(),
--     resolved against whichever model was loaded at the time.
--   - chMap / chDirQ   - built from model.getChannel(chIdx) for
--     whichever model was loaded (channel count/order can differ
--     between models).
-- If the underlying model changes while these are still populated,
-- wakeup()'s "push edits to Vars" block can call :value() on a Var
-- handle that no longer belongs to the now-current model, and a
-- queued chDirQ entry can call model.getChannel(chIdx):direction()
-- against the wrong model's channel table. Confirmed sequence: run
-- tool, edit directions, return, switch to a different model, switch
-- back - 3 Var-missing errors then Ethos emergency mode. Root cause is
-- exactly this: stale cross-model handles being used after the model
-- underneath them changed.
--
-- Fix: resetModelState() clears every model-scoped cache. It's called
-- from close() (normal exit) AND from wakeup() the instant a model
-- change is detected (covers the tool staying resident through a
-- Models-menu switch, which is the path that actually crashed). The
-- S.Port sensor handle (sgSensor) and receiver register caches
-- (sgPacked/sgLoaded/invState) are deliberately NOT touched - those
-- represent the physical receiver's live state over the same S.Port
-- session, not anything tied to which model.bin is loaded (KB-confirmed:
-- do not drop the sensor handle here, that ends the S.Port session).
local function resetModelState()
    clearPress()
    wizPage        = PG_WELCOME
    wizInitialized = false

    chMap    = {}
    radioDir = {}
    slDir    = {}
    stDir    = {}
    chDirQ   = {}   -- pending radio-channel writes reference chIdx -
                     -- draining these against a new model would hit
                     -- the wrong channel entirely
    dirEdited = false

    egExpo     = {0, 0, 0}
    egWeight   = {100, 100, 100}
    egVarSrcs  = {nil,nil,nil,nil,nil,nil}
    egLoaded   = {false,false,false,false,false,false}
    egLastSent = {nil,nil,nil,nil,nil,nil}
    allVarsLoaded  = false

    -- wzFound holds Var source handles resolved against whichever model
    -- was loaded at the time - model-scoped, same as egVarSrcs above, so
    -- this must re-run the gate from scratch on every model switch.
    wzPhase        = "IDLE"
    wzDoWork       = false
    wzScanIdx      = 0
    wzFound        = {}
    wzPlaceholders = {}
    wzLog          = {}
    wzAllDone      = false
end

local function create(widget)
    resetModelState()
    return widget
end

local function close(widget)
    resetModelState()
    return true
end

local function wakeup(widget)
    if lcd and lcd.resetFocusTimeout then lcd.resetFocusTimeout() end

    -- Model-change guard: if the loaded model changed since our last
    -- tick WITHOUT this tool's close()/create() being called (tool left
    -- resident in the background while the user switched models from
    -- the Models menu), every model-scoped cache below is stale. This
    -- is the confirmed crash path — see BUG NOTE above resetModelState().
    -- Force a full reset before touching anything else this tick.
    do
        local ok, mn = pcall(model.name)
        if ok and mn then
            if lastModelName and lastModelName ~= mn then
                resetModelState()
            end
            lastModelName = mn
        end
    end

    -- Tap/hold-to-repeat for arrow cells (Expo, Weight, Self Level
    -- Gain/Offset, Stabilization Gain) — matches ExpStbSL3's ExpGn-style
    -- pattern: 0.5s hold starts auto-repeat at 150ms, 2.0s hold speeds
    -- it up to 60ms. Only fires while a cell is actively pressed;
    -- wizPressTime is only ever set by a zone's TOUCH_START handler and
    -- cleared by clearPress() on release, so this is a no-op otherwise.
    local repeatChanged = false
    if wizPressed and wizPressTime then
        local now  = os.clock()
        local held = now - wizPressTime
        if held >= HOLD_START then
            local interval = held >= HOLD_FAST_AT and REPEAT_FAST or REPEAT_NORMAL
            if not wizLastRpt or (now - wizLastRpt) >= interval then
                if wizPressed.group then
                    egApplyStep(wizPressed.group, wizPressed.idx, wizPressed.dir)
                else
                    sgApplyStep(wizPressed.key, wizPressed.dir)
                end
                wizLastRpt = now
                repeatChanged = true
            end
        end
    end

    -- Deferred init: model API needs wakeup context
    if not wizInitialized then
        buildChMap()
        readRadioDirs()
        wizInitialized = true
        if lcd and lcd.invalidate then lcd.invalidate() end
    end

    sgCheckTlm()
    local sgChanged = false
    if sgTlm and cfg.hasStab then sgChanged = sgPoll() end

    -- wzWakeupTick self-paces to one scan/rename step per tick (matches
    -- the confirmed-working original pacing, KB V6) and auto-kicks-off
    -- from IDLE, so the Var check/fix starts the instant the tool
    -- opens, before PG_WELCOME is ever shown - see paint()'s gate.
    wzWakeupTick()

    -- Resolve + seed the 6 required Vars - only starts once the SCAN/
    -- RENAME gate above has confirmed all 6 exist (wzAllDone), same
    -- gating the original design used. Only loop while something is
    -- still unresolved, stop touching getSource once all 6 are loaded.
    local egChanged = false
    if wzAllDone and not allVarsLoaded then
        local stillMissing = false
        for i, nm in ipairs(WZ_REQUIRED) do
            if not egLoaded[i] then
                stillMissing = true
                local ok, s = pcall(system.getSource, {name=nm})
                if ok and s then
                    egVarSrcs[i] = s
                    local vok, v = pcall(function() return s:value() end)
                    if vok and type(v)=="number" then
                        local vi = math.floor(v+0.5)
                        if i<=3 then egExpo[i]=vi else egWeight[i-3]=vi end
                        egLastSent[i]=vi; egLoaded[i]=true
                        egChanged = true
                    end
                end
            end
        end
        if not stillMissing then allVarsLoaded = true end
    end

    -- Push any edits to Vars (cheap - only runs once resolved)
    if allVarsLoaded then
        for i = 1, 3 do
            if egVarSrcs[i] and egLastSent[i]~=egExpo[i] then
                pcall(function() egVarSrcs[i]:value(egExpo[i]) end)
                egLastSent[i]=egExpo[i]
            end
            if egVarSrcs[i+3] and egLastSent[i+3]~=egWeight[i] then
                pcall(function() egVarSrcs[i+3]:value(egWeight[i]) end)
                egLastSent[i+3]=egWeight[i]
            end
        end
    end

    -- Only repaint when something actually changed. Touch events
    -- already call lcd.invalidate() themselves in event(), so this
    -- covers background work (S.Port data arriving, Var scan progress).
    -- Also keep repainting continuously while on the "waiting for
    -- telemetry" page (live connection status) or on any throttle-gated
    -- direction page (PG_RADIO / PG_SL_DIR) - the throttle position can
    -- change at any time and must be reflected immediately, both in the
    -- displayed warning text and in whether the direction zones are
    -- actually registered as tappable.
    if sgChanged or egChanged or repeatChanged or
       wizPage==PG_WAIT or wizPage==PG_RADIO or wizPage==PG_SL_DIR or
       wzPhase=="SCAN" or wzPhase=="RENAME" then
        if lcd and lcd.invalidate then lcd.invalidate() end
    end
end

local function paint(widget)
    initColors()
    local sw, sh = lcd.getWindowSize()
    zones = {}

    lcd.color(C_BG)
    lcd.drawFilledRectangle(0, 0, sw, sh)

    -- REQUIRED-VAR GATE: block every page, including PG_WELCOME, until
    -- all 6 Vars exist. wzWakeupTick() (see wakeup()) drives the SCAN/
    -- RENAME state machine that tries to fix this automatically first,
    -- using leftover placeholder Vars, before ever falling through to
    -- the blocking "exit and create them" screen. See
    -- missingRequiredVarNames() / drawSetupRequired() above.
    if wzPhase=="IDLE" or wzPhase=="SCAN" or wzPhase=="RENAME" then
        drawCheckingVars(sw, sh)
        return
    end
    if not wzAllDone then
        drawSetupRequired(sw, sh, missingRequiredVarNames())
        return
    end

    local pg = wizPage
    if     pg==PG_WELCOME   then paintWelcome(sw, sh)
    elseif pg==PG_EXPO      then paintExpo(sw, sh)
    elseif pg==PG_WEIGHT    then paintWeight(sw, sh)
    elseif pg==PG_WAIT      then paintWait(sw, sh)
    elseif pg==PG_SL_GAIN   then paintSLGain(sw, sh)
    elseif pg==PG_SL_OFFSET then paintSLOffset(sw, sh)
    elseif pg==PG_RATE_GAIN then paintRateGain(sw, sh)
    elseif pg==PG_SUMMARY   then paintSummary(sw, sh)
    elseif pg==PG_DIR_WARN  then paintDirWarn(sw, sh)
    elseif pg==PG_RADIO     then paintRadioDirs(sw, sh)
    elseif pg==PG_SL_DIR    then paintSLDir(sw, sh)
    end

    drawNavBar(sw, sh, pg)
end

local function event(widget, category, value, x, y)
    if category~=EVT_TOUCH then return false end
    if value==TOUCH_START then
        for i = #zones, 1, -1 do
            local z = zones[i]
            if (x or 0)>=z.x and (x or 0)<=z.x+z.w and
               (y or 0)>=z.y and (y or 0)<=z.y+z.h then
                z.fn()
                if lcd and lcd.invalidate then lcd.invalidate() end
                return true
            end
        end
    end
    -- Any non-START touch event (END, MOVE, CANCEL, etc.) stops the
    -- arrow auto-repeat — TOUCH_END is not always delivered reliably,
    -- so any event that isn't a fresh START is treated as a release.
    if wizPressed then
        clearPress()
    end
    if lcd and lcd.invalidate then lcd.invalidate() end
    return false
end

-- ======================================================================
-- REGISTRATION
-- ======================================================================
local function init()
    system.registerSystemTool({
        name   = function() return "Setup Wizard" end,
        icon   = toolIcon,
        create = create,
        paint  = paint,
        wakeup = wakeup,
        event  = event,
        close  = close,
        title  = false,
    })
end

return { init = init }
