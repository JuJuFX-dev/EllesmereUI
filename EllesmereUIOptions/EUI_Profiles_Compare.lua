if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_Profiles_Compare.lua -- Compare Profiles: rows whose value differs in
--  profile B (picked on the Profiles page) are tinted, with a bar and a
--  badge whose tooltip lists A's and B's values; a strip under the preview counts
--  them, Hold to Peek shows B on the page, Only differences hides the rest.
--  B is a throwaway copy per module folder. db.profile points at it only inside
--  one synchronous call under pcall (UnderB) and is restored on every path: a
--  swap that outlived the call would let logout, harvest or sync save B as A.
-------------------------------------------------------------------------------
local _, ns = ...
local PP = EllesmereUI.PanelPP
local L, Lf = EllesmereUI.L, EllesmereUI.Lf

-- Compare colour: EllesmereUI.COMPARE_RGB (Panel), one hue for every piece of
-- the mode. The left bar's shape is the main tell, not the hue.
local CMP_RGB = EllesmereUI.COMPARE_RGB or { 12/255, 210/255, 157/255 }
local CMP_R, CMP_G, CMP_B = CMP_RGB[1], CMP_RGB[2], CMP_RGB[3]
local CMP_HEX = string.format("|cff%02x%02x%02x", CMP_R * 255 + 0.5, CMP_G * 255 + 0.5, CMP_B * 255 + 0.5)

local EPS = 1e-4

-- Pages the mode does not mark: no per-profile data, or data the override
-- system keeps in account-wide stores (RF HoverCast).
local EXCLUDED = {
    ["_EUIProfiles"] = true,
    ["_EUIPatchNotes"] = true,
    ["_EUIGlobal"] = true,
    ["EllesmereUIRaidFrames"] = { ["HoverCast"] = true },
}

-- Pages whose rows also read profile-root data (fonts, number format, dark
-- mode, per-profile colors on Appearance; unlock anchor links on Global
-- Settings): the trace cannot see those reads.
local ROOT_MODULES = { ["_EUIAppearance"] = true, ["_EUIGlobal"] = true }

-- Per-character data parked in a profile, never compared: the export
-- strip's own list (EllesmereUI_Profiles.lua), as key sets.
local PRIVATE_KEYS = {}
for folder, keys in pairs(EllesmereUI._PrivateAddonKeys or {}) do
    local set = {}
    for _, k in ipairs(keys) do set[k] = true end
    PRIVATE_KEYS[folder] = set
end

-- Bookkeeping no row shows: an id counter, the bar picked in the menu, the
-- spec whose bar glows the page edits.
local INTERNAL_KEYS = {
    ["EllesmereUIDataBars"]        = { nextBarId = true, selectedBarId = true },
    ["EllesmereUICooldownManager"] = { activeSpecKey = true },
}

-- Position subtrees: no row shows them, so the sidebar tooltip counts the
-- frames whose position differs. Their numbers are compared in whole screen
-- pixels: the sub-pixel drift a drag or a scale change leaves is not one.
local POSITION_KEYS = {
    ["EllesmereUICooldownManager"] = { cdmBarPositions = true },
}

local S = {
    active = false,      -- mode on (strip shown, walks run)
    token = 0,           -- bumps on every start/end; a stale build drops out
    aName = nil, bName = nil,
    aRoot = nil, bRoot = nil,   -- profile tables at start (replaced = mode ends)
    copies = {},         -- folder -> B copy
    raw = {},            -- folder -> { [fkey] = true } raw differences
    rawN = {},           -- folder -> count
    dirty = {},          -- folder -> true: raw diff to recompute
    bGid = nil,          -- B's conditional group that would apply now
    view = false,        -- A was in Default Editing Mode at the start: B is read the same way
    ovOn = false,        -- A has an override group with the current spec (at the start)
    ovShow = false,      -- view or ovOn: B's column is its base, override lines show
    ovA = nil, ovB = nil, -- the current spec's override layers (fkey -> stored value)
    ovName = nil,        -- the group the override lines name (A's, else B's)
    ovCand = {},         -- folder -> { [fkey] = true }: held differently in A and B
    ovCond = {},         -- folder -> { [fkey] = name }: B's column shows its conditional
    ovSig = {},          -- folder -> signature of ovCand (a change counts again)
    peekCopies = {},     -- folder -> B copy as it looks for the spec (Ov.PeekCopy)
    baseCopies = nil,    -- the copies Hold to Peek put aside (peekCopies swapped in)
    root = nil,          -- B's profile-root data swapped in by UnderB (BuildRootCopies)
    peeking = false,
    onlyInA = false,     -- the selected entry of the shown page exists in A only
    peekBuild = nil,     -- the peek shows the page as built under B
    peekBuilding = nil,  -- that build runs (EllesmereUI.CompareInA)
    onlyDiff = false,    -- Only differences: same rows hidden (kept for the session)
    filterPending = false, -- the next walk applies or lifts that filter
    rows = {},           -- folder -> page -> { n, labels[, variants] } (row counts)
    passDirty = {},      -- folder -> true: written to, count its pages again
    passDone = false,    -- the first row pass has finished
    cancelPass = nil,    -- stops the running row pass
    swapped = nil,       -- db -> real profile while UnderB runs
    pageCount = 0,
}

local FS, PS = "\31", "\30"   -- fkey separators, as EllesmereUI_SpecOverrides.lua

local function Registry()
    return EllesmereUI.Lite and EllesmereUI.Lite._dbRegistry
end

local function ProfilesDB()
    return EllesmereUIDB and EllesmereUIDB.profiles
end

-------------------------------------------------------------------------------
--  Value comparison (briefing 5a.3): numbers with a tolerance, colours as one
--  leaf with a missing alpha read as 1, tables compared deep.
-------------------------------------------------------------------------------
local function IsColor(t)
    return type(t) == "table" and type(t.r) == "number" and type(t.g) == "number"
        and type(t.b) == "number"
end

local function Same(a, b)
    if type(a) == "number" and type(b) == "number" then return math.abs(a - b) < EPS end
    return a == b
end

-- An empty table and a missing one read the same everywhere (an empty list,
-- no entries): not a difference.
local function Blank(v)
    return v == nil or (type(v) == "table" and next(v) == nil)
end

local function SamePixels(a, b)
    local gamePP = EllesmereUI.PP
    if gamePP and gamePP.ToPixels then
        local ok, pa = pcall(gamePP.ToPixels, a)
        local ok2, pb = pcall(gamePP.ToPixels, b)
        if ok and ok2 and type(pa) == "number" and type(pb) == "number" then
            return math.abs(pa - pb) < 1
        end
    end
    return math.abs(a - b) < 0.5
end

local function SameDeep(a, b, depth)
    if Blank(a) and Blank(b) then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return Same(a, b) end
    if IsColor(a) and IsColor(b) then
        return Same(a.r, b.r) and Same(a.g, b.g) and Same(a.b, b.b) and Same(a.a or 1, b.a or 1)
    end
    depth = (depth or 0) + 1
    if depth > 20 then return true end
    for k, v in pairs(a) do
        if not SameDeep(v, b[k], depth) then return false end
    end
    for k, v in pairs(b) do
        if a[k] == nil and v ~= nil then return false end
    end
    return true
end

-- Raw difference of two module tables (both filled with defaults): every
-- differing leaf as an fkey (folder FS seg PS seg ...), colours as one leaf.
-- Keys starting with "_" are internal markers and are skipped. px: numbers
-- are positions, compared in whole pixels (POSITION_KEYS, anchor links).
local function RawWalk(a, b, folder, prefix, out, depth, px)
    if depth > 30 then return end
    local seen = {}
    for pass = 1, 2 do
        local t = (pass == 1) and a or b
        if type(t) == "table" then
            for k in pairs(t) do
                if not seen[k] and not (type(k) == "string" and k:sub(1, 1) == "_") then
                    seen[k] = true
                    local va, vb
                    if type(a) == "table" then va = a[k] end
                    if type(b) == "table" then vb = b[k] end
                    local path = prefix and (prefix .. PS .. tostring(k)) or tostring(k)
                    if Blank(va) and Blank(vb) then
                        -- nothing on either side
                    elseif IsColor(va) or IsColor(vb) then
                        if not (IsColor(va) and IsColor(vb) and SameDeep(va, vb)) then
                            out[folder .. FS .. path] = true
                        end
                    elseif type(va) == "table" and type(vb) == "table" then
                        RawWalk(va, vb, folder, path, out, depth + 1, px)
                    elseif type(va) == "table" or type(vb) == "table" then
                        out[folder .. FS .. path] = true
                    elseif px and type(va) == "number" and type(vb) == "number" then
                        if not SamePixels(va, vb) then out[folder .. FS .. path] = true end
                    elseif not Same(va, vb) then
                        out[folder .. FS .. path] = true
                    end
                end
            end
        end
    end
end

-------------------------------------------------------------------------------
--  B copies, one per module folder
-------------------------------------------------------------------------------
local function LiveProfileOf(folder)
    local reg = Registry()
    if not reg then return nil end
    for _, db in ipairs(reg) do
        if db.folder == folder and type(db.profile) == "table" then return db.profile end
    end
    return nil
end

-- B as the game would load it: B's stored table, or for a module synced
-- between A and B what B would get on the next switch (A plus B's excluded
-- keys, as EllesmereUI.SyncModuleToProfiles builds it), then every default of
-- the folder's dbs filled in.
local function BuildCopy(folder)
    local Lite = EllesmereUI.Lite
    local DeepCopy, Merge = Lite and Lite.DeepCopy, Lite and Lite.DeepMergeDefaults
    local profiles = ProfilesDB()
    if not (DeepCopy and Merge and profiles) then return nil end
    local bProf = profiles[S.bName]
    local stored = bProf and bProf.addons and bProf.addons[folder]
    local copy = type(stored) == "table" and DeepCopy(stored) or {}

    local sm = EllesmereUIDB.syncedModules
    local targets = sm and sm[folder]
    local live = LiveProfileOf(folder)
    if type(targets) == "table" and targets[S.aName] and targets[S.bName] and live
       and EllesmereUI._SelectiveOverlay then
        local exclusions = EllesmereUI._syncExclusions and EllesmereUI._syncExclusions[folder]
        local exFn = EllesmereUI._SyncExclusionsWithOverrides
        local aProf = profiles[S.aName]
        if exFn and aProf then
            local ok, m = pcall(exFn, folder, exclusions, aProf, bProf)
            if ok and m then exclusions = m end
        end
        if exclusions and next(exclusions) then
            EllesmereUI._SelectiveOverlay(live, copy, exclusions, DeepCopy)
        else
            copy = DeepCopy(live)
        end
    end

    for _, db in ipairs(Registry()) do
        if db.folder == folder and type(db._profileDefaults) == "table" then
            Merge(copy, db._profileDefaults)
        end
    end
    return copy
end

-- B's spec and conditional overrides for the current spec and context, laid
-- over its copy (B was saved in the state of its last spec and conditional).
-- Same walk as the core's WriteLive: a missing numeric segment is an array
-- entry B does not have, so nothing is created for it; a deletion marker on a
-- key with a registered default is skipped, as the apply sites do.
local function SegKey(t, seg)
    if t[seg] ~= nil then return seg end
    local n = tonumber(seg)
    if n ~= nil and t[n] ~= nil then return n end
    return seg
end

local function Segments(path)
    local segs = {}
    for seg in (path .. PS):gmatch("(.-)" .. PS) do segs[#segs + 1] = seg end
    return segs
end

local function HasDefault(folder, segs)
    for _, db in ipairs(Registry()) do
        local t = db.folder == folder and db._profileDefaults
        for i = 1, #segs do
            if type(t) ~= "table" then t = nil; break end
            t = t[SegKey(t, segs[i])]
        end
        if t ~= nil then return true end
    end
    return false
end

local function SetPath(copy, folder, path, v)
    local segs = Segments(path)
    local t = copy
    for i = 1, #segs - 1 do
        local k = SegKey(t, segs[i])
        if type(t[k]) ~= "table" then
            if v == nil or tonumber(segs[i]) ~= nil then return end
            t[k] = {}
        end
        t = t[k]
    end
    if v == nil and HasDefault(folder, segs) then return end
    local k = SegKey(t, segs[#segs])
    if t[k] == nil and v ~= nil and type(k) == "string" and tonumber(k) then k = tonumber(k) end
    t[k] = v
end

-- copy, dv (optional): another copy, read as Default Editing Mode shows it or not.
local function ApplyOverrides(folder, copy, dv)
    local Peek = EllesmereUI.SpecOverrides_PeekEffectiveValues
    copy = copy or S.copies[folder]
    if dv == nil then dv = S.view or S.ovOn end
    if not (Peek and copy and S.bRoot) then return end
    local ok, map = pcall(Peek, folder, S.bRoot, S.bGid, dv)
    if not ok or type(map) ~= "table" then return end
    local NIL = EllesmereUI.SPECOV_NIL
    local prefix = folder .. FS
    for fkey, v in pairs(map) do
        if fkey:sub(1, #prefix) == prefix then
            if v == NIL then v = nil end
            SetPath(copy, folder, fkey:sub(#prefix + 1), v)
        end
    end
end

-- The conditional group B would apply in the current context: B's own groups
-- on the same ladder, its Dark Mode tier reading the B copies (UnderB).
local UnderB   -- forward
local function ResolveBGid()
    local groups = S.bRoot and S.bRoot.condOverrideGroups
    if type(groups) ~= "table" or #groups == 0 or not EllesmereUI.Conditions_ActiveGroup then
        return nil
    end
    -- inside a swap UnderB refuses: the known answer, not "no group"
    if S.swapped then return S.bGid end
    local gid
    UnderB(function()
        local g = EllesmereUI.Conditions_ActiveGroup(groups)
        gid = g and g.id
    end)
    return gid
end

local function CountRaw(folder, out)
    local n = 0
    for _ in pairs(out) do n = n + 1 end
    S.raw[folder], S.rawN[folder] = out, n
end

-- Raid Frames' party_<key> values show only where the key's section is set
-- to custom (EllesmereUIRaidFrames: _IsPartySectionCustom reads
-- partySyncSections[section] == false); elsewhere the party tab shows the
-- raid value, so a party_ difference there is seen nowhere.
local function DropDeadPartyKeys(folder, a, b, out)
    if folder ~= "EllesmereUIRaidFrames" then return end
    local rf = EllesmereUI._ModuleNS and EllesmereUI._ModuleNS.EllesmereUIRaidFrames
    local sections = rf and rf._PARTY_KEY_SECTION
    if type(sections) ~= "table" then return end
    local prefix = folder .. FS .. "party_"
    for fkey in pairs(out) do
        if fkey:sub(1, #prefix) == prefix then
            local base = fkey:sub(#prefix + 1):match("^[^" .. PS .. "]+")
            local sec = base and sections[base]
            if sec then
                local sa = type(a.partySyncSections) == "table" and a.partySyncSections
                local sb = type(b.partySyncSections) == "table" and b.partySyncSections
                if not ((sa and sa[sec] == false) or (sb and sb[sec] == false)) then
                    out[fkey] = nil
                end
            end
        end
    end
end

-- Stored differences of one module: positions (POSITION_KEYS, in whole
-- pixels) and every other key; bookkeeping and per-character keys are left
-- out.
local function ComputeRaw(folder)
    local a, b = LiveProfileOf(folder), S.copies[folder]
    local out = {}
    if a and b then
        local skip, internal, pos = PRIVATE_KEYS[folder], INTERNAL_KEYS[folder], POSITION_KEYS[folder]
        local a2, b2 = {}, {}
        for k, v in pairs(a) do
            if not ((skip and skip[k]) or (internal and internal[k]) or (pos and pos[k])) then a2[k] = v end
        end
        for k, v in pairs(b) do
            if not ((skip and skip[k]) or (internal and internal[k]) or (pos and pos[k])) then b2[k] = v end
        end
        RawWalk(a2, b2, folder, nil, out, 0)
        DropDeadPartyKeys(folder, a2, b2, out)
        for k in pairs(pos or {}) do
            RawWalk(a[k], b[k], folder, tostring(k), out, 1, true)
        end
    end
    CountRaw(folder, out)
end

-- B's profile-root data as the game would load it on a switch. Fonts: B's
-- snapshot, or none (a switch then keeps the current fonts). Colors: only
-- sections set per profile come from B; a shared section reads the same
-- table for both profiles, so it keeps A's (it may pull from A's root).
local ROOT_FIELDS = { "numberFormat", "darkMode", "customColors", "euiAccent" }
local BuildSpellCopy   -- below
local function BuildRootCopies()
    local DeepCopy = EllesmereUI.Lite and EllesmereUI.Lite.DeepCopy
    local a, b = S.aRoot, S.bRoot
    if not (DeepCopy and a and b) then S.root = nil; return end
    local r = { fields = {} }
    r.fields.numberFormat = DeepCopy(b.numberFormat)
    r.fields.darkMode = DeepCopy(b.darkMode)
    r.fields.euiAccent = DeepCopy(b.euiAccent)
    local secOf = EllesmereUI._COLOR_SECTION_OF
    local applyAll = EllesmereUI.ColorSectionApplyAll
    if type(secOf) == "table" and applyAll then
        local cc, aCC, bCC = {}, a.customColors or {}, b.customColors or {}
        for k, v in pairs(aCC) do cc[k] = v end
        for key, section in pairs(secOf) do
            if not applyAll(section) then
                cc[key] = DeepCopy(bCC[key])
            end
        end
        r.fields.customColors = cc
    else
        r.fields.customColors = a.customColors
    end
    if type(b.fonts) == "table" then
        local f = DeepCopy(b.fonts)
        if f.global == nil then f.global = "Expressway" end
        if f.outlineMode == nil then f.outlineMode = "shadow" end
        -- Equal fonts: no swap, so no font cache to drop on every walk.
        if not SameDeep(f, EllesmereUIDB.fonts) then r.fonts = f end
    end
    -- Caches to drop after a swap: only for the parts that differ.
    r.nfDiff = not SameDeep(a.numberFormat or {}, r.fields.numberFormat or {})
    -- Colors and dark mode both feed the lazily rebuilt color palette.
    r.colorDiff = not SameDeep(a.customColors or {}, r.fields.customColors or {})
        or not SameDeep(a.darkMode or {}, r.fields.darkMode or {})
    S.root = r
end

-- The Cooldown Manager keeps tracked spells, per-spell settings and Tracking
-- Bars per profile name and spec (EllesmereUIDB.spellAssignments), outside
-- db.profile: a throwaway copy of B's bucket, handed to the CDM store while
-- UnderB runs (EllesmereUI._cdmCompareSpecProfiles, EUI_CDM_Store.lua). Read
-- without creating anything; B without a bucket reads empty.
BuildSpellCopy = function()
    local DeepCopy = EllesmereUI.Lite and EllesmereUI.Lite.DeepCopy
    local sa = EllesmereUIDB and EllesmereUIDB.spellAssignments
    local bucket = type(sa) == "table" and type(sa.profiles) == "table" and sa.profiles[S.bName]
    local sp = type(bucket) == "table" and bucket.specProfiles
    S.spellB = (DeepCopy and type(sp) == "table") and DeepCopy(sp) or {}
end

-- Unlock Mode anchor links (Global Settings): B's snapshot against the live
-- links. A profile without a snapshot is stamped from the live links on its
-- first switch, so it would get A's links: nothing to count.
local function ComputeRootRaw()
    local b = S.bRoot
    local glob = {}
    local snap = EllesmereUI._SnapshotUnlockLayout
    if b and snap and type(b.unlockLayout) == "table" then
        local ok, live = pcall(snap)
        if ok and type(live) == "table" then
            RawWalk(live, b.unlockLayout, "_EUIGlobal", "unlockLayout", glob, 0, true)
        end
    end
    CountRaw("_EUIGlobal", glob)
end

-- Style latches: each module reads its look from its profile once a session
-- (a profile switch reloads). Under B the latches of the swapped folders are
-- cleared, so B's page builds with B's look (Style banners, gated rows,
-- preview art), and put back after. Minimap and the Threat Meter keep theirs
-- (on the addon object / file upvalues, out of reach).
local Latch = {}
do
    -- { module ns folder, db folder if another, fields }
    local LIST = {
        { "EllesmereUIUnitFrames", nil, { "_ufStyle", "_ufForever", "UF_BLIZZ", "_pabStyle" } },
        { "EllesmereUINameplates", nil, { "_npStyle", "_npForever" } },
        { "EllesmereUIDamageMeters", nil, { "_dmStyle", "_dmForever", "_dmFvKind", "_dmFvHeavy" } },
        { "EllesmereUICooldownManager", nil, { "_cdmIconStyle", "_cdmFvIcons", "_cdmBarStyle", "_cdmFvBars" } },
        { "EllesmereUIRaidFrames", nil, { "_rfStyle" } },
        { "EllesmereUIResourceBars", nil, { "_erbCastStyle", "_erbFvCast", "_erbBarsStyle" } },
        { "EllesmereUIQuestTracker", nil, { "_qtStyle" } },
        { "EllesmereUIFriends", nil, { "_frStyle" } },
        { "EllesmereUIChat", nil, { "_chatStyle", "_chatForeverFlag", "_chatForever", "_chatFvKind" } },
        { "EllesmereUIBlizzardSkin", "EllesmereUIDragonRiding", { "_edrStyle" } },
    }
    -- A cleared latch reads the profile again; UF's kit pointer goes back to
    -- the Blizzard kit, which UF_Style replaces only for Classic / Forever.
    -- One entry { ns, field, value } per latch: a nil value must not shift
    -- a flat list.
    local function Clear(rec)
        for i = 1, #rec do
            local n, k = rec[i][1], rec[i][2]
            if k == "UF_BLIZZ" then
                n[k] = n.UF_KITS and n.UF_KITS.blizzard or rec[i][3]
            else
                n[k] = nil
            end
        end
    end
    function Latch.Take(saved)
        local folders, rec = {}, {}
        for db in pairs(saved) do
            if db.folder then folders[db.folder] = true end
        end
        local reg = EllesmereUI._ModuleNS
        for _, e in ipairs(LIST) do
            local n = reg and reg[e[1]]
            if type(n) == "table" and folders[e[2] or e[1]] then
                for _, k in ipairs(e[3]) do
                    rec[#rec + 1] = { n, k, rawget(n, k) }
                end
            end
        end
        Clear(rec)
        return rec
    end
    Latch.Clear = Clear
    function Latch.Put(rec)
        if not rec then return end
        for i = 1, #rec do rec[i][1][rec[i][2]] = rec[i][3] end
    end
end

-------------------------------------------------------------------------------
--  The swap. fn runs with every db.profile of a copied folder pointing at its
--  B copy; the real tables are put back on every path before UnderB returns.
--  No nesting, and never while the gold walk's trace holds the profiles
--  (that one is synchronous too, so the two never overlap).
-------------------------------------------------------------------------------
UnderB = function(fn, ...)
    local reg = Registry()
    if S.swapped or not reg then return false end
    local saved = {}
    S.swapped = saved
    for _, db in ipairs(reg) do
        local c = db.folder and S.copies[db.folder]
        if c and type(db.profile) == "table" then
            saved[db] = db.profile
            db.profile = c
        end
    end
    -- Nameplates keeps a profile alias per file (p, set through SetProfile):
    -- pointed at B for the call, then at the real table, so getters reading
    -- it follow the swap and none is left on the copy.
    local npDB, npSet
    for db in pairs(saved) do
        if db.folder == "EllesmereUINameplates" then
            local mns = EllesmereUI._ModuleNS and EllesmereUI._ModuleNS.EllesmereUINameplates
            local I = type(mns) == "table" and rawget(mns, "_npInternals")
            npSet = type(I) == "table" and rawget(I, "SetProfile") or nil
            npDB = npSet and db
        end
    end
    if npSet then pcall(npSet, npDB.profile) end
    S.npSet, S.npDB = npSet, npDB
    -- Page builders that keep a profile table for their getters follow the
    -- swap the same way (EllesmereUI.CompareRebind), here and after it.
    local rebind = EllesmereUI.RunCompareRebinds
    if rebind then rebind() end
    -- Profile-root data: the same rule, put back before UnderB returns.
    local r, aRoot = S.root, S.aRoot
    local savedFields, savedFonts, fontsSwapped
    if r and aRoot then
        savedFields = {}
        for _, f in ipairs(ROOT_FIELDS) do
            savedFields[f] = aRoot[f]
            aRoot[f] = r.fields[f]
        end
        if r.fonts then
            savedFonts, fontsSwapped = EllesmereUIDB.fonts, true
            EllesmereUIDB.fonts = r.fonts
            -- Under pcall: nothing between the swap and the put-back may raise.
            if EllesmereUI.InvalidateFontCache then pcall(EllesmereUI.InvalidateFontCache) end
        end
        -- The palette rebuilds lazily from the root fields: drop it so a read
        -- under B rebuilds from B, never from a palette A left behind.
        if r.colorDiff and EllesmereUI.InvalidateColorCache then pcall(EllesmereUI.InvalidateColorCache) end
    end
    if S.spellB then EllesmereUI._cdmCompareSpecProfiles = S.spellB end
    local okL, latch = pcall(Latch.Take, saved)
    S.latch = okL and latch or nil
    local ok, err = pcall(fn, ...)
    EllesmereUI._cdmCompareSpecProfiles = nil
    pcall(Latch.Put, S.latch)
    S.latch = nil
    for db, real in pairs(saved) do db.profile = real end
    if npSet then pcall(npSet, npDB.profile) end
    if rebind then rebind() end
    if savedFields then
        for _, f in ipairs(ROOT_FIELDS) do aRoot[f] = savedFields[f] end
    end
    -- Unconditional: a nil account font table (after Appearance reset) goes back as nil.
    if fontsSwapped then EllesmereUIDB.fonts = savedFonts end
    S.swapped, S.npSet, S.npDB = nil, nil, nil
    -- Caches filled from B during the call are dropped (each rebuilds from A).
    if savedFields then
        if fontsSwapped and EllesmereUI.InvalidateFontCache then pcall(EllesmereUI.InvalidateFontCache) end
        if r.nfDiff and EllesmereUI.RefreshNumberFormat then pcall(EllesmereUI.RefreshNumberFormat) end
        if r.colorDiff then
            if EllesmereUI.GetCustomColorsDB then pcall(EllesmereUI.GetCustomColorsDB) end
            if EllesmereUI.InvalidateColorCache then pcall(EllesmereUI.InvalidateColorCache) end
        end
    end
    if not ok and err then geterrorhandler()(err) end
    return ok, err
end

-- A selector page (CDM bars, Data Bars, Action Bars, unit frames) is read
-- under B with A's selection key, never with A's index or B's stored
-- selection: the page's setter picks the same entry in B's copy, and A's
-- selection is put back after (restore() where it is stored in the
-- profile). Returns ok, inB (false: the entry exists in A only and fn did
-- not run) and the key (nil on a page without a selector).
local function UnderBKey(folder, page, fn)
    local PV = EllesmereUI.PageVariants
    local v = PV and folder and page and PV(folder, page)
    local key = v and v.currentKey
    if key == nil then return UnderB(fn), true, nil end
    local idA = v.identity and v.identity(key)
    local inB = false
    local ok = UnderB(function()
        local vb = PV(folder, page)
        if not vb then return end
        for _, k in ipairs(vb.keys) do
            if k == key then inB = true; break end
        end
        if inB and vb.identity and vb.identity(key) ~= idA then inB = false end
        if not inB then return end
        vb.setter(key)
        -- a builder's kept table may hang off the selection
        if EllesmereUI.RunCompareRebinds then EllesmereUI.RunCompareRebinds() end
        fn()
    end)
    if v.restore then pcall(v.restore) else pcall(v.setter, key) end
    -- refused (a swap runs) or failed: no answer, never "only in A"
    if not ok then inB = nil end
    return ok, inB, key
end

-------------------------------------------------------------------------------
--  Row values and the chip text (briefing 5a.4)
-------------------------------------------------------------------------------
local function Pack(ok, ...)
    if not ok then return nil end
    return { n = select("#", ...), ... }
end

-- Hold to Peek's build of a page (S.peekBuilding, inside the swap): fn runs
-- with the real profiles for the one call (db.profile, Nameplates' alias and
-- the kept tables of EllesmereUI.CompareRebind and the CDM spec store; root
-- data stays on B), so a slot builder can keep what only A shows and the
-- peek strikes it. Nil outside that build.  EllesmereUI.CompareInA(fn, ...) -> fn's results
do
    local keptSpell
    local function Point(toReal)
        for db, real in pairs(S.swapped) do
            db.profile = toReal and real or S.copies[db.folder]
        end
        if toReal then
            keptSpell, EllesmereUI._cdmCompareSpecProfiles = EllesmereUI._cdmCompareSpecProfiles, nil
        else
            EllesmereUI._cdmCompareSpecProfiles, keptSpell = keptSpell, nil
        end
        if S.npSet then pcall(S.npSet, S.npDB.profile) end
        if S.latch then pcall(toReal and Latch.Put or Latch.Clear, S.latch) end
        if EllesmereUI.RunCompareRebinds then EllesmereUI.RunCompareRebinds() end
    end
    function EllesmereUI.CompareInA(fn, ...)
        if not (S.peekBuilding and S.swapped) then return nil end
        Point(true)
        local ok, r = (function(k, ...) return k, { n = select("#", ...), ... } end)(pcall(fn, ...))
        Point(false)
        -- the caller does not run fn a second time; reported in dev mode
        if not ok then
            if EllesmereUI.IsDevModeActive and EllesmereUI.IsDevModeActive() then geterrorhandler()(r[1]) end
            return nil
        end
        return unpack(r, 1, r.n)
    end
end

-- The profile-root table a read sees: B's while a read runs under B (only
-- ROOT_FIELDS are swapped into A's root), else the active profile's. For
-- root data a module reads itself (Action Bars' bar spells).
function EllesmereUI.CompareProfileRoot()
    if S.swapped and S.bRoot then return S.bRoot end
    return EllesmereUI.GetActiveProfileData and EllesmereUI.GetActiveProfileData() or nil
end

local function ReadAccessor(acc)
    if not acc.getValue then return nil end
    return Pack(pcall(acc.getValue))
end

local function SamePacked(x, y)
    if not (x and y) then return true end   -- a getter failed: not comparable
    local n = math.max(x.n, y.n)
    for i = 1, n do
        if not SameDeep(x[i], y[i]) then return false end
    end
    return true
end

local function FmtNumber(v)
    if math.abs(v - math.floor(v + 0.5)) < EPS then
        return tostring(math.floor(v + 0.5))
    end
    local s = string.format("%.2f", v):gsub("0+$", ""):gsub("%.$", "")
    return s
end

local function ColorOf(p)
    if not p then return nil end
    if IsColor(p[1]) then return p[1].r, p[1].g, p[1].b end
    if type(p[1]) == "number" and type(p[2]) == "number" and type(p[3]) == "number" then
        return p[1], p[2], p[3]
    end
    return nil
end

-- One accessor's value as its control shows it; colour accessors return the
-- rgb. full: long strings are not cut (the text compared, not the text shown).
local function ChipText(acc, p, full)
    if not p then return nil end
    local t = acc.type
    if t == "colorpicker" or IsColor(p[1]) then
        local r, g, b = ColorOf(p)
        if r then
            local text = string.format("#%02x%02x%02x", r * 255 + 0.5, g * 255 + 0.5, b * 255 + 0.5)
            local a = IsColor(p[1]) and p[1].a or p[4]
            if type(a) == "number" and a < 1 - EPS then
                text = text .. " " .. math.floor(a * 100 + 0.5) .. "%"
            end
            return text, r, g, b
        end
    end
    local v = p[1]
    -- Pixel sliders show screen pixels; their capture getter reads the saved
    -- coordinate units (PixelizeSliderCfg converts only the control).
    if t == "slider" and acc.pixel and type(v) == "number" then
        local gamePP = EllesmereUI.PP
        if gamePP and gamePP.ToPixels then
            local okP, px = pcall(gamePP.ToPixels, v)
            if okP and type(px) == "number" then v = px end
        end
    end
    if t == "dropdown" and acc.values ~= nil and v ~= nil then
        local values, order = acc.values, acc.order
        if type(values) == "function" then
            local ok, r = pcall(values); values = ok and r or nil
        end
        if type(order) == "function" then
            local ok, r = pcall(order); order = ok and r or nil
        end
        local WI = EllesmereUI._widgetInternals
        if type(values) == "table" and WI and WI.DDResolveLabel then
            local ok, label = pcall(WI.DDResolveLabel, values, type(order) == "table" and order or {}, v)
            if ok and label ~= nil then return tostring(label) end
        end
    end
    if type(v) == "boolean" then return v and L("On") or L("Off") end
    if type(v) == "number" and t == "slider" then
        -- The slider box's own format (FormatVal in BuildSliderCore).
        local step = acc.pixel and 1 or (tonumber(acc.step) or 1)
        if step >= 1 then return tostring(math.floor(v + 0.5)) end
        if step < 0.1 then return string.format("%.2f", v) end
        return string.format("%.1f", v)
    end
    if type(v) == "number" then return FmtNumber(v) end
    if type(v) == "string" then
        if not full and #v > 24 then v = v:sub(1, 23) .. "..." end
        return v
    end
    -- nothing set: what the control shows (an unticked box, an empty choice)
    if v == nil then return (t == "toggle" or t == "checkbox") and L("Off") or L("None") end
    return "{...}"
end

-- A row differs only where its control would show something else: a slider
-- value both sides round to the same box text, a pixel slider at the same
-- screen pixel, a dropdown key both resolve to the same entry read as equal.
-- Multi-value getters other than colours compare by value only.
-- An order accessor (cmpOrder, OrderAccessor in the checklist widgets):
-- only the keys both lists hold count, in each profile's order; nil in either
-- profile (the order takes no effect there) is no difference. Returns true and
-- both shared lists when they differ.
local function AccDiffers(acc, pa, pb)
    if acc.cmpOrder then
        local la, lb = pa and pa[1], pb and pb[1]
        if type(la) ~= "table" or type(lb) ~= "table" then return false end
        local inA, inB, sa, sb = {}, {}, {}, {}
        for _, k in ipairs(la) do inA[k] = true end
        for _, k in ipairs(lb) do inB[k] = true end
        for _, k in ipairs(la) do if inB[k] then sa[#sa + 1] = k end end
        for _, k in ipairs(lb) do if inA[k] then sb[#sb + 1] = k end end
        for i = 1, #sa do
            if sa[i] ~= sb[i] then return true, sa, sb end
        end
        return false
    end
    if SamePacked(pa, pb) then return false end
    local color = acc.type == "colorpicker" or IsColor(pa[1]) or IsColor(pb[1])
    if color or (pa.n <= 1 and pb.n <= 1) then
        local ta, tb = ChipText(acc, pa, true), ChipText(acc, pb, true)
        if ta and ta == tb and ta ~= "{...}" then return false end
    end
    return true
end

-- Gated accessors (cmpGate, the gradient's settings in
-- EllesmereUI_Widgets_Gradient.lua) are compared only while their gate is on
-- in A or in B: a gradient that is off in both shows nothing of itself.
local function GatedOff(acc, j, aRow, bRow)
    if not acc.cmpGate then return false end
    local ga, gb = aRow.gate, bRow.gate
    return not (ga and ga[j]) and not (gb and gb[j])
end

-------------------------------------------------------------------------------
--  Override lines: a setting whose key the current spec's override group
--  holds differently in A and B is one more difference of its row. Only
--  where B's column is its base (S.ovShow, as A's Default Editing Mode).
--  Both layers are read again on every walk; a folder whose candidates
--  change counts its pages again. Getters are traced only in such folders.
-------------------------------------------------------------------------------
local Ov = {}
do
    local function FolderOf(fkey) return fkey:match("^([^" .. FS .. "]+)") end

    -- Hold to Peek shows B as it looks for the current spec. Where B's column
    -- is its base only because A has a group with the spec (outside Default
    -- Editing Mode), the peek reads copies of its own with B's spec values.
    function Ov.PeekCopy(folder)
        local c = S.ovOn and not S.view and BuildCopy(folder) or nil
        S.peekCopies[folder] = c
        if c then ApplyOverrides(folder, c, false) end
    end
    function Ov.PeekSwap(on)
        if on and not S.baseCopies and next(S.peekCopies) then
            S.baseCopies, S.copies = S.copies, S.peekCopies
        elseif not on and S.baseCopies then
            S.copies, S.baseCopies = S.baseCopies, nil
        end
    end

    -- A has an override group with the current spec.
    function Ov.OnNow()
        local cur, own = EllesmereUI.SpecOverrides_CurrentSpecID, EllesmereUI.SpecOverrides_OwningGroupFor
        return (cur and own and own(cur()) ~= nil) or false
    end

    -- Reads both layers. Returns the folders whose candidates changed.
    function Ov.Refresh()
        local Layer = EllesmereUI.SpecOverrides_OverrideLayer
        local cand, cond, changed = {}, {}, {}
        S.ovA, S.ovB, S.ovName = nil, nil, nil
        if Layer and S.ovShow and S.bRoot then
            local okA, a, gA = pcall(Layer, nil)
            local okB, b, gB, cb = pcall(Layer, nil, S.bRoot, S.bGid, true)
            if okA and okB and type(a) == "table" and type(b) == "table" then
                S.ovA, S.ovB, S.ovName = a, b, gA or gB
                local function Add(fk)
                    local f = FolderOf(fk)
                    if f then cand[f] = cand[f] or {}; cand[f][fk] = true end
                end
                for fk, v in pairs(a) do if not SameDeep(v, b[fk]) then Add(fk) end end
                for fk in pairs(b) do if a[fk] == nil then Add(fk) end end
                for fk, name in pairs(type(cb) == "table" and cb or {}) do
                    local f = FolderOf(fk)
                    if f then cond[f] = cond[f] or {}; cond[f][fk] = name end
                end
            end
        end
        local seen = {}
        for f, set in pairs(cand) do
            local list = {}
            for fk in pairs(set) do list[#list + 1] = fk .. "=" .. tostring(S.ovA[fk]) .. "/" .. tostring(S.ovB[fk]) end
            table.sort(list)
            local sig = table.concat(list, ";")
            if S.ovSig[f] ~= sig then changed[f] = true end
            S.ovSig[f], seen[f] = sig, true
        end
        for f in pairs(S.ovSig) do
            if not seen[f] then S.ovSig[f] = nil; changed[f] = true end
        end
        S.ovCand, S.ovCond = cand, cond
        return changed
    end

    -- The keys behind one accessor that matter here, traced once per read
    -- of a page (tr: shared by its A and B read): { all, cand, cond } or false.
    function Ov.Keys(acc, folder, tr)
        local k = tr[acc]
        if k ~= nil then return k end
        k = false
        local Reads = EllesmereUI.SpecOverrides_AccessorReads
        local ok, reads = false, nil
        if Reads then ok, reads = pcall(Reads, acc) end
        local cs, cd = S.ovCand[folder] or {}, S.ovCond[folder] or {}
        if ok and type(reads) == "table" then
            local all, cand, cname = {}, {}, nil
            for fk in pairs(reads) do
                all[#all + 1] = fk
                if cs[fk] then cand[#cand + 1] = fk end
                if cd[fk] then cname = cname or cd[fk] end
            end
            if #cand > 0 or cname then
                table.sort(all); table.sort(cand)
                k = { all = all, cand = cand, cond = cname }
            end
        end
        tr[acc] = k
        return k
    end

    -- A registered default at a key's path (what a deletion marker shows).
    local function DefaultAt(folder, segs)
        for _, db in ipairs(Registry()) do
            local t = db.folder == folder and db._profileDefaults
            for i = 1, #segs do
                if type(t) ~= "table" then t = nil; break end
                t = t[SegKey(t, segs[i])]
            end
            if t ~= nil then return t end
        end
    end

    -- The getter's value with the given stored values laid over the
    -- profile it reads now (A's, or B's copy inside the swap): a copy of
    -- only the tables on each key's path; nothing is written.
    local function Through(acc, folder, vals)
        local db
        for _, d in ipairs(Registry() or {}) do
            if d.folder == folder and type(d.profile) == "table" then db = d; break end
        end
        if not db then return nil end
        local saved, NIL = db.profile, EllesmereUI.SPECOV_NIL
        local mine = {}
        local function Own(t)
            if mine[t] then return t end
            local c = {}
            for k, v in pairs(t) do c[k] = v end
            mine[c] = true
            return c
        end
        local root = Own(saved)
        local prefix = folder .. FS
        for fk, v in pairs(vals) do
            local segs = Segments(fk:sub(#prefix + 1))
            local t = root
            for i = 1, #segs - 1 do
                local k = SegKey(t, segs[i])
                if type(t[k]) ~= "table" then t = nil; break end
                t[k] = Own(t[k])
                t = t[k]
            end
            if t then
                if v == NIL then v = DefaultAt(folder, segs) end
                t[SegKey(t, segs[#segs])] = v
            end
        end
        db.profile = root
        -- Nameplates' alias and the kept tables follow, as in UnderB
        local mns = folder == "EllesmereUINameplates" and EllesmereUI._ModuleNS
            and EllesmereUI._ModuleNS.EllesmereUINameplates
        local nI = type(mns) == "table" and rawget(mns, "_npInternals")
        local npSet = type(nI) == "table" and rawget(nI, "SetProfile") or nil
        local rebind = EllesmereUI.RunCompareRebinds
        if npSet then pcall(npSet, root) end
        if rebind then rebind() end
        local p = ReadAccessor(acc)
        db.profile = saved
        if npSet then pcall(npSet, saved) end
        if rebind then rebind() end
        return p
    end

    -- One accessor's override state in the profile read now: its layer's
    -- values for the keys, the getter's value with them, B's conditional.
    function Ov.Read(acc, folder, keys)
        local layer = (S.swapped and S.ovB or S.ovA) or {}
        local vals, has = {}, false
        for _, fk in ipairs(keys.all) do
            if layer[fk] ~= nil then vals[fk], has = layer[fk], true end
        end
        local x = { keys = keys, has = has }
        if has and #keys.cand > 0 then x.p = Through(acc, folder, vals) end
        if S.swapped then x.cond = keys.cond end
        return x
    end
end

-------------------------------------------------------------------------------
--  The marker: the slot lightly tinted (Take.TINT), a 2px bar inside its left
--  edge, and a badge in its top-right corner with the number of differing
--  settings. Hovering the badge lists each one with A's and B's value (the
--  house widget tooltip). Its own frame field (_euiCmpMark), one level under
--  the gold override border so both stay visible; the tint is a texture of
--  the slot itself, so it sits under the slot's controls. On a region of the
--  options page pool it rides on the region like SetSlotMark's marks (hidden
--  at the region's reset, re-levelled at its next dress).
-------------------------------------------------------------------------------
local ShowCard, HideCard   -- forward (the docked card, below)
local Take = {}            -- take values from B (filled below the walk)
local StrikeSlot           -- forward (below HideMark)
local ShortName            -- forward (selector menus)

-- The take button's hover gate (EllesmereUI_Widgets_ApplyToAll.lua's
-- pattern): a dropdown list opened from the slot keeps its button after the
-- cursor left for the list, until the list closes; one hidden frame checks
-- each frame while any is held.
do
    local held = {}   -- release fn -> list frame
    local function Tick(self)
        local any = false
        for release, list in pairs(held) do
            if list:IsShown() then
                any = true
            else
                held[release] = nil
                release()
            end
        end
        if not any then self:Hide() end
    end
    function Take.OpenList()
        local dd = EllesmereUI._openDropdownMenu
        if dd and dd:IsShown() then return dd end
    end
    function Take.HoldUntilClosed(release, list)
        held[release] = list
        if not Take.heldFrame then
            Take.heldFrame = CreateFrame("Frame")
            Take.heldFrame:Hide()
            Take.heldFrame:SetScript("OnUpdate", Tick)
        end
        Take.heldFrame:Show()
    end
    -- Opaque, so it covers the end of a long label; outline and text in the
    -- compare colour.
    Take.TINT = { 0.04, 0.08 }   -- a marked slot's tint: at rest, hovered
    Take.GREY_EDGE = { 0x6f / 255, 0x80 / 255, 0x7a / 255 }
    Take.CMP_RGB = { CMP_R, CMP_G, CMP_B }
    Take.BTN_COLOURS = {
        0.05, 0.06, 0.065, 0.96,  0.07, 0.08, 0.085, 0.98,
        CMP_R, CMP_G, CMP_B, 0.55,  CMP_R, CMP_G, CMP_B, 0.95,
        CMP_R, CMP_G, CMP_B, 0.9,  CMP_R, CMP_G, CMP_B, 1,
    }
end
local function EnsureMark(region)
    local m = region._euiCmpMark
    if m then
        if m._stale then
            m._stale = nil
            m:SetFrameLevel(region:GetFrameLevel() + 28)
            m._hit:SetFrameLevel(region:GetFrameLevel() + 27)
            m._hovHost:SetFrameLevel(region:GetFrameLevel())
        end
        return m
    end
    m = CreateFrame("Frame", nil, region)
    m:SetAllPoints()
    m:SetFrameLevel(region:GetFrameLevel() + 28)
    -- A marked slot is lightly tinted (Take.TINT: at rest, hovered), in the
    -- edge's colour (compare, gold, or grey when nothing can be imported): on a
    -- frame of its own at the slot's level (under its controls), since a
    -- texture of the slot itself is the pool's to reset and hand out again.
    local hovHost = CreateFrame("Frame", nil, region)
    hovHost:SetAllPoints()
    hovHost:SetFrameLevel(region:GetFrameLevel())
    hovHost:EnableMouse(false)
    hovHost:Hide()
    local hov = hovHost:CreateTexture(nil, "BACKGROUND", nil, 7)
    hov:SetAllPoints()
    m._hovHost = hovHost
    function m._shade(hovered)
        if hovered ~= nil then m._hovered = hovered or nil end
        local c = m._dashed and Take.GREY_EDGE or m._gold and (EllesmereUI._SPECOV_GOLD or Take.GOLD) or Take.CMP_RGB
        local a = Take.TINT[m._hovered and 2 or 1]
        -- grey or gold runs into the compare colour (left to right): still reads as a difference
        if CreateColor and hov.SetGradient then
            local t = (m._dashed or m._gold) and Take.CMP_RGB or c
            hov:SetColorTexture(1, 1, 1, 1)
            hov:SetGradient("HORIZONTAL", CreateColor(c[1], c[2], c[3], a), CreateColor(t[1], t[2], t[3], a))
        else
            hov:SetColorTexture(c[1], c[2], c[3], a)
        end
    end
    -- The edge: a 2px line inside the slot's left edge (gold when only
    -- override lines can be imported); dashed grey (4 on, 3 off) when
    -- nothing of the slot can be imported (Take.MarkDashes after the walk).
    local bar = m:CreateTexture(nil, "OVERLAY", nil, 6)
    bar:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.95)
    PP.Point(bar, "TOPLEFT", m, "TOPLEFT", 3, -5)
    PP.Point(bar, "BOTTOMLEFT", m, "BOTTOMLEFT", 3, 5)
    PP.Width(bar, 2)
    local dash = {}
    for i = 1, 6 do
        local t = m:CreateTexture(nil, "OVERLAY", nil, 6)
        t:SetColorTexture(Take.GREY_EDGE[1], Take.GREY_EDGE[2], Take.GREY_EDGE[3], 1)
        PP.Point(t, "TOPLEFT", m, "TOPLEFT", 3, -5 - (i - 1) * 7)
        PP.Size(t, 2, 4)
        t:Hide()
        dash[i] = t
    end
    function m._setDashed(on, gold)
        local g = gold and (EllesmereUI._SPECOV_GOLD or { 0.78, 0.65, 0.35 })
        -- gold (or grey dashes) at the top running into the compare colour at the bottom,
        -- as the tint runs left to right
        if g and CreateColor and bar.SetGradient then
            bar:SetColorTexture(1, 1, 1, 1)
            bar:SetGradient("VERTICAL", CreateColor(CMP_R, CMP_G, CMP_B, 0.95), CreateColor(g[1], g[2], g[3], 0.95))
        elseif g then
            bar:SetColorTexture(g[1], g[2], g[3], 0.95)
        elseif CreateColor and bar.SetGradient then
            bar:SetColorTexture(1, 1, 1, 1)
            local c = CreateColor(CMP_R, CMP_G, CMP_B, 0.95)
            bar:SetGradient("VERTICAL", c, c)
        else
            bar:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.95)
        end
        m._gold = (gold and not on) or nil
        bar:SetShown(not on)
        local ge = Take.GREY_EDGE
        for i = 1, #dash do
            local t = (i - 1) / (#dash - 1)
            dash[i]:SetColorTexture(ge[1] + (CMP_R - ge[1]) * t, ge[2] + (CMP_G - ge[2]) * t, ge[3] + (CMP_B - ge[3]) * t, 1)
            dash[i]:SetShown(on and true or false)
        end
        m._dashed = on or nil
        m._shade()
    end
    -- Hover gate: a motion-only frame over the slot gives its enter and
    -- leave edges; clicks and motion pass through it to the controls beneath
    -- (EllesmereUI_Widgets_ApplyToAll.lua's pattern). While the slot is
    -- hovered, its card docks under it (ShowCard with the slot's imports);
    -- the card keeps itself open while the cursor is on it.
    local hit = CreateFrame("Frame", nil, region)
    hit:SetAllPoints()
    hit:SetFrameLevel(region:GetFrameLevel() + 27)
    hit:SetMouseClickEnabled(false)
    local function OpenCard(on)
        if not (on and m._diffs) then
            if Take.cardOwner == region then HideCard() end
            return
        end
        -- docked also with nothing to import (its footer says why), as wide as the row's half
        local acts = Take.CardActs(region, m._diffs, hit) or { dock = region, hit = hit }
        acts.exact = true
        ShowCard(region, m._diffs, Take.Footer(region, true, acts.locked), acts)
        m._shade(true)
        Take.cardOnHide = function() m._shade(false) end
    end
    -- hovered: the cursor is on the slot. foreign: a list already open as the
    -- cursor came in (another slot's). holding: this slot's list keeps it.
    local hovered, foreign, holding = false, nil, false
    local function Release()
        holding = false
        if hovered or hit:IsMouseOver() or Take.CardOver() then return end
        OpenCard(false)
    end
    hit:SetScript("OnEnter", function()
        hovered = true
        if not holding then foreign = Take.OpenList() end
        OpenCard(true)
    end)
    hit:SetScript("OnLeave", function()
        hovered = false
        -- onto the docked card: still the slot
        if Take.cardDock == region and Take.CardOver() then return end
        local list = Take.OpenList()
        if list and list ~= foreign then
            holding = true
            Take.HoldUntilClosed(Release, list)
            return
        end
        OpenCard(false)
    end)
    hit:SetPropagateMouseClicks(true)
    hit:SetPropagateMouseMotion(true)
    m._hit, m._openCard = hit, OpenCard
    region._euiCmpMark = m
    local Pool = EllesmereUI._Pool
    if Pool and Pool.Gen and Pool.Gen(region) then
        Pool.Attach(region, m, "_euiCmpMark", function(h)
            h._stale = true
            if h._hovHost then h._hovHost:Hide() end
            if h._setDashed then h._setDashed(false) end
            if h._struck then h._struck = nil; StrikeSlot(region, false) end
        end)
        Pool.Attach(region, hit, nil, function() end)
        Pool.Attach(region, hovHost, nil, function() end)
    end
    return m
end

-- Every region with a shown mark, so the end of the mode clears cached
-- (hidden) pages too, not only the one on screen.
local marked = setmetatable({}, { __mode = "k" })

-- A slot whose every difference is unset in B exists only in A: while
-- Hold to Peek shows B, its label and its control's text are struck through
-- (EllesmereUI.SetStrike). Outside the peek the page shows A, where it exists.
local function FrameText(c)
    if not (c and c.GetRegions) then return nil end
    for _, r in ipairs({ c:GetRegions() }) do
        if r.GetObjectType and r:GetObjectType() == "FontString" and r:IsShown() then return r end
    end
end

-- Every font string the page strikes, so the end of a peek clears them all,
-- also one a refresh replaced as the control's shown text since.
local struckFS = setmetatable({}, { __mode = "k" })
local function Strike(fs, on)
    EllesmereUI.SetStrike(fs, on)
    struckFS[fs] = on or nil
end
local function ClearStrikes()
    for fs in pairs(struckFS) do EllesmereUI.SetStrike(fs, false) end
    wipe(struckFS)
end

-- A struck slot is also greyed and takes no clicks: a mouse catcher over the
-- slot, under the marker's badge (its card still shows on hover).
local function LockSlot(region, on)
    local c = region._control
    if c and c.SetAlpha then
        if on then
            if not region._euiCmpDim then region._euiCmpDim = c:GetAlpha() end
            c:SetAlpha(0.35)
        elseif region._euiCmpDim then
            c:SetAlpha(region._euiCmpDim)
            region._euiCmpDim = nil
        end
    end
    local blk = region._euiCmpBlock
    if on and not blk then
        blk = CreateFrame("Frame", nil, region)
        blk:SetAllPoints()
        blk:EnableMouse(true)
        region._euiCmpBlock = blk
        -- on a pooled region it rides like the marker (kept across resets)
        local Pool = EllesmereUI._Pool
        if Pool and Pool.Gen and Pool.Gen(region) then
            Pool.Attach(region, blk, "_euiCmpBlock", function(h) h:Hide() end)
        end
    end
    if blk then
        blk:SetFrameLevel(region:GetFrameLevel() + 20)
        blk:SetShown(on and true or false)
    end
end

StrikeSlot = function(region, on)
    if not EllesmereUI.SetStrike then return end
    LockSlot(region, on)
    if region._label then Strike(region._label, on) end
    local old = region._euiCmpStruck
    local fs = on and FrameText(region._control) or old
    if old and old ~= fs then Strike(old, false) end
    if fs then Strike(fs, on) end
    region._euiCmpStruck = on and fs or nil
end

-- The Spec Overrides info badge (EUI_SpecOverrides_Borders.lua, region
-- _specOvHover, TOPLEFT 3, -3) sits on the compare edge (x 3 to 5): while
-- the slot is marked it moves right of it, unmarked it is back.
function Take.SeatOvBadge(region, marked)
    local b = rawget(region, "_specOvHover")
    if not (b and b.SetPoint) then return end
    b:ClearAllPoints()
    b:SetPoint("TOPLEFT", region, "TOPLEFT", marked and 7 or 3, -3)
end

local function HideMark(region)
    local m = region._euiCmpMark
    if m then
        Take.SeatOvBadge(region, false)
        m:Hide()
        m._hit:Hide()
        m._hovHost:Hide()
        m._openCard(false)
        m._diffs = nil
        if m._struck then m._struck = nil; StrikeSlot(region, false) end
    end
    marked[region] = nil
end

-- The cog rows that differ on the marked slot the cog anchor sits in:
-- { [row] = true } (the accessor's cmpRow, set by the cog builders), or nil.
function EllesmereUI.CompareCogRows(anchor)
    if not (S.active and anchor) then return nil end
    local f, set = anchor, nil
    for _ = 1, 6 do
        local m = type(f) == "table" and rawget(f, "_euiCmpMark")
        if m and m:IsShown() and m._diffs then
            for _, d in ipairs(m._diffs) do
                local row = d.accRef and d.accRef.cmpRow
                if row then set = set or {}; set[row] = true end
            end
            return set
        end
        f = f and f.GetParent and f:GetParent()
        if not f then return nil end
    end
end

-- Card lines: the setting, then A's and B's value under each profile's name.
-- A slot with one setting named like the slot skips the setting line.
local function CardText(title, diffs)
    local GREY, CMP = "|cffb4b4bc", CMP_HEX
    local esc = function(s) return (tostring(s or ""):gsub("|", "||")) end
    local lines = { "|cffffffff" .. esc(title) .. "|r" }
    local aName, bName = esc(S.aName or "A"), esc(S.bName or "B")
    for i = 1, #diffs do
        local d = diffs[i]
        if #diffs > 1 or d.part ~= title then
            lines[#lines + 1] = esc(d.part)
        end
        lines[#lines + 1] = "   " .. GREY .. aName .. ":|r  " .. esc(d.a)
        lines[#lines + 1] = "   " .. CMP .. bName .. ":  " .. esc(d.b) .. "|r"
    end
    return table.concat(lines, "\n")
end

-- diffs: { { part, a, b }, ... } in the slot's accessor order.
local function ShowMark(region, title, diffs)
    local m = EnsureMark(region)
    m._diffs, m._title = diffs, title
    m._card = CardText(title, diffs)
    m._hit:Show()
    m:Show()
    Take.SeatOvBadge(region, true)
    m._shade(false)
    m._hovHost:Show()
    -- a slot marked again under the cursor (a refresh) gets no new enter
    if m._hit:IsMouseOver() then m._openCard(true) end
    marked[region] = true
    local gone, slotGone = #diffs > 0, false
    for i = 1, #diffs do
        if diffs[i].slotGone then slotGone = true end
        -- an element of the region's list (_cmpItems) never strikes its host
        if diffs[i].item or not diffs[i].bGone then gone = false end
    end
    gone = gone or slotGone
    m._gone = gone or nil
    local want = gone and S.peeking or false
    if want or m._struck then StrikeSlot(region, want) end
    m._struck = want or nil
end

local SWATCH = 10   -- a colour value's swatch in the docked card
-- The active profile (A) in the live theme accent (ELLESMERE_GREEN is
-- updated in place on an accent change), read at paint time.
local function AccentRGB()
    local c = EllesmereUI.ELLESMERE_GREEN
    if c and c.r then return c.r, c.g, c.b end
    return 1, 1, 1
end

-- A swatch rounded like the colour picker's (a rounded outline over the
-- fill): .brd the frame to place and show, .fill the colour.
function Take.Swatch(parent, size)
    local brd = CreateFrame("Frame", nil, parent)
    PP.Size(brd, size, size)
    local fill = brd:CreateTexture(nil, "ARTWORK")
    fill:SetAllPoints()
    if EllesmereUI.MakeRoundedBorder then EllesmereUI.MakeRoundedBorder(brd, 1, 1, 1, 1, fill) end
    return { brd = brd, fill = fill }
end

-- A prefix two or more lines in a row share ("Right Slot Settings:"): once
-- as a head line (head, on the first), the lines show the rest (short).
-- name(row): the line's whole name.
function Take.Prefix(rows, name)
    local k = 1
    while k <= #rows do
        local pre, e = name(rows[k]):match("^(.-): .+$"), k
        while pre and rows[e + 1] and name(rows[e + 1]):match("^(.-): .+$") == pre do e = e + 1 end
        if e > k then
            rows[k].head = pre
            for q = k, e do rows[q].short = name(rows[q]):sub(#pre + 3) end
        end
        k = e + 1
    end
end

-- acts (a marked slot's card, docked under acts.dock): acts.take[i] imports
-- diffs[i] (a button at the end of its line), acts.all imports every one
-- (a button in the footer, acts.allN of them); acts.exact: as wide as the
-- slot (a row's half). A docked card is a frame of its own (Take.ShowDock);
-- it takes the mouse and stays open while the cursor is on it or on acts.hit.
-- (fields, not locals: this file is at Lua's 200-locals limit)
Take.BTN_W, Take.BTN_H, Take.cardBtns = 64, 18, {}
-- Import all: dark text on a filled compare colour.
Take.BTN_FILLED = {
    CMP_R, CMP_G, CMP_B, 0.9,  CMP_R, CMP_G, CMP_B, 1,
    CMP_R, CMP_G, CMP_B, 0.9,  CMP_R, CMP_G, CMP_B, 1,
    4/255, 20/255, 15/255, 1,  4/255, 20/255, 15/255, 1,
}
Take.BACK_A = 0.6   -- the docked card's backing under the tooltip look
function Take.CardButton(text, colours)
    local b = CreateFrame("Button", nil, Take.dock)
    PP.Size(b, Take.BTN_W, Take.BTN_H)
    b:SetFrameLevel(Take.dock:GetFrameLevel() + 2)
    local _, _, lbl = EllesmereUI.MakeStyledButton(b, text, 12, colours or Take.BTN_COLOURS, function()
        local fn = b._fn
        HideCard()
        if fn then fn() end
    end)
    b._lbl = lbl
    b:HookScript("OnLeave", function() if Take.cardGate then Take.cardGate() end end)
    return b
end

-- The docked card: a rounded card (the house tooltip look, a compare-colour
-- edge on top) under its slot, one 25px line per difference (setting | A's
-- value -> B's value | Import), a footer with the reasons on the left and
-- Import all on the right. It fades in and out over 0.15s, as the Apply to
-- All link does (EllesmereUI_Widgets_ApplyToAll.lua, HOVER_DUR); hovered
-- again while fading out, it turns back.
do
    local PAD, ROW, NAME_W, GAP, ARROW, FADE = 10, 25, 160, 8, 10, 0.15
    local HEAD, IND = 18, 8   -- a shared prefix's head line; its lines' indent
    local MAX_ROWS = 10       -- more lines: "and N more in Import" (the strip's dialog)
    local NAME_RGB = { 0xcf / 255, 0xd5 / 255, 0xd8 / 255 }
    local ARROW_RGB = { 0x56 / 255, 0x62 / 255, 0x5e / 255 }
    local f, sep
    local lines, foots, conts, locks = {}, {}, {}, {}
    local LOCK_W, LOCK_H = 9, 12
    local LOCK_RGB = { 0xa7 / 255, 0xb0 / 255, 0xb4 / 255 }
    local CONT = 16   -- a list's further lines under its row

    local function Fade(self, elapsed)
        local to = self._leaving and 0 or 1
        local a = self:GetAlpha() + (to == 1 and 1 or -1) * elapsed / FADE
        if (to == 1 and a >= 1) or (to == 0 and a <= 0) then
            self:SetAlpha(to)
            self:SetScript("OnUpdate", nil)
            if to == 0 then self._leaving = nil; self:Hide() end
            return
        end
        self:SetAlpha(a)
    end
    -- a card fading out takes no clicks
    local function Mouse(on)
        f:EnableMouse(on)
        for _, b in ipairs(Take.cardBtns) do b:EnableMouse(on) end
        if Take.cardAll then Take.cardAll:EnableMouse(on) end
    end

    local function Swatch() return Take.Swatch(f, SWATCH) end
    local function Line(i)
        local ln = lines[i]
        if ln then return ln end
        ln = {
            name = EllesmereUI.MakeFont(f, 12, nil, NAME_RGB[1], NAME_RGB[2], NAME_RGB[3], 1),
            a = EllesmereUI.MakeFont(f, 12, nil, 1, 1, 1, 1),
            b = EllesmereUI.MakeFont(f, 12, nil, CMP_R, CMP_G, CMP_B, 1),
            arrow = f:CreateTexture(nil, "ARTWORK"),
            eq = EllesmereUI.MakeFont(f, 12, nil, ARROW_RGB[1], ARROW_RGB[2], ARROW_RGB[3], 1),
            aSw = Swatch(), bSw = Swatch(),
        }
        ln.eq:SetText("=")
        ln.eq:SetJustifyH("CENTER")
        ln.eq:SetWidth(ARROW)
        for _, fs in ipairs({ ln.name, ln.a, ln.b }) do
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
        end
        ln.arrow:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-arrow-long-right.png")
        ln.arrow:SetVertexColor(ARROW_RGB[1], ARROW_RGB[2], ARROW_RGB[3], 1)
        PP.Size(ln.arrow, ARROW, ARROW)
        lines[i] = ln
        return ln
    end
    local function ShowLine(ln, on)
        for _, r in ipairs({ ln.name, ln.a, ln.b, ln.arrow, ln.aSw.brd, ln.aSw.fill, ln.bSw.brd, ln.bSw.fill }) do
            r:SetShown(on)
        end
        ln.eq:Hide()
        if ln.lock and not on then ln.lock:Hide() end
        if not on and EllesmereUI.SetStrike then
            EllesmereUI.SetStrike(ln.name, false)
            EllesmereUI.SetStrike(ln.b, false)
        end
    end
    -- a further line of an order (aList / bList), in its value's colour
    local function Cont(i)
        local fs = conts[i]
        if not fs then
            fs = EllesmereUI.MakeFont(f, 12, nil, 1, 1, 1, 1)
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
            conts[i] = fs
        end
        return fs
    end
    -- An order is never cut: its entries continue on lines of the cell's width.
    local function Chunks(fs, list, maxW, esc)
        local out, cur = {}, nil
        for i = 1, #list do
            local s = esc(list[i]) .. (i < #list and "," or "")
            local try = cur and (cur .. " " .. s) or s
            fs:SetText(try)
            if cur and (fs:GetUnboundedStringWidth() or 0) > maxW then
                out[#out + 1] = cur
                cur = s
            else
                cur = try
            end
        end
        out[#out + 1] = cur or ""
        return out
    end
    local function Foot(i)
        local fs = foots[i]
        if not fs then
            fs = EllesmereUI.MakeFont(f, 12, nil, 1, 1, 1, 1)
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(true)
            foots[i] = fs
        end
        return fs
    end

    local function Build()
        f = CreateFrame("Frame", nil, EllesmereUI._panelBody or UIParent)
        f:SetFrameStrata("TOOLTIP")
        f:SetFrameLevel(200)
        f:SetClampedToScreen(true)
        -- the house tooltip look (skin, outline, radius) plus the compare-colour strip
        EllesmereUI.MakeTooltipLook(f)
        f._strip = f:CreateTexture(nil, "ARTWORK", nil, 7)
        f._strip:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
        PP.Point(f._strip, "TOPLEFT", f, "TOPLEFT", 0, -1)
        PP.Point(f._strip, "TOPRIGHT", f, "TOPRIGHT", 0, -1)
        PP.Height(f._strip, 1)
        -- a backing under the look: the card reads over busy rows whatever
        -- the tooltip opacity (Take.BACK_A over it)
        f._back = f:CreateTexture(nil, "BACKGROUND", nil, -8)
        f._back:SetAllPoints()
        sep = f:CreateTexture(nil, "ARTWORK")
        sep:SetColorTexture(0x17 / 255, 0x30 / 255, 0x2a / 255, 1)
        f:SetScript("OnLeave", function() if Take.cardGate then Take.cardGate() end end)
        -- A click anywhere off the card (a cog, another control) closes it,
        -- as Blizzard's colour picker does: listened to only while shown.
        f:SetScript("OnShow", function(self) self:RegisterEvent("GLOBAL_MOUSE_DOWN") end)
        f:SetScript("OnHide", function(self) self:UnregisterEvent("GLOBAL_MOUSE_DOWN") end)
        f:SetScript("OnEvent", function(self)
            if self._leaving then return end
            local inside
            if DoesAncestryIncludeAny and GetMouseFoci then inside = DoesAncestryIncludeAny(self, GetMouseFoci())
            else inside = self:IsMouseOver() end
            if not inside then HideCard() end
        end)
        f:Hide()
        Take.dock = f
    end

    -- a value cell's own colour (d.aTint / d.bTint with an rgb), or nil
    local function TintOf(d, isB)
        local t = isB and d.bTint or d.aTint
        return t and t[1] and t or nil
    end

    -- The card's lines, locked ones last (stable): a Base line and its
    -- override line move as one; a group is locked when it has a lock and
    -- no button.
    function Take.LockedLast(rows)
        local first, last = {}, {}
        local q = 1
        while q <= #rows do
            local r, nx = rows[q], rows[q + 1]
            local e = (nx and (nx.d.baseOwn == r.d or nx.d.base == r.d)) and q + 1 or q
            local lock, act = false, false
            for k = q, e do
                lock = lock or rows[k].lock ~= nil
                act = act or rows[k].act ~= nil
            end
            local to = (lock and not act) and last or first
            for k = q, e do to[#to + 1] = rows[k] end
            q = e + 1
        end
        for _, r in ipairs(last) do first[#first + 1] = r end
        return first
    end

    function Take.ShowDock(owner, diffs, footer, acts)
        if not f then Build() end
        local acR, acG, acB = AccentRGB()
        local esc = function(s) return (tostring(s or ""):gsub("|", "||")) end
        local take = acts.take or {}
        local rows, anyBtn = {}, false
        local locked = acts.locked or {}
        local idx, moved, anyLock = {}, {}, false
        for i, d in ipairs(diffs) do
            idx[d] = i
            if d.baseOwn then moved[d.baseOwn] = true end
        end
        local function Add(d, i)
            -- in one profile only (d.only): one cell naming it, no arrow
            local lock = i and locked[i] or nil
            local r = { esc(d.cardPart or d.part),
                esc(d.onlyText or d.aList and table.concat(d.aList, ", ") or d.a),
                d.onlyText and "" or esc(d.bList and table.concat(d.bList, ", ") or d.b),
                d = d, act = i and take[i], eq = d.eq, lock = lock, bR = d.bR, bG = d.bG, bB = d.bB }
            local bs = d.rm and (d.baseOwn or d.base)
            if lock == Lf("Only in '%1$s'", S.aName or "?") and d.bGone and not d.onlyText then
                -- locked as only in A (B has none): that in B's place, no arrow
                r[3], r.bOnly, r.bR = esc(Lf("Only in '%1$s'", ShortName(S.aName))), true, nil
            elseif d.ovr and d.rm then
                -- B holds no override: its import leaves A's base value (as the dialog)
                r[3] = bs and (esc(bs.a) .. " |cff8a8a91" .. esc(L("(base)")) .. "|r") or esc(L("Base value"))
                r.rmB, r.bR, r.bG, r.bB = true, bs and bs.aR, bs and bs.aG, bs and bs.aB
            end
            rows[#rows + 1] = r
            if i and take[i] then anyBtn = true end
            if lock then anyLock = true end
        end
        for i, d in ipairs(diffs) do
            -- an override line: its Base line right over it (Feedback 8)
            if d.baseOwn then Add(d.baseOwn, idx[d.baseOwn])
            elseif d.base then Add(d.base) end
            if not moved[d] then Add(d, i) end
        end
        rows = Take.LockedLast(rows)
        -- past MAX_ROWS: the rest is counted (an equal Base line is no
        -- difference) and left to the dialog; a Base line keeps its override
        local moreN = 0
        -- locked lines go first, from the end, so every line Import all
        -- counts keeps its place (not one of a Base/override pair)
        for q = #rows, 1, -1 do
            if #rows <= MAX_ROWS then break end
            local r = rows[q]
            local paired = r.eq or r.d.baseOwn or r.d.base or (rows[q + 1] and rows[q + 1].d.baseOwn == r.d)
            if r.lock and not r.act and not paired then
                table.remove(rows, q)
                moreN = moreN + 1
            end
        end
        if moreN > 0 then
            anyLock = false
            for _, r in ipairs(rows) do anyLock = anyLock or r.lock ~= nil end
        end
        if #rows > MAX_ROWS then
            local cut = MAX_ROWS
            if rows[cut].d.eq or rows[cut + 1].d.baseOwn == rows[cut].d then cut = cut - 1 end
            anyBtn, anyLock = false, false
            for q = #rows, 1, -1 do
                if q > cut then
                    if not rows[q].eq then moreN = moreN + 1 end
                    rows[q] = nil
                else
                    anyBtn = anyBtn or rows[q].act ~= nil
                    anyLock = anyLock or rows[q].lock ~= nil
                end
            end
        end
        local btnW = anyBtn and (Take.BTN_W + GAP) or anyLock and (LOCK_W + GAP) or 0
        Take.Prefix(rows, function(x) return x[1] end)
        -- natural widths of the names and of A's and B's cells (a colour's swatch before its text)
        local nat, valMax, nameNat = {}, 0, 0
        for i, r in ipairs(rows) do
            local ln = Line(i)
            ln.name:SetWidth(0); ln.name:SetText(r.short or r[1])
            nameNat = math.max(nameNat, (ln.name:GetUnboundedStringWidth() or 0) + (r.short and IND or 0))
            ln.a:SetWidth(0); ln.a:SetText(r[2])
            ln.b:SetWidth(0); ln.b:SetText(r[3])
            local d = r.d
            local aw = (ln.a:GetUnboundedStringWidth() or 0) + (not d.onlyText and d.aR and (SWATCH + 4) or 0)
            local bw = (ln.b:GetUnboundedStringWidth() or 0) + (r.bR and (SWATCH + 4) or 0)
            nat[i] = { aw, bw }
            valMax = math.max(valMax, aw + bw + (r.bOnly and 6 or ARROW + 12))
        end
        local cardAll = Take.cardAll
        local allW = 0
        if acts.all then
            if not cardAll then
                cardAll = Take.CardButton("", Take.BTN_FILLED)
                Take.cardAll = cardAll
            end
            if cardAll._lbl then cardAll._lbl:SetText(acts.allText or Lf("Import all (%1$d)", acts.allN or 0)) end
            allW = cardAll._lbl and (cardAll._lbl:GetStringWidth() or 0) + 24 or 110
        end
        local nFoot = footer and #footer or 0
        local w
        if acts.exact then
            w = acts.dock:GetWidth() or 0
        else
            w = PAD + math.min(nameNat, NAME_W) + GAP + math.min(valMax, 260) + btnW + PAD
            for i = 1, nFoot do
                local fs = Foot(i)
                fs:SetWidth(0)
                fs:SetText(footer[i][1])
                w = math.max(w, math.min(fs:GetUnboundedStringWidth() or 0, 260) + 2 * PAD + (allW > 0 and allW + GAP or 0))
            end
            if allW > 0 then w = math.max(w, allW + 2 * PAD) end
            w = math.max(w, acts.dock:GetWidth() or 0)
        end
        -- lines: name | A -> B | button, centred on their 25px row
        -- names as wide as the longest, values first when both do not fit
        -- (the names keep 40% of the room)
        local avail = math.max(0, w - 2 * PAD - btnW - GAP)
        local nameW = math.max(1, math.floor(math.min(nameNat, math.max(avail - valMax, avail * 0.4)) + 0.5))
        f._nameW = nameW
        local xv = PAD + nameW + GAP
        local valW = math.max(0, w - PAD - btnW - xv)
        local nBtn, top, nCont = 0, 4, 0
        local y = top
        for i, r in ipairs(rows) do
            local ln, d = Line(i), r.d
            if r.head then
                nCont = nCont + 1
                local hfs = Cont(nCont)
                hfs:SetText(r.head)
                -- grey as the dialog's section heads: a head, not a line without values
                hfs:SetTextColor(0x8a / 255, 0x8a / 255, 0x92 / 255, 1)
                hfs:ClearAllPoints()
                hfs:SetPoint("LEFT", f, "TOPLEFT", PAD, -(y + HEAD / 2))
                hfs:SetWidth(math.max(1, w - 2 * PAD))
                hfs:Show()
                y = y + HEAD
            end
            local yc = -(y + ROW / 2)
            local ind = r.short and IND or 0
            ShowLine(ln, true)
            ln.name:SetText(r.short or r[1])
            ln.name:ClearAllPoints()
            ln.name:SetPoint("LEFT", f, "TOPLEFT", PAD + ind, yc)
            ln.name:SetWidth(math.max(1, nameW - ind))
            local gold = EllesmereUI._SPECOV_GOLD or { 0.78, 0.65, 0.35 }
            if r.lock then
                ln.name:SetTextColor(LOCK_RGB[1], LOCK_RGB[2], LOCK_RGB[3], 1)
            elseif d.ovr then
                ln.name:SetTextColor(gold[1], gold[2], gold[3], 1)
            else
                ln.name:SetTextColor(NAME_RGB[1], NAME_RGB[2], NAME_RGB[3], 1)
            end
            -- both cells fit, else the shorter keeps its width and the
            -- longer is cut (both cut at half when neither fits)
            local aw, bw = nat[i][1], nat[i][2]
            local room = math.max(0, valW - ARROW - 12)
            if d.onlyText then
                aw, bw = math.min(aw, valW), 0
            elseif aw + bw > room then
                local half = room / 2
                if aw <= half then bw = room - aw
                elseif bw <= half then aw = room - bw
                else aw, bw = half, half end
            end
            -- an order too long for its cell: lines of the cell's width
            local chunks = { r[2], r[3] }
            if d.aList and nat[i][1] + nat[i][2] > room then
                -- the first cell as wide as its widest line, at most half: the
                -- arrow follows it and the other cell gets the rest
                local ca = Chunks(ln.a, d.aList, math.max(room / 2, room - nat[i][2]), esc)
                aw = 0
                for _, t in ipairs(ca) do
                    ln.a:SetText(t)
                    aw = math.max(aw, ln.a:GetUnboundedStringWidth() or 0)
                end
                aw = math.min(aw, math.max(room / 2, room - nat[i][2]))
                bw = room - aw
                chunks = { ca, Chunks(ln.b, d.bList or {}, bw, esc) }
                r.aChunks, r.bChunks = chunks[1], chunks[2]
            end
            local more = 0
            local x = xv
            for k = 1, 2 do
                local fs, sw = k == 1 and ln.a or ln.b, k == 1 and ln.aSw or ln.bSw
                local cr = not d.onlyText and (k == 1 and d.aR or k == 2 and r.bR)
                local cw = k == 1 and aw or bw
                local ind = cr and (SWATCH + 4) or 0
                if cr then
                    sw.brd:ClearAllPoints()
                    sw.brd:SetPoint("LEFT", f, "TOPLEFT", x, yc)
                    if k == 1 then sw.fill:SetColorTexture(d.aR, d.aG, d.aB, 1)
                    else sw.fill:SetColorTexture(r.bR, r.bG, r.bB, 1) end
                else
                    sw.brd:Hide(); sw.fill:Hide()
                end
                local list = chunks[k]
                fs:SetText(type(list) == "table" and list[1] or list)
                fs:ClearAllPoints()
                fs:SetPoint("LEFT", f, "TOPLEFT", x + ind, yc)
                fs:SetWidth(math.max(1, cw - ind + 1))
                local t = TintOf(d, k == 2)
                local cr2, cg2, cb2
                if d.only == "a" or r.lock then cr2, cg2, cb2 = LOCK_RGB[1], LOCK_RGB[2], LOCK_RGB[3]
                elseif k == 2 and r.rmB then cr2, cg2, cb2 = 1, 1, 1
                elseif d.only == "b" then cr2, cg2, cb2 = CMP_R, CMP_G, CMP_B
                elseif t then cr2, cg2, cb2 = t[1], t[2], t[3]
                elseif k == 1 and d.ovr then cr2, cg2, cb2 = gold[1], gold[2], gold[3]
                elseif k == 1 then cr2, cg2, cb2 = acR, acG, acB
                else cr2, cg2, cb2 = CMP_R, CMP_G, CMP_B end
                fs:SetTextColor(cr2, cg2, cb2, 1)
                if type(list) == "table" then
                    for c = 2, #list do
                        nCont = nCont + 1
                        local cfs = Cont(nCont)
                        cfs:SetText(list[c])
                        cfs:SetTextColor(cr2, cg2, cb2, 1)
                        cfs:ClearAllPoints()
                        cfs:SetPoint("LEFT", f, "TOPLEFT", x + ind, yc - (c - 1) * CONT)
                        cfs:SetWidth(math.max(1, cw - ind + 1))
                        cfs:Show()
                    end
                    more = math.max(more, #list - 1)
                end
                x = x + cw + 6
                if k == 1 then
                    ln.arrow:ClearAllPoints()
                    ln.arrow:SetPoint("LEFT", f, "TOPLEFT", x, yc)
                    ln.eq:ClearAllPoints()
                    ln.eq:SetPoint("LEFT", f, "TOPLEFT", x, yc)
                    x = x + (r.bOnly and 0 or ARROW + 6)
                end
            end
            -- an equal Base line (eq): "=" in the arrow's place
            ln.arrow:SetShown(not d.onlyText and not r.eq and not r.bOnly)
            ln.eq:SetShown(r.eq and true or false)
            -- the card strikes nothing: B's missing value reads None / Default
            if EllesmereUI.SetStrike then
                EllesmereUI.SetStrike(ln.b, false)
                EllesmereUI.SetStrike(ln.name, false)
            end
            if r.lock and not ln.lock then
                ln.lock = f:CreateTexture(nil, "ARTWORK")
                ln.lock:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-lock-locked.png")
                ln.lock:SetVertexColor(LOCK_RGB[1], LOCK_RGB[2], LOCK_RGB[3], 1)
                PP.Size(ln.lock, LOCK_W, LOCK_H)
            end
            if ln.lock then
                ln.lock:ClearAllPoints()
                PP.Point(ln.lock, "RIGHT", f, "TOPRIGHT", -PAD, yc)
                ln.lock:SetShown(r.lock and true or false)
            end
            if r.act then
                nBtn = nBtn + 1
                local b = Take.cardBtns[nBtn]
                if not b then b = Take.CardButton(L("Import")); Take.cardBtns[nBtn] = b end
                b._fn = r.act
                b:ClearAllPoints()
                PP.Point(b, "RIGHT", f, "TOPRIGHT", -PAD, yc)
                b:Show()
            end
            y = y + ROW + more * CONT
        end
        f._moreText = moreN > 0 and Lf("and %1$d more in Import", moreN) or nil
        if f._moreText then
            nCont = nCont + 1
            local mfs = Cont(nCont)
            mfs:SetText(f._moreText)
            mfs:SetTextColor(LOCK_RGB[1], LOCK_RGB[2], LOCK_RGB[3], 1)
            mfs:ClearAllPoints()
            mfs:SetPoint("LEFT", f, "TOPLEFT", PAD, -(y + HEAD / 2))
            mfs:SetWidth(math.max(1, w - 2 * PAD))
            mfs:Show()
            y = y + HEAD
        end
        for i = #rows + 1, #lines do ShowLine(lines[i], false) end
        for i = nCont + 1, #conts do conts[i]:Hide() end
        for i = nBtn + 1, #Take.cardBtns do Take.cardBtns[i]:Hide(); Take.cardBtns[i]._fn = nil end
        -- footer: a hairline, the reasons left, Import all right
        local h = y + 2
        if nFoot > 0 or allW > 0 then
            sep:ClearAllPoints()
            PP.Point(sep, "TOPLEFT", f, "TOPLEFT", 1, -h)
            PP.Size(sep, w - 2, 1)
            sep:Show()
            local y, textW = h + 1 + PAD, w - 2 * PAD - (allW > 0 and allW + GAP or 0)
            for i = 1, nFoot do
                local fs, e = Foot(i), footer[i]
                -- a reason (nothing to import): grey, after a lock
                local ind = e.lock and (LOCK_W + 5) or 0
                local lk = locks[i]
                if e.lock and not lk then
                    lk = f:CreateTexture(nil, "ARTWORK")
                    lk:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-lock-locked.png")
                    lk:SetVertexColor(LOCK_RGB[1], LOCK_RGB[2], LOCK_RGB[3], 1)
                    PP.Size(lk, LOCK_W, LOCK_H)
                    locks[i] = lk
                end
                if lk then
                    lk:ClearAllPoints()
                    PP.Point(lk, "TOPLEFT", f, "TOPLEFT", PAD, -y)
                    lk:SetShown(e.lock and true or false)
                end
                fs:SetText(e[1])
                if e.lock then fs:SetTextColor(LOCK_RGB[1], LOCK_RGB[2], LOCK_RGB[3], 1)
                else fs:SetTextColor(e[2] or 1, e[3] or 1, e[4] or 1, 1) end
                fs:ClearAllPoints()
                fs:SetPoint("TOPLEFT", f, "TOPLEFT", PAD + ind, -y)
                fs:SetWidth(math.max(1, textW - ind))
                fs:Show()
                y = y + math.max(fs:GetStringHeight() or 14, e.lock and LOCK_H or 0) + 3
            end
            local textH = nFoot > 0 and (y - 3 - (h + 1 + PAD)) or 0
            local footH = math.max(textH, allW > 0 and (Take.BTN_H + 4) or 0)
            if allW > 0 then
                PP.Size(cardAll, allW, Take.BTN_H + 4)
                cardAll._fn = acts.all
                cardAll:ClearAllPoints()
                PP.Point(cardAll, "RIGHT", f, "TOPRIGHT", -PAD, -(h + 1 + PAD + footH / 2))
                cardAll:Show()
            end
            h = h + 1 + PAD + footH + PAD
        else
            sep:Hide()
            h = h + 2
        end
        for i = nFoot + 1, #foots do foots[i]:Hide() end
        for i = 1, #locks do if i > nFoot or not footer[i].lock then locks[i]:Hide() end end
        if allW == 0 and cardAll then cardAll:Hide(); cardAll._fn = nil end
        f:SetSize(w, h)
        f:ClearAllPoints()
        -- flush under the slot (1px over it: no gap for the cursor)
        f:SetPoint("TOPLEFT", acts.dock, "BOTTOMLEFT", 0, 1)
        f._leaving = nil
        if not f:IsShown() then f:SetAlpha(0); f:Show() end
        -- painted on every show (a settings change shows on the next card);
        -- the strip's mask spans the card, so its ends follow the corners
        if EllesmereUI.PaintTooltipLook then EllesmereUI.PaintTooltipLook(f) end
        if EllesmereUI.GetTooltipBg then
            local br, bgc, bb = EllesmereUI.GetTooltipBg()
            f._back:SetColorTexture(br, bgc, bb, Take.BACK_A)
        end
        local r = EllesmereUI.TooltipLookRadius and math.floor(EllesmereUI.TooltipLookRadius(f) + 0.5) or 0
        if r ~= f._stripR and EllesmereUI.RoundBody then
            if f._stripM then
                f._strip:RemoveMaskTexture(f._stripM); f._back:RemoveMaskTexture(f._stripM); f._stripM = nil
            end
            f._stripR = r
            local m = r > 0 and EllesmereUI.RoundBody(f, f._strip, r)
            if m then m:ClearAllPoints(); m:SetAllPoints(f); f._back:AddMaskTexture(m); f._stripM = m end
        end
        Mouse(true)
        if f:GetAlpha() < 1 then f:SetScript("OnUpdate", Fade) end
        Take.cardDock, Take.cardHit, Take.cardOwner = acts.dock, acts.hit, owner
        f._rows = rows   -- the lines' texts, for the harness
    end

    -- now: at once (another card takes over), else a fade-out
    function Take.HideDock(now)
        if not (f and f:IsShown()) then return end
        if now then
            f._leaving = nil
            f:SetScript("OnUpdate", nil)
            f:Hide()
            return
        end
        if f._leaving then return end
        f._leaving = true
        Mouse(false)
        f:SetScript("OnUpdate", Fade)
    end
    function Take.DockOver()
        return f and f:IsShown() and not f._leaving and f:IsMouseOver() and true or false
    end
end
ShowCard = function(owner, diffs, footer, acts)
    if Take.cardOnHide then local f = Take.cardOnHide; Take.cardOnHide = nil; f() end
    Take.ShowDock(owner, diffs, footer, acts)
end

HideCard = function()
    Take.HideDock()
    Take.cardDock, Take.cardHit, Take.cardOwner = nil, nil, nil
    if Take.cardOnHide then local f = Take.cardOnHide; Take.cardOnHide = nil; f() end
end

-- Whether the cursor is on the docked card (or one of its buttons).
function Take.CardOver()
    return Take.cardDock ~= nil and Take.DockOver()
end
-- The docked card closes once the cursor is on neither it nor its slot.
function Take.cardGate()
    if not Take.cardDock then return end
    if Take.CardOver() or (Take.cardHit and Take.cardHit:IsMouseOver()) then return end
    HideCard()
end


-- The sidebar's card (EllesmereUI.ShowCompareList, called by Panel): the
-- module, a Tab | Rows head, a hairline and a count circle per tab, selector
-- entries indented under their tab behind a tree corner with their count or
-- "only in". rows = { { text, n, only, sub }, ... }; a row without n and
-- only is a plain line (Unlock Mode's positions). Own frame and pools, so
-- the badge card keeps its cells.
do
    local list, cells, pills, trees, seps
    local PAD, GAP, MAIN_H, SUB_H, TREE_W = 8, 18, 24, 18, 14
    local MAX = 25   -- more rows: "and N more"
    local function Cell(i)
        local fs = cells[i]
        if not fs then
            fs = EllesmereUI.MakeFont(list, 11, nil, 1, 1, 1, 0.85)
            fs:SetWordWrap(false)
            cells[i] = fs
        end
        -- Pooled: a cell may have been a fixed-width left cell last time.
        fs:SetWidth(0)
        fs:SetJustifyH("LEFT")
        fs:Show()
        return fs
    end
    local function Pill(i)
        local p = pills[i]
        if not p then
            p = EllesmereUI.MakeCompareCountPill(list)
            pills[i] = p
        end
        p:Show()
        return p
    end
    -- A tree corner: a 1 px stem down from the row above and a 1 px arm to the text.
    local function Tree(i)
        local t = trees[i]
        if not t then
            t = { v = list:CreateTexture(nil, "ARTWORK"), h = list:CreateTexture(nil, "ARTWORK") }
            t.v:SetColorTexture(1, 1, 1, 0.3)
            t.h:SetColorTexture(1, 1, 1, 0.3)
            trees[i] = t
        end
        t.v:Show(); t.h:Show()
        return t
    end
    local function Sep(i)
        local t = seps[i]
        if not t then
            t = list:CreateTexture(nil, "ARTWORK")
            t:SetColorTexture(1, 1, 1, 0.1)
            seps[i] = t
        end
        t:Show()
        return t
    end

    -- opts (optional): head = the left column's head (default "Tab"),
    -- up = above its owner, right edges flush (the selector's badge)
    function EllesmereUI.ShowCompareList(owner, title, rows, opts)
        -- past MAX: entries under a tab go first, from the end, then tabs
        local full, more = rows, #rows - MAX
        if more > 0 then
            rows = {}
            for i, row in ipairs(full) do rows[i] = row end
            for _, sub in ipairs({ true, false }) do
                for i = #rows, 1, -1 do
                    if #rows <= MAX then break end
                    if not sub or rows[i].sub then table.remove(rows, i) end
                end
            end
        end
        if not list then
            list = CreateFrame("Frame", nil, EllesmereUI._panelBody or UIParent)
            list:SetFrameStrata("TOOLTIP")
            list:SetFrameLevel(200)
            EllesmereUI.MakeTooltipLook(list)
            cells, pills, trees, seps = {}, {}, {}, {}
        end
        local nc, np, nt, ns = 0, 0, 0, 0
        local function NextCell(text, r, g, b, a)
            nc = nc + 1
            local fs = Cell(nc)
            fs:SetText((tostring(text or ""):gsub("|", "||")))
            fs:SetTextColor(r, g, b, a)
            return fs
        end
        local titleFS = NextCell(title, 1, 1, 1, 1)
        local headL = NextCell(opts and opts.head or L("Tab"), 1, 1, 1, 0.45)
        local headR = NextCell(L("Rows"), 1, 1, 1, 0.45)
        local D = EllesmereUI.COMPARE_COUNT_D or 20
        local col1, col2 = headL:GetStringWidth() or 0, math.max(D, headR:GetStringWidth() or 0)
        local laid = {}
        for i = 1, #rows do
            local row = rows[i]
            local fs = NextCell(row.text, 1, 1, 1, row.sub and 0.7 or 0.9)
            local ind = row.sub and TREE_W or 0
            col1 = math.max(col1, math.min(fs:GetStringWidth() or 0, 220) + ind)
            local right
            if row.only then
                -- the profile's own colour: A the accent, B the compare colour
                local r, g, b = CMP_R, CMP_G, CMP_B
                if row.only == S.aName then r, g, b = AccentRGB() end
                right = NextCell(Lf("Only in '%1$s'", ShortName(row.only)), r, g, b, 1)
            elseif row.note then
                right = NextCell(row.note, 1, 1, 1, 0.6)
            elseif row.n and row.sub then
                right = NextCell(tostring(row.n), 1, 1, 1, 0.85)
            end
            if right then col2 = math.max(col2, right:GetStringWidth() or 0) end
            laid[i] = { fs = fs, right = right, ind = ind }
        end
        local w = math.max(PAD * 2 + col1 + GAP + col2, (titleFS:GetStringWidth() or 0) + PAD * 2)
        local xR = w - PAD
        titleFS:ClearAllPoints()
        titleFS:SetPoint("TOPLEFT", list, "TOPLEFT", PAD, -PAD)
        local y = -PAD - 16
        headL:ClearAllPoints(); headL:SetPoint("TOPLEFT", list, "TOPLEFT", PAD, y)
        headR:ClearAllPoints(); headR:SetPoint("TOPRIGHT", list, "TOPLEFT", xR, y)
        headR:SetJustifyH("RIGHT")
        y = y - 15
        for i = 1, #rows do
            local row, l = rows[i], laid[i]
            local h = row.sub and SUB_H or MAIN_H
            if not row.sub then
                ns = ns + 1
                local sep = Sep(ns)
                sep:ClearAllPoints()
                PP.Point(sep, "TOPLEFT", list, "TOPLEFT", PAD, y - 1)
                PP.Size(sep, w - 2 * PAD, 1)
                y = y - 3
            end
            local mid = y - h / 2
            l.fs:ClearAllPoints()
            l.fs:SetPoint("LEFT", list, "TOPLEFT", PAD + l.ind, mid)
            l.fs:SetWidth(col1 - l.ind + 1)
            if row.sub then
                nt = nt + 1
                local t = Tree(nt)
                t.v:ClearAllPoints(); t.h:ClearAllPoints()
                PP.Point(t.v, "TOP", list, "TOPLEFT", PAD + 4, y + 3)
                PP.Size(t.v, 1, h / 2 + 3)
                PP.Point(t.h, "LEFT", list, "TOPLEFT", PAD + 4, mid)
                PP.Size(t.h, TREE_W - 7, 1)
            end
            -- Counts (circles and plain) centre in a column as wide as a
            -- circle at the right edge; words end at the edge.
            local xC = xR - D / 2
            if l.right then
                l.right:ClearAllPoints()
                if row.only or row.note then
                    l.right:SetPoint("RIGHT", list, "TOPLEFT", xR, mid)
                else
                    l.right:SetPoint("CENTER", list, "TOPLEFT", xC, mid)
                end
            elseif row.n and not row.sub then
                np = np + 1
                local p = Pill(np)
                p:SetCount(tostring(row.n))
                p:ClearAllPoints()
                p:SetPoint("CENTER", list, "TOPLEFT", xC, mid)
            end
            y = y - h
        end
        if more > 0 then
            local fs = NextCell(Lf("and %1$d more", more), 1, 1, 1, 0.45)
            fs:ClearAllPoints()
            fs:SetPoint("LEFT", list, "TOPLEFT", PAD, y - SUB_H / 2)
            y = y - SUB_H
        end
        for i = nc + 1, #cells do cells[i]:Hide() end
        for i = np + 1, #pills do pills[i]:Hide() end
        for i = nt + 1, #trees do trees[i].v:Hide(); trees[i].h:Hide() end
        for i = ns + 1, #seps do seps[i]:Hide() end
        list:SetSize(w, -y + PAD - 2)
        list:ClearAllPoints()
        if opts and opts.up then list:SetPoint("BOTTOMRIGHT", owner, "TOPRIGHT", 0, 4)
        else list:SetPoint("TOPLEFT", owner, "TOPRIGHT", 10, 6) end
        list:SetClampedToScreen(true)
        list:Show()
        if EllesmereUI.PaintTooltipLook then EllesmereUI.PaintTooltipLook(list) end
        list._rows, list._shownRows = full, rows   -- for the harness
    end

    function EllesmereUI.HideCompareList()
        if list then list:Hide() end
    end
end

-------------------------------------------------------------------------------
--  Strip: one line in the module header, in the description's place,
--  placed by EllesmereUI.SetCompareStrip (Panel): "Comparing", a pill per profile
--  (a dot on the one the page shows, B while peeking), Only differences,
--  Hold to Peek and Close. A "Preview: <profile>" hint sits at
--  the top right of the content header when the page has one.
-------------------------------------------------------------------------------
local STRIP_H, STRIP_BOX_H, NAME_MAX_W = 40, 40, 170
local banner, bannerText, previewHint
local End, RequestWalk, Start, WindowFrame   -- forward
local Ghosts = {}   -- Unlock Mode ghosts, filled below

-- The house button (MakeStyledButton, the look of the page buttons).
local function BannerButton(parent, w, text, onClick)
    local btn = CreateFrame("Button", nil, parent)
    PP.Size(btn, w, 28)
    btn:SetFrameLevel(parent:GetFrameLevel() + 2)
    local _, brd, lbl = EllesmereUI.MakeStyledButton(btn, text, 13, EllesmereUI.WB_COLOURS, onClick)
    btn._brd, btn._lbl = brd, lbl
    return btn
end

-- A Hold to Peek button glows in the compare colour while held (outline and
-- label); release puts back its hover or rest look. btn._brd/_lbl from
-- MakeStyledButton.
local function PeekGlow(btn, on)
    if not (btn._brd and btn._lbl) then return end
    if not btn._glowHooked then
        btn._glowHooked = true
        local function Keep(self) if self._held then PeekGlow(self, true) end end
        btn:HookScript("OnEnter", Keep)
        btn:HookScript("OnLeave", Keep)
    end
    btn._held = on
    if on then
        btn._brd:SetColor(CMP_R, CMP_G, CMP_B, 1)
        btn._lbl:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
        return
    end
    local c, o = EllesmereUI.WB_COLOURS, btn:IsMouseOver() and 4 or 0
    btn._brd:SetColor(c[9 + o], c[10 + o], c[11 + o], c[12 + o])
    btn._lbl:SetTextColor(c[17 + o], c[18 + o], c[19 + o], c[20 + o])
end

local StartPeek, StopPeek   -- forward

-- Only differences: a row (an options-page member) stays while one of its
-- slots carries a shown mark (EllesmereUI.SetInlineRowFilter, Panel).
local function RowShowsDiff(member)
    for _, r in ipairs({ member, member._leftRegion or false, member._midRegion or false,
                         member._rightRegion or false }) do
        local m = r and r._euiCmpMark
        if m and m:IsShown() then return true end
    end
    return false
end

-- Modules whose options file registers a panel preview repaint
-- (EllesmereUI._comparePreview[folder]): a peek shows B there too. The hint
-- never claims B for a preview that keeps A: a module may name the pages
-- whose preview follows (EllesmereUI._comparePreviewPages[folder]).
local function PreviewRepaint(module)
    local t = EllesmereUI._comparePreview
    local fn = t and module and t[module]
    local only = fn and EllesmereUI._comparePreviewPages
    only = only and only[module]
    if only and not only[EllesmereUI:GetActivePage()] then return nil end
    return fn or nil
end

local function UpdatePreviewHint()
    if not previewHint then return end
    local hdr = EllesmereUI._contentHeader
    if not (S.active and hdr and hdr:IsShown() and hdr:GetHeight() > 2) then
        previewHint:Hide()
        return
    end
    local onB = S.peeking and PreviewRepaint(EllesmereUI:GetActiveModule()) and true
    previewHint._name = onB and S.bName or S.aName or "?"
    previewHint._text:SetText(Lf("Preview: %1$s", previewHint._name))
    previewHint._text:SetTextColor(onB and CMP_R or 1, onB and CMP_G or 1, onB and CMP_B or 1, onB and 1 or 0.8)
    previewHint:SetPillWidth(math.min(previewHint._text:GetUnboundedStringWidth() or 0, NAME_MAX_W + 50) + 20)
    previewHint:ClearAllPoints()
    previewHint:SetPoint("TOPRIGHT", hdr, "TOPRIGHT", -12, -8)
    previewHint:SetFrameLevel(hdr:GetFrameLevel() + 40)
    previewHint:Show()
end

-- A profile's name in the strip: a 2px stroke left of it (A in the accent,
-- B in the compare colour, B's text too), cut to NAME_MAX_W, or shorter when
-- the strip has no room (FitBox; full name in the tooltip); the profile the page does not show is dimmed.
local function SetProfilePill(p, name, shown)
    p._name = name or "?"
    p._text:SetWidth(0)
    p._text:SetText(p._name)
    local w = math.min(p._text:GetStringWidth() or 0, NAME_MAX_W)
    p._textW = w
    p._text:SetWidth(w)
    PP.Width(p, w + 8)
    p._shown = shown and true or nil
    local r, g, b = AccentRGB()
    p._stroke:SetColorTexture(p._isB and CMP_R or r, p._isB and CMP_G or g, p._isB and CMP_B or b, 1)
    if p._isB then p._text:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
    else p._text:SetTextColor(1, 1, 1, 1) end
    p:SetAlpha(shown and 1 or 0.55)
end

local function UpdateShows()
    if not banner then return end
    SetProfilePill(banner._pillA, S.aName, not S.peeking)
    SetProfilePill(banner._pillB, S.bName, S.peeking)
    if banner.FitBox then banner.FitBox() end
    UpdatePreviewHint()
end

-- Only differences: a switch in the house toggle's size (a pill track with a
-- round knob, in the compare colour while on) and its label; the whole width
-- clicks. Not BuildToggleControl: that one reports a setting write and an
-- undo step, and this writes no setting.
local function BannerToggle(parent, text)
    local btn = CreateFrame("Button", nil, parent)
    PP.Height(btn, 32)
    local track = EllesmereUI.MakePill(btn, 20)
    track:SetPillWidth(40)
    track:SetPoint("LEFT", btn, "LEFT", 0, 0)
    local knob = EllesmereUI.MakePill(track._top, 16)
    btn._track, btn._knob = track, knob
    local lbl = EllesmereUI.MakeFont(btn, 13, nil, 1, 1, 1, 0.9)
    lbl:SetPoint("LEFT", track, "RIGHT", 8, 0)
    lbl:SetText(text)
    PP.Width(btn, 40 + 8 + (lbl:GetStringWidth() or 100) + 2)
    btn:SetScript("OnEnter", function() lbl:SetTextColor(1, 1, 1, 1) end)
    btn:SetScript("OnLeave", function() lbl:SetTextColor(1, 1, 1, 0.9) end)
    return btn
end

local function UpdateOnlyButton()
    local btn = banner and banner._only
    if not btn then return end
    local on = S.onlyDiff
    if on then
        btn._track:SetFill(CMP_R, CMP_G, CMP_B, 0.55)
        btn._knob:SetFill(1, 1, 1, 1)
    else
        btn._track:SetFill(0.2, 0.2, 0.22, 1)
        btn._knob:SetFill(0.67, 0.67, 0.67, 1)
    end
    btn._knob:ClearAllPoints()
    PP.Point(btn._knob, "LEFT", btn._track, "LEFT", on and 22 or 2, 0)
end

-- left-aligned; textFn's second value is the footer (smaller, dimmer)
local function HoverTip(f, textFn)
    f:EnableMouse(true)
    if f.SetMouseClickEnabled then f:SetMouseClickEnabled(false) end
    f:SetScript("OnEnter", function(self)
        if not EllesmereUI.ShowWidgetTooltip then return end
        local text, foot = textFn()
        EllesmereUI.ShowWidgetTooltip(self, text, { justify = "LEFT", footer = foot })
    end)
    f:SetScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
end

local function ProfilePill(parent, isB)
    local p = CreateFrame("Frame", nil, parent)
    PP.Height(p, 18)
    p._isB = isB
    local stroke = p:CreateTexture(nil, "OVERLAY")
    PP.Point(stroke, "TOPLEFT", p, "TOPLEFT", 0, 0)
    PP.Point(stroke, "BOTTOMLEFT", p, "BOTTOMLEFT", 0, 0)
    PP.Width(stroke, 2)
    p._stroke = stroke
    local fs = EllesmereUI.MakeFont(p, 13, nil, 1, 1, 1, 1)
    fs:SetWordWrap(false)
    fs:SetJustifyH("LEFT")
    fs:SetPoint("LEFT", p, "LEFT", 8, 0)
    p._text = fs
    HoverTip(p, function() return p._name or "" end)
    return p
end

local function EnsureBanner()
    if banner then return banner end
    banner = CreateFrame("Frame", nil, EllesmereUI._panelBody or UIParent)
    banner:SetSize(800, STRIP_H)
    local pad = EllesmereUI.CONTENT_PAD or 45
    local box = CreateFrame("Frame", nil, banner)
    PP.Point(box, "TOPLEFT", banner, "TOPLEFT", pad - 12, 0)
    PP.Height(box, STRIP_BOX_H)
    -- One row, every control after the last; the box is only as wide as its
    -- content and ends at the content's edge at the latest (FitBox).
    local bg = box:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.06, 0.065, 0.92)
    EllesmereUI.MakeRoundedBorder(box, CMP_R, CMP_G, CMP_B, 0.55, bg)
    banner._box = box
    bannerText = EllesmereUI.MakeFont(box, 14, nil, CMP_R, CMP_G, CMP_B, 1)
    bannerText:SetPoint("LEFT", box, "LEFT", 14, 0)
    bannerText:SetText(L("Comparing"))
    HoverTip(box, function()
        return Lf("Comparing '%1$s' with '%2$s'", S.aName or "?", S.bName or "?"),
            L("Hover a marked setting to see and import values. Positions are listed at Unlock Mode in the sidebar.")
    end)
    local pillA = ProfilePill(box, false)
    pillA:SetPoint("LEFT", bannerText, "RIGHT", 12, 0)
    local vs = EllesmereUI.MakeFont(box, 13, nil, 1, 1, 1, 0.45)
    vs:SetPoint("LEFT", pillA, "RIGHT", 10, 0)
    vs:SetText(L("with"))
    local pillB = ProfilePill(box, true)
    pillB:SetPoint("LEFT", vs, "RIGHT", 10, 0)
    banner._pillA, banner._pillB = pillA, pillB

    local close = BannerButton(box, 90, L("Close"), function() End() end)
    banner._close = close

    -- Press and hold: the page shows B while the button is down. Every
    -- release path (mouse up anywhere, the banner hiding) shows A again.
    local peek = BannerButton(box, 120, L("Hold to Peek"))
    peek:SetScript("OnMouseDown", function() PeekGlow(peek, true); StartPeek() end)
    peek:SetScript("OnMouseUp", function() PeekGlow(peek, false); StopPeek() end)
    peek:SetScript("OnHide", function() PeekGlow(peek, false); StopPeek() end)
    peek:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            EllesmereUI.ShowWidgetTooltip(self, L("Shows the other profile's values on this page while held."),
                { justify = "LEFT", footer = L("Nothing is changed.") })
        end
    end)
    peek:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._peek = peek

    -- Import B's values on this page (Take.OpenDialog): icon, text and the
    -- page's difference count; dimmed at 0.
    local take = BannerButton(box, 32, L("Import"), function() Take.OpenDialog() end)
    local ico = take:CreateTexture(nil, "OVERLAY")
    PP.Size(ico, 16, 16)
    PP.Point(ico, "LEFT", take, "LEFT", 9, 0)
    take._lbl:ClearAllPoints()
    take._lbl:SetPoint("LEFT", ico, "RIGHT", 5, 0)
    local function Tint(hover)
        ico:SetVertexColor(1, 1, 1, hover and 1 or 0.9)
        if take._brd then
            local c, o = EllesmereUI.WB_COLOURS, hover and 4 or 0
            take._brd:SetColor(1, 1, 1, math.max(c and c[12 + o] or 0, 0.4))
        end
    end
    -- the page's count after the text, inside the button (UpdateBanner
    -- widens it): no room above the strip, no shape to centre a number in
    take._n = EllesmereUI.MakeFont(take, 12, nil, CMP_R, CMP_G, CMP_B, 1)
    take._n:SetPoint("LEFT", take._lbl, "RIGHT", 6, 0)
    take._n:Hide()
    take._ico, take._cmpTake = ico, true   -- _cmpTake: the harness finds it
    take:HookScript("OnEnter", function() Tint(true) end)
    take:HookScript("OnLeave", function() Tint(false) end)
    -- the Profiles page's import icon: eui-download.png is drawn at 25 % alpha
    ico:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\icons\\import.png")
    Tint(false)
    PP.Point(take, "LEFT", peek, "RIGHT", 8, 0)
    take:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            local why = Take.Why and Take.Why()
            EllesmereUI.ShowWidgetTooltip(self, why or Lf("Import values from '%1$s'...", S.bName or "?"),
                { justify = "LEFT", footer = not why and Take.HasList and Take.HasList()
                    and L("Includes this bar's spells and their order") or nil })
        end
    end)
    take:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._take = take

    local only = BannerToggle(box, L("Only differences"))
    PP.Point(only, "LEFT", pillB, "RIGHT", 18, 0)
    PP.Point(peek, "LEFT", only, "RIGHT", 16, 0)
    only:SetScript("OnClick", function()
        S.onlyDiff = not S.onlyDiff
        UpdateOnlyButton()
        S.filterPending = true
        RequestWalk()
    end)
    only:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            EllesmereUI.ShowWidgetTooltip(self, L("Hides every row that is the same in both profiles."), { justify = "LEFT" })
        end
    end)
    only:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._only = only
    UpdateOnlyButton()

    -- Close follows the last shown control; the box ends 9 px after it. Past
    -- the content's edge (or with the only-in-B hint past the window's) the
    -- names give way, the longer one first, down to 60 px each.
    function banner.FitBox()
        local shown = peek:IsShown()
        close:ClearAllPoints()
        local tShown = shown and take:IsShown()
        if shown then PP.Point(close, "LEFT", tShown and take or peek, "RIGHT", 8, 0)
        else PP.Point(close, "LEFT", pillB, "RIGHT", 18, 0) end
        local function W(f) return f:GetWidth() or 0 end
        local w = 14 + (bannerText:GetStringWidth() or 0) + 12 + W(pillA) + 10
            + (vs:GetStringWidth() or 0) + 10 + W(pillB) + 18 + W(close) + 9
        if shown then w = w + W(only) + 16 + W(peek) + 8 end
        if tShown then w = w + W(take) + 8 end
        local a, b = pillA._textW or 0, pillB._textW or 0
        w = w - W(pillA) - W(pillB) + a + b + 16
        local hint = banner._onlyBHint
        local over = math.ceil(w) + pad - 12 + pad - W(banner)
        if hint and hint:IsShown() then over = math.max(over, over - pad + 10 + W(hint) + 12) end
        if over > 0 then
            local room = math.max(a + b - over, 0)
            local cap = math.max(60, math.floor(math.max(room / 2, room - math.min(a, b))))
            w = w - a - b
            a, b = math.min(a, cap), math.min(b, cap)
            w = w + a + b
        end
        pillA._text:SetWidth(a); PP.Width(pillA, a + 8)
        pillB._text:SetWidth(b); PP.Width(pillB, b + 8)
        box:SetWidth(math.ceil(w))
    end

    previewHint = EllesmereUI.MakePill(banner, 24)
    previewHint:SetFill(1, 1, 1, 0.08)
    previewHint._text = EllesmereUI.MakeFont(previewHint._top, 12, nil, 1, 1, 1, 0.8)
    previewHint._text:SetPoint("LEFT", previewHint, "LEFT", 10, 0)
    previewHint._text:SetPoint("RIGHT", previewHint, "RIGHT", -10, 0)
    previewHint._text:SetWordWrap(false)
    HoverTip(previewHint, function()
        return Lf("The preview shows '%1$s'.", previewHint._name or "?")
    end)
    -- A page whose selector lists nothing in A: B's entries (names in the tip).
    local obh = EllesmereUI.MakePill(banner, 24)
    obh:SetFill(CMP_R, CMP_G, CMP_B, 0.12)
    obh._text = EllesmereUI.MakeFont(obh._top, 12, nil, CMP_R, CMP_G, CMP_B, 1)
    obh._text:SetPoint("LEFT", obh, "LEFT", 10, 0)
    obh._text:SetWordWrap(false)
    obh:SetPoint("LEFT", box, "RIGHT", 10, 0)
    HoverTip(obh, function() return obh._tip, obh._tipFoot end)
    obh:Hide()
    banner._onlyBHint = obh
    previewHint:Hide()
    banner:Hide()
    return banner
end

-- A 2 px compare-colour frame round the options window while compare runs
-- (on the click area, the window's visible body; motion and clicks pass).
local winFrame
WindowFrame = function(on)
    local ca = EllesmereUI._clickArea
    if on and ca and not winFrame then
        winFrame = CreateFrame("Frame", nil, ca)
        -- The window art reaches 1 px further left than the click area
        -- (x 99..1399 of 1500 against 100..1399); top, right and bottom match.
        PP.Point(winFrame, "TOPLEFT", ca, "TOPLEFT", -1, 0)
        PP.Point(winFrame, "BOTTOMRIGHT", ca, "BOTTOMRIGHT", 0, 0)
        winFrame:EnableMouse(false)
        winFrame:SetFrameLevel(ca:GetFrameLevel() + 80)
        -- The window art's corners (backgrounds\eui-bg.png) round by about 5 px.
        EllesmereUI.MakeRoundedBorder(winFrame, CMP_R, CMP_G, CMP_B, 0.9, nil, 5, nil, 2)
    end
    if winFrame then winFrame:SetShown(on) end
end

-- Unlock Mode anchors that differ, by name (the Unlock Mode row's tooltip).
local function AnchorNames(raw)
    local names, seen = {}, {}
    local pat = "^_EUIGlobal" .. FS .. "unlockLayout" .. PS .. "anchors" .. PS .. "([^" .. PS .. "]+)"
    for fkey in pairs(raw or {}) do
        local n = fkey:match(pat)
        if n and not seen[n] then seen[n] = true; names[#names + 1] = n end
    end
    table.sort(names)
    return names
end

-- The strip shows no counts (sidebar, tabs and badges carry them); excluded
-- pages drop Hold to Peek and Only differences.
local function UpdateBanner(excluded)
    if not banner then return end
    UpdateShows()
    if banner._peek then banner._peek:SetShown(not excluded) end
    if banner._only then banner._only:SetShown(not excluded) end
    if banner._take then
        local take, n = banner._take, S.pageCount or 0
        take:SetShown(not excluded and not ROOT_MODULES[EllesmereUI:GetActiveModule() or ""])
        take:SetAlpha(n > 0 and 1 or 0.45)
        take._n:SetText(n > 99 and "99+" or tostring(n))
        take._n:SetShown(n > 0)
        PP.Width(take, math.ceil(9 + 16 + 5 + (take._lbl:GetUnboundedStringWidth() or 0)
            + (n > 0 and 6 + (take._n:GetUnboundedStringWidth() or 0) or 0) + 9))
    end
    local h = banner._onlyBHint
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    local r = h and not excluded and S.rows[module or ""] and S.rows[module][page or ""]
    if r and r.emptyA then
        local names = {}
        for i, e in ipairs(r.onlyB) do
            if i > 12 then names[i] = Lf("and %1$d more", #r.onlyB - 12); break end
            names[i] = e.text
        end
        h._tip = Take.OnlyTag(true, true) .. "\n" .. table.concat(names, "\n")
        h._tipFoot = #r.onlyB == 1 and L("1 entry") or Lf("%1$d entries", #r.onlyB)
        h._text:SetText(Lf("%1$d only in '%2$s'", #r.onlyB, ShortName(S.bName)))
        h:SetPillWidth((h._text:GetUnboundedStringWidth() or 0) + 20)
        h:Show()
    elseif h then
        h:Hide()
    end
    if banner.FitBox then banner.FitBox() end   -- after the hint: it takes room
end

-------------------------------------------------------------------------------
--  The walk
-------------------------------------------------------------------------------
local function IsExcludedPage()
    local module = EllesmereUI:GetActiveModule()
    local ex = module and EXCLUDED[module]
    if ex == true then return true end
    if type(ex) == "table" then
        local page = EllesmereUI:GetActivePage()
        return (page and ex[page]) and true or false
    end
    return false
end

-- Compare Profiles: the cfg a region counts with. A Compare-only cfg
-- (_cmpCfg) wins over the slot's Spec Overrides cfg; its cogs' settings
-- (EllesmereUI.CompareCogCfg) join it as one row, built
-- once per pair. A list of elements (_cmpItems, EllesmereUI.CompareItems)
-- rides on the result as cmpItems, a row gate (_cmpShown,
-- EllesmereUI.CompareGateRows) as cmpShown. rawget: absorbers answer every
-- other key.
do
    local joined = setmetatable({}, { __mode = "k" })
    local withItems = setmetatable({}, { __mode = "k" })
    local gated = setmetatable({}, { __mode = "k" })
    local function SlotCfg(region)
        local cfg = rawget(region, "_cmpCfg") or rawget(region, "_captureCfg")
        if type(cfg) ~= "table" or cfg.noCapture then cfg = nil end
        local extra = EllesmereUI.CompareCogCfg and EllesmereUI.CompareCogCfg(region)
        if type(extra) ~= "table" then return cfg end
        if not cfg then return extra end
        local j = joined[extra]
        if j and j.base == cfg and j.n == #extra.accessors then return j.cfg end
        local accs = {}
        for _, a in ipairs(cfg.accessors or { cfg }) do accs[#accs + 1] = a end
        for _, a in ipairs(extra.accessors) do accs[#accs + 1] = a end
        j = { base = cfg, n = #extra.accessors, cfg = { type = "multi", text = cfg.text, accessors = accs } }
        joined[extra] = j
        return j.cfg
    end
    local function ItemsCfg(region)
        local cfg = SlotCfg(region)
        local items = rawget(region, "_cmpItems")
        if type(items) ~= "table" then return cfg end
        local j = withItems[items]
        if j and j.base == cfg then return j.cfg end
        j = { base = cfg, cfg = { type = "multi", text = cfg and cfg.text or items.text,
            accessors = cfg and (cfg.accessors or { cfg }) or {}, cmpItems = items.fn,
            cmpItemsText = items.text, cmpItemsSrc = items } }
        withItems[items] = j
        return j.cfg
    end
    function EllesmereUI.CompareSlotCfg(region)
        if type(region) ~= "table" then return nil end
        local cfg = ItemsCfg(region)
        local shown = rawget(region, "_cmpShown")
        if not cfg or type(shown) ~= "function" then return cfg end
        local both = rawget(region, "_cmpBoth") and true or nil
        local j = gated[region]
        if j and j.base == cfg and j.fn == shown and j.both == both then return j.cfg end
        j = { base = cfg, fn = shown, both = both, cfg = { type = "multi", text = cfg.text,
            accessors = cfg.accessors or { cfg }, cmpItems = cfg.cmpItems, cmpShown = shown,
            cmpItemsText = cfg.cmpItemsText, cmpItemsSrc = cfg.cmpItemsSrc, cmpBoth = both } }
        gated[region] = j
        return j.cfg
    end
    -- EllesmereUI.CompareGateRows(parent, from, fn, to, both): the rows built
    -- on parent after the mark from (EllesmereUI.CompareRowMark), up to the
    -- mark to (an entry only A has) read as unset in a profile where fn() is
    -- false; with both they are compared only where fn() is true in A and B
    -- (a bar on Never: its settings take no effect). A live mark keeps each child's pool
    -- generation: a rebuilt page reuses its frames, so a row built after the
    -- mark is one handed out (or made) since, wherever it sits among the
    -- children. In a hidden build a mark counts the pass's stand-in regions.
    local function PassRows()
        return EllesmereUI._PrebuildRows and EllesmereUI._PrebuildRows()
    end
    local function GenOf(kid)
        local Pool = EllesmereUI._Pool
        return Pool and Pool.Gen and Pool.Gen(kid) or false
    end
    function EllesmereUI.CompareRowMark(parent)
        local rows = PassRows()
        if rows then return #rows end
        local gens = {}
        for _, kid in ipairs({ parent:GetChildren() }) do gens[kid] = GenOf(kid) end
        return gens
    end
    local function Gate(row, fn, both)
        for _, rgn in ipairs({ row, rawget(row, "_leftRegion") or false, rawget(row, "_midRegion") or false,
            rawget(row, "_rightRegion") or false }) do
            if type(rgn) == "table" then
                rawset(rgn, "_cmpShown", fn)
                rawset(rgn, "_cmpBoth", both and true or nil)
            end
        end
    end
    function EllesmereUI.CompareGateRows(parent, from, fn, to, both)
        if type(parent) ~= "table" or type(fn) ~= "function" then return end
        local rows = PassRows()
        if rows then
            if type(from) ~= "number" then return end
            local last = type(to) == "number" and to or #rows
            for i = from + 1, math.min(last, #rows) do Gate(rows[i], fn, both) end
            return
        end
        if type(from) ~= "table" then return end
        for _, kid in ipairs({ parent:GetChildren() }) do
            local was, now = from[kid], GenOf(kid)
            if type(to) == "table" then now = to[kid] end
            if now ~= nil and (was == nil or was ~= now) then Gate(kid, fn, both) end
        end
    end
    -- EllesmereUI.CompareItems(rgn, label, fn, put): elements a profile may
    -- have or lack (a class card, a threshold entry), read under A and under
    -- B. fn() -> { { key, text, value, chip, copy }, ... }; an element only one
    -- profile has, or whose value differs, counts one row of its own on rgn's
    -- row. put (optional): put(key, data) writes B's element into A (data:
    -- a copy of its copy, else its value; nil removes it, for undo); true: the
    -- checklist dropdown built on rgn ticks its box. ready (optional):
    -- ready(key) -> a reason A cannot take that element now, or nil.
    function EllesmereUI.CompareItems(rgn, label, fn, put, ready)
        if type(rgn) ~= "table" or type(fn) ~= "function" then return end
        rawset(rgn, "_cmpItems", { text = label, fn = fn, put = put, ready = ready })
        if EllesmereUI._PrebuildSink then EllesmereUI._PrebuildSink(rgn) end
    end
end

-- Visible slots with a capture cfg, in walk order; every other visible frame
-- loses a stale marker on the way (pooled regions change use). A Compare-only
-- cfg (_cmpCfg) wins over the slot's Spec Overrides cfg (a checklist's placeholder),
-- a cog's checklists join it (EllesmereUI.CompareSlotCfg).
local function CollectSlots(frame, out, forceOff)
    if EllesmereUI.CompareSlotCfg(frame) and not forceOff then
        out[#out + 1] = frame
    elseif frame._euiCmpMark then
        HideMark(frame)
    end
    local kids = { frame:GetChildren() }
    for i = 1, #kids do
        local kid = kids[i]
        if kid:IsShown() then CollectSlots(kid, out, forceOff) end
    end
end

local function Accessors(cfg)
    return cfg.accessors or { cfg }
end

-- Every accessor of each cfg, read in the current profile state; gated
-- accessors also read their gate (GatedOff). acc.cmpShown() false: the
-- setting shows nothing in this profile (a hidden text), read as unset.
-- folder, tr (one table for a page's A and B read): override lines (Ov).
local function ReadCfgs(cfgs, folder, tr)
    local vals = {}
    local ov = folder and tr and (S.ovCand[folder] or S.ovCond[folder])
    for i = 1, #cfgs do
        local accs = Accessors(cfgs[i])
        local row = {}
        -- a gated row (cmpShown on the cfg): every setting unset where it is off
        local gOk, gShown = true, true
        if cfgs[i].cmpShown then gOk, gShown = pcall(cfgs[i].cmpShown) end
        local rowOff = gOk and gShown == false
        row.off = rowOff or nil
        for j = 1, #accs do
            local acc = accs[j]
            local okS, shown = true, not rowOff
            if acc.cmpShown and not rowOff then okS, shown = pcall(acc.cmpShown) end
            -- hid: a setting this profile does not show (RowDiffs' bundle)
            row[j] = (okS and shown == false) and { n = 1, hid = true } or ReadAccessor(acc)
            if acc.cmpGate then
                local ok, on = pcall(acc.cmpGate)
                row.gate = row.gate or {}
                row.gate[j] = ok and on == true
            end
            local keys = ov and Ov.Keys(acc, folder, tr)
            if keys then
                row.ov = row.ov or {}
                row.ov[j] = Ov.Read(acc, folder, keys)
            end
        end
        if cfgs[i].cmpItems then
            local ok, list = pcall(cfgs[i].cmpItems)
            local items = { map = {}, order = {} }
            for _, it in ipairs(ok and type(list) == "table" and list or {}) do
                if type(it) == "table" and it.key ~= nil and items.map[it.key] == nil then
                    items.map[it.key] = it
                    items.order[#items.order + 1] = it.key
                end
            end
            row.items = items
        end
        vals[i] = row
    end
    return vals
end

local function RowTitle(cfg)
    local accs = Accessors(cfg)
    return L(cfg.text or (accs[1] and accs[1].text) or "Setting")
end

-- acc.cmpGone(v): the value shows nothing (a Nameplates text position set
-- to Remove), so it counts as missing like nil.
local function GoneIn(acc, v)
    if v == nil or not acc.cmpGone then return false end
    local ok, gone = pcall(acc.cmpGone, v)
    return ok and gone == true
end

-- A setting's name on the card; a cog's setting: its cog or list name
-- first, each translated.
local function PartOf(acc, cfg)
    return (acc.cmpPre and acc.text) and Lf("%1$s: %2$s", L(acc.cmpPre), L(acc.text))
        or L(acc.text or cfg.text or "Value")
end

-- The settings of one row that differ ({ part, a, b } in accessor order), or nil.
local function RowDiffs(cfg, aRow, bRow)
    -- a row gated for both (cmpBoth): off in either profile, nothing to compare
    if cfg.cmpBoth and (aRow.off or bRow.off) then return nil end
    local accs = Accessors(cfg)
    local diffs
    -- Same-named controls of one row (a style and its colour without names
    -- of their own): the first keeps the name, the others add their type.
    -- Controls from different sections of a cog (cmpSec) all add the section.
    local parts, used, sec = {}, {}, {}
    for j = 1, #accs do
        local p, s = PartOf(accs[j], cfg), accs[j].cmpSec or false
        if sec[p] == nil then sec[p] = s elseif sec[p] ~= s then sec[p] = true end
    end
    for j = 1, #accs do
        local p = PartOf(accs[j], cfg)
        if sec[p] == true and accs[j].cmpSec then p = Lf("%1$s (%2$s)", p, L(accs[j].cmpSec)) end
        if used[p] then
            local base = Lf("%1$s: %2$s", p, L(accs[j].type == "colorpicker" and "Color" or "Value"))
            local n = 1
            p = base
            while used[p] do n = n + 1; p = base .. " " .. n end
        end
        used[p], parts[j] = true, p
    end
    for j = 1, #accs do
        local acc = accs[j]
        local differs, sa, sb = false, nil, nil
        if not GatedOff(acc, j, aRow, bRow) then differs, sa, sb = AccDiffers(acc, aRow[j], bRow[j]) end
        if differs then
            diffs = diffs or {}
            -- colour values also hand the card their rgb (its swatch)
            local ta, ar, ag, ab = ChipText(acc, aRow[j])
            local tb, br, bg, bb = ChipText(acc, bRow[j])
            local av, bv = aRow[j][1], bRow[j][1]
            local bGone = (bv == nil and av ~= nil) or (GoneIn(acc, bv) and not GoneIn(acc, av))
            -- an order: the shared keys' labels, one card line per few entries
            local aList, bList
            if sa then
                local la, lb = aRow[j][2] or {}, bRow[j][2] or {}
                aList, bList = {}, {}
                for i = 1, #sa do aList[i] = L(la[sa[i]] or lb[sa[i]] or tostring(sa[i])) end
                for i = 1, #sb do bList[i] = L(lb[sb[i]] or la[sb[i]] or tostring(sb[i])) end
                ta, tb, bGone = table.concat(aList, ", "), table.concat(bList, ", "), false
            end
            diffs[#diffs + 1] = {
                part = parts[j],
                a = ta or "?", aR = ar, aG = ag, aB = ab,
                b = tb or "?", bR = br, bG = bg, bB = bb,
                -- slotGone: the slot's own content (cmpGone) is missing in B,
                -- so the whole slot is, whatever its colours or size say.
                bGone = bGone, slotGone = (bGone and acc.cmpGone) and true or nil,
                acc = j, aList = aList, bList = bList,
                accRef = acc,   -- a cog popup marks its row (CompareCogRows)
                -- a value's own colour (cmpTint(v, isB) -> r, g, b: Show / Hide lanes)
                aTint = acc.cmpTint and Pack(pcall(acc.cmpTint, av, false)) or nil,
                bTint = acc.cmpTint and Pack(pcall(acc.cmpTint, bv, true)) or nil,
            }
        end
    end
    -- A list's boxes (cmpGroup): one line at its first differing box with
    -- each side's ticked entries (two lanes: shown first, then "Hide: x");
    -- its import sets every differing box (list: their accessor indexes).
    if diffs then
        local out, done = {}, {}
        for _, d in ipairs(diffs) do
            local g = d.accRef and d.accRef.cmpGroup
            if not g then
                out[#out + 1] = d
            elseif not done[g] then
                done[g] = true
                local list, canSet, noImp = {}, true, nil
                for _, x in ipairs(diffs) do
                    local a = x.accRef
                    if a and a.cmpGroup == g then
                        list[#list + 1] = x.acc
                        if not a.setValue then canSet = false end
                        noImp = noImp or a.cmpNoImport
                    end
                end
                local function Side(row)
                    local on, off = {}, {}
                    for j = 1, #accs do
                        if accs[j].cmpGroup == g then
                            local v, name = row[j] and row[j][1], L(accs[j].text or "?")
                            if v == true or v == "show" then on[#on + 1] = name
                            elseif v == "hide" then off[#off + 1] = Lf("%1$s: %2$s", L("Hide"), name) end
                        end
                    end
                    for _, s in ipairs(off) do on[#on + 1] = s end
                    if #on == 0 then on[1] = L("None") end
                    return on
                end
                local aL, bL, first = Side(aRow), Side(bRow), accs[list[1]]
                local ref = { type = "list", cmpList = true, cmpRow = first.cmpRow, cmpNoImport = noImp,
                    getValue = function()
                        local t = {}
                        for _, j in ipairs(list) do t[j] = accs[j].getValue() end
                        return t
                    end,
                    setValue = canSet and function(t) for j, v in pairs(t) do accs[j].setValue(v) end end or nil }
                out[#out + 1] = { part = L(first.cmpPre or cfg.text or "Value"), list = list,
                    a = table.concat(aL, ", "), b = table.concat(bL, ", "), aList = aL, bList = bL,
                    acc = list[1], accRef = ref }
            end
        end
        diffs = out
        -- A slot's box list (a Nameplates slot: its content dropdown and
        -- the cog's element boxes, the dropdown's value one of the boxes in
        -- either profile) is its whole content: the list's line takes the
        -- dropdown's place, first, one import; a list that reads as the
        -- row's own value line goes the same way
        local own = diffs[1]
        if own and own.acc == 1 and not own.list and not own.item then
            local va, vb = aRow[1] and aRow[1][1], bRow[1] and bRow[1][1]
            for k = 2, #diffs do
                local d = diffs[k]
                local same = d.list and d.a == own.a and d.b == own.b
                for _, j in ipairs(d.list or {}) do
                    local ck = accs[j].cmpKey
                    if ck ~= nil and (ck == va or ck == vb) then same = true end
                end
                if same then
                    table.remove(diffs, k)
                    diffs[1] = d
                    break
                end
            end
        end
    end
    -- A slot only B fills (cmpGone content unset in A, Hold to Peek's build
    -- shows it): one difference, its content (or its box list), as A's view
    -- counts it.
    local d1, acc1 = diffs and diffs[1], accs[1]
    if d1 and (d1.acc == 1 or d1.list) and #diffs > 1 and acc1.cmpGone then
        local av, bv = aRow[1][1], bRow[1][1]
        if (av == nil or GoneIn(acc1, av)) and bv ~= nil and not GoneIn(acc1, bv) then diffs = { d1 } end
    end
    -- Override lines (Ov): after the settings, one per setting whose keys
    -- the override group holds differently; B's conditional on its value.
    local oa, ob = aRow.ov, bRow.ov
    if oa and ob then
        for _, d in ipairs(diffs or {}) do
            local xb = d.acc and not d.item and ob[d.acc]
            if xb and xb.cond then d.bCond = xb.cond end
        end
        for j = 1, #accs do
            local xa, xb = oa[j], ob[j]
            local cand = xa and xb and not GatedOff(accs[j], j, aRow, bRow) and xa.keys.cand
            if cand and #cand > 0 then
                local acc = accs[j]
                local function Text(x, layer)
                    if not x.has then return L("None") end
                    if x.p then return ChipText(acc, x.p) end
                    local v = layer and layer[cand[1]]
                    return (v == nil or v == EllesmereUI.SPECOV_NIL) and L("None") or tostring(v)
                end
                local ta, ar, ag, ab = Text(xa, S.ovA)
                local tb, br, bg, bb = Text(xb, S.ovB)
                local part = parts[j]
                -- the card's Base line over it: the setting's own line, else
                -- A's base value on both sides (eq, no button)
                local pre = #accs > 1 and (part .. ": ") or ""
                local own, base
                for _, d in ipairs(diffs or {}) do
                    if d.acc == j and not d.item and not d.list and not d.ovr then own = d end
                end
                if own then
                    own.cardPart = pre .. L("Base value")
                else
                    local t, r, g, b = ChipText(acc, aRow[j])
                    base = { part = pre .. L("Base value"), a = t or "?", b = t or "?", eq = true,
                        aR = r, aG = g, aB = b, bR = r, bG = g, bB = b }
                end
                diffs = diffs or {}
                diffs[#diffs + 1] = { part = Lf("%1$s (override '%2$s')", part, S.ovName or "?"),
                    cardPart = pre .. Lf("Override '%1$s'", S.ovName or "?"), baseOwn = own, base = base,
                    basePart = part, ovr = true, rm = not xb.has or nil, aNone = not xa.has or nil, fks = cand, acc = j, accRef = acc,
                    a = ta or "?", aR = ar, aG = ag, aB = ab, b = tb or "?", bR = br, bG = bg, bB = bb }
            end
        end
    end
    -- The region's elements (cmpItems): one difference each, kept apart (item).
    local ia, ib = aRow.items, bRow.items
    if ia and ib then
        local seen = {}
        -- a chip "#rrggbb" also hands the card its swatch
        local function Hex(e)
            if type(e and e.chip) ~= "string" then return end
            local r, g, b = e.chip:match("^#(%x%x)(%x%x)(%x%x)")
            if r then return tonumber(r, 16) / 255, tonumber(g, 16) / 255, tonumber(b, 16) / 255 end
        end
        local function One(k)
            if seen[k] then return end
            seen[k] = true
            local ea, eb = ia.map[k], ib.map[k]
            if ea and eb and SameDeep(ea.value, eb.value) then return end
            local e = ea or eb
            local ar, ag, ab = Hex(ea)
            local br, bg, bb = Hex(eb)
            diffs = diffs or {}
            -- in one profile only: one card line naming it (only, onlyText)
            local only = not eb and "a" or not ea and "b" or nil
            diffs[#diffs + 1] = { part = L(e.text or tostring(k)), item = true, key = k,
                bData = eb and (eb.copy ~= nil and eb.copy or eb.value) or nil,
                a = ea and (ea.chip or L("On")) or L("None"), b = eb and (eb.chip or L("On")) or L("None"),
                aR = ar, aG = ag, aB = ab, bR = br, bG = bg, bB = bb,
                only = only, onlyText = only and Lf("Only in '%1$s'", ShortName(only == "a" and S.aName or S.bName)),
                bGone = (eb == nil) or nil }
        end
        for _, k in ipairs(ia.order) do One(k) end
        for _, k in ipairs(ib.order) do One(k) end
    end
    return diffs
end

-- What a row with differences adds to its page: one for its settings, one
-- per differing element (cmpItems); the labels follow the same split.
local function RowWeight(cfg, diffs, labels)
    local n, plain = 0, false
    for i = 1, #diffs do
        if diffs[i].item then
            n = n + 1
            -- the list's name ("Extra Spells"), as a checklist row is named
            labels[#labels + 1] = cfg.cmpItemsText and L(cfg.cmpItemsText) or diffs[i].part
        else
            plain = true
        end
    end
    if plain then
        n = n + 1
        labels[#labels + 1] = RowTitle(cfg)
    end
    return n
end

-------------------------------------------------------------------------------
--  Row counts per page (sidebar, tabs, banner): one pass over every page
--  (EllesmereUI.WalkPageRows), each page's rows read under A, then under B in
--  one swap, by the rules of the row marks. The page on screen replaces its
--  count after every walk (it sees inline extras the frameless build cannot);
--  a page with selector variants keeps the sum of its variants. A write
--  counts its module again at the next page change.
-------------------------------------------------------------------------------
-- An entry of a selector that exists in A only counts as one row.
local function OnlyInA()
    return 1, { Lf("Only in '%1$s'", S.aName or "?") }, true
end

local function CountRows(cfgs, folder, page)
    local n, labels = 0, {}
    local aVals, bVals, inB
    -- in the page's own read context (a pass reads after the build is done)
    local function Read()
        local tr = {}
        aVals = ReadCfgs(cfgs, folder, tr)
        local _
        _, inB = UnderBKey(folder, page, function() bVals = ReadCfgs(cfgs, folder, tr) end)
    end
    local Ctx = EllesmereUI.ComparePageContext
    if Ctx then Ctx(folder, page, Read) else Read() end
    if inB == false then return OnlyInA() end
    if #cfgs == 0 or not bVals then return n, labels end
    for i = 1, #cfgs do
        local diffs = RowDiffs(cfgs[i], aVals[i], bVals[i])
        if diffs then n = n + RowWeight(cfgs[i], diffs, labels) end
    end
    return n, labels
end

local function CollectCfgs(frame, out)
    local cfg = EllesmereUI.CompareSlotCfg(frame)
    if cfg then out[#out + 1] = cfg end
    local kids = { frame:GetChildren() }
    for i = 1, #kids do
        if kids[i]:IsShown() then CollectCfgs(kids[i], out) end
    end
end

-- Entries of a selector that exist in B only, by the rule of UnderBKey
-- (same key, same identity): { key, text } each, nil without a selector.
-- B's list is read under B; A's selection is put back after (reading the
-- CDM variants clamps the shared bar index to B's bar count). A module
-- whose selector lists nothing in A (no Data Bar) has every B entry here.
local function OnlyInBEntries(folder, page)
    local PV = EllesmereUI.PageVariants
    local va = PV and PV(folder, page)
    if not (va and va.keys) then
        if not (PV and EllesmereUI.HasPageVariants and EllesmereUI.HasPageVariants(folder)) then return nil end
        va = nil
    end
    local idA = {}
    for _, k in ipairs(va and va.keys or {}) do idA[k] = va.identity and va.identity(k) or true end
    local out = {}
    UnderB(function()
        local vb = PV(folder, page)
        if not (vb and vb.keys) then return end
        for _, k in ipairs(vb.keys) do
            local idB = vb.identity and vb.identity(k) or true
            -- label nil: an entry the menu never lists (CDM's ghost bar).
            local text
            if vb.label then text = vb.label(k) else text = tostring(k) end
            if idA[k] ~= idB and text then
                out[#out + 1] = { key = k, text = text, icon = vb.icon and vb.icon(k) or nil,
                    group = vb.groupName and vb.groupName(k) or nil }
            end
        end
    end)
    if not va then return out end
    if va.restore then pcall(va.restore) elseif va.currentKey ~= nil then pcall(va.setter, va.currentKey) end
    return out
end

-- "only in '<profile>'" in that profile's colour (A accent, B compare), as a
-- list line's end; cap: the sentence of its own ("Only in ...").
function Take.OnlyTag(isB, cap)
    local r, g, b = CMP_R, CMP_G, CMP_B
    if not isB then r, g, b = AccentRGB() end
    local nm = ShortName(isB and S.bName or S.aName)
    return string.format("|cff%02x%02x%02x", math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
        .. (cap and Lf("Only in '%1$s'", nm) or Lf("only in '%1$s'", nm)) .. "|r"
end

-- A page without a selector entry in A: its rows, plus one per entry only
-- in B where its module has a selector (r.emptyA: the strip says so).
local function SetPageRows(folder, page, n, labels)
    local pages = S.rows[folder]
    if not pages then pages = {}; S.rows[folder] = pages end
    local r = { n = n, labels = labels }
    pages[page] = r
    local ob = OnlyInBEntries(folder, page)
    if not (ob and #ob > 0) then return end
    r.onlyB, r.emptyA = ob, true
    for _, e in ipairs(ob) do
        r.n = r.n + 1
        labels[#labels + 1] = tostring(e.text) .. " " .. Take.OnlyTag(true)
    end
end

-- One selector entry's count; the page holds the sum of its entries.
-- keys: the selector's entries now; an entry without a count yet is left
-- out until a walk reaches it. onlyA: the entry
-- exists in A only. Entries in B only count one each (r.onlyB, read again
-- when A's entries change).
local function SetVariant(folder, page, key, n, labels, onlyA, spells)
    local pages = S.rows[folder]
    if not pages then pages = {}; S.rows[folder] = pages end
    local r = pages[page]
    if not (r and r.variants) then r = { variants = {} }; pages[page] = r end
    r.variants[key] = { n = n, labels = labels, onlyA = onlyA or nil,
        spells = spells and spells > 0 and spells or nil }
    local PV = EllesmereUI.PageVariants
    local v = PV and PV(folder, page)
    local keys = v and v.keys or {}
    local sum, all, sig = 0, {}, {}
    for _, k in ipairs(keys) do
        sig[#sig + 1] = tostring(k) .. FS .. tostring(v.identity and v.identity(k))
        local e = r.variants[k]
        if e then
            sum = sum + e.n
            -- an entry only in A: by its name (its own label says only "Only in")
            if e.onlyA then
                all[#all + 1] = tostring(v.label and v.label(k) or k) .. " " .. Take.OnlyTag(false)
            else
                for i = 1, #e.labels do all[#all + 1] = e.labels[i] end
            end
        end
    end
    sig = table.concat(sig, PS)
    if r.onlyBSig ~= sig then
        r.onlyB, r.onlyBSig = OnlyInBEntries(folder, page) or {}, sig
    end
    for _, e in ipairs(r.onlyB) do
        sum = sum + 1
        all[#all + 1] = tostring(e.text) .. " " .. Take.OnlyTag(true)
    end
    r.n, r.labels = sum, all
end

-------------------------------------------------------------------------------
--  Selector menus: a note pill per entry (its differing rows, or "only in
--  <A>") and greyed entries at the end for B's entries missing in A. UF and
--  Action Bars pass their dropdown button to CompareSelectorMenu (the options
--  ride on ddBtn._menuOpts, EllesmereUI_Widgets.lua BuildDropdownMenu); CDM and
--  Data Bars build their own menus and ask CompareMenuNote/CompareMenuExtras.
--  Every tracked button's _invalidateMenu runs at Start, End and pass end.
-------------------------------------------------------------------------------
ShortName = function(name)
    name = tostring(name or "?")
    if #name <= 14 then return name end
    -- Cut on a whole UTF-8 character.
    return (name:sub(1, 13):gsub("[\192-\255][\128-\191]*$", "")) .. "..."
end

local function MenuNote(folder, page, key)
    if not (S.active and S.passDone) then return nil end
    local r = S.rows[folder] and S.rows[folder][page]
    local e = r and r.variants and r.variants[key]
    if not e then return nil end
    -- an entry only in A: a dim note naming A (struck as well while peeking)
    if e.onlyA then return Lf("Only in '%1$s'", ShortName(S.aName)) end
    if e.n > 0 then return tostring(e.n) end
    return nil
end

-- A menu count's card: the entry's differing rows by name, a repeated name
-- once with its count, at most 12 lines.
local function MenuTip(folder, page, key)
    if not (S.active and S.passDone) then return nil end
    local r = S.rows[folder] and S.rows[folder][page]
    local e = r and r.variants and r.variants[key]
    if not (e and e.labels and #e.labels > 0) then return nil end
    local seen, order = {}, {}
    for _, n in ipairs(e.labels) do
        if not seen[n] then seen[n] = 0; order[#order + 1] = n end
        seen[n] = seen[n] + 1
    end
    local lines = {}
    for i, n in ipairs(order) do
        if i > 12 then lines[#lines + 1] = Lf("and %1$d more", #order - 12); break end
        lines[#lines + 1] = seen[n] > 1 and (n .. " (" .. seen[n] .. ")") or n
    end
    return table.concat(lines, "\n"), not e.onlyA and e.n or nil
end

-- "1 entry differs" / "N entries differ" (the selector and group cards' title)
function Take.Differ(n)
    return n == 1 and L("1 entry differs") or Lf("%1$d entries differ", n)
end

-- The menu list as a tooltip: left-aligned, its count (the pill's) in the
-- footer. Returns a pill tip (function) or nil.
function Take.MenuTipFn(folder, page, key)
    local text, n = MenuTip(folder, page, key)
    if not text then return nil end
    local foot = n and (n == 1 and L("1 setting differs") or Lf("%1$d settings differ", n)) or nil
    return function(owner, show)
        if show then
            local hint = foot and Take.ListHint and Take.ListHint(folder, page, key)
            EllesmereUI.ShowWidgetTooltip(owner, text, { justify = "LEFT", footer = hint and (foot .. "\n" .. hint) or foot })
        else EllesmereUI.HideWidgetTooltip() end
    end
end

-- An entry only in A (the active profile) is struck through in the menu
-- while Hold to Peek shows B; outside the peek only its "only in" pill shows.
local function MenuStrike(folder, page, key)
    if not (S.active and S.passDone and S.peeking) then return false end
    local r = S.rows[folder] and S.rows[folder][page]
    local e = r and r.variants and r.variants[key]
    return e and e.onlyA and true or false
end

-- B's entries missing in A, listed after the menu's own: each { text, key,
-- style }, style(row, lbl, onImport) dresses the menu's row (CompareExtraRow).
local function MenuExtras(folder, page)
    if not (S.active and S.passDone) then return nil end
    local r = S.rows[folder] and S.rows[folder][page]
    if not (r and r.onlyB and #r.onlyB > 0) then return nil end
    local out = {}
    for i, e in ipairs(r.onlyB) do
        out[i] = { text = e.text, key = e.key, icon = e.icon, group = e.group, style = EllesmereUI.CompareExtraRow }
    end
    return out
end

-- A menu row for an entry only B has: laid out as the menu's own entries,
-- its name in the compare colour. onImport (an entry the import can add):
-- hovered, the row is tinted and shows an Import button at its right end;
-- the click runs onImport (the caller closes its menu there). On a reused
-- row (Data Bars keeps its rows) the button is made once.
-- why (no onImport): the reason, in a tooltip on hover.
function EllesmereUI.CompareExtraRow(row, lbl, onImport, why)
    lbl:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
    -- "Only in '<B>'" in a muted compare colour at the row's end
    -- at the size of the menus' counts (12 at the panel's scale: a menu
    -- on UIParent, the CDM bar menu, runs at another)
    local note = row._cmpOnly
    if not note then
        note = EllesmereUI.MakeFont(row, 12, nil, CMP_R, CMP_G, CMP_B, 0.6)
        note:SetPoint("RIGHT", row, "RIGHT", -10, 0)
        note:SetWordWrap(false)
        row._cmpOnly = note
    end
    local mf, rs = EllesmereUI._mainFrame, row:GetEffectiveScale()
    local size = (mf and rs > 0) and 12 * mf:GetEffectiveScale() / rs or 12
    local path, _, flags = note:GetFont()
    if path then note:SetFont(path, size, flags or "") end
    note:SetText(Lf("Only in '%1$s'", ShortName(S.bName)))
    note:Show()
    lbl:SetPoint("RIGHT", note, "LEFT", -6, 0)
    local btn = row._cmpImport
    if not btn and onImport then
        btn = CreateFrame("Button", nil, row)
        PP.Size(btn, 56, 16)
        PP.Point(btn, "RIGHT", row, "RIGHT", -6, 0)
        btn:SetFrameLevel(row:GetFrameLevel() + 2)
        EllesmereUI.MakeStyledButton(btn, L("Import"), 11, Take.BTN_COLOURS, function()
            local fn = row._cmpImportFn
            if fn then fn() end
        end)
        local hl = row:CreateTexture(nil, "ARTWORK")
        hl:SetAllPoints()
        hl:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.08)
        hl:Hide()
        local function Hover(on)
            on = on and row._cmpImportFn ~= nil
            hl:SetShown(on)
            btn:SetShown(on)
            note:SetShown(not on)
        end
        row:EnableMouse(true)
        row:HookScript("OnEnter", function() Hover(true) end)
        row:HookScript("OnLeave", function() if not row:IsMouseOver() then Hover(false) end end)
        btn:HookScript("OnLeave", function() if not row:IsMouseOver() then Hover(false) end end)
        btn:Hide()
        row._cmpImport = btn
    end
    row._cmpImportFn = onImport
    if btn and not onImport then btn:Hide() end
    if why and not onImport and not row._cmpWhyHooked then
        row._cmpWhyHooked = true
        row:EnableMouse(true)
        row:HookScript("OnEnter", function()
            if row._cmpWhy and EllesmereUI.ShowWidgetTooltip then EllesmereUI.ShowWidgetTooltip(row, row._cmpWhy, { justify = "LEFT" }) end
        end)
        row:HookScript("OnLeave", function()
            if row._cmpWhy and EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
        end)
    end
    row._cmpWhy = not onImport and why or nil
end

local menuButtons = setmetatable({}, { __mode = "k" })

-- all: End (every menu, an open one closes); otherwise an open menu is left
-- as it is and shows the new state at its next open.
local function InvalidateMenus(all)
    for btn, info in pairs(menuButtons) do
        if btn._cmpSel == info then
            local open = btn._ddMenu and btn._ddMenu:IsShown()
            if btn._compareMenuOpen then open = btn._compareMenuOpen() end
            if btn._invalidateMenu and (all or not open) then pcall(btn._invalidateMenu) end
        end
    end
end

-- A selector page's entries for the badge card and the sidebar tooltip:
-- { text, n (rows; nil: no count yet), only = profile name }.
local function SelectorEntries(folder, page)
    local r = S.rows[folder] and S.rows[folder][page]
    if not (r and r.variants) then return nil end
    local PV = EllesmereUI.PageVariants
    local v = PV and PV(folder, page)
    if not (v and v.keys) then return nil end
    local out = {}
    for _, k in ipairs(v.keys) do
        local text
        if v.label then text = v.label(k) else text = tostring(k) end
        if text then   -- nil: an entry the menu never lists
            local e = r.variants[k]
            if e and e.onlyA then
                out[#out + 1] = { text = text, n = 1, only = S.aName }
            elseif e then
                out[#out + 1] = { text = text, n = e.n, spells = e.spells }
            else
                out[#out + 1] = { text = text }
            end
        end
    end
    for _, e in ipairs(r.onlyB or {}) do out[#out + 1] = { text = e.text, n = 1, only = S.bName } end
    return out
end

-- The selector's mark: a 2px compare-colour edge at the dropdown button's
-- left side and "N differ" as text left of its arrow; hovering the text
-- shows the card (entry | rows | only in). On a pooled button it rides on
-- the button as the row marks do.
local function SelectorBadge(btn)
    local b = btn._euiCmpSel
    if b then
        if b._stale then b._stale = nil; b:SetFrameLevel(btn:GetFrameLevel() + 6) end
        return b
    end
    b = CreateFrame("Frame", nil, btn)
    b:SetFrameLevel(btn:GetFrameLevel() + 6)
    PP.Height(b, 20)
    local fs = EllesmereUI.MakeFont(b, 12, nil, CMP_R, CMP_G, CMP_B, 1)
    fs:SetPoint("RIGHT", b, "RIGHT", 0, 0)
    b._fs = fs
    PP.Point(b, "RIGHT", btn, "RIGHT", -30, 0)
    local edge = b:CreateTexture(nil, "OVERLAY", nil, 7)
    edge:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.95)
    -- inside the field, clear of its border
    PP.Point(edge, "TOPLEFT", btn, "TOPLEFT", 4, -5)
    PP.Point(edge, "BOTTOMLEFT", btn, "BOTTOMLEFT", 4, 5)
    PP.Width(edge, 2)
    -- The button's own text ends before the badge ("..."); a button too
    -- narrow for both keeps only the number. Its right anchor is restored
    -- when the badge goes (b:Release).
    function b:SetCount(n)
        b._n = n
        fs:SetText(Lf("%1$d differ", n))
        local w = fs:GetUnboundedStringWidth() or 60
        local bw = btn:GetWidth() or 0
        if bw > 0 and bw - 30 - w - 6 - 12 < 40 then
            fs:SetText(tostring(n))
            w = fs:GetUnboundedStringWidth() or 20
        end
        PP.Width(b, math.ceil(w))
        local lbl = FrameText(btn)
        if lbl and lbl ~= b._lbl then
            b:Release()
            for i = 1, lbl:GetNumPoints() do
                local pt, rel, rp, x, y = lbl:GetPoint(i)
                if pt == "RIGHT" then b._lblRight = { rel, rp, x, y } end
            end
            b._lbl = lbl
        end
        if lbl then lbl:SetPoint("RIGHT", b, "LEFT", -6, 0) end
    end
    function b:Release()
        local lbl, r = b._lbl, b._lblRight
        if lbl and r then lbl:SetPoint("RIGHT", r[1], r[2], r[3], r[4]) end
        b._lbl, b._lblRight = nil, nil
    end
    b:SetScript("OnEnter", function()
        -- above the button: under it the card would cover the list it opens
        if b._rows then
            HideCard()
            EllesmereUI.ShowCompareList(b, b._title, b._rows, { head = L("Entry"), up = true })
        end
    end)
    b:SetScript("OnLeave", function() EllesmereUI.HideCompareList() end)
    b:SetMouseClickEnabled(false)
    btn._euiCmpSel = b
    local Pool = EllesmereUI._Pool
    if Pool and Pool.Gen and Pool.Gen(btn) then
        Pool.Attach(btn, b, "_euiCmpSel", function(h) h._stale = true; h._rows = nil; h:Release() end)
    end
    return b
end

local UpdateManagerTiles   -- forward (the manager-page tiles, below)

-- A marked row's 2px edge on a manager tile: its
-- own frame on f (field: where f keeps it, pooled with f), shown when on.
local function MarkTint(f, field, on)
    local tint = f[field]
    if on and not tint then
        tint = CreateFrame("Frame", nil, f)
        tint:SetAllPoints()
        tint:EnableMouse(false)
        local bar = tint:CreateTexture(nil, "OVERLAY", nil, 7)
        bar:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.95)
        bar:SetPoint("TOPLEFT", tint, "TOPLEFT", 0, 0)
        bar:SetPoint("BOTTOMLEFT", tint, "BOTTOMLEFT", 0, 0)
        PP.Width(bar, 2)
        f[field] = tint
        local Pool = EllesmereUI._Pool
        if Pool and Pool.Gen and Pool.Gen(f) then
            Pool.Attach(f, tint, field, function(h) h:Hide() end)
        end
    end
    if tint then
        tint:SetFrameLevel(f:GetFrameLevel() + 1)
        tint:SetShown(on and true or false)
    end
end

-- Every tracked selector still dressed as one (btn._cmpSel, a Lua key the
-- options pool clears when the button is dressed for something else).
local function UpdateSelectorBadges()
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    for btn, info in pairs(menuButtons) do
        if btn._cmpSel == info then
            -- The shown entry exists only in A: while peeking at B its name on
            -- the button is struck.
            local struck = S.active and S.peeking and S.onlyInA and info.folder == module
                and info.page == page or false
            local fs = struck and FrameText(btn) or btn._euiCmpStruck
            if fs and EllesmereUI.SetStrike then Strike(fs, struck) end
            btn._euiCmpStruck = struck and fs or nil
            local entries = S.active and S.passDone and SelectorEntries(info.folder, info.page)
            local n, rows = 0, {}
            for _, e in ipairs(entries or {}) do
                if e.n and e.n > 0 then
                    n = n + 1
                    rows[#rows + 1] = { text = e.text, n = not e.only and e.n or nil, only = e.only }
                end
            end
            if n > 0 then
                local b = SelectorBadge(btn)
                b:SetCount(n)
                b._rows, b._title = rows, Take.Differ(n)
                b:Show()
            elseif btn._euiCmpSel then
                btn._euiCmpSel:Hide()
                btn._euiCmpSel:Release()
                btn._euiCmpSel._rows = nil
            end
        elseif btn._euiCmpStruck then
            -- Dressed for something else since: its strike goes.
            if EllesmereUI.SetStrike then Strike(btn._euiCmpStruck, false) end
            btn._euiCmpStruck = nil
        end
    end
    UpdateManagerTiles()
end

local function Track(btn, folder, page)
    local info = { folder = folder, page = page }
    btn._cmpSel = info
    menuButtons[btn] = info
end

-- A BuildDropdownControl selector: options for the menu, tracked.
function EllesmereUI.CompareSelectorMenu(ddBtn, folder, page)
    ddBtn._menuOpts = {
        notePill = function(key) return MenuNote(folder, page, key) end,
        noteTip = function(key) return Take.MenuTipFn(folder, page, key) end,
        extraItems = function() return MenuExtras(folder, page) end,
        strike = function(key) return MenuStrike(folder, page, key) end,
    }
    Track(ddBtn, folder, page)
    UpdateSelectorBadges()
end
-- A module's own menu: btn._invalidateMenu closes it (it is built on every
-- open), btn._compareMenuOpen tells whether it is open.
function EllesmereUI.CompareTrackMenu(btn, folder, page)
    Track(btn, folder, page)
    UpdateSelectorBadges()
end
-- A selector over groups of the page's entries (the managers' Editing Spec:
-- a bucket holds many entries; the variants' group(key) names an entry's
-- menu key). Each menu row counts its group's differing entries and is tinted
-- like a marked row; the button carries the badge. menuOpts: the dropdown's
-- own option table (values._menuOpts), else the button's.
function EllesmereUI.CompareGroupMenu(ddBtn, folder, page, menuOpts)
    -- the variants once per menu open, not per row (they build a roster)
    local vCache, vAt
    local function Group(key)
        local r = S.active and S.passDone and S.rows[folder] and S.rows[folder][page]
        if not (r and r.variants) then return 0 end
        local now = GetTime()
        if not vAt or now - vAt > 1 then
            local PV = EllesmereUI.PageVariants
            vCache, vAt = PV and PV(folder, page), now
        end
        local v = vCache
        if not (v and v.group) then return 0 end
        -- one per differing entry, rows as on the badge card
        local rows = {}
        for vk, e in pairs(r.variants) do
            if (e.onlyA or (e.n or 0) > 0) and v.group(vk) == key then
                rows[#rows + 1] = { text = v.label and v.label(vk) or tostring(vk),
                    n = not e.onlyA and e.n or nil, only = e.onlyA and S.aName or nil }
            end
        end
        for _, e in ipairs(r.onlyB or {}) do
            if v.group(e.key) == key then rows[#rows + 1] = { text = e.text, only = S.bName } end
        end
        table.sort(rows, function(x, y) return tostring(x.text) < tostring(y.text) end)
        return #rows, rows
    end
    local o = menuOpts or {}
    o.notePill = function(key) local n = Group(key); return n > 0 and tostring(n) or nil end
    o.noteTip = function(key)
        local n, rows = Group(key)
        if n == 0 then return nil end
        return function(pill, show)
            if show then HideCard(); EllesmereUI.ShowCompareList(pill, Take.Differ(n), rows, { head = L("Entry") })
            else EllesmereUI.HideCompareList() end
        end
    end
    if not menuOpts then ddBtn._menuOpts = o end
    Track(ddBtn, folder, page)
    UpdateSelectorBadges()
end
EllesmereUI.CompareMenuNote = MenuNote
EllesmereUI.CompareMenuTip = Take.MenuTipFn
EllesmereUI.CompareMenuExtras = MenuExtras
EllesmereUI.CompareMenuStrike = MenuStrike

-- Manager-page sidebar tiles (Player Aura Bars, Debuff Manager): a count pill
-- on each tile whose entry differs, its rows in the hover text. Tracked like
-- the selector buttons (tile._cmpTile, cleared when the pool dresses the tile
-- for something else) and updated with their badges.
do
    local tiles = setmetatable({}, { __mode = "k" })
    local function Update(tile, info)
        local r = S.active and S.passDone and S.rows[info.folder] and S.rows[info.folder][info.page]
        local e = r and r.variants and r.variants[info.key]
        -- a tile only B has (built while peeking): counts 1, as in the menu
        local onlyB
        if r and r.onlyB and (S.peeking or not e) then
            for _, ob in ipairs(r.onlyB) do
                if ob.key == info.key then onlyB = true; break end
            end
        end
        local n = onlyB and 1 or e and (e.onlyA and 1 or e.n) or 0
        local p = tile._euiCmpTile
        -- while peeking, a tile only B has is tinted like a marked row
        MarkTint(tile, "_euiCmpTileTint", onlyB and S.peeking)
        if n <= 0 then
            if p then p:Hide() end
            return
        end
        if not p then
            p = EllesmereUI.MakeCountPill(tile, EllesmereUI.COMPARE_COUNT_D or 20, 12, { CMP_R, CMP_G, CMP_B, 0.9 }, { 0.08, 0.06, 0.02, 1 })
            p:SetScript("OnEnter", function()
                p:SetFill(CMP_R, CMP_G, CMP_B, 1)
                if type(p._tip) == "function" then p._tip(p, true)
                elseif p._tip then EllesmereUI.ShowWidgetTooltip(p, p._tip) end
            end)
            p:SetScript("OnLeave", function()
                p:SetFill(CMP_R, CMP_G, CMP_B, 0.9)
                EllesmereUI.HideWidgetTooltip()
            end)
            p:SetMouseClickEnabled(false)
            tile._euiCmpTile = p
            local Pool = EllesmereUI._Pool
            if Pool and Pool.Gen and Pool.Gen(tile) then
                Pool.Attach(tile, p, "_euiCmpTile", function(h) h._tip = nil end)
            end
        end
        -- Left of the toggle pill's column, centered on the tile.
        p:ClearAllPoints()
        p:SetPoint("CENTER", tile, "RIGHT", -58, 0)
        p:SetFrameLevel(tile:GetFrameLevel() + 6)
        p:SetCount(tostring(n))
        p._tip = onlyB and Take.OnlyTag(true, true) or e.onlyA and Take.OnlyTag(false, true)
            or Take.MenuTipFn(info.folder, info.page, info.key)
        p:Show()
    end
    UpdateManagerTiles = function()
        for tile, info in pairs(tiles) do
            if tile._cmpTile == info then Update(tile, info)
            else
                if tile._euiCmpTile then tile._euiCmpTile:Hide() end
                if tile._euiCmpTileTint then tile._euiCmpTileTint:Hide() end
            end
        end
    end
    -- key: the tile's entry as the page's selector variants name it.
    function EllesmereUI.CompareTile(tile, folder, page, key)
        if not tile or key == nil then return end
        local info = { folder = folder, page = page, key = key }
        tile._cmpTile = info
        tiles[tile] = info
        Update(tile, info)
    end
end

-------------------------------------------------------------------------------
--  Cooldown Manager spells: each tracked spell's settings of a CDM bar, from
--  the CDM's own store per profile name and spec (A live, B S.spellB; the
--  current spec). Settings = own entry over the bar's "Apply to Bar" tier,
--  colour channels as one row. A count circle and card on the preview
--  icon; each spell counts once in its bar (variants[key].spells).
-------------------------------------------------------------------------------
local CDM_FOLDER, CDM_PAGE = "EllesmereUICooldownManager", "CDM Bars"
local Spells = {}
do
    local GLOW = { [0] = "None", [1] = "Pixel Glow", [2] = "Shape Glow", [3] = "Action Button Glow",
        [4] = "Auto-Cast Shine", [5] = "GCD", [6] = "Modern WoW Glow", [7] = "Classic WoW Glow" }
    local ENUMS = {
        procGlow = GLOW, activeGlow = GLOW, buffGlow = GLOW, frigidGlow = GLOW,
        activeSwipeMode = { custom = "CD Swipe Color", class = "CD Swipe Class Colored", none = "Hide Active State" },
        cdStateEffect = { lowerAlphaOnCD = "Lower Alpha (On CD)", hiddenOnCD = "Hidden (On CD)",
            hiddenReady = "Hidden (CD Ready)", hiddenUnusable = "Hidden (Until Usable)",
            hiddenCastable = "Hidden (Until Castable)", hiddenForm = "Hidden (Outside Form/Stance)",
            hiddenOnCDShift = "Hidden on CD (Shift Icons)", hiddenReadyShift = "Hidden CD Ready (Shift Icons)",
            hiddenUnusableShift = "Hidden Until Usable (Shift Icons)",
            hiddenCastableShift = "Hidden Until Castable (Shift Icons)",
            hiddenFormShift = "Hidden Outside Form/Stance (Shift Icons)" },
        hideCDSwipe = { reverse = "Reverse Swipe", hide = "Hide CD Swipe" },
    }
    local NAMES = {
        procGlow = "Glow", activeGlow = "Active Glow", buffGlow = "Buff Glow", frigidGlow = "Frigid Glow",
        activeSwipeMode = "Active State", cdStateEffect = "Cooldown State Effect",
        hideCDSwipe = "CD Swipe", reverseSwipe = "Reverse Swipe", alwaysShow = "Always Show",
        showCooldownText = "Cooldown Text", showBuffStacks = "Stacks", showSwingTimer = "Swing Timer",
        suppressGCD = "Suppress GCD", hideChargeText = "Hide Charge Text",
        chargeHideSwipe = "Hide Swipe (Charges)", hideRechargeEdge = "Hide Recharge Edge",
        chargeHideCdText = "Hide Duration (Charges > 0)",
        chargeHideUntilSpent = "Stay Hidden While Charges Remain",
        cdReadySoundKey = "Sound: CD Ready", buffActiveSoundKey = "Sound: Buff Gain",
        buffLostSoundKey = "Sound: Buff Loss", talentConditions = "Talent Conditions",
        customIcon = "Custom Icon",
    }
    -- "cooldownFontSize" -> "Cooldown Font Size"
    local function Human(k)
        if NAMES[k] then return NAMES[k] end
        local t = k:gsub("(%l)(%u)", "%1 %2")
        return (t:gsub("^%l", string.upper))
    end
    local function CDM() return EllesmereUI._ModuleNS and EllesmereUI._ModuleNS[CDM_FOLDER] end
    local function Spec(sp)
        local ns = CDM()
        local key = ns and ns.GetActiveSpecKey and ns.GetActiveSpecKey()
        return type(sp) == "table" and key and sp[key] or nil
    end
    -- The settings key of a bar list entry, and the family store a hosted buff uses.
    local function EntryKey(ns, id)
        if type(id) ~= "number" then return id end
        local cd = ns.CdClaimMarkerToCdID and ns.CdClaimMarkerToCdID(id)
        if cd then return "c" .. cd end
        local hb = ns.HostedBuffMarkerToSpell and ns.HostedBuffMarkerToSpell(id)
        if hb then return hb, "spellSettingsBuff" end
        return id
    end
    -- Keys the CDM options clear with false where a tier would show through
    -- (SetOwn, SpellPicker_Options.lua): false renders as nil for them.
    local CLEAR = {}
    for k in ("procGlow activeGlow buffGlow frigidGlow activeSwipeMode activeSwipeClassColor alwaysShow"
        .. " reverseSwipe hideCDSwipe showBuffStacks showSwingTimer stanceBarHide cdStateGlowStyle"
        .. " frigidGlowStyle glowColor buffGlowColor cdSwipeColor cdReadySoundKey buffActiveSoundKey"
        .. " buffLostSoundKey frigidSoundKey desatInactive desatNotActive noDesatOnCD noResourceTint"
        .. " glowWhenVisible maxStacksGlow missingShowBelow hostedMissingVis activeBorderEnabled"):gmatch("%S+") do
        CLEAR[k] = true
    end
    local CDS = { cdStateEffect = true, cdStateGlow = true, cdStateGlowStyle = true,
        cdStateGlowAlpha = true, cdStateLowerAlpha = true }
    local CDS_GLOW = { pixelGlowReady = "Glow (CD Ready)", pixelGlowReadyUsable = "Glow CD Ready (Resource Aware)",
        glowOnCD = "Glow (On CD)" }
    local function ModProf(isB)
        if isB then
            local a = S.bRoot and S.bRoot.addons
            return type(a) == "table" and a[CDM_FOLDER] or nil
        end
        for _, db in ipairs(Registry() or {}) do
            if db.folder == CDM_FOLDER then return db.profile end
        end
    end
    local function BarData(ns, barKey, isB)
        if not isB then return ns.barDataByKey and ns.barDataByKey[barKey] end
        local p = ModProf(true)
        local bars = type(p) == "table" and type(p.cdmBars) == "table" and p.cdmBars.bars
        for _, bd in ipairs(type(bars) == "table" and bars or {}) do
            if type(bd) == "table" and bd.key == barKey then return bd end
        end
    end
    local function OwnOf(ns, store, key)
        if type(store) ~= "table" then return nil end
        local t = store[key]
        if t ~= nil or type(key) ~= "number" or not ns.ResolveVariantValue then return t, key end
        t = ns.ResolveVariantValue(store, key)
        if type(t) ~= "table" then return nil end
        for k, v in pairs(store) do if v == t then return t, k end end
    end
    local function Flat(e)
        local t = {}
        for _, src in ipairs({ e.all or false, e.bar or false, e.own or false, e.cas or false }) do
            if type(src) == "table" then for k, v in pairs(src) do t[k] = v end end
        end
        for k, v in pairs(t) do if v == false and CLEAR[k] then t[k] = nil end end
        return t
    end
    -- A Forever slot: { key = own spell, read = the entry the icon reads }; A as
    -- the options open it, B by its stored entries (no live icon of B's).
    function Spells.RankOf(ns, RS, prof, bs, barKey, id, i, isB)
        if type(id) ~= "number" or id <= 0 then return nil end
        local store = type(prof.spellSettingsCD) == "table" and prof.spellSettingsCD or {}
        if not isB then
            local ok, st = pcall(RS.Open, barKey, bs, store, id, i)
            return ok and st and { key = st.own, read = st.readKey, listed = id, slot = i } or nil
        end
        local function Has(t) return type(t) == "table" and t[id] end
        if Has(bs.customSpellIDs) or (ns._myRacialsSet and ns._myRacialsSet[id]) or ((Has(bs.spellDurations) or 0) > 0)
            or Has(bs.customSpellDurations) or Has(bs.customSpellGroups) or Has(bs.hostedBuffSpellIDs) then
            return nil
        end
        local ok, own, linked = pcall(RS.Find, barKey, id)
        local rn = ok and own and ns.CDMRankName(own)
        if rn == nil then return nil end
        local okR, read = pcall(RS.ReadKey, { store = store, own = own, linked = linked, listed = id, rn = rn })
        return { key = own, read = okR and read or nil }
    end
    -- One side of a bar: { order = { key, ... }, eff = { [key] = entry } }.
    local function Side(ns, prof, barKey, isB)
        local out = { order = {}, eff = {} }
        local bs = prof and prof.barSpells and prof.barSpells[barKey]
        if type(bs) ~= "table" then return out end
        local fam = ns.SettingsFamilyKey and ns.SettingsFamilyKey(barKey) or "spellSettingsCD"
        local bd = BarData(ns, barKey, isB)
        local mp = ModProf(isB)
        local cas = type(mp) == "table" and type(mp.customActiveStates) == "table" and mp.customActiveStates or nil
        local RS = EllesmereUI.IS_FOREVER and ns.CDMRankName and rawget(ns, "_cdmRankSlot")
        for i, id in ipairs(bs.assignedSpells or {}) do
            if id ~= 0 then
                local key, famOver = EntryKey(ns, id)
                local rk = RS and not famOver and fam == "spellSettingsCD" and Spells.RankOf(ns, RS, prof, bs, barKey, id, i, isB)
                if rk then key = rk.key end
                if out.eff[key] == nil then
                    out.order[#out.order + 1] = key
                    local own, ownKey = OwnOf(ns, prof[famOver or fam], key)
                    if rk then
                        ownKey = rk.read or nil
                        own = ownKey and type(prof[fam]) == "table" and prof[fam][ownKey] or nil
                        if type(own) ~= "table" then own = nil end
                    end
                    local e = { own = own, ownKey = ownKey, fam = famOver or fam, hosted = famOver ~= nil,
                        bar = not famOver and bs.barSettings or nil,
                        all = not famOver and type(bd) == "table" and bd.barSpellSettings or nil,
                        empty = ns.IsEmptySlotMarker and ns.IsEmptySlotMarker(key) or nil,
                        rank = rk and not isB and rk or nil, idx = i, id = id }
                    if type(key) == "number" and (key < 0 or (ns._myRacialsSet and ns._myRacialsSet[key])
                        or (type(bs.customSpellIDs) == "table" and bs.customSpellIDs[key])) then
                        e.casKey = ns.ResolveCustomActiveKey and ns.ResolveCustomActiveKey(key) or key
                        e.cas = cas and cas[e.casKey] or nil
                    end
                    e.flat = Flat(e)
                    out.eff[key] = e
                end
            end
        end
        return out
    end
    -- The Cooldown State Effect as it renders (preset icons: their own store only).
    local function CdsTable(e)
        if e.casKey then return type(e.cas) == "table" and e.cas or {} end
        local function C(t)
            local c = {}
            if type(t) == "table" then for k in pairs(CDS) do c[k] = rawget(t, k) end end
            return c
        end
        local o, b = C(e.own), C(e.bar)
        setmetatable(b, { __index = C(e.all) })
        return setmetatable(o, { __index = b })
    end
    local function Cds(ns, t)
        if not (ns.CdStateHideOf and ns.CdStateGlowOf) then return nil end
        local h, g = ns.CdStateHideOf(t), ns.CdStateGlowOf(t)
        local gm = g and ns.CD_STATE_GLOWS and ns.CD_STATE_GLOWS[g] or g
        return { h = h or nil, g = gm or nil,
            st = g and ns.CdReadyGlowStyle and ns.CdReadyGlowStyle(g, t) or nil,
            al = g and t.cdStateGlowAlpha or nil,
            la = h == "lowerAlphaOnCD" and (t.cdStateLowerAlpha or 0.5) or nil }
    end
    local function Text(k, v)
        if v == nil then return L("Default") end
        local e = ENUMS[k]
        if e and e[v] then return L(e[v]) end
        if v == true then return L("On") elseif v == false then return L("Off") end
        if type(v) == "number" then return (string.format("%.2f", v):gsub("%.?0+$", "")) end
        if type(v) == "table" then return L("Custom") end
        return tostring(v)
    end
    -- The settings that differ ({ part, a, b, aR.. } as the row card takes).
    local function Diffs(a, b)
        local keys, seen, out = {}, {}, {}
        for _, t in ipairs({ a, b }) do
            for k in pairs(t) do
                if type(k) == "string" and k:sub(1, 1) ~= "_" and not seen[k] and not CDS[k] then
                    seen[k] = true; keys[#keys + 1] = k
                end
            end
        end
        table.sort(keys)
        local done = {}
        for _, k in ipairs(keys) do
            local stem = k:match("^(.-)[RGBA]$")
            local isColor = stem and stem ~= "" and seen[stem .. "R"] and seen[stem .. "G"] and seen[stem .. "B"]
            if isColor then
                if not done[stem] then
                    done[stem] = true
                    local same = true
                    for _, c in ipairs({ "R", "G", "B", "A" }) do
                        local x, y = a[stem .. c], b[stem .. c]
                        if not (x == y or (type(x) == "number" and type(y) == "number" and math.abs(x - y) < 0.002)) then
                            same = false
                        end
                    end
                    if not same then
                        local function Hex(t)
                            if t[stem .. "R"] == nil then return L("Default") end
                            return string.format("#%02X%02X%02X", (t[stem .. "R"] or 0) * 255 + 0.5,
                                (t[stem .. "G"] or 0) * 255 + 0.5, (t[stem .. "B"] or 0) * 255 + 0.5)
                        end
                        out[#out + 1] = { part = L(Human(stem)), a = Hex(a), b = Hex(b), stem = stem,
                            aR = a[stem .. "R"], aG = a[stem .. "G"], aB = a[stem .. "B"],
                            bR = b[stem .. "R"], bG = b[stem .. "G"], bB = b[stem .. "B"] }
                    end
                end
            elseif not SameDeep(a[k], b[k]) then
                out[#out + 1] = { part = L(Human(k)), a = Text(k, a[k]), b = Text(k, b[k]), k = k }
            end
        end
        return out
    end

    local function CdsText(t)
        if not (t and (t.h or t.g)) then return L("None") end
        local s = t.h and Text("cdStateEffect", t.h) or nil
        if t.g then
            local g = L(CDS_GLOW[t.g] or tostring(t.g))
            if t.st and GLOW[t.st] then g = g .. " (" .. L(GLOW[t.st]) .. ")" end
            s = s and (s .. " + " .. g) or g
        end
        return s
    end

    local function SpellName(key)
        local id = type(key) == "number" and key or tonumber(tostring(key):match("^c?(%d+)$") or "")
        local name = id and id > 0 and C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(id)
        -- the CDM's item entries: -itemID (<= -100), an equipment slot (-13/-14: the item in it)
        if id and id < 0 and C_Item and C_Item.GetItemNameByID then
            local item = id <= -100 and -id or (GetInventoryItemID and GetInventoryItemID("player", -id))
            name = item and C_Item.GetItemNameByID(item)
        end
        return name or tostring(key)
    end
    Spells.Name = SpellName

    -- A bar's spells: { [key] = { name, diffs, ea, eb } } for every spell whose
    -- settings differ, or that only one profile tracks (onlyA / onlyB).
    function Spells.Bar(barKey)
        local ns = CDM()
        if not (ns and S.spellB and barKey and ns.GetActiveSpecProfiles) then return nil end
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        if not okA then return nil end
        local A = Side(ns, Spec(spA), barKey, false)
        local B = Side(ns, Spec(S.spellB), barKey, true)
        local res, n = {}, 0
        for i, key in ipairs(A.order) do
            local ea, eb = A.eff[key], B.eff[key]
            if eb == nil then
                if not ea.empty then
                    res[key] = { name = SpellName(key), onlyA = true, ord = i, diffs = { { part = L("Spell"),
                        a = L("Tracked"), b = L("None"), bGone = true,
                        only = "a", onlyText = Lf("Only in '%1$s'", ShortName(S.aName)) } } }
                    n = n + 1
                end
            else
                local d = Diffs(ea.flat, eb.flat)
                local ca, cb = Cds(ns, CdsTable(ea)), Cds(ns, CdsTable(eb))
                if not SameDeep(ca, cb) then
                    d[#d + 1] = { part = L("Cooldown State Effect"), a = CdsText(ca), b = CdsText(cb), cds = true }
                end
                if #d > 0 then res[key] = { name = SpellName(key), diffs = d, ea = ea, eb = eb, ord = i }; n = n + 1 end
            end
        end
        for i, key in ipairs(B.order) do
            if A.eff[key] == nil and not B.eff[key].empty then
                res[key] = { name = SpellName(key), onlyB = true, ord = #A.order + i, eb = B.eff[key] }
                n = n + 1
            end
        end
        -- a spell that changed place (ListDiff, as the list row): a Position
        -- line, never counted (the list row is). Not on the default buff bar,
        -- whose preview follows its display order.
        if barKey ~= "buffs" and barKey ~= (ns.GHOST_CD_BAR_KEY or "__ghost_cd") then
            local function Tok(side)
                local t = {}
                for i, k in ipairs(side.order) do t[i] = side.eff[k].empty and "E" or tostring(k) end
                return t
            end
            for _, mv in ipairs(Spells.ListDiff(Tok(A), Tok(B)).moved) do
                local key = A.order[mv.a]
                local r, d = res[key], { part = L("Position"), a = tostring(mv.a), b = tostring(mv.b), pos = true }
                if r and r.diffs and not r.onlyA then
                    r.diffs[#r.diffs + 1], r.moved = d, mv
                elseif not r then
                    res[key] = { name = SpellName(key), diffs = { d }, ea = A.eff[key], eb = B.eff[key], ord = mv.a,
                        moved = mv, movedOnly = true }
                end
            end
        end
        return res, n
    end

    local function LiveA(barKey, key)
        local ns = CDM()
        local okA, spA = pcall(ns and ns.GetActiveSpecProfiles)
        local prof = okA and Spec(spA)
        if not prof then return nil end
        return Side(ns, prof, barKey, false).eff[key], prof, ns
    end
    -- What an import writes: A's preset entry, or A's own entry chained over the tiers.
    local function Target(barKey, key, toCas)
        local e, prof, ns = LiveA(barKey, key)
        if not e then return nil end
        if toCas then return ns.GetCustomActiveState and ns.GetCustomActiveState(e.casKey, true), e, ns end
        local bs = prof.barSpells and prof.barSpells[barKey]
        if e.rank then
            -- as the options' first write: the entry the icon reads, moved under the own spell
            local RS, store = rawget(ns, "_cdmRankSlot"), ns.GetSpellSettingsStoreForProf(prof, e.fam, true)
            local st = RS and type(bs) == "table" and RS.Open(barKey, bs, store, e.rank.listed, e.rank.slot)
            if not st then return nil end
            local ss = st.readKey and store[st.readKey] or {}
            if ns.ChainSettings and ns.GetBarTierSettings then ns.ChainSettings(ss, ns.GetBarTierSettings(bs, barKey)) end
            st.ss = ss
            RS.Commit(st)
            return ss, e, ns
        end
        if not e.own then
            local store = ns.GetSpellSettingsStoreForProf(prof, e.fam, true)
            e.own = {}
            store[key] = e.own
            if type(key) == "string" and key:byte(1) == 99 and ns.MarkBuffFamHasCdKey then ns.MarkBuffFamHasCdKey() end
        end
        if ns.ChainSettings and not e.hosted and ns.GetBarTierSettings then
            ns.ChainSettings(e.own, ns.GetBarTierSettings(bs, barKey))
        end
        return e.own, e, ns
    end
    -- sync: a write (not its undo), so synced specs follow as after a picker edit
    function Spells.Touch(barKey, rank, sync)
        local ns = CDM()
        if not ns then return end
        if sync and ns.MaybePropagateRPT then pcall(ns.MaybePropagateRPT) end
        ns._cdmResGen = (ns._cdmResGen or 0) + 1
        if rank then
            ns._spellOrderDirty = true
            if ns.RebuildSpellRouteMap then pcall(ns.RebuildSpellRouteMap) end
        end
        if ns.RefreshCDMIconSettings then pcall(ns.RefreshCDMIconSettings, barKey) end
        if ns.QueueReanchor then pcall(ns.QueueReanchor) end
    end

    -- Import slots as Take.Snap's, one per spell (only: the preview circle's). Never the
    -- single-write path (Apply): undo is the step's root over A's spell store.
    function Spells.Slots(barKey, only)
        local res, ns, slots = Spells.Bar(barKey), CDM(), {}
        if not res then return slots end
        local keys = {}
        for key, r in pairs(res) do
            if r.ea and not r.movedOnly and (only == nil or key == only) then keys[#keys + 1] = key end
        end
        table.sort(keys, function(x, y) return res[x].ord < res[y].ord end)
        local DC = EllesmereUI.Lite.DeepCopy
        local blocked = (EllesmereUI.IS_FOREVER and ns.CDMRankName and not rawget(ns, "_cdmRankSlot"))
            and L("WoW Forever ranks: not importable yet") or nil
        for _, key in ipairs(keys) do
            local r = res[key]
            local ea, eb = r.ea, r.eb
            -- a preset's settings sit in the module profile (every spec); RPT
            -- sync copies racials, trinkets and potions into the synced specs
            local note = ea.casKey ~= nil and L("Applies to every spec of this profile") or L("Applies to every bar with this spell")
            if ea.casKey == nil and ns.IsRPTSyncId and ns.HasRPTSync and ns.IsRPTSyncId(key) and ns.HasRPTSync() then
                note = note .. "\n" .. L("Synced specs follow this setting")
            end
            local slot = { title = Lf("Spell: %1$s", r.name), frame = _G.EllesmereUIFrame, items = {}, note = note }
            local function TierHas(k)
                return (type(ea.bar) == "table" and ea.bar[k] ~= nil) or (type(ea.all) == "table" and ea.all[k] ~= nil)
            end
            local function InCas(k)
                return ea.casKey ~= nil and ((type(ea.cas) == "table" and ea.cas[k] ~= nil)
                    or (type(eb.cas) == "table" and eb.cas[k] ~= nil))
            end
            for _, d in ipairs(r.diffs) do
                if d.pos then break end   -- the Position line (last): the list row imports it
                local it = { part = d.part, a = d.a, b = d.b, aR = d.aR, aG = d.aG, aB = d.aB,
                    bR = d.bR, bG = d.bG, bB = d.bB, spell = true, frame = slot.frame, kind = "dropdown",
                    after = function() Spells.Touch(barKey, ea.rank ~= nil) end }
                -- a hosted buff writes its buff-family entry (Target: no bar tiers)
                it.reason = blocked
                local why = Lf("Set by Apply to Bar in '%1$s'", S.aName or "?")
                if d.cds then
                    local tb = CdsTable(eb)
                    it.val = { n = 2, Cds(ns, tb), tb.cdStateLowerAlpha }
                    it.get = function()
                        local e = LiveA(barKey, key)
                        if not e then return nil end
                        local t = CdsTable(e)
                        return Cds(ns, t), t.cdStateLowerAlpha
                    end
                    it.set = function(tp, lar)
                        local t = Target(barKey, key, ea.casKey ~= nil)
                        if not (t and tp) then return end
                        ns.CdStateWriteHide(t, tp.h)
                        ns.CdStateWriteGlow(t, tp.g)
                        t.cdStateGlowStyle = tp.g and tp.st or nil
                        t.cdStateGlowAlpha = tp.g and tp.al or nil
                        t.cdStateLowerAlpha = lar
                        Spells.Touch(barKey, nil, true)
                    end
                elseif d.stem then
                    local st, toCas = d.stem, InCas(d.stem .. "R")
                    local fb = eb.flat
                    it.val = { n = 4, fb[st .. "R"], fb[st .. "G"], fb[st .. "B"], fb[st .. "A"] }
                    if fb[st .. "R"] == nil and not toCas and TierHas(st .. "R") then it.reason = it.reason or why end
                    it.get = function()
                        local e = LiveA(barKey, key)
                        local f = e and e.flat or {}
                        return f[st .. "R"], f[st .. "G"], f[st .. "B"], f[st .. "A"]
                    end
                    it.set = function(cr, cg, cb, ca)
                        local t = Target(barKey, key, toCas)
                        if not t then return end
                        t[st .. "R"], t[st .. "G"], t[st .. "B"], t[st .. "A"] = cr, cg, cb, ca
                        Spells.Touch(barKey, nil, true)
                    end
                else
                    local k = d.k
                    local toCas = InCas(k)
                    it.val = { n = 1, DC(eb.flat[k]) }
                    if eb.flat[k] == nil and not toCas and TierHas(k) and not CLEAR[k] then
                        it.reason = it.reason or why
                    end
                    it.get = function()
                        local e = LiveA(barKey, key)
                        return e and e.flat[k]
                    end
                    it.set = function(v)
                        local t = Target(barKey, key, toCas)
                        if not t then return end
                        t[k] = DC(v)
                        if v == nil and not toCas and (rawget(t, k) == nil) and t[k] ~= nil then t[k] = false end
                        Spells.Touch(barKey, nil, true)
                    end
                end
                slot.items[#slot.items + 1] = it
            end
            slots[#slots + 1] = slot
        end
        return slots
    end

    -- A bar's spell list (dialog only): the import replaces A's list with B's, as if
    -- every entry A loses were removed in the picker (RemoveTrackedSpell) and B's
    -- added (AddTrackedSpell). Side tables: ProfileCompare_CDMImport_Plan.md.
    Spells.SIDE = { "spellDurations", "customSpellDurations", "customSpellIDs" }
    function Spells.BarName(isB, key)
        local p = ModProf(isB)
        local bars = type(p) == "table" and type(p.cdmBars) == "table" and p.cdmBars.bars
        for _, bd in ipairs(type(bars) == "table" and bars or {}) do
            if type(bd) == "table" and bd.key == key then return bd.name or key end
        end
        return key
    end
    function Spells.BuffName(key)
        local cd = tonumber(tostring(key):match("^c(%d+)$") or "")
        local sid = tonumber(tostring(key):match("^s(%d+)$") or "")
        local CV = _G.C_CooldownViewer
        if cd and CV and CV.GetCooldownViewerCooldownInfo then
            local ok, info = pcall(CV.GetCooldownViewerCooldownInfo, cd)
            sid = ok and type(info) == "table" and info.spellID or nil
        end
        local name = sid and C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(sid)
        return name or tostring(key)
    end
    -- { [entry] = barKey } over the other bars of one family (ghost and custom_buff bars excepted).
    -- fuzzy: a spell's variants and ranks count as it, as the picker's own move matches them
    -- (FindVariantIndexInList); never an empty slot, whose ids repeat between profiles.
    function Spells.Holders(ns, prof, isB, barKey, buff, fuzzy)
        local out, p, lists = {}, ModProf(isB), {}
        local bars = type(p) == "table" and type(p.cdmBars) == "table" and p.cdmBars.bars
        local bsAll = type(prof) == "table" and type(prof.barSpells) == "table" and prof.barSpells or {}
        for _, bd in ipairs(type(bars) == "table" and bars or {}) do
            local k = type(bd) == "table" and bd.key
            local bs = k and k ~= barKey and not bd.isGhostBar and k ~= ns.GHOST_CD_BAR_KEY
                and bd.barType ~= "custom_buff" and bsAll[k]
            if type(bs) == "table" and (ns.IsBarBuffFamily(bd) and true or false) == buff then
                lists[#lists + 1] = { k, bs.assignedSpells }
                for _, id in ipairs(type(bs.assignedSpells) == "table" and bs.assignedSpells or {}) do
                    if out[id] == nil and not (fuzzy and ns.IsEmptySlotMarker(id)) then out[id] = k end
                end
            end
        end
        if fuzzy and ns.FindVariantIndexInList then
            setmetatable(out, { __index = function(_, id)
                if type(id) ~= "number" or id <= 0 then return nil end
                for _, l in ipairs(lists) do
                    if ns.FindVariantIndexInList(l[2], id) then return l[1] end
                end
            end })
        end
        return out
    end
    -- The bar a default-bar buff key sits on instead (cd claim or hosted marker), or nil.
    function Spells.HeldBy(ns, prof, isB)
        local hb, hc = Spells.Holders(ns, prof, isB, "buffs", true), Spells.Holders(ns, prof, isB, "buffs", false)
        return function(key)
            local cd = tonumber(tostring(key):match("^c(%d+)$") or "")
            if cd and ns.CdClaimMarker then
                local m = ns.CdClaimMarker(cd)
                if hb[m] or hc[m] then return hb[m] or hc[m] end
                local CV = _G.C_CooldownViewer
                local ok, info = pcall(CV and CV.GetCooldownViewerCooldownInfo, cd)
                local sid = ok and type(info) == "table" and info.spellID
                if sid then return hb[sid] or (ns.HostedBuffMarker and hc[ns.HostedBuffMarker(sid)]) end
            end
            return nil
        end
    end
    -- The default bar's order as it renders: B's own order with the flag, else
    -- present keys in Blizzard's order (gaps keep their slots, as the reconcile).
    function Spells.BuffOrder(ns, bs, held)
        local out = {}
        for i, k in ipairs(type(bs.buffDisplayOrder) == "table" and bs.buffDisplayOrder or {}) do out[i] = k end
        if bs._buffDisplayOrderUserModified then return out end
        local rank, n = {}, 0
        local ok, pool = pcall(ns.EnumerateCDMViewerSpells, true)
        for _, e in ipairs(ok and type(pool) == "table" and pool or {}) do
            local k = type(e.cdID) == "number" and ("c" .. e.cdID) or (type(e.sid) == "number" and ("s" .. e.sid)) or nil
            if k and rank[k] == nil and not held(k) then n = n + 1; rank[k] = n end
        end
        local pres = {}
        for _, k in ipairs(out) do if rank[k] then pres[#pres + 1] = k end end
        table.sort(pres, function(x, y) return rank[x] < rank[y] end)
        local j = 0
        for i, k in ipairs(out) do if rank[k] then j = j + 1; out[i] = pres[j] end end
        return out
    end
    -- barKey (a cooldown bar on WoW Forever): a rank reads as its slot's own
    -- spell, so a list the menu moved to the own spell matches B's rank
    function Spells.ListSig(ns, list, barKey)
        local RS = barKey and EllesmereUI.IS_FOREVER and ns.CDMRankName and rawget(ns, "_cdmRankSlot")
        if RS and ns.IsBarBuffFamily(barKey) then RS = nil end
        local t, ids = {}, {}
        for _, id in ipairs(type(list) == "table" and list or {}) do
            if id ~= 0 then
                local k = id
                if RS and type(id) == "number" and id > 0 then
                    local ok, own = pcall(RS.Find, barKey, id)
                    if ok and own and ns.CDMRankName(own) ~= nil then k = own end
                end
                t[#t + 1] = ns.IsEmptySlotMarker(id) and "E" or tostring(k)
                ids[#t] = id
            end
        end
        return table.concat(t, ","), #t, t, ids
    end
    -- How token list b differs from a: plus/minus by count ("E" included), add
    -- (b's indices) and rem (a's indices) without "E", and moved: common real
    -- entries outside the longest common subsequence, { a = pos in a, b = pos
    -- in b } by b's order. An empty slot ("E") is never moved, nor is an
    -- entry on the same slot in both (W: those outweigh any longer run).
    function Spells.ListDiff(a, b)
        local function Count(t) local c = {} for _, x in ipairs(t) do c[x] = (c[x] or 0) + 1 end return c end
        local ca, cb = Count(a), Count(b)
        local out = { plus = 0, minus = 0, add = {}, rem = {}, moved = {} }
        local ra, rb = {}, {}
        for i, x in ipairs(a) do
            if (cb[x] or 0) > 0 then
                cb[x] = cb[x] - 1
                if x ~= "E" then ra[#ra + 1] = i end
            else
                out.minus = out.minus + 1
                if x ~= "E" then out.rem[#out.rem + 1] = i end
            end
        end
        for j, x in ipairs(b) do
            if (ca[x] or 0) > 0 then
                ca[x] = ca[x] - 1
                if x ~= "E" then rb[#rb + 1] = j end
            else
                out.plus = out.plus + 1
                if x ~= "E" then out.add[#out.add + 1] = j end
            end
        end
        local n, m, lcs = #ra, #rb, {}
        local function W(i, j) return a[ra[i]] == b[rb[j]] and (ra[i] == rb[j] and n + 1 or 1) or nil end
        for i = n, 0, -1 do
            for j = m, 0, -1 do
                local k = i * (m + 1) + j
                if i == n or j == m then lcs[k] = 0
                else
                    local w = W(i + 1, j + 1)
                    lcs[k] = math.max(lcs[k + m + 1], lcs[k + 1], w and lcs[k + m + 2] + w or 0)
                end
            end
        end
        local inA, inB, i, j = {}, {}, 0, 0
        while i < n and j < m do
            local k = i * (m + 1) + j
            local w = W(i + 1, j + 1)
            if w and lcs[k] == lcs[k + m + 2] + w then inA[i + 1], inB[j + 1] = true, true; i, j = i + 1, j + 1
            elseif lcs[k + m + 1] >= lcs[k + 1] then i = i + 1
            else j = j + 1 end
        end
        local used = {}
        for jj = 1, m do
            if not inB[jj] then
                local x = b[rb[jj]]
                for ii = 1, n do
                    if not inA[ii] and not used[ii] and a[ra[ii]] == x then
                        used[ii] = true
                        out.moved[#out.moved + 1] = { a = ra[ii], b = rb[jj] }
                        break
                    end
                end
            end
        end
        return out
    end
    function Spells.ListTouch(barKey)
        local ns = CDM()
        if not ns then return end
        ns._spellOrderDirty = true
        ns._cdmResGen = (ns._cdmResGen or 0) + 1
        local fr = rawget(ns, "cdmBarFrames")
        for _, k in ipairs({ barKey, "buffs", ns.GHOST_CD_BAR_KEY or "__ghost_cd" }) do
            local f = type(fr) == "table" and fr[k]
            if type(f) == "table" then f._blizzCache = nil; f._prevVisibleCount = nil end
        end
        if ns.IsBarBuffFamily and ns.IsBarBuffFamily(barKey) then ns._cdmBuffOrderDirty = true end
        for _, fn in ipairs({ "RebuildSpellRouteMap", "UpdateCustomBuffAuraTracking", "QueueReanchor" }) do
            if ns[fn] then pcall(ns[fn]) end
        end
        if barKey == ns.FOCUSKICK_BAR_KEY and ns.RefreshFocusKickProxies then pcall(ns.RefreshFocusKickProxies, "spell-added") end
        if ns.RefreshCDMIconSettings then pcall(ns.RefreshCDMIconSettings, barKey) end
        -- placed now, as the picker's add does: the preview's redraw lists the
        -- live icons, and the queued pass would leave it the old ones
        if ns.CollectAndReanchor then pcall(ns.CollectAndReanchor) end
    end
    -- What the preview's redraw writes to a list (ids to their base, imported
    -- spells no longer held once Blizzard tracks them), run inside the import's
    -- step: a later write of it would void the step's undo.
    function Spells.ListSettle(barKey)
        local ns = CDM()
        if not ns then return end
        if barKey == "buffs" then
            if ns.ReconcileBuffDisplayOrder then pcall(ns.ReconcileBuffDisplayOrder) end
        elseif ns.CDMO_EnsureAssignedSpells then
            pcall(ns.CDMO_EnsureAssignedSpells, barKey)
        end
    end
    -- Writes B's list (src: B's entries in order, bb: B's bar for its side tables) into A's bar.
    -- quiet: data only, the icons on screen are another spec's (Spells.WriteOther).
    function Spells.WriteList(barKey, src, bb, pb, order, flag, quiet)
        local ns = CDM()
        local okA, spA = pcall(ns and ns.GetActiveSpecProfiles)
        local prof = okA and Spec(spA)
        local all = prof and type(prof.barSpells) == "table" and prof.barSpells
        local ba = all and all[barKey]
        if type(ba) ~= "table" then return end
        local DC = EllesmereUI.Lite.DeepCopy
        local buff = ns.IsBarBuffFamily(barKey) and true or false
        local GK = ns.GHOST_CD_BAR_KEY or "__ghost_cd"
        local ES = ns.IsEmptySlotMarker
        local function Has(t, v) for i, x in ipairs(type(t) == "table" and t or {}) do if x == v then return i end end end
        local inB, old = {}, {}
        for _, id in ipairs(src) do inB[id] = true end
        -- a spell of B's list on another bar of A's family moves here (one
        -- home), off the hidden spells too, as the picker's add sweeps them
        if barKey ~= "buffs" and ns.RemoveSpellFromBar then
            local pa = ModProf(false)
            local bars = type(pa) == "table" and type(pa.cdmBars) == "table" and pa.cdmBars.bars
            for _, bd in ipairs(type(bars) == "table" and bars or {}) do
                if bd.key and bd.key ~= barKey and bd.barType ~= "custom_buff" and all[bd.key]
                    and (ns.IsBarBuffFamily(bd) and true or false) == buff then
                    for _, id in ipairs(src) do
                        if not ES(id) then pcall(ns.RemoveSpellFromBar, bd.key, id) end
                    end
                end
            end
        end
        for i, id in ipairs(type(ba.assignedSpells) == "table" and ba.assignedSpells or {}) do old[i] = id end
        local store = ns.GetSpellSettingsStoreForProf(prof, "spellSettingsCD", true)
        local function Ghost()
            all[GK] = type(all[GK]) == "table" and all[GK] or { assignedSpells = {} }
            all[GK].assignedSpells = all[GK].assignedSpells or {}
            return all[GK].assignedSpells
        end
        for _, id in ipairs(old) do
            if id ~= 0 and (ES(id) or not inB[id]) then
                local custom = type(ba.customSpellIDs) == "table" and ba.customSpellIDs[id]
                local hosted = ns.HostedBuffMarkerToSpell(id) or (type(ba.hostedBuffSpellIDs) == "table"
                    and ba.hostedBuffSpellIDs[id] and not ns.ListHasHostedMarker(old, id))
                for _, t in ipairs(Spells.SIDE) do if type(ba[t]) == "table" then ba[t][id] = nil end end
                if type(ba.customSpellGroups) == "table" then
                    for v, p in pairs(ba.customSpellGroups) do if p == id then ba.customSpellGroups[v] = nil end end
                end
                if ES(id) and store then store[id] = nil end
                if not buff and ns.NoteItemEntryRemoved then pcall(ns.NoteItemEntryRemoved, ba, id) end
                if not buff and not hosted and not custom and type(id) == "number" and id > 0 then
                    local g = Ghost()
                    if not Has(g, id) then g[#g + 1] = id end
                end
            end
        end
        local list, esNext = {}, nil
        local bStore = type(pb) == "table" and type(pb.spellSettingsCD) == "table" and pb.spellSettingsCD or {}
        for _, id in ipairs(src) do
            local nid = id
            if ES(id) then
                -- one scan, then counted down: a fresh id per slot, never reused
                esNext = esNext and (esNext - 1) or ns.NewEmptySlotMarker()
                nid = esNext
                if store and type(bStore[id]) == "table" then store[nid] = DC(bStore[id]) end
            end
            list[#list + 1] = nid
            for _, t in ipairs(Spells.SIDE) do
                local v = type(bb[t]) == "table" and bb[t][id]
                if v ~= nil and v ~= false then
                    ba[t] = type(ba[t]) == "table" and ba[t] or {}
                    ba[t][nid] = DC(v)
                elseif type(ba[t]) == "table" then
                    ba[t][nid] = nil
                end
            end
            if type(ba.removedSpells) == "table" then ba.removedSpells[nid] = nil end
            if type(ba.nativeItems) == "table" and not Has(old, nid) then ba.nativeItems[nid] = nil end
            if not buff and type(all[GK]) == "table" then
                local gi = Has(all[GK].assignedSpells, nid)
                if gi then table.remove(all[GK].assignedSpells, gi) end
            end
        end
        if type(ba.customSpellGroups) == "table" then
            for v, p in pairs(ba.customSpellGroups) do if inB[p] then ba.customSpellGroups[v] = nil end end
        end
        if type(bb.customSpellGroups) == "table" then
            for v, p in pairs(bb.customSpellGroups) do
                if inB[p] then
                    ba.customSpellGroups = type(ba.customSpellGroups) == "table" and ba.customSpellGroups or {}
                    ba.customSpellGroups[v] = p
                end
            end
        end
        ba.assignedSpells = type(ba.assignedSpells) == "table" and ba.assignedSpells or {}
        local al = ba.assignedSpells
        for i = #al, 1, -1 do al[i] = nil end
        for i, id in ipairs(list) do al[i] = id end
        -- hosted buffs: flags follow the markers (B's empty sentinel table kept)
        local want, flip = {}, false
        for _, id in ipairs(list) do
            local hs = ns.HostedBuffMarkerToSpell(id)
            if hs then want[hs] = true
            elseif type(id) == "number" and id > 0 and type(bb.hostedBuffSpellIDs) == "table" and bb.hostedBuffSpellIDs[id] then
                want[id] = true
            end
        end
        if type(ba.hostedBuffSpellIDs) == "table" then
            for k in pairs(ba.hostedBuffSpellIDs) do if not want[k] then ba.hostedBuffSpellIDs[k] = nil; flip = true end end
        end
        if next(want) or type(bb.hostedBuffSpellIDs) == "table" then
            ba.hostedBuffSpellIDs = type(ba.hostedBuffSpellIDs) == "table" and ba.hostedBuffSpellIDs or {}
            for k in pairs(want) do
                if not ba.hostedBuffSpellIDs[k] then ba.hostedBuffSpellIDs[k] = true; flip = true end
            end
        end
        if flip then ns._cdmResGen = (ns._cdmResGen or 0) + 1 end
        -- plain Blizzard ids held through the keep/drop passes, as the profile import
        local keep = prof._importKeep
        for _, id in ipairs(list) do
            local function M(t) return type(ba[t]) == "table" and ba[t][id] end
            if type(id) == "number" and id > 0 and not (M("customSpellIDs") or M("customSpellDurations")
                or M("spellDurations") or M("customSpellGroups")) then
                keep = type(keep) == "table" and keep or {}
                keep[id] = true
            end
        end
        prof._importKeep = keep
        if order then
            local o = {}
            for i, k in ipairs(order) do o[i] = k end
            ba.buffDisplayOrder = o
            ba._buffDisplayOrderUserModified = flag and true or nil
        end
        if quiet then return end
        Spells.ListTouch(barKey)
        if ns.MaybePropagateRPT then pcall(ns.MaybePropagateRPT) end
    end
    -- The import slot of a bar's list ("Spells", "Spell order" or "Spells and
    -- order"), or nil when the lists render the same.
    function Spells.ListSlot(barKey)
        local ns = CDM()
        if not (ns and S.spellB and ns.GetActiveSpecProfiles and ns.IsEmptySlotMarker and ns.IsBarBuffFamily
            and ns.HostedBuffMarkerToSpell and ns.GetSpellSettingsStoreForProf) then
            return nil
        end
        if barKey == (ns.GHOST_CD_BAR_KEY or "__ghost_cd") then return nil end
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        local pa, pb = okA and Spec(spA), Spec(S.spellB)
        local ba = pa and type(pa.barSpells) == "table" and pa.barSpells[barKey]
        local bb = pb and type(pb.barSpells) == "table" and pb.barSpells[barKey]
        if type(ba) ~= "table" or type(bb) ~= "table" then return nil end
        local buff, def = ns.IsBarBuffFamily(barKey) and true or false, barKey == "buffs"
        local holdA = Spells.Holders(ns, pa, false, barKey, buff, not def)
        local src, tips, reason, order, flag = {}, {}, nil, nil, nil
        local moves = {}
        local heldA, heldB
        for _, id in ipairs(type(bb.assignedSpells) == "table" and bb.assignedSpells or {}) do
            if id ~= 0 then
                if holdA[id] and not def then
                    -- moved off A's other bar on import, as the picker's add does
                    local key = EntryKey(ns, id)
                    moves[#moves + 1] = Lf("'%1$s' moves from bar '%2$s'", type(key) == "string" and Spells.BuffName(key)
                        or SpellName(key), Spells.BarName(false, holdA[id]))
                end
                if not (def and holdA[id]) then src[#src + 1] = id end
            end
        end
        local sigB, nB, tB, idB = Spells.ListSig(ns, src, barKey)
        local nA
        local function SigA()
            local okL, spL = pcall(ns.GetActiveSpecProfiles)
            local pl = okL and Spec(spL)
            local bl = pl and type(pl.barSpells) == "table" and pl.barSpells[barKey]
            if type(bl) ~= "table" then return nil end
            local s, n, t, ids = Spells.ListSig(ns, bl.assignedSpells, barKey)
            local o
            if def then
                o = Spells.BuffOrder(ns, bl, Spells.HeldBy(ns, pl, false))
                s, n = s .. "|" .. table.concat(o, ",") .. "|" .. (bl._buffDisplayOrderUserModified and "1" or "0"), #o
            end
            return s, n, t, ids, o, bl._buffDisplayOrderUserModified and true or nil
        end
        local sigA, tA, idA, oA, fA
        sigA, nA, tA, idA, oA, fA = SigA()
        if def then
            heldA, heldB = Spells.HeldBy(ns, pa, false), Spells.HeldBy(ns, pb, true)
            order = Spells.BuffOrder(ns, bb, heldB)
            flag = bb._buffDisplayOrderUserModified and true or nil
            sigB, nB = sigB .. "|" .. table.concat(order, ",") .. "|" .. (flag and "1" or "0"), #order
            for _, k in ipairs(order) do
                local on = heldA(k)
                if on then
                    tips[#tips + 1] = Lf("'%1$s' is on bar '%2$s' in '%3$s': import that bar too",
                        Spells.BuffName(k), Spells.BarName(false, on), S.aName or "?")
                end
            end
            for _, k in ipairs(Spells.BuffOrder(ns, ba, heldA)) do
                local on = not heldA(k) and heldB(k)
                if on then
                    tips[#tips + 1] = Lf("'%1$s' is on bar '%2$s' in '%3$s': import that bar too",
                        Spells.BuffName(k), Spells.BarName(true, on), S.bName or "?")
                end
            end
        end
        if sigA == nil or sigA == sigB then return nil end
        if ns.HasRPTSync and ns.HasRPTSync() then
            tips[#tips + 1] = L("Synced specs follow this bar's racials, trinkets, potions and buff presets")
        end
        -- what differs: other spells (+/-), their order (moved), or on the
        -- default bar its order flag alone; lines after the bar moves
        local function Name(id) local key = EntryKey(ns, id); return type(key) == "string" and Spells.BuffName(key) or SpellName(key) end
        local adds, rems, movs = {}, {}, {}
        local plus, minus, nMoved, same = 0, 0, 0, true
        local function Absorb(d, a, b, nameA, nameB)
            plus, minus, nMoved = plus + d.plus, minus + d.minus, nMoved + #d.moved
            same = same and table.concat(a, ",") == table.concat(b, ",")
            for _, j in ipairs(d.add) do
                local nm = nameB(j)
                if nm then adds[#adds + 1] = Lf("'%1$s' is added", nm) end
            end
            for _, i in ipairs(d.rem) do rems[#rems + 1] = Lf("'%1$s' is removed from this bar", nameA(i)) end
            for _, mv in ipairs(d.moved) do
                movs[#movs + 1] = Lf("'%1$s' moves from slot %2$d to slot %3$d", nameB(mv.b, true), mv.a, mv.b)
            end
        end
        Absorb(Spells.ListDiff(tA, tB), tA, tB, function(i) return Name(idA[i]) end,
            function(j, any) return (any or not holdA[idB[j]]) and Name(idB[j]) or nil end)
        if def then
            Absorb(Spells.ListDiff(oA, order), oA, order, function(i) return Spells.BuffName(oA[i]) end,
                function(j) return Spells.BuffName(order[j]) end)
        end
        local content = plus + minus > 0
        local title, aText, bText = L("Spells"), Lf("%1$d spells", nA or 0), nil
        if def and not content and same then
            title, aText, bText = L("Spell order"), fA and L("Custom order") or L("Default order"),
                flag and L("Custom order") or L("Default order")
        elseif not content then
            title, bText = L("Spell order"), nMoved > 0 and Lf("%1$d moved", nMoved) or L("Empty slot moved")
        else
            -- only what there is: "+1", "-1", "1 moved"
            local parts = {}
            if plus > 0 then parts[#parts + 1] = "+" .. plus end
            if minus > 0 then parts[#parts + 1] = "-" .. minus end
            if nMoved > 0 then
                title = L("Spells and order")
                parts[#parts + 1] = Lf("%1$d moved", nMoved)
            end
            bText = Lf("%1$d spells (%2$s)", nB, table.concat(parts, ", "))
        end
        local lines = {}
        for _, set in ipairs({ moves, adds, rems, movs }) do for _, l in ipairs(set) do lines[#lines + 1] = l end end
        if #lines > 8 then
            local more = #lines - 8
            for i = #lines, 9, -1 do lines[i] = nil end
            lines[9] = Lf("and %1$d more", more)
        end
        local head = content and L("Replaces the spell list of this bar") or L("Sets the spell order of this bar")
        local slot = { title = title, frame = _G.EllesmereUIFrame, items = {},
            note = head .. (#lines > 0 and ("\n" .. table.concat(lines, "\n")) or ""), tip = #tips > 0 and table.concat(tips, "\n") or nil }
        slot.items[1] = { part = title, a = aText, b = bText,
            spell = true, list = true, frame = slot.frame, kind = "dropdown", reason = reason,
            val = { n = 1, sigB },
            get = function() return (SigA()) end,
            -- runs only with B's list (undo's record and repaint pass other values)
            set = function(v) if v == sigB then Spells.WriteList(barKey, src, bb, pb, order, flag) end end,
            after = function() Spells.ListTouch(barKey) end,
            settle = function() Spells.ListSettle(barKey) end }
        return slot
    end
    function Spells.PageSlots()
        if EllesmereUI:GetActiveModule() ~= CDM_FOLDER or EllesmereUI:GetActivePage() ~= CDM_PAGE
            or S.onlyInA or S.peekBuild then
            return {}
        end
        local PV = EllesmereUI.PageVariants
        local v = PV and PV(CDM_FOLDER, CDM_PAGE)
        local key = v and v.currentKey
        local slots = key ~= nil and Spells.Slots(key) or {}
        local ls = key ~= nil and Spells.ListSlot(key)
        if ls then slots[#slots + 1] = ls end
        return slots
    end

    -- Tracking Bars: B's bars that A lacks (by the page's keys; none without
    -- a spell), one dialog line each. A copy of B's bar and position goes to
    -- the end of A's list: A's bars, indices and Unlock links stay. Where it
    -- goes by B's group: A's group that holds exactly the bars of it A has
    -- ("join"), a new local group when A has none ("new"), else ungrouped.
    function Spells.TbbPlace(ns, aBars, aKeys, bBars, bKeys, bi)
        local gB = ns.TBBBarGroupID(bBars[bi])
        if gB == 0 then return "none" end
        local inB, at = {}, {}
        for j, b in ipairs(bBars) do if j ~= bi and ns.TBBBarGroupID(b) == gB then inB[bKeys[j]] = true end end
        for i, k in ipairs(aKeys) do at[k] = i end
        local gA
        for k in pairs(inB) do
            local i = at[k]
            if i then
                local g = ns.TBBBarGroupID(aBars[i])
                if g == 0 or (gA and g ~= gA) then return "note" end
                gA = g
            end
        end
        if not gA then return "new" end
        for i, b in ipairs(aBars) do
            if ns.TBBBarGroupID(b) == gA and not inB[aKeys[i]] then return "note" end
        end
        return "join", gA
    end
    -- B's group values, read raw: a global group's from B's registry.
    function Spells.TbbGroupVals(ns, pb, tb, gB)
        local g = type(tb.groups) == "table" and tb.groups[tostring(gB)] or nil
        local mp = ModProf(true)
        local reg = type(mp) == "table" and type(mp.tbbGlobalGroups) == "table" and mp.tbbGlobalGroups or nil
        local e = g and g.globalKey and reg and reg[g.globalKey]
        if type(e) == "table" then return { grow = e.grow or "DOWN", spacing = e.spacing or 2, name = e.name, pos = e.pos } end
        local v = { grow = (g and g.grow) or (gB == 1 and tb.groupGrowDirection) or "DOWN", name = g and g.name }
        if g and g.spacing ~= nil then v.spacing = g.spacing elseif gB == 1 and tb.groupSpacing ~= nil then v.spacing = tb.groupSpacing else v.spacing = 2 end
        for j, b in ipairs(tb.bars) do
            if b.enabled ~= false and ns.TBBBarGroupID(b) == gB then
                v.pos = type(pb.tbbPositions) == "table" and pb.tbbPositions[tostring(j)] or nil
                break
            end
        end
        return v
    end
    -- Links of an index no bar holds now (a deleted bar's): its own anchor and
    -- size matches go before a new bar takes it. Links onto it stay: they
    -- follow whatever bar holds that index in each spec (EUI_CDM_BuffBarStore.lua).
    function Spells.TbbClearLinks(key)
        local db = EllesmereUIDB
        if type(db) ~= "table" then return end
        for _, s in ipairs({ "unlockAnchors", "unlockWidthMatch", "unlockHeightMatch", "unlockWidthMatchExtra", "unlockHeightMatchExtra" }) do
            if type(db[s]) == "table" then db[s][key] = nil end
        end
    end
    -- Adds B's bar bi to A unless A has its key by now (placement read again).
    function Spells.TbbAdd(bi, want)
        local ns, DeepCopy = CDM(), EllesmereUI.Lite and EllesmereUI.Lite.DeepCopy
        local pb = Spec(S.spellB)
        local tb = pb and type(pb.trackedBuffBars) == "table" and pb.trackedBuffBars or nil
        local b = tb and type(tb.bars) == "table" and tb.bars[bi]
        if not (ns and DeepCopy and type(b) == "table") then return end
        local t = ns.GetTrackedBuffBars()
        t.bars = t.bars or {}
        local bars = t.bars
        local aKeys = ns._TBBCompareKeys(bars)
        for _, k in ipairs(aKeys) do if k == want then return end end
        local mode, gA = Spells.TbbPlace(ns, bars, aKeys, tb.bars, ns._TBBCompareKeys(tb.bars), bi)
        local nb = DeepCopy(b)
        if nb.stylePresetName and not (ns.FindTBBStylePreset and ns.FindTBBStylePreset(nb.stylePresetName)) then nb.stylePresetName = nil end
        local idx = #bars + 1
        Spells.TbbClearLinks("TBB_" .. idx)
        local pos = type(pb.tbbPositions) == "table" and pb.tbbPositions[tostring(bi)] or nil
        if mode == "join" then
            -- shared with the group, as a bar added to it is styled
            local src = ns.TBBGroupStyleSource(gA)
            for _, k in ipairs({ "height", "width", "verticalOrientation", "strata" }) do nb[k] = src and src[k] end
            ns.TBBSetBarGroup(nb, gA)
            bars[idx] = nb
        elseif mode == "new" then
            -- smallest id free of bars and of memberless global links
            local used = {}
            for _, c in ipairs(bars) do used[ns.TBBBarGroupID(c)] = true end
            for k, g in pairs(type(t.groups) == "table" and t.groups or {}) do
                if type(g) == "table" and g.globalKey and tonumber(k) then used[tonumber(k)] = true end
            end
            local g = 1
            while used[g] do g = g + 1 end
            ns.TBBSetBarGroup(nb, g)
            bars[idx] = nb
            ns.TBBResetGroupSettings(g)
            local v = Spells.TbbGroupVals(ns, pb, tb, ns.TBBBarGroupID(b))
            ns.TBBSetGroupGrow(g, v.grow)
            ns.TBBSetGroupSpacing(g, v.spacing)
            ns.TBBSetGroupName(g, v.name)
            pos = v.pos or pos
        else
            ns.TBBSetBarGroup(nb, 0)
            bars[idx] = nb
        end
        if type(pos) == "table" then ns.GetTBBPositions()[tostring(idx)] = DeepCopy(pos) end
    end
    function Spells.TbbSlots()
        if EllesmereUI:GetActiveModule() ~= CDM_FOLDER or EllesmereUI:GetActivePage() ~= "Tracking Bars" or S.peekBuild then
            return {}
        end
        local ns = CDM()
        if not (ns and ns._TBBCompareKeys and ns.TBBBarGroupID and ns.GetTrackedBuffBars and S.spellB) then return {} end
        local pb = Spec(S.spellB)
        local tb = pb and type(pb.trackedBuffBars) == "table" and pb.trackedBuffBars or nil
        local okA, ta = pcall(ns.GetTrackedBuffBars)
        if not (tb and type(tb.bars) == "table" and okA and type(ta) == "table") then return {} end
        local aBars = ta.bars or {}
        local aKeys, bKeys = ns._TBBCompareKeys(aBars), ns._TBBCompareKeys(tb.bars)
        local have = {}
        for _, k in ipairs(aKeys) do have[k] = true end
        local slot = { title = L("Bars"), frame = _G.EllesmereUIFrame, items = {}, note = L("Adds the bar to this spec only") }
        local tips = {}
        local function Has(k)
            local okL, tl = pcall(ns.GetTrackedBuffBars)
            if not (okL and type(tl) == "table") then return false end
            for _, x in ipairs(ns._TBBCompareKeys(tl.bars or {})) do if x == k then return true end end
            return false
        end
        Spells.tbbRoot = Spells.tbbRoot or (EllesmereUI._UndoUnlockRoot and EllesmereUI._UndoUnlockRoot(function() Spells.tbbMain = Spells.tbbMain or {}; return Spells.tbbMain end))
        for bi, b in ipairs(tb.bars) do
            local k = bKeys[bi]
            if not have[k] and k:sub(1, 2) ~= "n:" then
                local label = ns._TBBCompareLabel and ns._TBBCompareLabel(b) or tostring(b.name)
                if Spells.TbbPlace(ns, aBars, aKeys, tb.bars, bKeys, bi) == "note" then
                    tips[#tips + 1] = Lf("'%1$s' comes ungrouped: '%2$s' holds the bars of its group in another arrangement", label, S.aName or "?")
                end
                slot.items[#slot.items + 1] = { part = label, a = L("None"), b = Lf("Only in '%1$s'", ShortName(S.bName)),
                    tbbKey = k, spell = true, frame = slot.frame, kind = "toggle", val = { n = 1, true },
                    get = function() return Has(k) end,
                    -- runs only with true (undo's record passes false)
                    set = function(v) if v == true then Spells.TbbAdd(bi, k) end end,
                    deepFn = Spells.tbbRoot,
                    after = function() if ns.BuildTrackedBuffBars then ns.BuildTrackedBuffBars() end end }
            end
        end
        if #slot.items == 0 then return {} end
        if #tips > 0 then slot.tip = table.concat(tips, "\n") end
        return { slot }
    end

    -- CDM Bars: B's bars that A lacks (by key), one dialog line each. The bar
    -- goes to the end of A's list: overrides name a bar by its place there.
    -- A spell lives on one bar of its family, so B's list takes it off A's.
    local CDM_FIXED = { none = true, mouse = true, partyframe = true, playerframe = true }
    function Spells.CdmBars(isB)
        local p = ModProf(isB)
        local bars = type(p) == "table" and type(p.cdmBars) == "table" and p.cdmBars.bars
        return type(bars) == "table" and bars or {}
    end
    function Spells.CdmBarAt(key)
        for i, bd in ipairs(Spells.CdmBars(false)) do
            if type(bd) == "table" and bd.key == key then return i, bd end
        end
    end
    -- How many more custom bars fit (AddCDMBar's count).
    function Spells.CdmRoom(ns)
        local n = 0
        for _, b in ipairs(Spells.CdmBars(false)) do
            if b.key ~= "cooldowns" and b.key ~= "utility" and b.key ~= "buffs" and not b.isGhostBar then n = n + 1 end
        end
        return (ns.MAX_CUSTOM_BARS or 20) - n
    end
    -- How many override values (spec and conditional) name bar i of a profile.
    function Spells.CdmBarOv(prof, i)
        local n, pre = 0, CDM_FOLDER .. FS .. table.concat({ "cdmBars", "bars", tostring(i), "" }, PS)
        for _, store in ipairs({ prof and prof.specOverrides or false, prof and prof.condOverrides or false }) do
            for _, e in ipairs(type(store) == "table" and store or {}) do
                for _, vals in pairs(type(e.values) == "table" and e.values or {}) do
                    for fk in pairs(type(vals) == "table" and vals or {}) do
                        if type(fk) == "string" and fk:sub(1, #pre) == pre then n = n + 1 end
                    end
                end
            end
        end
        return n
    end
    -- The undo root beside profile and spell store: the Unlock links and A's layouts.
    function Spells.CdmRoot()
        Spells.cdmMain = Spells.cdmMain or {}
        local prof = EllesmereUI.GetActiveProfileData and EllesmereUI.GetActiveProfileData()
        Spells.cdmMain.layout = type(prof) == "table" and prof.specUnlockOverrides or nil
        Spells.cdmUndoRoot = Spells.cdmUndoRoot or (EllesmereUI._UndoUnlockRoot
            and EllesmereUI._UndoUnlockRoot(function() return Spells.cdmMain end))
        return Spells.cdmUndoRoot and Spells.cdmUndoRoot() or nil
    end
    -- After the import, its undo and redo: the bars are built from the list; a
    -- bar no longer in it gives up its frame and mover (as RemoveCDMBar).
    Spells.cdmAdded = {}
    function Spells.CdmBarsAfter()
        local ns = CDM()
        if not ns then return end
        for key in pairs(Spells.cdmAdded) do
            local fr = ns.cdmBarFrames and ns.cdmBarFrames[key]
            if fr and not Spells.CdmBarAt(key) then
                if EllesmereUI.SetElementVisibility then EllesmereUI.SetElementVisibility(fr, false) end
                ns.cdmBarFrames[key] = nil
                if ns.cdmBarIcons then ns.cdmBarIcons[key] = nil end
                if EllesmereUI.UnregisterUnlockElement then EllesmereUI:UnregisterUnlockElement("CDM_" .. key) end
            end
        end
        for _, fn in ipairs({ "BuildAllCDMBars", "RegisterCDMUnlockElements", "RebuildSpellRouteMap", "CollectAndReanchor" }) do
            if ns[fn] then pcall(ns[fn]) end
        end
        -- the page falls back to the last bar, which may be the hidden one
        local PV = EllesmereUI.PageVariants
        local v = PV and PV(CDM_FOLDER, CDM_PAGE)
        local _, bd = Spells.CdmBarAt(v and v.currentKey)
        if bd and bd.isGhostBar and EllesmereUI._setCDMBar then EllesmereUI._setCDMBar("cooldowns") end
    end
    -- What the preview's redraw writes, inside the step: the new bar, the
    -- selected one and every bar that gave up a spell (Spells.ListSettle).
    function Spells.CdmBarsSettle()
        local PV = EllesmereUI.PageVariants
        local v = PV and PV(CDM_FOLDER, CDM_PAGE)
        local keys = Spells.cdmTouched or {}
        if v and v.currentKey then keys[v.currentKey] = true end
        for key in pairs(keys) do Spells.ListSettle(key) end
        Spells.cdmTouched = nil
    end
    -- B's entries for one bar, without gaps.
    function Spells.CdmSrc(prof, key)
        local bs = type(prof) == "table" and type(prof.barSpells) == "table" and prof.barSpells[key]
        local src = {}
        if type(bs) ~= "table" then return src, nil end
        for _, id in ipairs(type(bs.assignedSpells) == "table" and bs.assignedSpells or {}) do
            if id ~= 0 then src[#src + 1] = id end
        end
        return src, bs
    end
    -- Adds B's bar to A unless A has it or is full: its settings as B shows
    -- them without overrides, B's place on screen, and for an enabled bar B's
    -- spells of this spec.
    function Spells.CdmBarAdd(key)
        local ns, DC = CDM(), EllesmereUI.Lite and EllesmereUI.Lite.DeepCopy
        local pa = ModProf(false)
        if not (ns and DC and pa and ns.BuildAllCDMBars) or Spells.CdmBarAt(key) or Spells.CdmRoom(ns) < 1 then return end
        local copy, def = BuildCopy(CDM_FOLDER), nil
        if copy then ApplyOverrides(CDM_FOLDER, copy, true) end
        for _, bd in ipairs(copy and copy.cdmBars and copy.cdmBars.bars or {}) do
            if type(bd) == "table" and bd.key == key then def = bd; break end
        end
        if not def then return end
        local nb = DC(def)
        nb.visibilityOverride = nil   -- B's override marker; no override comes along
        if nb.overflowTarget and not Spells.CdmBarAt(nb.overflowTarget) then nb.overflowTarget = nil end
        if type(nb.anchorTo) == "string" and not CDM_FIXED[nb.anchorTo] and nb.anchorTo:sub(1, 4) ~= "erb_" then nb.anchorTo = "none" end
        local pos, grow, layered = Ghosts.BPos(key, copy)
        if layered then nb.growDirection = grow end
        -- a list left from a bar of this key A once had goes first
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        for _, prof in pairs(okA and type(spA) == "table" and spA or {}) do
            if type(prof) == "table" and type(prof.barSpells) == "table" then prof.barSpells[key] = nil end
        end
        ns._cdmStoreMemo = nil
        Spells.TbbClearLinks("CDM_" .. key)
        pa.cdmBars.bars[#pa.cdmBars.bars + 1] = nb
        pa.cdmBarPositions = type(pa.cdmBarPositions) == "table" and pa.cdmBarPositions or {}
        pa.cdmBarPositions[key] = pos and DC(pos) or nil
        -- Unlock layouts per spec or condition: one that does not know the bar
        -- reads the base layout (ApplyLayer)
        local root = EllesmereUI.GetActiveProfileData and EllesmereUI.GetActiveProfileData()
        local base = type(root) == "table" and type(root.specUnlockOverrides) == "table" and root.specUnlockOverrides.baselineLayout
        if type(base) == "table" and type(base.cdmPos) == "table" then
            base.cdmPos[key] = pos and DC(pos) or nil
            base.cdmGrow = type(base.cdmGrow) == "table" and base.cdmGrow or {}
            base.cdmGrow[key] = nb.growDirection
        end
        Spells.cdmAdded[key] = true
        local ba = ns.GetBarSpellData(key)
        if ba then ba.assignedSpells = {} end
        ns.BuildAllCDMBars()
        local src, bb = Spells.CdmSrc(Spec(S.spellB), key)
        if ba and bb then
            if type(bb.barSettings) == "table" then ba.barSettings = DC(bb.barSettings) end
            if nb.enabled ~= false and #src > 0 then Spells.CdmBarFill(ns, key, src, bb, Spec(S.spellB)) end
        end
        if ns.LayoutCDMBar then pcall(ns.LayoutCDMBar, key) end
        if ns.RegisterCDMUnlockElements then pcall(ns.RegisterCDMUnlockElements) end
    end
    -- B's list into the new bar, and which bars it took spells from.
    function Spells.CdmBarFill(ns, key, src, bb, pb)
        local prof = Spec(ns.GetActiveSpecProfiles())
        local hold = Spells.Holders(ns, prof, false, key, ns.IsBarBuffFamily(key) and true or false, true)
        Spells.cdmTouched = Spells.cdmTouched or {}
        Spells.cdmTouched[key] = true
        for _, id in ipairs(src) do if hold[id] then Spells.cdmTouched[hold[id]] = true end end
        Spells.WriteList(key, src, bb, pb)
    end
    -- The class's other specs B has spells in for this bar and A has a spell
    -- store for (one never played, or still waiting for its first setup after
    -- a profile import, is left alone).
    function Spells.CdmOthers(ns, key, bd)
        local out = {}
        if bd.enabled == false or not ns.GetCDMSpecInfo then return out end
        local ok, info = pcall(ns.GetCDMSpecInfo)
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        local now = ns.GetActiveSpecKey()
        for _, s in ipairs(ok and okA and type(info) == "table" and info or {}) do
            local prof = s.key ~= now and s.hasData and spA[s.key]
            if type(prof) == "table" and not prof._importGhostMode then
                local src, bb = Spells.CdmSrc(S.spellB[s.key], key)
                if #src > 0 then out[#out + 1] = { key = s.key, name = s.name, prof = prof, src = src, bb = bb, pb = S.spellB[s.key] } end
            end
        end
        return out
    end
    -- B's list of another spec into that spec's store of A: WriteList under a
    -- root where the active spec's key names that store, with the calls that
    -- work on the icons on screen or the active spec's racials left out.
    function Spells.WriteOther(ns, key, o)
        local spA, now = ns.GetActiveSpecProfiles(), ns.GetActiveSpecKey()
        local shim = {}
        for k, v in pairs(spA) do shim[k] = v end
        shim[now], shim[FS] = o.prof, spA[now]   -- still scanned for empty slot ids
        local off = { "SetNativeRacial", "UpdateCustomBuffAuraTracking", "RefreshFocusKickProxies" }
        local kept, was = {}, EllesmereUI._cdmCompareSpecProfiles
        for _, f in ipairs(off) do kept[f] = ns[f]; ns[f] = nil end
        EllesmereUI._cdmCompareSpecProfiles, ns._cdmStoreMemo = shim, nil
        local ok, err = pcall(function()
            local ba = ns.GetBarSpellData(key)
            ba.assignedSpells = {}
            if type(o.bb.barSettings) == "table" then ba.barSettings = EllesmereUI.Lite.DeepCopy(o.bb.barSettings) end
            Spells.WriteList(key, o.src, o.bb, o.pb, nil, nil, true)
        end)
        EllesmereUI._cdmCompareSpecProfiles, ns._cdmStoreMemo = was, nil
        for _, f in ipairs(off) do ns[f] = kept[f] end
        if not ok then geterrorhandler()(err) end
        local nat = EllesmereUI.CharData and EllesmereUI.CharData("cdmNativeRacials")
        nat = type(nat) == "table" and nat[o.key]
        if type(nat) == "table" then for _, id in ipairs(o.src) do nat[id] = nil end end
    end
    function Spells.CdmHasOther(o, key)
        local bs = type(o.prof.barSpells) == "table" and o.prof.barSpells[key]
        return type(bs) == "table" and type(bs.assignedSpells) == "table" and #bs.assignedSpells > 0
    end
    -- The lines behind a bar's (i): which spells leave which bar of A.
    function Spells.CdmMoves(ns, prof, bd, src, out, spec)
        local buff = ns.IsBarBuffFamily(bd) and true or false
        local hold, loose = Spells.Holders(ns, prof, false, bd.key, buff, true), false
        for _, id in ipairs(src) do
            local from = hold[id]
            if from then
                local k = EntryKey(ns, id)
                local line = Lf("'%1$s' moves from bar '%2$s'", type(k) == "string" and Spells.BuffName(k) or SpellName(k),
                    L(Spells.BarName(false, from)))
                out[#out + 1] = spec and (spec .. ": " .. line) or line
            elseif not ns.IsEmptySlotMarker(id) then
                loose = true
            end
        end
        return loose
    end
    function Spells.CdmBarSlots()
        if EllesmereUI:GetActiveModule() ~= CDM_FOLDER or EllesmereUI:GetActivePage() ~= CDM_PAGE or S.peekBuild then return {} end
        local ns = CDM()
        if not (ns and ns.BuildAllCDMBars and ns.GetBarSpellData and ns.GetActiveSpecProfiles and ns.IsBarBuffFamily
            and ns.IsEmptySlotMarker and S.spellB) then
            return {}
        end
        local names, slot = {}, { title = L("Bars"), frame = _G.EllesmereUIFrame, items = {} }
        for _, bd in ipairs(Spells.CdmBars(false)) do if bd.name then names[bd.name] = true end end
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        local pa, pb = okA and Spec(spA), Spec(S.spellB)
        local room, tips, n = Spells.CdmRoom(ns), {}, 0
        for i, bd in ipairs(Spells.CdmBars(true)) do
            local key = type(bd) == "table" and bd.key
            if key and not bd.isGhostBar and key ~= ns.GHOST_CD_BAR_KEY and key ~= ns.FOCUSKICK_BAR_KEY
                and key ~= "cooldowns" and key ~= "utility" and key ~= "buffs" and not Spells.CdmBarAt(key) then
                n = n + 1
                local name = L(bd.name or key)
                local lines = {}
                local src = Spells.CdmSrc(pb, key)
                if bd.enabled == false then
                    if #src > 0 then lines[1] = L("Disabled: comes without its spells") end
                elseif Spells.CdmMoves(ns, pa, bd, src, lines) then
                    lines[#lines + 1] = L("Its other spells leave the default bars, if shown there")
                end
                local others = Spells.CdmOthers(ns, key, bd)
                for _, o in ipairs(others) do Spells.CdmMoves(ns, o.prof, bd, o.src, lines, o.name) end
                if #lines > 8 then
                    local more = #lines - 8
                    for j = #lines, 9, -1 do lines[j] = nil end
                    lines[9] = Lf("and %1$d more", more)
                end
                if bd.enabled ~= false and #src > 0 and ns.HasRPTSync and ns.HasRPTSync() then
                    lines[#lines + 1] = L("Synced specs follow this bar's racials, trinkets, potions and buff presets")
                end
                if names[bd.name or key] then lines[#lines + 1] = Lf("'%1$s' has a bar of this name already", S.aName or "?") end
                if Ghosts.BLinked(key) then lines[#lines + 1] = L("Comes free-standing: its Unlock Mode link stays behind") end
                if Spells.CdmBarOv(S.bRoot, i) > 0 then
                    lines[#lines + 1] = Lf("Comes without the overrides '%1$s' has on it", S.bName or "?")
                end
                if #lines > 0 then tips[#tips + 1] = name .. "\n" .. table.concat(lines, "\n") end
                local at, ov0
                slot.items[#slot.items + 1] = { part = name, a = L("None"), b = Lf("Only in '%1$s'", ShortName(S.bName)),
                    tbbKey = key, spell = true, frame = slot.frame, kind = "toggle", offByDefault = true,
                    reason = bd.barType == "custom_buff" and Lf("Switch to '%1$s' once first: an older bar type", S.bName or "?")
                        or room < 1 and Lf("Maximum of %1$d custom bars reached", ns.MAX_CUSTOM_BARS or 20) or nil,
                    val = { n = 1, true },
                    get = function() return Spells.CdmBarAt(key) ~= nil end,
                    -- runs only with true (undo's record passes false)
                    set = function(v)
                        if v ~= true then return end
                        Spells.CdmBarAdd(key)
                        if not at then
                            at = Spells.CdmBarAt(key)
                            ov0 = at and Spells.CdmBarOv(EllesmereUI.GetActiveProfileData(), at)
                        end
                    end,
                    -- no undo once an override was made on the bar: it names
                    -- the bar by its place, which the undo would free
                    guard = function()
                        return not at or Spells.CdmBarOv(EllesmereUI.GetActiveProfileData(), at) == ov0
                    end,
                    deepFn = Spells.CdmRoot, after = Spells.CdmBarsAfter, settle = Spells.CdmBarsSettle }
                -- a line of its own, never ticked for the user: other specs' bars change
                if #others > 0 then
                    local specs = {}
                    for j, o in ipairs(others) do specs[j] = o.name end
                    local bar = slot.items[#slot.items]
                    slot.items[#slot.items + 1] = { part = Lf("%1$s: spells for other specs", name), a = L("None"),
                        b = table.concat(specs, ", "), withBar = key, spell = true, frame = slot.frame, kind = "toggle",
                        offByDefault = true, reason = bar.reason, val = { n = 1, true },
                        get = function()
                            if not Spells.CdmBarAt(key) then return false end
                            for _, o in ipairs(others) do if not Spells.CdmHasOther(o, key) then return false end end
                            return true
                        end,
                        set = function(v)
                            if v ~= true then return end
                            bar.set(true)
                            if not Spells.CdmBarAt(key) then return end
                            for _, o in ipairs(others) do
                                if not Spells.CdmHasOther(o, key) then Spells.WriteOther(ns, key, o) end
                            end
                            if ns.MaybePropagateRPT then pcall(ns.MaybePropagateRPT) end
                        end,
                        guard = bar.guard, deepFn = bar.deepFn, after = bar.after, settle = bar.settle }
                end
            end
        end
        if n == 0 then return {} end
        slot.note = room > 0 and room < n and Lf("Room for %1$d more", room) or L("A spell moves here from its bar")
        if #tips > 0 then slot.tip = table.concat(tips, "\n\n") end
        return { slot }
    end
    -- B's bars A lacks, as dialog lines: Tracking Bars or CDM Bars, by page.
    function Spells.BarSlots()
        local t = Spells.TbbSlots()
        return #t > 0 and t or Spells.CdmBarSlots()
    end

    -- Labels for the tab tooltip: one per spell.
    function Spells.Count(folder, page, key)
        if folder ~= CDM_FOLDER or page ~= CDM_PAGE or key == nil then return 0, nil end
        local res, n = Spells.Bar(key)
        local labels = {}
        for _, e in pairs(res or {}) do
            if not e.movedOnly then
                labels[#labels + 1] = Lf("Spell: %1$s", e.name)
                    .. ((e.onlyA or e.onlyB) and (" " .. Take.OnlyTag(e.onlyB)) or "")
            end
        end
        table.sort(labels)
        n = res and n or 0
        -- the bar's spell list (order and members): a dialog line, one count;
        -- a spell that only moved counts in it, not on its own
        local ls = Spells.ListSlot(key)
        if ls then
            n = n + 1
            table.insert(labels, 1, ls.title)   -- first: never cut by "and N more"
        end
        if n == 0 then return 0, nil end
        return n, labels
    end
    -- The menu count's hint: a bar's list is imported by the page's dialog.
    function Take.ListHint(folder, page, key)
        if folder ~= CDM_FOLDER or page ~= CDM_PAGE or not Spells.ListSlot(key) then return nil end
        return L("Spell list: select the bar, then Import at the top")
    end

    -- The preview's icons (EllesmereUI._cdmHeaderPreview._previewSlots): a
    -- count circle and a compare-colour edge on each icon whose spell differs, its
    -- card on hover. Motion only: clicks reach the icon (its spell menu).
    local marks = setmetatable({}, { __mode = "k" })
    local function SlotKey(ns, slot, bars, barKey)
        local isBuff = ns.IsBarBuffFamily and bars and ns.IsBarBuffFamily(bars)
        local id
        if isBuff then id = slot._previewSpellID end
        if not id then
            local okS, sp = pcall(ns.GetActiveSpecProfiles)
            local prof = okS and Spec(sp) or nil
            local bs = prof and prof.barSpells and prof.barSpells[barKey]
            id = bs and bs.assignedSpells and bs.assignedSpells[slot._slotIdx]
            if (not id or id == 0) and slot._previewSpellID then id = slot._previewSpellID end
        end
        return id and (EntryKey(ns, id))
    end
    local function Mark(slot)
        local m = marks[slot]
        if m then return m end
        m = CreateFrame("Frame", nil, slot)
        m:SetAllPoints()
        m:SetFrameLevel(slot:GetFrameLevel() + 12)
        m:EnableMouse(false)
        -- at rest a 2px line 2px under the icon (m._vert, a vertical bar: left
        -- of it), 2px in from each end; hovered, a 1px outline 1px outside the
        -- icon and the card docked under it (the slot's own hover and
        -- clicks pass through the gate, as on a row). Physical pixels of the
        -- preview's own scale (UIParent's, not the panel's): m._seat.
        m._edge = m:CreateTexture(nil, "OVERLAY", nil, 7)
        m._edge:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
        -- a spell that only changed place (m._dashed): the same line dashed
        m._dash = {}
        local frame = {}
        -- top, bottom, left, right: two corners each, 2px out (1px gap + line)
        local FRAME_PTS = { { "TOPLEFT", -2, 2, "TOPRIGHT", 2, 2 }, { "BOTTOMLEFT", -2, -2, "BOTTOMRIGHT", 2, -2 },
                            { "TOPLEFT", -2, 2, "BOTTOMLEFT", -2, -2 }, { "TOPRIGHT", 2, 2, "BOTTOMRIGHT", 2, -2 } }
        for i = 1, 4 do
            local t = m:CreateTexture(nil, "OVERLAY", nil, 7)
            t:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
            t:Hide()
            frame[i] = t
        end
        function m._seat()
            local es, perfect = m:GetEffectiveScale(), EllesmereUI.PP and EllesmereUI.PP.perfect
            local px = (type(es) == "number" and es > 0 and type(perfect) == "number") and perfect / es or 1
            local vert = m._vert
            m._edge:ClearAllPoints()
            if vert then
                m._edge:SetPoint("TOPRIGHT", m, "TOPLEFT", -2 * px, -2 * px)
                m._edge:SetPoint("BOTTOMRIGHT", m, "BOTTOMLEFT", -2 * px, 2 * px)
                m._edge:SetWidth(2 * px)
            else
                m._edge:SetPoint("TOPLEFT", m, "BOTTOMLEFT", 2 * px, -2 * px)
                m._edge:SetPoint("TOPRIGHT", m, "BOTTOMRIGHT", -2 * px, -2 * px)
                m._edge:SetHeight(2 * px)
            end
            m._edge:SetShown(not m._dashed and not m._ghost)
            -- dashes of about 10 px, 4 px apart, centred over the line's length
            local w = math.floor(((vert and m:GetHeight() or m:GetWidth()) or 0) / px + 0.5) - 4
            local n = m._dashed and math.max(2, math.floor((w + 4) / 14 + 0.5)) or 0
            local len = n > 0 and math.max(2, math.floor((w - 4 * (n - 1)) / n)) or 0
            local x0 = 2 + math.max(0, math.floor((w - (len + 4) * n + 4) / 2))
            for i = 1, math.max(n, #m._dash) do
                local t = m._dash[i]
                if not t then
                    t = m:CreateTexture(nil, "OVERLAY", nil, 7)
                    t:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
                    m._dash[i] = t
                end
                local at = (x0 + (len + 4) * (i - 1)) * px
                t:ClearAllPoints()
                if vert then
                    t:SetPoint("TOPRIGHT", m, "TOPLEFT", -2 * px, -at)
                    t:SetSize(2 * px, len * px)
                else
                    t:SetPoint("TOPLEFT", m, "BOTTOMLEFT", at, -2 * px)
                    t:SetSize(len * px, 2 * px)
                end
                t:SetShown(i <= n)
            end
            for i, pt in ipairs(FRAME_PTS) do
                local t = frame[i]
                t:ClearAllPoints()
                t:SetPoint(pt[1], m, pt[1], pt[2] * px, pt[3] * px)
                t:SetPoint(pt[4], m, pt[4], pt[5] * px, pt[6] * px)
                if i <= 2 then t:SetHeight(px) else t:SetWidth(px) end
            end
        end
        local function Framed(on) for i = 1, 4 do frame[i]:SetShown(on) end end
        local hit = CreateFrame("Frame", nil, m)
        hit:SetAllPoints()
        hit:SetFrameLevel(m:GetFrameLevel() + 1)
        hit:SetMouseClickEnabled(false)
        hit:SetScript("OnEnter", function()
            if not m._diffs then return end
            -- an icon's card has Import all only, no button per line (a lone
            -- importable line gets it too; lines that cannot go together
            -- keep their own buttons)
            local acts = Take.CardActs(m, m._diffs, hit)
            if acts then
                local n = 0
                for _ in pairs(acts.take) do n = n + 1 end
                if not acts.all and n == 1 then
                    acts.all, acts.allN = function() Take.Badge(m, nil, true) end, 1
                end
                if acts.all then acts.take = nil end
            end
            -- nothing to import on the icon itself (moved, or in one profile only): the
            -- page's dialog, with only the bar's spell list ticked
            if not (acts and (acts.all or (acts.take and next(acts.take) ~= nil))) and not Take.Why() then
                local res = Spells.Bar(m._cmpSpellBar)
                local r = res and res[m._cmpSpellKey]
                if r and (r.movedOnly or r.onlyA or r.onlyB) and Spells.ListSlot(m._cmpSpellBar) then
                    acts = { dock = m, hit = hit, allText = L("Open Import"),
                        all = function() HideCard(); Take.OpenDialog({ list = true }) end }
                end
            end
            ShowCard(m, m._diffs, Take.Footer(m, true, acts and acts.locked), acts or { dock = m, hit = hit })
            Framed(true)
            Take.cardOnHide = function() Framed(false) end
        end)
        hit:SetScript("OnLeave", function()
            if Take.cardDock == m and Take.CardOver() then return end
            if Take.cardOwner == m then HideCard() end
        end)
        hit:SetPropagateMouseClicks(true)
        hit:SetPropagateMouseMotion(true)
        m._hit = hit
        marks[slot] = m
        -- A pooled slot (a rebuild of the header, e.g. after Hold to Peek)
        -- would bury the mark as foreign: it rides on the slot instead.
        local Pool = EllesmereUI._Pool
        if Pool and Pool.Gen and Pool.Gen(slot) then
            Pool.Attach(slot, m, nil, function(h) h:Hide(); h._diffs = nil end)
        end
        return m
    end
    function Spells.ClearMarks()
        for _, m in pairs(marks) do
            if Take.cardOwner == m then HideCard() end
            m:Hide(); m._diffs = nil
        end
        for _, g in ipairs(Spells.ghosts) do g:Hide() end
    end
    -- A's lists of the current spec changed since the last look: a write (the
    -- picker, a drag and a removal tell no one), so every bar counts again.
    function Spells.ListsChanged()
        local ns = CDM()
        local ok, sp = pcall(ns and ns.GetActiveSpecProfiles)
        local prof = ok and Spec(sp)
        local t = {}
        for k, bs in pairs(prof and type(prof.barSpells) == "table" and prof.barSpells or {}) do
            if type(bs) == "table" then
                t[#t + 1] = tostring(k) .. "=" .. table.concat(type(bs.assignedSpells) == "table" and bs.assignedSpells or {}, ",")
                    .. "|" .. table.concat(type(bs.buffDisplayOrder) == "table" and bs.buffDisplayOrder or {}, ",")
            end
        end
        table.sort(t)
        local sig, was = table.concat(t, ";"), S.listSig
        S.listSig = sig
        return was ~= nil and was ~= sig
    end
    -- The preview redrawn (its slots hold other spells now): marked again.
    -- Update is set anew by each build of the header, so it is hooked anew.
    function Spells.Watch(pf)
        if not pf.Update or pf._cmpUpdate == pf.Update then return end
        hooksecurefunc(pf, "Update", function()
            if not S.active or S.peeking or EllesmereUI._prebuilding or EllesmereUI._cdmCompareSpecProfiles then return end
            if Spells.ListsChanged() then EllesmereUI.CompareWrite() else RequestWalk() end
        end)
        pf._cmpUpdate = pf.Update
    end
    -- The icon of a bar list entry, as the preview draws it.
    function Spells.Icon(ns, barKey, id)
        if type(id) ~= "number" then return nil end
        local cd = ns.CdClaimMarkerToCdID and ns.CdClaimMarkerToCdID(id)
        local sid = not cd and ns.HostedBuffMarkerToSpell and ns.HostedBuffMarkerToSpell(id) or nil
        if cd then
            local CV = _G.C_CooldownViewer
            local ok, info = pcall(CV and CV.GetCooldownViewerCooldownInfo, cd)
            sid = ok and type(info) == "table" and info.spellID or nil
            if issecretvalue and issecretvalue(sid) then sid = nil end
        elseif not sid and id <= -100 then
            local ok, tex = pcall(ns.ItemEntryPreview, barKey, id)
            return ok and tex or nil
        elseif not sid and id < 0 then
            local item = GetInventoryItemID and GetInventoryItemID("player", -id)
            return item and C_Item.GetItemIconByID(item) or nil
        end
        sid = sid or (id > 0 and id) or nil
        if not (sid and C_Spell and C_Spell.GetSpellTexture) then return nil end
        local env = ns._CDMO_OptEnv
        local ok, art = pcall(env and env.ResolveIconArt, sid, cd or nil)
        return C_Spell.GetSpellTexture(ok and art or sid) or C_Spell.GetSpellTexture(sid)
    end
    -- Spells only B has on this bar, in B's order.
    function Spells.OnlyB(res)
        local only = {}
        for key, r in pairs(res or {}) do
            if r.onlyB and r.eb then only[#only + 1] = { key = key, r = r } end
        end
        table.sort(only, function(x, y) return x.r.ord < y.r.ord end)
        return only
    end
    -- Read by the preview's layout (LivePreview_Options.lua): the places it
    -- keeps after the last icon for them, so rows, centring, the add buttons
    -- and the hint follow. None while B itself is drawn.
    function EllesmereUI.CompareExtraIcons(barKey)
        if not S.active or S.peeking or EllesmereUI._prebuilding or EllesmereUI._cdmCompareSpecProfiles then return 0 end
        return #Spells.OnlyB(Spells.Bar(barKey))
    end
    -- Those places' pale icons, in a dashed frame.
    Spells.ghosts = {}
    function Spells.Ghost(i, origin, level)
        local g = Spells.ghosts[i]
        if not g then
            g = CreateFrame("Frame", nil, origin)
            g:EnableMouse(false)
            g._icon = g:CreateTexture(nil, "ARTWORK")
            g._icon:SetAllPoints()
            g._icon:SetAlpha(0.38)
            g._dash = {}
            Spells.ghosts[i] = g
        end
        if g:GetParent() ~= origin then g:SetParent(origin) end
        local Pool = EllesmereUI._Pool
        if Pool and Pool.Attach and Pool.Gen and Pool.Gen(origin) then
            Pool.Attach(origin, g, nil, function(h) h:Hide() end)
        end
        g:SetFrameLevel(level)
        return g
    end
    -- g's frame: dashes of 6 px, 4 px apart, 1 px wide on its edge
    function Spells.GhostFrame(g, w, h)
        local es, perfect = g:GetEffectiveScale(), EllesmereUI.PP and EllesmereUI.PP.perfect
        local px = (type(es) == "number" and es > 0 and type(perfect) == "number") and perfect / es or 1
        local n = 0
        local function Put(x, y, tw, th)
            n = n + 1
            local t = g._dash[n]
            if not t then
                t = g:CreateTexture(nil, "OVERLAY")
                t:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.8)
                g._dash[n] = t
            end
            t:ClearAllPoints()
            t:SetPoint("TOPLEFT", g, "TOPLEFT", x, -y)
            t:SetSize(tw, th)
            t:Show()
        end
        for x = 0, w - px, 10 * px do
            local l = math.min(6 * px, w - x)
            Put(x, 0, l, px); Put(x, h - px, l, px)
        end
        for y = 0, h - px, 10 * px do
            local l = math.min(6 * px, h - y)
            Put(0, y, px, l); Put(w - px, y, px, l)
        end
        for i = n + 1, #g._dash do g._dash[i]:Hide() end
    end
    function Spells.MarkGhosts(pf, ns, barKey, bd, only, vert)
        local origin, z = pf._gridOrigin, type(bd) == "table" and bd.iconZoom or 0.08
        for n, e in ipairs(origin and only or {}) do
            local slot = pf._previewSlots[(pf._spellCount or 0) + n]
            if not (slot and slot._baseX) then break end
            local g = Spells.Ghost(n, origin, slot:GetFrameLevel())
            local w, h = slot:GetWidth(), slot:GetHeight()
            g:SetSize(w, h)
            g:ClearAllPoints()
            g:SetPoint("TOPLEFT", origin, "TOPLEFT", slot._baseX, slot._baseY)
            g._icon:SetTexture(Spells.Icon(ns, barKey, e.r.eb.id) or 134400)
            g._icon:SetTexCoord(z, 1 - z, z, 1 - z)
            Spells.GhostFrame(g, w, h)
            g:Show()
            Spells.Dress(g, barKey, e.key, e.r.name, { { part = e.r.name, a = L("None"), b = L("Tracked"), only = "b",
                onlyText = Lf("Only in '%1$s'", ShortName(S.bName)) } }, nil, vert, true)
        end
    end
    -- slot's mark for a spell; ghost: its own frame is the sign, no line
    function Spells.Dress(slot, barKey, key, name, diffs, dashed, vert, ghost)
        local m = Mark(slot)
        m._diffs, m._title, m._dashed, m._vert, m._ghost = diffs, name, dashed, vert, ghost
        m._cmpSpellBar, m._cmpSpellKey = barKey, key
        m:SetFrameLevel(slot:GetFrameLevel() + 12)
        m._hit:SetFrameLevel(m:GetFrameLevel() + 1)
        m:Show()
        m._seat()
    end
    function Spells.MarkPreview(barKey)
        Spells.ClearMarks()
        local pf = EllesmereUI._cdmHeaderPreview
        local ns = CDM()
        if not (S.active and pf and pf._previewSlots and ns and barKey) then return end
        Spells.Watch(pf)
        if Spells.ListsChanged() and EllesmereUI.CompareWrite then EllesmereUI.CompareWrite() end
        local res = Spells.Bar(barKey)
        if not res then return end
        local only = Spells.OnlyB(res)
        -- laid out for another number of them (the compare just started)
        if (pf._extraAsked or 0) ~= #only then
            local repaint = PreviewRepaint(CDM_FOLDER)
            if repaint then pcall(repaint) end
        end
        local bd = ns.barDataByKey and ns.barDataByKey[barKey]
        -- the preview's axis rule: a Centered bar follows Vertical Orientation
        local grow = type(bd) == "table" and bd.growDirection or "CENTER"
        local vert = not (grow == "RIGHT" or grow == "LEFT"
            or (grow == "CENTER" and not (type(bd) == "table" and bd.verticalOrientation)))
        local byIdx = {}
        for k, r in pairs(res) do if r.ea and r.ea.rank then byIdx[r.ea.idx] = k end end
        for _, slot in pairs(pf._previewSlots) do
            if type(slot) == "table" and slot.IsShown and slot:IsShown() and slot._slotIdx then
                local key = byIdx[slot._slotIdx] or SlotKey(ns, slot, bd, barKey)
                local e = key ~= nil and res[key]
                if e and e.diffs then
                    Spells.Dress(slot, barKey, key, e.name, e.diffs, e.movedOnly or nil, vert)
                end
            end
        end
        Spells.MarkGhosts(pf, ns, barKey, bd, only, vert)
    end
end

local function OnPassPage(token, folder, page, key, cfgs, entry)
    if token ~= S.token then return end
    local ex = EXCLUDED[folder]
    if ex == true or (type(ex) == "table" and ex[page]) then return end
    if entry then
        cfgs = {}
        if entry.wrapper then CollectCfgs(entry.wrapper, cfgs) end
    end
    cfgs = cfgs or {}
    local n, labels, onlyA = CountRows(cfgs, folder, page)
    local sn = 0
    if key ~= nil and not onlyA then
        local sl
        sn, sl = Spells.Count(folder, page, key)
        n = n + sn
        for _, l in ipairs(sl or {}) do labels[#labels + 1] = l end
    end
    if key == nil then
        SetPageRows(folder, page, n, labels)
        return
    end
    SetVariant(folder, page, key, n, labels, onlyA, sn)
end

-- Frames whose position differs, per POSITION_KEYS subtree (one per entry
-- under it): counted in the tooltip, not as rows.
local function PositionCount(folder)
    local keys, raw = POSITION_KEYS[folder], S.raw[folder]
    if not (keys and raw) then return 0 end
    local seen, n = {}, 0
    local pat = "^[^" .. FS .. "]+" .. FS .. "([^" .. PS .. "]+)" .. PS .. "([^" .. PS .. "]+)"
    for fkey in pairs(raw) do
        local top, item = fkey:match(pat)
        if top and keys[top] and not seen[top .. PS .. item] then
            seen[top .. PS .. item] = true
            n = n + 1
        end
    end
    return n
end

-- Sidebar and tab counts (EllesmereUI_Panel.lua): rows per module and page,
-- their names for the tooltips, and the lines rows cannot show (positions,
-- Unlock Mode anchors). Nothing until the first pass has finished.
local function PushCounts(clear)
    local fn = EllesmereUI.SetCompareCounts
    if not fn then return end
    if clear then fn(nil); return end
    -- Until the first pass has finished the shown counts stay (none, or a
    -- restart's previous ones).
    if not S.passDone then return end
    local counts, details = {}, {}
    for folder, pages in pairs(S.rows) do
        local n, pn, pl = 0, {}, {}
        for page, r in pairs(pages) do
            local total = r.n or 0
            if total > 0 then
                n = n + total
                pn[page], pl[page] = total, r.labels or {}
            end
        end
        counts[folder] = n
        details[folder] = { pages = pn, labels = pl }
    end
    -- Per selector entry (the sidebar tooltip lists them under their tab):
    -- details[folder].entries[page] = { { text, n, only }, ... }.
    for folder, pages in pairs(S.rows) do
        for page, r in pairs(pages) do
            local d = details[folder]
            if r.variants and d then
                local list = {}
                for _, e in ipairs(SelectorEntries(folder, page) or {}) do
                    if e.n and e.n > 0 then list[#list + 1] = e end
                end
                if #list > 0 then
                    d.entries = d.entries or {}
                    d.entries[page] = list
                end
            end
        end
    end
    -- Positions and anchors count on the sidebar's Unlock Mode row
    -- ("_EUIUnlock", Panel), not on the module or Global Settings.
    -- list: the rows of its sidebar card (Panel); extra: the same as text.
    -- With registered Unlock Mode elements the ghosts' own rules count
    -- (Ghosts.Count); the raw position and anchor keys are the fallback.
    local unlockN, unlockLines, unlockList = 0, {}, {}
    local byElem = Ghosts.Count and Ghosts.Count()
    if byElem then
        for _, r in ipairs(byElem) do
            unlockList[#unlockList + 1] = r
            unlockLines[#unlockLines + 1] = r.text .. ": " .. (r.note or Lf("Only in '%1$s'", r.only or "?"))
        end
        unlockN = #byElem
    end
    for folder in pairs(byElem and {} or POSITION_KEYS) do
        local m = PositionCount(folder)
        if m > 0 then
            unlockN = unlockN + m
            local title = EllesmereUI.GetModuleTitle and EllesmereUI:GetModuleTitle(folder)
            unlockLines[#unlockLines + 1] = Lf("%1$s: %2$d positions", L(title or folder), m)
            unlockList[#unlockList + 1] = { text = L(title or folder), n = m }
        end
    end
    local names = AnchorNames(S.raw["_EUIGlobal"])
    local gN = not byElem and S.rawN["_EUIGlobal"] or 0
    if gN > 0 then
        unlockN = unlockN + (#names > 0 and #names or gN)
        unlockLines[#unlockLines + 1] = #names > 0
            and Lf("Anchors: %1$s", table.concat(names, ", "))
            or Lf("%1$d layout differences.", gN)
        unlockList[#unlockList + 1] = { text = L("Anchors"), n = #names > 0 and #names or gN }
        for _, nm in ipairs(names) do unlockList[#unlockList + 1] = { text = nm, sub = true } end
    end
    if unlockN > 0 then
        counts["_EUIUnlock"] = unlockN
        details["_EUIUnlock"] = { title = L("Unlock Mode"), pages = {}, labels = {}, extra = unlockLines,
            list = unlockList }
    end
    fn(counts, details)
    UpdateSelectorBadges()
end

local passQueue = {}
local function RunPass(only)
    local Walker = EllesmereUI.WalkPageRows
    if not Walker then S.passDone = true; return end
    if S.cancelPass then
        -- One pass at a time: a module pass waits for the running one.
        if only then passQueue[only] = true end
        return
    end
    local token = S.token
    S.cancelPass = Walker(function(...) OnPassPage(token, ...) end, function()
        if token ~= S.token then return end
        S.cancelPass = nil
        S.passDone = true
        PushCounts()
        InvalidateMenus()
        RequestWalk()
        local nextOne = next(passQueue)
        if nextOne then passQueue[nextOne] = nil; RunPass(nextOne) end
    end, only)
end

local function SessionActive()
    return EllesmereUI.SpecOverrides_EditSessionActive
        and EllesmereUI.SpecOverrides_EditSessionActive() or false
end

-- Profiles switched, deleted, renamed or replaced under the mode: it ends.
local function StillValid()
    local profiles = ProfilesDB()
    if not profiles then return false end
    if (EllesmereUIDB.activeProfile or "Default") ~= S.aName then return false end
    if profiles[S.aName] ~= S.aRoot or profiles[S.bName] ~= S.bRoot then return false end
    return S.bRoot ~= nil
end

-- B's copies hold B's overrides for the spec and conditional of the start:
-- a spec change or a conditional flip builds them again.
local function ViewActive()
    return EllesmereUI.SpecOverrides_ViewActive
        and EllesmereUI.SpecOverrides_ViewActive() or false
end

local restartQueued = false
local function RequestRestart()
    if not S.active or restartQueued then return end
    restartQueued = true
    C_Timer.After(0, function()
        restartQueued = false
        if S.active and S.bName then Start(S.bName, true) end
    end)
end

local function Walk()
    local root = _G.EllesmereUIFrame
    if not (root and root:IsShown()) then return end
    -- A slider drag writes every frame; the drag end refreshes the page,
    -- which walks once with the final value.
    if EllesmereUI._sliderDragging then return end
    if not StillValid() or SessionActive() then End(); return end

    -- A slider drag writes every frame: the recount waits for the drag end
    -- (its page refresh marks the module dirty again).
    local recount = next(S.dirty) ~= nil and not EllesmereUI._sliderDragging and not S.peeking
    if recount then
        local rebuilt = false
        for folder in pairs(S.dirty) do
            local sm = EllesmereUIDB.syncedModules
            local t = sm and sm[folder]
            if type(t) == "table" and t[S.aName] and t[S.bName] then
                S.copies[folder] = BuildCopy(folder)
                ApplyOverrides(folder)
                Ov.PeekCopy(folder)
                rebuilt = true
                S.copyGen = (S.copyGen or 0) + 1
            end
            if S.copies[folder] then ComputeRaw(folder) end
            if ROOT_MODULES[folder] then ComputeRootRaw() end
        end
        wipe(S.dirty)
        -- A rebuilt synced copy can flip B's Dark Mode tier: B's conditional
        -- is resolved again, and a change builds everything anew.
        if rebuilt and ResolveBGid() ~= S.bGid then RequestRestart() end
    end
    -- Entering or leaving Default Editing Mode changes what A shows: B is
    -- resolved again for the new view.
    if ViewActive() ~= S.view or Ov.OnNow() ~= S.ovOn then RequestRestart() end
    -- An override changed without a setter (the Overrides list): its
    -- folders count their pages again.
    for f in pairs(Ov.Refresh()) do
        if S.passDone then RunPass(f) end
    end

    local excluded = IsExcludedPage()
    local slots = {}
    CollectSlots(root, slots, excluded)
    if excluded then
        for i = 1, #slots do HideMark(slots[i]) end
        PushCounts()
        UpdateBanner(true)
        return
    end

    local cfgs = {}
    for i = 1, #slots do cfgs[i] = EllesmereUI.CompareSlotCfg(slots[i]) end
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    local tr = {}
    local aVals = ReadCfgs(cfgs, module, tr)
    local bVals
    local _, inB, selKey = UnderBKey(module, page, function() bVals = ReadCfgs(cfgs, module, tr) end)
    S.onlyInA = inB == false

    local pageN, labels, markedNow = 0, {}, {}
    for i = 1, #slots do
        local region, cfg = slots[i], cfgs[i]
        local diffs = bVals and RowDiffs(cfg, aVals[i], bVals[i])
        if diffs then
            pageN = pageN + RowWeight(cfg, diffs, labels)
            ShowMark(region, RowTitle(cfg), diffs)
            markedNow[#markedNow + 1] = region
        else
            HideMark(region)
        end
    end
    if #markedNow > 0 then
        if S.peekBuild then Take.PeekDashes(markedNow) else Take.MarkDashes(markedNow) end
    end
    -- An entry in A only: no marks, it counts as one row (the strip says so).
    if S.onlyInA then pageN, labels = OnlyInA() end
    -- CDM Bars: the shown bar's spells (count and preview icons).
    local spellN = 0
    if not S.onlyInA and selKey ~= nil then
        local sl
        spellN, sl = Spells.Count(module, page, selKey)
        pageN = pageN + spellN
        for _, l in ipairs(sl or {}) do labels[#labels + 1] = l end
    end
    -- A peek shows B's build of the page (S.peekBuild): its rows are marked
    -- against A, but no count, spell mark or pass state follows from them.
    local peekBuild = S.peekBuild
    if module == CDM_FOLDER and page == CDM_PAGE and not S.onlyInA and not peekBuild then
        Spells.MarkPreview(selKey)
    else
        Spells.ClearMarks()
    end
    if not peekBuild then
        -- the import button also counts B's bars A lacks (dialog lines only)
        local tbbN = 0
        for _, s in ipairs(Spells.BarSlots()) do
            for _, it in ipairs(s.items) do if it.tbbKey then tbbN = tbbN + 1 end end
        end
        S.pageCount = pageN + tbbN
    end
    -- The page on screen replaces its pass count; on a selector page the
    -- selected entry's count, and the page sum follows.
    if S.passDone and module and page and not peekBuild then
        local r = S.rows[module] and S.rows[module][page]
        if selKey ~= nil then
            SetVariant(module, page, selKey, pageN, labels, S.onlyInA, spellN)
        elseif not (r and r.variants) then
            -- a selector page with no entry selected (Buff Manager without
            -- a chosen indicator) keeps the pass's entries
            SetPageRows(module, page, pageN, labels)
        end
    end
    if not peekBuild then PushCounts() end
    -- Only differences: applied after the marks of a new page are known, never
    -- on a write (a row would vanish under the control being dragged).
    if S.filterPending then
        S.filterPending = false
        if EllesmereUI.SetInlineRowFilter then
            EllesmereUI.SetInlineRowFilter(S.onlyDiff and RowShowsDiff or nil)
        end
    end
    UpdateBanner(false)
end

local function WalkNow()
    if not S.active then return end
    local ok, err = pcall(Walk)
    if not ok and err then
        geterrorhandler()(err)
        End()
    end
end

local walkQueued = false
RequestWalk = function()
    if not S.active or walkQueued then return end
    walkQueued = true
    C_Timer.After(0, function()
        walkQueued = false
        WalkNow()
    end)
end

-------------------------------------------------------------------------------
--  Take from B: B's value of a differing row written into A through the
--  row's own setter, as one undo step (a badge click, or the page dialog of
--  the strip's take button). B is never written. Every row is read into
--  accessors before the first write: a setter that rebuilds the page hands
--  its regions to other rows.
-------------------------------------------------------------------------------
do
    local DeepCopy = EllesmereUI.Lite.DeepCopy
    local KIND = { toggle = "toggle", checkbox = "toggle", slider = "slider",
        dropdown = "dropdown", colorpicker = "color" }
    local GREY_RGB = { 0.7, 0.7, 0.72 }

    -- A setting held by an override in A: the first line of the gold tip
    -- (any group, also another spec's or an inactive conditional's), traced
    -- for the one accessor (SpecOverrides_AccessorHeldTip); without that
    -- function the slot's own gold tip or live conditional overlay.
    local function FirstLine(tip)
        if type(tip) == "string" and tip ~= "" then return tip:match("^[^\n]+") or tip end
    end
    local function HeldBy(region, acc)
        local per = EllesmereUI.SpecOverrides_AccessorHeldTip
        -- Default Editing Mode writes the base values under the overrides,
        -- as a click by hand does there; the applied conditional's keys
        -- stay blocked, as for the hand
        if S.view then
            if not (per and acc) then return nil end
            local ok, _, cond = pcall(per, acc)
            return (ok and cond) and L("Conditional: set it in the group") or nil
        end
        if per then
            if not acc then return nil end
            local ok, tip = pcall(per, acc)
            return ok and FirstLine(tip) or nil
        end
        local tip = FirstLine(region._specOvTip)
        if tip then return tip end
        local ca = region._specOvCondActive
        if ca and ca:IsShown() then
            return (ca._label and ca._label:GetText()) or L("Overridden in this profile")
        end
    end

    -- Override lines: A's stored value of a key for the current spec, and
    -- why B's cannot go into A's group, or nil.
    local function OvNow(fk)
        local Layer = EllesmereUI.SpecOverrides_OverrideLayer
        local ok, l = false, nil
        if Layer then ok, l = pcall(Layer, fk:match("^([^" .. FS .. "]+)")) end
        if ok and type(l) == "table" then return l[fk] end
        return nil
    end
    local function SectionKey(region)
        local row = region._isOptionRow and region or region:GetParent()
        local hdr = row and row._sectionHeader
        return hdr and hdr._sectionName or nil
    end
    -- a border size key and its exact-size companion ("<key>Px") go together
    function Ov.Pair(fks)
        return #fks == 2 and fks[2] == fks[1] .. "Px"
    end
    local function OvReason(d, module, region)
        if #d.fks > 1 and not Ov.Pair(d.fks) then return L("Several keys: set it in the group") end
        local Why = EllesmereUI.SpecOverrides_ImportOverrideBlocked
        if not (Why and EllesmereUI.SpecOverrides_ImportOverride and LiveProfileOf(module or "")) then
            return L("Cannot be imported")
        end
        local ok, code, text = pcall(Why, d.fks[1], SectionKey(region))
        if not ok then return L("Cannot be imported") end
        if code == "nogroup" then return Lf("No override group for this spec in '%1$s'", S.aName or "?") end
        if code == "cond" then return L("Conditional: set it in the group") end
        if code then return text or L("Cannot be imported") end
        return nil
    end

    -- Why one difference cannot be taken, or nil.
    -- src: the slot's elements (EllesmereUI.CompareItems), or nil.
    local function Reason(d, acc, aRow, held, src)
        if d.item then
            if d.bData == nil then return Lf("Only in '%1$s'", S.aName or "?") end
            if not (src and type(src.put) == "function") then return L("This list cannot be imported yet") end
            if held then return held end
            if type(src.ready) == "function" then
                local ok, why = pcall(src.ready, d.key)
                if ok and type(why) == "string" then return L(why) end
            end
            return nil
        end
        if not acc then return L("Cannot be imported") end
        if acc.cmpNoImport then
            return L(type(acc.cmpNoImport) == "string" and acc.cmpNoImport or "Ids differ per profile: set it by hand")
        end
        if acc.cmpOrder and not acc.setValue then return L("Order cannot be imported yet") end
        if acc.cmpList and not acc.setValue then return L("This list cannot be imported yet") end
        if not acc.setValue then return L("Cannot be imported") end
        if held then return held end
        if d.bGone then return Lf("Only in '%1$s'", S.aName or "?") end
        local p = aRow[d.acc]
        -- a setting A only hides (its slot holds another element) imports on its own
        if aRow.off or not p or (p[1] == nil and not p.hid) then
            return Lf("Only in '%1$s'", S.bName or "?")
        end
        if acc.cmpGate and not (aRow.gate and aRow.gate[d.acc]) then return L("Not shown in this profile") end
        return nil
    end

    -- regions -> slots { title, frame, items }; item { part, a, b, reason }
    -- and, when takeable, its accessors and a copy of B's value (no table of
    -- B's copy reaches A).
    function Take.Snap(regions)
        local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
        local cfgs = {}
        for i = 1, #regions do cfgs[i] = EllesmereUI.CompareSlotCfg(regions[i]) end
        local tr = {}
        local aVals, bVals = ReadCfgs(cfgs, module, tr), nil
        -- Selector keys are ids counted per profile (BM indicators, PAB
        -- bars): the same key may name another entry in B. Its label under
        -- A and under B must match, else nothing on the page is imported.
        local PV = EllesmereUI.PageVariants
        local v = PV and module and page and PV(module, page)
        local key = v and v.currentKey
        local labA, labB = key ~= nil and v.label and v.label(key) or nil, nil
        local _, inB = UnderBKey(module, page, function()
            bVals = ReadCfgs(cfgs, module, tr)
            local vb = labA and PV(module, page)
            labB = vb and vb.label and vb.label(key) or nil
        end)
        local slots = {}
        if inB == false or not bVals then return slots end
        local root = ROOT_MODULES[module or ""] and L("Profile-wide settings cannot be imported") or nil
        -- byContent: a key made of the entry's content (Tracking Bars groups) pairs whatever the names
        if not root and labA and labA ~= labB and not (v.byContent and v.byContent(key)) then
            root = Lf("Another entry in '%1$s'", S.bName or "?")
        end
        for i = 1, #regions do
            local aRow, bRow = aVals[i], bVals[i]
            local diffs = RowDiffs(cfgs[i], aRow, bRow)
            if diffs then
                local slot = { title = RowTitle(cfgs[i]), frame = regions[i], items = {} }
                -- the row's element list, traced like an accessor (its getter)
                local itemsAcc = cfgs[i].cmpItems and { getValue = cfgs[i].cmpItems } or nil
                for _, d in ipairs(diffs) do
                    local acc = d.accRef
                    local it = { part = d.part, a = d.a, b = d.b, frame = regions[i],
                        aR = d.aR, aG = d.aG, aB = d.aB, bR = d.bR, bG = d.bG, bB = d.bB,
                        bCond = d.bCond, onlyA = d.only == "a" or nil }
                    local held = not d.ovr and not d.list and HeldBy(regions[i], d.item and itemsAcc or acc) or nil
                    -- a list: any of its differing boxes held
                    for _, j in ipairs(not d.ovr and d.list or {}) do
                        held = held or HeldBy(regions[i], Accessors(cfgs[i])[j])
                    end
                    it.held = held
                    local src = cfgs[i].cmpItemsSrc
                    if d.ovr then
                        it.ovr, it.basePart, it.fks, it.rm, it.aNone = true, d.basePart, d.fks, d.rm, d.aNone
                        -- A's base value (the card's Base line): what a removal leaves
                        local bs = d.baseOwn or d.base
                        if bs then it.baseA, it.baseR, it.baseG, it.baseB = bs.a, bs.aR, bs.aG, bs.aB end
                        it.reason = root or OvReason(d, module, regions[i])
                    else
                        it.reason = root or Reason(d, acc, aRow, held, src)
                    end
                    if d.ovr then
                        -- the override store only: B's stored value for the
                        -- current spec's group (nil removes A's)
                        if not it.reason then
                            local fk, px = d.fks[1], d.fks[2]
                            local raw = S.ovB and S.ovB[fk]
                            local cc = rawget(regions[i], "_captureCfg") or cfgs[i]
                            local meta = { slotLabel = tostring(cc.text or "?"), module = module, page = page,
                                section = SectionKey(regions[i]) }
                            it.raw, it.kind = DeepCopy(raw), "dropdown"
                            it.val = { n = px and 2 or 1, it.raw, px and S.ovB and S.ovB[px] or nil }
                            it.get = function() return OvNow(fk), px and OvNow(px) or nil end
                            it.set = function(v, pv)
                                meta.pair, meta.partnerRaw = px ~= nil, pv
                                EllesmereUI.SpecOverrides_ImportOverride(fk, v, meta)
                            end
                            if px and raw == nil then it.raw = S.ovB and S.ovB[px] end
                        end
                    elseif not it.reason and d.item then
                        -- an element: read back by its key, written by the slot's put
                        local list, key = cfgs[i].cmpItems, d.key
                        it.item, it.kind = true, "dropdown"
                        it.get = function()
                            local ok, l = pcall(list)
                            for _, e in ipairs(ok and type(l) == "table" and l or {}) do
                                if e.key == key then
                                    if e.copy ~= nil then return e.copy end
                                    return e.value
                                end
                            end
                            return nil
                        end
                        it.set = function(v) src.put(key, v) end
                        it.val = { n = 1, DeepCopy(d.bData) }
                        -- the row's own store outside the profile joins the step
                        local cc = rawget(regions[i], "_captureCfg")
                        it.deepFn = type(cc) == "table" and type(cc.undoDeep) == "function" and cc.undoDeep or nil
                    elseif not it.reason then
                        local p, v = bRow[d.acc], {}
                        v.n = p.n
                        for k = 1, p.n do v[k] = DeepCopy(p[k]) end
                        -- a list: B's state of each differing box ({ [index] = value })
                        if d.list then
                            v = { n = 1, {} }
                            for _, j in ipairs(d.list) do v[1][j] = DeepCopy(bRow[j][1]) end
                        end
                        it.val, it.get, it.set, it.acc = v, acc.getValue, acc.setValue, acc
                        -- what the row's own undo would cover, read before any write
                        local cc = rawget(regions[i], "_captureCfg")
                        local deep = acc.undoDeep or (type(cc) == "table" and cc.undoDeep)
                        it.deepFn = type(deep) == "function" and deep or nil
                        it.after = acc.undoAfter or (type(cc) == "table" and cc.undoAfter) or nil
                        it.reload = acc.undoReload or (type(cc) == "table" and cc.undoReload) or nil
                        -- cmpAsks: true, or function(bValue) for a row that asks on one edge only
                        local ca = acc.cmpAsks
                        if type(ca) == "function" then
                            local ok, r = pcall(ca, v[1])
                            ca = not ok or r
                        end
                        it.asks = ca and true or nil
                        -- a row the undo never records (SlotOf's noUndo rule)
                        local own = type(cc) == "table" and (cc.accessors and cc.accessors[1] or cc)
                        it.noUndo = (acc.noUndo or (own and own.noUndo) or rawget(regions[i], "_noUndo")) and true or nil
                        it.kind = KIND[acc.type] or "dropdown"
                        if it.kind == "slider" then it.fmt = acc.step
                        elseif it.kind == "dropdown" and type(acc.values) == "table" then it.fmt = acc.values end
                    end
                    slot.items[#slot.items + 1] = it
                end
                -- A gold slot where no setting traced as held (a trace that
                -- could not run): every setting stays blocked. The held one
                -- may be equal in both profiles, so every accessor is asked.
                local gold = not S.view and EllesmereUI.SpecOverrides_AccessorHeldTip and FirstLine(regions[i]._specOvTip)
                if gold then
                    local found = false
                    for _, a in ipairs(cfgs[i].accessors or { cfgs[i] }) do
                        if HeldBy(regions[i], a) then found = true; break end
                    end
                    if not found and itemsAcc and HeldBy(regions[i], itemsAcc) then found = true end
                    if not found then
                        for _, it in ipairs(slot.items) do
                            if not it.reason and not it.ovr then it.reason, it.val = gold, nil end
                        end
                    end
                end
                slots[#slots + 1] = slot
            end
        end
        return slots
    end

    local function PageSlots()
        local root, out = _G.EllesmereUIFrame, {}
        if root and root:IsShown() then CollectSlots(root, out, false) end
        return out
    end
    function Take.PageSnap()
        local slots = Take.Snap(PageSlots())
        for _, s in ipairs(Spells.PageSlots()) do slots[#slots + 1] = s end
        for _, s in ipairs(Spells.BarSlots()) do slots[#slots + 1] = s end
        return slots
    end

    -- A row that asks before it writes (cmpAsks: a confirmation popup) or
    -- that undo never records (noUndo) cannot share an undo step: with
    -- other settings to import it waits.
    -- The settings of one noUndo row go together (no step either way).
    local function MarkAsks(slots)
        local n, rowOf, oneRow = 0, nil, true
        for _, s in ipairs(slots) do
            for _, it in ipairs(s.items) do
                if not it.reason then
                    n = n + 1
                    if not it.noUndo or (rowOf and rowOf ~= s) then oneRow = false end
                    rowOf = s
                end
            end
        end
        if n < 2 then return slots end
        for _, s in ipairs(slots) do
            for _, it in ipairs(s.items) do
                if it.asks and not it.reason then
                    it.reason, it.waits = L("Asks first: import it on its own"), true
                elseif it.noUndo and not oneRow and not it.reason then
                    it.reason, it.waits = L("Cannot be undone: import it on its own"), true
                end
            end
        end
        return slots
    end

    -- The section a slot sits in (the page's section header), or its title.
    local function SectionOf(region)
        local row = region._isOptionRow and region or region:GetParent()
        local hdr = row and row._sectionHeader
        local name = hdr and (hdr._sectionNameLoc or (hdr._sectionName and L(hdr._sectionName)))
        return name
    end

    -- The importable rows by section, title and occurrence there (the notice
    -- counts the ones an import made importable; a row that only waits for
    -- an import of its own counts as importable).
    local function TakeableKeys(slots)
        local keys, seen = {}, {}
        for _, s in ipairs(slots) do
            local k = (SectionOf(s.frame) or "") .. "\31" .. s.title
            seen[k] = (seen[k] or 0) + 1
            for _, it in ipairs(s.items) do
                if not it.reason or it.waits then keys[k .. "\31" .. seen[k]] = true; break end
            end
        end
        return keys
    end

    -- Rows with at least one takeable setting.
    local function Takeable(slots)
        local n = 0
        for _, s in ipairs(slots) do
            for _, it in ipairs(s.items) do
                if not it.reason then n = n + 1; break end
            end
        end
        return n
    end

    -- Why nothing on the page can be taken right now, or nil. bars: the
    -- dialog, which still offers Tracking Bars only in B beside an entry in A only.
    local function Blocked(bars)
        if not (S.active and StillValid()) then return L("Compare has ended") end
        if S.peeking then return L("Not while peeking") end
        if InCombatLockdown() then return L("Not in combat") end
        if S.onlyInA and not (bars and #Spells.BarSlots() > 0) then return Lf("Only in '%1$s'", S.aName or "?") end
        return nil
    end

    local function Run(it)
        local ok, err = pcall(it.set, unpack(it.val, 1, it.val.n))
        if not ok then geterrorhandler()(err) end
    end

    -- A holds B's value: as the row compares it (an order only over the keys
    -- both hold, a slider by its shown step), an element by its data.
    local function Holds(it)
        local cur = Pack(pcall(it.get))
        if not cur then return false end
        if it.ovr then return SameDeep(cur[1], it.val[1]) and SameDeep(cur[2], it.val[2]) end
        if it.spell then return SamePacked(cur, it.val) end
        if it.acc then return not AccDiffers(it.acc, cur, it.val) end
        return SamePacked(cur, it.val) and cur[1] ~= nil
    end

    -- One undo step over several setters (the undo's own record): open
    -- keeps every item's value before, close after; undo and redo run the
    -- setters with one side's values (last item first for the old side),
    -- then the module's full refresh where it has one.
    local function ImportRecord(items, module)
        local function Read(it)
            local p = Pack(pcall(it.get))
            if p then for k = 1, p.n do p[k] = DeepCopy(p[k]) end end
            return p
        end
        local rec = {}
        function rec.new() return { mixed = true } end
        function rec.open(r)
            r.old = {}
            for i, it in ipairs(items) do r.old[i] = Read(it) end
        end
        function rec.close(r)
            r.new = {}
            local changed = false
            for i, it in ipairs(items) do
                r.new[i] = Read(it)
                if not (r.new[i] and r.old[i] and SamePacked(r.new[i], r.old[i])) then changed = true end
            end
            return changed
        end
        function rec.holds(r, side)
            local vals = r[side]
            if not vals then return false end
            for i, it in ipairs(items) do
                local cur = Pack(pcall(it.get))
                if not (cur and vals[i] and SamePacked(cur, vals[i])) then return false end
            end
            return true
        end
        function rec.apply(r, side)
            local vals = r[side]
            local n = #items
            for j = 1, n do
                local i = side == "old" and (n - j + 1) or j
                local v = vals and vals[i]
                if v then
                    local c = { n = v.n }
                    for k = 1, v.n do c[k] = DeepCopy(v[k]) end
                    local ok, err = pcall(items[i].set, unpack(c, 1, c.n))
                    if not ok then geterrorhandler()(err) end
                end
            end
            if EllesmereUI.RunModuleRefresh then EllesmereUI.RunModuleRefresh(module) end
            for _, it in ipairs(items) do
                if it.item then EllesmereUI:RefreshPage(true); break end
            end
        end
        return rec
    end
    local NO_ROOT = function() return nil end

    -- Writes items whose value in A still differs from B's. A single
    -- setting is a step of its own, as a click on its row (_UndoWrite);
    -- several are one step (ImportRecord), whatever module or store they
    -- write. The write is reported inside its step (_NotifySettingWrite:
    -- Compare recounts, the editing guide warns as for a click). Returns the
    -- rows that now hold B's value.
    -- The module profile and every store a row's own undo names outside it
    -- (undoDeep), as one root table for the import's step; nil without a
    -- module profile (the record stands in).
    local function ImportRoot(live, module)
        local root, seen = {}, {}
        for _, db in ipairs(Registry() or {}) do
            if db.folder == module and type(db.profile) == "table" then
                root[1], seen[db.profile] = db.profile, true
                break
            end
        end
        if not root[1] then return nil end
        -- CDM: Tracking Bars and per-spell settings live in A's spell store
        -- (BuildSpellCopy's path), not every row of it names undoDeep
        if module == "EllesmereUICooldownManager" then
            local sa = EllesmereUIDB and EllesmereUIDB.spellAssignments
            local bucket = type(sa) == "table" and type(sa.profiles) == "table" and sa.profiles[S.aName]
            local sp = type(bucket) == "table" and bucket.specProfiles
            if type(sp) == "table" and not seen[sp] then
                seen[sp] = true
                root[#root + 1] = sp
            end
        end
        for _, it in ipairs(live) do
            if it.deepFn then
                local ok, t = pcall(it.deepFn)
                if ok and type(t) == "table" and not seen[t] then
                    seen[t] = true
                    root[#root + 1] = t
                end
            end
        end
        return root
    end

    -- Writes items whose value in A still differs from B's. One plain
    -- setting: a step of its own, as a click on its row (_UndoWrite). More:
    -- one diff step over ImportRoot, as Apply to All records (undo writes
    -- back every key the setters changed, then runs the module refresh and
    -- the rows' own undoAfter); a setter that depends on another's state is
    -- run once more inside it. label (a page import): the step's name.
    -- Returns the rows now holding B's value, whether elements were written,
    -- and whether anything was written at all.
    local function Apply(items, frame, tag, label)
        local module = EllesmereUI:GetActiveModule()
        local live, elements, ovr = {}, false, {}
        for _, it in ipairs(items) do
            if not Holds(it) then
                -- override lines after the setters (a new entry's default is the new base)
                if it.ovr then ovr[#ovr + 1] = it else live[#live + 1] = it end
                if it.item then elements = true end
            end
        end
        for _, it in ipairs(ovr) do live[#live + 1] = it end
        if #live == 0 then return 0 end
        EllesmereUI._settingsChanged = true
        local Notify = EllesmereUI._NotifySettingWrite
        local one = #live == 1 and not elements and #ovr == 0 and type(live[1].val[1]) ~= "table" and not live[1].spell
        if one then
            local it = live[1]
            EllesmereUI._UndoWrite(it.frame, it.get, it.set, it.kind, it.fmt, function()
                Run(it)
                Notify(it.frame)
            end)
        else
            local root = ImportRoot(live, module)
            -- the override store joins the step (made first, so undo finds it)
            local prof = #ovr > 0 and root and EllesmereUI.GetActiveProfileData and EllesmereUI.GetActiveProfileData()
            if prof then
                prof.specOverrides = prof.specOverrides or {}
                root[#root + 1] = prof.specOverrides
            end
            local afters, seenAfter = {}, {}
            for _, it in ipairs(live) do
                if type(it.after) == "function" and not seenAfter[it.after] then
                    seenAfter[it.after] = true
                    afters[#afters + 1] = it.after
                end
            end
            -- A module without a full refresh (Bags, QoL, ...) repaints
            -- through each setter, run once with the value undo put back
            -- (not a row that asks for a reload).
            local function after()
                if not (EllesmereUI.RunModuleRefresh and EllesmereUI.RunModuleRefresh(module)) then
                    for _, it in ipairs(live) do
                        local p = not (it.item or it.reload or it.ovr) and Pack(pcall(it.get))
                        if p then
                            local ok, err = pcall(it.set, unpack(p, 1, p.n))
                            if not ok then geterrorhandler()(err) end
                        end
                    end
                end
                for _, f in ipairs(afters) do pcall(f) end
                if #ovr > 0 and EllesmereUI.SpecOverrides_StoreChanged then pcall(EllesmereUI.SpecOverrides_StoreChanged) end
            end
            -- an item's guard (a CDM bar's): false takes the step out of undo
            local function Root()
                for _, it in ipairs(live) do
                    if it.guard and not it.guard() then return nil end
                end
                return root
            end
            local u = EllesmereUI._UndoBegin(frame, nil, after, "diff", nil, nil,
                root and Root or NO_ROOT, ImportRecord(live, module))
            if u then
                u.labelTag = tag
                if label then u.label, u.section = label, nil end
            end
            for _, it in ipairs(live) do Run(it) end
            for _, it in ipairs(live) do
                if not Holds(it) then Run(it) end
            end
            -- counted before the clean-up, which may turn an id of B into its base
            for _, it in ipairs(live) do
                if it.settle then it.held = Holds(it); it.settle() end
            end
            -- A's first override entry: the panel shows the base from now on,
            -- so a hand edit after the import lands in the base, not in the spec
            if #ovr > 0 and not ViewActive() and EllesmereUI.SpecOverrides_ResumeDefaultView then
                pcall(EllesmereUI.SpecOverrides_ResumeDefaultView)
            end
            -- a new element shows only after its module and page are rebuilt
            if elements and EllesmereUI.RunModuleRefresh then EllesmereUI.RunModuleRefresh(module) end
            -- without a step (a noUndo row) this notice is the barrier
            Notify(frame)
            if u then EllesmereUI._UndoEnd(u) end
            -- a page refresh only re-reads the rows: the preview shows the new list now
            for _, it in ipairs(live) do
                local repaint = (it.list or it.settle) and PreviewRepaint(module)
                if repaint then pcall(repaint); break end
            end
        end
        local rows, n = {}, 0
        for _, it in ipairs(live) do
            if (it.held or Holds(it)) and not rows[it.frame] then
                rows[it.frame] = true
                n = n + 1
            end
        end
        return n, elements, true
    end

    -- The strip's note after a take: what was taken, and the rows a taken
    -- parent switch made takeable (before: takeable on the page before).
    local function Notice(taken, more)
        if not banner then return end
        local n = banner._takeNote
        if not n then
            n = EllesmereUI.MakePill(banner, 24)
            n:SetFill(CMP_R, CMP_G, CMP_B, 0.12)
            n._text = EllesmereUI.MakeFont(n._top, 12, nil, CMP_R, CMP_G, CMP_B, 1)
            n._text:SetPoint("LEFT", n, "LEFT", 10, 0)
            n._text:SetWordWrap(false)
            HoverTip(n, function() return n._full end)
            banner._takeNote = n
        end
        local function Compose(name)
            local t = taken > 0 and Lf("Imported values from '%1$s'", name) or L("Nothing could be imported")
            if more == 1 then t = t .. "  " .. L("1 more row can be imported now")
            elseif more > 1 then t = t .. "  " .. Lf("%1$d more rows can be imported now", more) end
            return t
        end
        n:ClearAllPoints()
        local obh = banner._onlyBHint
        local anchor = (obh and obh:IsShown()) and obh or banner._box
        -- Beside the strip when the whole text fits up to the window's edge
        -- (12 px margin), else above its right end, up to the page title: there
        -- B's name gives way first ("..."), then the text cuts itself; the tip
        -- shows it whole.
        local br, ar = banner:GetRight(), anchor:GetRight()
        local room = (br and ar) and (br - ar - 10 - 12 - 20) or math.huge
        local full = Compose(tostring(S.bName or "?"))
        local name, text = tostring(S.bName or "?"), full
        n._text:SetWidth(0)
        n._text:SetText(text)
        if (n._text:GetUnboundedStringWidth() or 0) <= room then
            n:SetPoint("LEFT", anchor, "RIGHT", 10, 0)
        else
            n:SetPoint("BOTTOMRIGHT", banner._box, "TOPRIGHT", 0, 6)
            local hdr = banner:GetParent()
            local title = hdr and hdr._title
            local l = title and title:GetRight() or banner:GetLeft()
            local r = banner._box:GetRight()
            room = (l and r) and (r - l - 20 - 20) or room
        end
        while taken > 0 and #name > 4 and (n._text:GetUnboundedStringWidth() or 0) > room do
            name = name:sub(1, -2):gsub("[\192-\255][\128-\191]*$", "")
            text = Compose(name .. "...")
            n._text:SetText(text)
        end
        local w = n._text:GetUnboundedStringWidth() or 0
        if w > room then
            w = math.max(room, 0)
            n._text:SetWidth(w)
            text = nil
        end
        n._full = text ~= full and full or nil
        n:EnableMouse(n._full ~= nil)
        n:SetPillWidth(w + 20)
        n:Show()
        n._gen = (n._gen or 0) + 1
        local gen = n._gen
        C_Timer.After(8, function() if n._gen == gen then n:Hide() end end)
    end
    Take.Notice = Notice

    -- quiet: the import only opened a row's own question (cmpAsks), whose
    -- answer writes later; no "nothing" note meanwhile.
    local function After(before, taken, rebuild, quiet)
        EllesmereUI:RefreshPage(rebuild and true or nil)
        C_Timer.After(0, function()
            if not S.active or quiet then return end
            local more = 0
            for k in pairs(TakeableKeys(Take.PageSnap())) do
                if not before[k] then more = more + 1 end
            end
            Notice(taken, more)
        end)
    end

    -- A badge click: every takeable difference of the slot, after a
    -- confirmation (a row that asks itself skips it); confirm reads again.
    -- pick(it, i): only the slot's settings it accepts (a card line's import)
    local function BadgeItems(region, pick)
        if Blocked() then return nil end
        local slots = region._cmpSpellKey ~= nil and Spells.Slots(region._cmpSpellBar, region._cmpSpellKey)
            or Take.Snap({ region })
        if pick and slots[1] then
            local keep = {}
            for i, it in ipairs(slots[1].items) do
                if pick(it, i) then keep[#keep + 1] = it end
            end
            slots[1].items = keep
        end
        slots = MarkAsks(slots)
        if not slots[1] or Takeable(slots) == 0 then return nil end
        local items = {}
        for _, it in ipairs(slots[1].items) do
            if not it.reason then items[#items + 1] = it end
        end
        return items, slots[1]
    end
    local function BadgeImport(region, title, pick)
        local items, slot = BadgeItems(region, pick)
        -- the region is a pool frame: it must still show the clicked row
        if not items or (title and slot.title ~= title) then return end
        local before = TakeableKeys(Take.PageSnap())
        local n, rebuild, wrote = Apply(items, region, Lf("Import from '%1$s'", ShortName(S.bName)))
        if wrote then After(before, n, rebuild, n == 0 and #items == 1 and items[1].asks) end
    end
    -- direct (the card's buttons, which show every value already): no
    -- confirmation, unless the import removes an override or cannot be undone.
    function Take.Badge(region, pick, direct)
        local items, slot = BadgeItems(region, pick)
        if not items then return end
        if #items == 1 and items[1].asks then return BadgeImport(region, nil, pick) end
        if direct then
            local warn = false
            for _, it in ipairs(items) do
                if it.noUndo or (it.ovr and it.raw == nil) then warn = true end
            end
            if not warn then return BadgeImport(region, slot.title, pick) end
        end
        -- The dialog's lines in small: "<setting>:  A -> B" for each, the
        -- override ones under a gold head, removals under a red one.
        local strip = function(s) return (tostring(s or ""):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")) end
        local function C255(c) return math.floor(c[1] * 255 + 0.5), math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5) end
        local function Hex(c) return string.format("|cff%02x%02x%02x", C255(c)) end
        -- a colour value's hex is written in its own colour (the popup's text
        -- cannot hold a framed swatch); one too dark to read on the popup keeps
        -- the line's colour
        local function Own(r, g, b, fallback)
            if not r or (0.299 * r + 0.587 * g + 0.114 * b) < 0.25 then return fallback end
            return Hex({ r, g, b })
        end
        local function Line(name, a, b, ac, bc, it)
            local ca = Own(it.aR, it.aG, it.aB, it.aHex)
            return strip(name) .. ":  " .. (ca and (ca .. strip(a) .. "|r") or strip(a)) .. "  |T" .. EllesmereUI.MEDIA_PATH
                .. "icons\\eui-arrow-long-right.png:11:11:0:-4:20:20:0:20:0:20:"
                .. string.format("%d:%d:%d", C255(ac)) .. "|t  " .. Own(it.bR, it.bG, it.bB, Hex(bc)) .. strip(b) .. "|r"
        end
        local G, gold, red, cmp = S.ovName or "?", Take.GOLD, Take.RED, { CMP_R, CMP_G, CMP_B }
        local base, ov, rm, noUndo = {}, {}, {}, false
        for _, it in ipairs(items) do
            if it.noUndo then noUndo = true end
            if not it.ovr then
                base[#base + 1] = Line(it.part, it.a, it.b, { 0.55, 0.55, 0.55 }, cmp, it)
            elseif it.raw == nil then
                -- as the dialog: the base value that applies then
                local known = it.baseA ~= nil
                rm[#rm + 1] = Line(it.basePart, it.a, known and it.baseA or L("Base value"),
                    { 0.55, 0.55, 0.55 }, { 1, 1, 1 }, { aR = it.aR, aG = it.aG, aB = it.aB, aHex = Hex(gold),
                        bR = known and it.baseR or nil, bG = it.baseG, bB = it.baseB })
                    .. (known and (" |cff8a8a91" .. L("(base)") .. "|r") or "")
            else
                ov[#ov + 1] = Line(it.basePart, it.a, it.b, gold, cmp, it)
            end
        end
        -- one block's lines, at most 8
        local function Join(t)
            local n = #t
            if n <= 8 then return table.concat(t, "\n") end
            return table.concat(t, "\n", 1, 8) .. "\n" .. Lf("and %1$d more", n - 8)
        end
        local parts = {}
        local rmOnly = #rm > 0 and #base == 0 and #ov == 0
        if #base > 0 then
            -- next to an override block the plain lines get a head of their own
            local head = (#ov > 0 or #rm > 0) and (Hex({ 0.7, 0.7, 0.72 }) .. L("Base value") .. "|r\n") or ""
            parts[#parts + 1] = head .. Join(base)
        end
        if #ov > 0 then
            parts[#parts + 1] = Hex(gold) .. Lf("Override '%1$s'", G) .. "|r\n" .. Join(ov)
            if #base == 0 and #rm == 0 then parts[#parts + 1] = L("Only the override changes, not the base value.") end
        end
        if rmOnly then
            parts[#parts + 1] = Join(rm) .. "\n" .. (#rm == 1
                and Lf("'%1$s' has no override for this setting. The base value applies again.", S.bName or "?")
                or Lf("'%1$s' has no override for these settings. The base values apply again.", S.bName or "?"))
        elseif #rm > 0 then
            parts[#parts + 1] = Hex(red) .. Lf("Remove from override '%1$s'", G) .. "|r\n" .. Join(rm)
        end
        if noUndo then parts[#parts + 1] = "|cffe0a140" .. L("This cannot be undone.") .. "|r" end
        local msg = table.concat(parts, "\n\n")
        EllesmereUI:ShowConfirmPopup({
            title = rmOnly and Lf("Remove from override '%1$s'", ShortName(G)) or Lf("Import from '%1$s'", ShortName(S.bName)),
            message = msg,
            confirmText = rmOnly and L("Remove") or L("Import"),
            cancelText = L("Cancel"),
            onConfirm = function() BadgeImport(region, slot.title, pick) end,
        })
    end

    -- The card's footer: the click's effect first, then each difference it
    -- leaves and why.
    -- noClick: the docked card, whose buttons say what a click imports
    -- locked: the card's locked lines (CardActs); with any, a lock line
    -- counts its settings instead of naming them (the lines show the names)
    function Take.Footer(region, noClick, locked)
        if not S.active then return nil end
        local why = Blocked()
        if why then return { { why, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3], lock = true } } end
        -- a spell's circle in the CDM preview: its slot, as its click reads it
        local spell = region._cmpSpellKey
        local s = MarkAsks(spell ~= nil and Spells.Slots(region._cmpSpellBar, spell) or Take.Snap({ region }))[1]
        -- a spell that changed place or is in one profile only: grey, the dialog row
        -- (the bar's spell list) that imports it
        local function Moved()
            local res = spell ~= nil and Spells.Bar(region._cmpSpellBar)
            local r = res and res[spell]
            local ls = r and (r.moved or r.onlyA or r.onlyB) and Spells.ListSlot(region._cmpSpellBar)
            if not ls then return nil end
            -- the default buff bar's list leaves a buff in place: no promise
            local line = r.moved and Lf("'%1$s' in the Import dialog sets this position", ls.title)
                or region._cmpSpellBar == "buffs" and Lf("See '%1$s' in the Import dialog", ls.title)
                or r.onlyB and Lf("'%1$s' in the Import dialog adds it to this bar", ls.title)
                or Lf("'%1$s' in the Import dialog removes it from this bar", ls.title)
            return { line, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3] }
        end
        if not s and spell ~= nil then
            local res = Spells.Bar(region._cmpSpellBar)
            local r = res and res[spell]
            return r and (r.movedOnly or r.onlyA or r.onlyB) and { Moved() } or nil
        end
        if not s then return nil end
        local out, seen, any = {}, {}, false
        -- Locks with one reason and one name prefix ("Spell Name Settings:")
        -- share a line: the prefix once, then the names (three and "and N
        -- more" past four). An element only in A: its card line says so.
        local groups, gList = {}, {}
        for _, it in ipairs(s.items) do
            if it.reason and not it.onlyA then
                local named = #s.items > 1 or it.part ~= s.title
                local pre, rest = it.part:match("^(.-): (.+)$")
                local gk = (named and "1" or "0") .. "\0" .. it.reason .. "\0" .. (pre or "")
                local g = groups[gk]
                if not g then
                    g = { reason = it.reason, pre = pre, named = named, names = {} }
                    groups[gk] = g
                    gList[#gList + 1] = g
                end
                g.names[#g.names + 1] = pre and rest or it.part
            elseif not it.reason then
                any = true
            end
        end
        for _, g in ipairs(gList) do
            local line = g.reason
            if g.named and locked and next(locked) ~= nil then
                local n = 0
                for _, g2 in ipairs(gList) do
                    if g2.named and g2.reason == g.reason then n = n + #g2.names end
                end
                line = n == 1 and Lf("1 setting: %1$s", g.reason) or Lf("%1$d settings: %2$s", n, g.reason)
            elseif g.named then
                local nm = g.names
                local list = #nm > 4 and Lf("%1$s and %2$d more", table.concat(nm, ", ", 1, 3), #nm - 3)
                    or table.concat(nm, ", ")
                if g.pre then list = Lf("%1$s: %2$s", g.pre, list) end
                line = Lf("%1$s: %2$s", list, g.reason)
            end
            if not seen[line] then
                seen[line] = true
                out[#out + 1] = { line, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3], lock = true }
            end
        end
        -- B's column from its applied conditional: an import sets the base
        for _, it in ipairs(s.items) do
            if it.bCond then
                local line = Lf("'%1$s' shows this from conditional '%2$s'", S.bName or "?", it.bCond)
                if not seen[line] then
                    seen[line] = true
                    out[#out + 1] = { line, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3] }
                end
            end
        end
        -- an override line A's group holds nothing for yet: the import adds it
        for _, it in ipairs(s.items) do
            if it.ovr and it.aNone and not it.reason then
                local line, g = Lf("Creates a new override in '%1$s'", S.ovName or "?"), Take.GOLD
                if not seen[line] then
                    seen[line] = true
                    out[#out + 1] = { line, g[1], g[2], g[3] }
                end
            end
        end
        if any and not noClick then
            table.insert(out, 1, { Lf("Click to import '%1$s''s value", S.bName or "?"), CMP_R, CMP_G, CMP_B })
        end
        out[#out + 1] = Moved()
        return out
    end

    -- A docked card's imports (ShowCard's acts): a button per line that can
    -- be imported on its own, "Import all" when more than one goes together.
    -- acts.locked[i]: the reason of a line that cannot be imported
    function Take.CardActs(region, diffs, hit)
        if Blocked() then return nil end
        local spell = region._cmpSpellKey
        local slot = (spell ~= nil and Spells.Slots(region._cmpSpellBar, spell) or Take.Snap({ region }))[1]
        if not slot then return nil end
        local acts, n = { take = {}, dock = region, hit = hit }, 0
        -- a line with a reason (not one only A has): grey, a lock at its end
        acts.locked = {}
        for i, d in ipairs(diffs) do
            local it = slot.items[i]
            if it and it.part == d.part and not it.reason then
                n = n + 1
                acts.take[i] = function()
                    Take.Badge(region, function(_, k) return k == i end, true)
                end
            elseif it and it.part == d.part and it.reason and not it.onlyA then
                acts.locked[i] = it.reason
            end
        end
        if n == 0 then return acts end
        -- removing one of A's overrides stays out of Import all (the dialog
        -- never ticks it either); its line keeps its own button
        local function Keep(it) return not (it.ovr and (it.rm or (not it.reason and it.raw == nil))) end
        local together = 0
        for k, it in ipairs(MarkAsks({ slot })[1].items) do
            if not it.reason and Keep(it) then together = together + 1 end
        end
        if together > 1 then
            acts.all, acts.allN = function() Take.Badge(region, Keep, true) end, together
        end
        return acts
    end

    -- After a walk: a marked slot none of whose settings can be imported
    -- gets a dashed edge.
    function Take.MarkDashes(regions)
        -- open: true, or "ov" when every line that can be imported is an override line
        local open = {}
        -- kept by row title (and its occurrence) for Hold to Peek's build,
        -- which cannot read what A can import (Take.PeekDashes)
        local kinds, seen = {}, {}
        Take.peekKinds = kinds
        for _, s in ipairs(Take.Snap(regions)) do
            for _, it in ipairs(s.items) do
                if not it.reason then
                    if it.ovr and open[s.frame] ~= true then open[s.frame] = "ov" else open[s.frame] = true end
                end
            end
        end
        for _, r in ipairs(regions) do
            local m = r._euiCmpMark
            if m and m._setDashed then
                m._setDashed(not open[r], open[r] == "ov")
                local t = tostring(m._title)
                seen[t] = (seen[t] or 0) + 1
                kinds[t .. "\31" .. seen[t]] = { not open[r], open[r] == "ov" }
            end
        end
    end
    -- Hold to Peek: B's build of the page takes each row's look from A's
    -- walk before it (a row only B has keeps the compare colour)
    function Take.PeekDashes(regions)
        local kinds, seen = Take.peekKinds or {}, {}
        for _, r in ipairs(regions) do
            local m = r._euiCmpMark
            if m and m._setDashed then
                local t = tostring(m._title)
                seen[t] = (seen[t] or 0) + 1
                local k = kinds[t .. "\31" .. seen[t]]
                m._setDashed(k and k[1] or false, k and k[2] or nil)
            end
        end
    end

    ---------------------------------------------------------------------------
    --  The page dialog: every difference of the page by section, one line
    --  each (box, setting, A's value -> B's value); a setting that cannot be
    --  imported is faded, without a box, its reason in a tag. Confirm reads
    --  the page again and imports the ticked settings that still differ, as
    --  one undo step.
    ---------------------------------------------------------------------------
    local dlg
    -- DLG_W, LIST_W, the columns and the value widths follow each open (Take.DlgCols)
    local DLG_W, ROW_H, HEAD_H, PAD = 640, 24, 22, 16
    local LIST_W = DLG_W - 2 * PAD
    local COL_A, COL_ARROW, COL_B = 440, 448, 468   -- x of A's value end, the arrow's left, B's value
    local SW = 10   -- swatch size
    Take.VAL_A, Take.VAL_B = 144, 144   -- widest value cell of A and of B (swatch included)
    Take.IND = 8   -- a line's indent under its shared prefix
    Take.GUTTER = 14   -- kept clear right of the values: the scrollbar (4 wide, 2 in) and air
    local WARN = { 0.88, 0.63, 0.25 }
    Take.DLG_TEXT_W = LIST_W - 2 * 125 - 10 - 16   -- the footer's text, left of Cancel and Import
    Take.GOLD = EllesmereUI._SPECOV_GOLD or { 0.78, 0.65, 0.35 }
    Take.RED = EllesmereUI.STRIKE_TEXT or { 0.90, 0.33, 0.29 }   -- what an import removes
    local esc = function(s) return (tostring(s or ""):gsub("|", "||")) end
    local plain = function(s) return (tostring(s or ""):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")) end

    -- Ticked rows are found again by title, setting and occurrence.
    local function Key(s, it, seen)
        local k = s.title .. "\31" .. it.part
        seen[k] = (seen[k] or 0) + 1
        return k .. "\31" .. seen[k]
    end

    -- A profile name as on the strip (ProfilePill): a 2px stroke left of
    -- it, A's in the accent, B's (and B's text) in the compare colour;
    -- SetPill names it, cut to maxW (full name on hover).
    function Take.Pill(parent, isB, h, size)
        local p = ProfilePill(parent, isB)
        PP.Height(p, h)
        local path, _, flags = p._text:GetFont()
        if path then p._text:SetFont(path, size, flags or "") end
        return p
    end
    function Take.SetPill(p, name, maxW)
        p._name = name or "?"
        p._text:SetWidth(0)
        p._text:SetText(esc(p._name))
        local w = math.min(p._text:GetStringWidth() or 0, maxW)
        p._text:SetWidth(w)
        PP.Width(p, w + 8)
        local r, g, b = AccentRGB()
        p._stroke:SetColorTexture(p._isB and CMP_R or r, p._isB and CMP_G or g, p._isB and CMP_B or b, 1)
        if p._isB then p._text:SetTextColor(CMP_R, CMP_G, CMP_B, 1) else p._text:SetTextColor(1, 1, 1, 1) end
    end

    local function UpdateCount()
        local n = 0
        for _ in pairs(dlg._ticked) do n = n + 1 end
        dlg._import._lbl:SetText(Lf("Import %1$d", n))
        dlg._import:SetAlpha(n > 0 and 1 or 0.3)
        dlg._import:EnableMouse(n > 0)
        -- the head box: ticked when every line is (removals too), empty when
        -- none is, else a dash (some ticked)
        local all, none, any = true, true, false
        for _, ln in ipairs(dlg._lines) do
            if ln:IsShown() and ln._key then
                any = true
                if dlg._ticked[ln._key] then none = false else all = false end
            end
        end
        dlg._allApply(any and all, false)
        dlg._allDash:SetShown(any and not all and not none)
        dlg._allBtn:SetShown(any)
        -- the usual footer names how many ticked lines go into the override
        -- and how many overrides go
        if dlg._msgStd then
            local nOv, nRm = 0, 0
            for k in pairs(dlg._ticked) do
                if dlg._ovKeys[k] then nOv = nOv + 1 elseif dlg._rmKeys[k] then nRm = nRm + 1 end
            end
            dlg._msg:SetText(Take.FootText(nOv, nRm))
        end
    end
    function Take.FootText(nOv, nRm)
        local function Hex(c) return string.format("|cff%02x%02x%02x", math.floor(c[1] * 255 + 0.5),
            math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5)) end
        local G = S.ovName or "?"
        local m = L("The ticked settings are imported as one undo step.")
        if nOv > 0 then
            local nm = Hex(Take.GOLD) .. G .. "|r"
            m = m .. "\n" .. (nOv == 1 and Lf("1 of them is written to override '%1$s'.", nm)
                or Lf("%1$d of them are written to override '%2$s'.", nOv, nm))
        end
        if nRm > 0 then
            m = m .. "\n" .. Hex(Take.RED) .. (nRm == 1 and Lf("1 override value is removed from '%1$s'.", G)
                or Lf("%1$d override values are removed from '%2$s'.", nRm, G)) .. "|r"
        end
        return m
    end

    -- A value cell: its text and, for a colour, a swatch before it; returns
    -- the cell's width.
    local function ValueCell(ln, key, x, right, text, r, g, b, tr, tg, tb, tail)
        local fs, sw = ln[key], ln[key .. "Sw"]
        fs:ClearAllPoints()
        sw:ClearAllPoints()
        fs:SetText(esc(text) .. (tail or ""))
        fs:SetTextColor(tr, tg, tb, 1)
        local swW = r and (SW + 4) or 0
        local w = math.max(0, math.min(fs:GetStringWidth() or 0, (right and Take.VAL_A or Take.VAL_B) - swW))
        -- a few px of slack: a measured width can come out short of the drawn text
        fs:SetWidth(w + 4)
        if right then
            fs:SetPoint("RIGHT", ln, "LEFT", x, 0)
            if r then sw:SetPoint("RIGHT", ln, "LEFT", x - w - 4, 0) end
        else
            if r then sw:SetPoint("LEFT", ln, "LEFT", x, 0) end
            fs:SetPoint("LEFT", ln, "LEFT", x + swW, 0)
        end
        if r then sw._fill:SetColorTexture(r, g, b, 1) end
        sw:SetShown(r ~= nil)
        return w + swW
    end

    local function Line(i)
        local ln = dlg._lines[i]
        if ln then return ln end
        ln = CreateFrame("Button", nil, dlg._list)
        PP.Size(ln, LIST_W, ROW_H)
        local box, _, brd, apply = EllesmereUI.BuildCheckboxControl(ln, ln:GetFrameLevel() + 1)
        PP.Point(box, "LEFT", ln, "LEFT", 4, 0)
        -- an empty box keeps a light outline (it reads as tickable on the
        -- tinted blocks too), the accent green while hovered
        ln._box = box
        ln._apply = function(on, hov)
            apply(on, hov)
            if not on and brd and brd.SetColor then
                if hov then
                    local eg = EllesmereUI.ELLESMERE_GREEN or { r = 1, g = 1, b = 1 }
                    brd:SetColor(eg.r, eg.g, eg.b, 0.9)
                else
                    brd:SetColor(1, 1, 1, 0.35)
                end
            end
        end
        local name = EllesmereUI.MakeFont(ln, 13, nil, 1, 1, 1, 0.9)
        name:SetJustifyH("LEFT")
        name:SetWordWrap(false)
        name:SetPoint("LEFT", ln, "LEFT", 30, 0)
        ln._name = name
        for _, k in ipairs({ "_a", "_b" }) do
            local fs = EllesmereUI.MakeFont(ln, 13, nil, 1, 1, 1, 1)
            fs:SetWordWrap(false)
            fs:SetJustifyH(k == "_a" and "RIGHT" or "LEFT")
            ln[k] = fs
            local s = Take.Swatch(ln, SW)
            local sw = s.brd
            sw._fill = s.fill
            ln[k .. "Sw"] = sw
        end
        local arrow = ln:CreateTexture(nil, "ARTWORK")
        PP.Size(arrow, 12, 12)
        arrow:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-arrow-long-right.png")
        ln._arrow = arrow
        -- the reason tag: warn-coloured text in a thin frame after the name
        local tag = CreateFrame("Frame", nil, ln)
        local tagText = EllesmereUI.MakeFont(tag, 11, nil, WARN[1], WARN[2], WARN[3], 1)
        tagText:SetPoint("LEFT", tag, "LEFT", 5, 0)
        tagText:SetWordWrap(false)
        if EllesmereUI.PP and EllesmereUI.PP.CreateBorder then
            EllesmereUI.PP.CreateBorder(tag, WARN[1], WARN[2], WARN[3], 0.8, 1)
        end
        tag._text = tagText
        ln._tag = tag
        local sep = ln:CreateTexture(nil, "ARTWORK")
        sep:SetColorTexture(1, 1, 1, 0.06)
        PP.Point(sep, "BOTTOMLEFT", ln, "BOTTOMLEFT", 0, 0)
        PP.Size(sep, LIST_W, 1)
        ln._sep = sep
        local head = EllesmereUI.MakeFont(ln, 11, nil, CMP_R, CMP_G, CMP_B, 1)
        head:SetPoint("BOTTOMLEFT", ln, "BOTTOMLEFT", 4, 3)
        ln._head = head
        local headR = EllesmereUI.MakeFont(ln, 11, nil, 0.6, 0.63, 0.65, 1)
        headR:SetPoint("BOTTOMRIGHT", ln, "BOTTOMRIGHT", -6, 4)
        headR:SetWordWrap(false)
        ln._headR = headR
        -- (i) after a head: its note on hover (the removal block's)
        local info = CreateFrame("Frame", nil, ln)
        PP.Size(info, 12, 12)
        info:SetPoint("LEFT", head, "RIGHT", 6, 0)
        local ico = info:CreateTexture(nil, "ARTWORK")
        ico:SetAllPoints()
        ico:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-info.png")
        ico:SetVertexColor(0.55, 0.57, 0.58)
        HoverTip(info, function() return ln._infoTip or "", ln._infoFoot end)
        info:Hide()
        ln._info = info
        ln:SetScript("OnClick", function(self)
            if not self._key then return end
            local on = not dlg._ticked[self._key]
            dlg._ticked[self._key] = on or nil
            self._apply(on, true)
            -- a bar and its line for other specs: that one brings the bar along
            local bar, pair = self._bar, self._withBar or self._bar
            if pair and on == (bar == nil) then
                for _, o in ipairs(dlg._lines) do
                    if o ~= self and o:IsShown() and o._key and (o._bar == pair or o._withBar == pair) then
                        dlg._ticked[o._key] = on or nil
                        o._apply(on, false)
                    end
                end
            end
            UpdateCount()
        end)
        ln:SetScript("OnEnter", function(self)
            if self._key then self._apply(dlg._ticked[self._key] and true or false, true) end
            if self._tip and EllesmereUI.ShowWidgetTooltip then EllesmereUI.ShowWidgetTooltip(self, self._tip, { justify = "LEFT", footer = self._tipFoot }) end
        end)
        ln:SetScript("OnLeave", function(self)
            if self._key then self._apply(dlg._ticked[self._key] and true or false, false) end
            if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
        end)
        dlg._lines[i] = ln
        return ln
    end

    -- A line as a head (text) or a setting (it); nothing else shows. kind:
    -- nil (base settings), "ov" (into A's override), "rm" (removes one of
    -- A's overrides); a head: "ov"/"rm" for a block's own head (right: its
    -- note, tip: a longer one behind (i)), "sub" for a section inside a block,
    -- "pre" for a prefix its lines share (short: a line's name without it).
    local function Dress(ln, y, h, text, it, key, kind, right, tip, foot, short)
        ln:ClearAllPoints()
        PP.Point(ln, "TOPLEFT", dlg._list, "TOPLEFT", 0, -y)
        PP.Height(ln, h)
        ln:SetAlpha(1)
        ln._key, ln._why, ln._tip = nil, nil, nil
        ln._bar, ln._withBar = it and it.tbbKey, it and it.withBar
        local isHead, gold = it == nil, Take.GOLD
        ln._head:SetShown(isHead)
        ln._headR:SetShown(isHead and right ~= nil)
        ln._info:Hide()
        ln._rm = kind == "rm"
        ln._sep:SetShown(not isHead)
        for _, f in ipairs({ ln._name, ln._a, ln._b, ln._arrow }) do f:SetShown(not isHead) end
        ln._box:Hide()
        ln._tag:Hide()
        ln._aSw:Hide(); ln._bSw:Hide()
        if isHead then
            local c = kind == "ov" and gold or kind == "rm" and Take.RED or { 0.54, 0.54, 0.57 }
            ln._head:SetTextColor(c[1], c[2], c[3], 1)
            ln._head:SetText(kind == "pre" and esc(text) or string.upper(esc(text)))
            ln._head:ClearAllPoints()
            ln._head:SetPoint("BOTTOMLEFT", ln, "BOTTOMLEFT", kind == "pre" and 30 or 4, 3)
            -- a note of several lines (a spell list's moves) keeps its first
            -- on the head, the others behind the (i)
            local first, rest
            if right then first, rest = right:match("^([^\n]*)\n(.*)$") end
            if first then
                tip = tip and (tip .. "\n\n" .. rest) or rest
                right = first
            end
            ln._headR:SetText(esc(right))
            -- the note never runs into the head (cut, whole on the (i) or the row's tip)
            ln._headR:SetWidth(0)
            local hw = (ln._head:GetStringWidth() or 0) + (tip and 18 or 0) + 24
            ln._headR:SetWidth(math.max(40, math.min(ln._headR:GetStringWidth() or 0, LIST_W - 16 - hw)))
            ln._infoTip, ln._infoFoot = tip, foot
            ln._headR:SetShown(right ~= nil)
            ln._info:SetShown(tip ~= nil)
            ln:EnableMouse(false)
            ln:Show()
            return
        end
        local aW = ValueCell(ln, "_a", COL_A, true, it.a, it.aR, it.aG, it.aB, 1, 1, 1)
        if kind == "rm" and it.baseA ~= nil then
            -- the value A keeps once its override goes: its base value
            ValueCell(ln, "_b", COL_B, false, it.baseA, it.baseR, it.baseG, it.baseB, 1, 1, 1,
                " |cff8a8a91" .. esc(L("(base)")) .. "|r")
        elseif kind == "rm" then
            ValueCell(ln, "_b", COL_B, false, L("Base value"), nil, nil, nil, 1, 1, 1)
        else
            ValueCell(ln, "_b", COL_B, false, it.b, it.bR, it.bG, it.bB, CMP_R, CMP_G, CMP_B)
        end
        -- in a block the block names the override; the tooltip keeps it
        ln._name:SetText(esc(short or kind and it.basePart or it.part))
        ln._name:SetTextColor(1, 1, 1, 0.9)
        local nx = 30 + (short and Take.IND or 0)
        ln._name:ClearAllPoints()
        ln._name:SetPoint("LEFT", ln, "LEFT", nx, 0)
        ln._arrow:SetVertexColor(1, 1, 1, 0.55)
        -- placed on each dress: the columns move with every open's widths
        ln._arrow:ClearAllPoints()
        ln._arrow:SetPoint("LEFT", ln, "LEFT", COL_ARROW, 0)
        -- the full name in the tooltip (a long one is cut on the line)
        ln._tip, ln._tipFoot = plain(it.part), nil
        -- the name ends 16 before A's value; a blocked line keeps 30 px of
        -- its reason tag (+ 8 gap) clear of it
        local room0 = COL_A - aW - 16 - nx
        local nameW = math.max(0, math.min(ln._name:GetStringWidth() or 0, room0 - (it.reason and 38 or 0)))
        if it.reason then
            local why = plain(it.reason)
            ln._why = why
            ln._tipFoot = why
            ln._tag._text:SetText(esc(why))
            local room = room0 - nameW - 8
            local tw = math.max(30, math.min((ln._tag._text:GetStringWidth() or 0) + 10, room))
            ln._tag._text:SetWidth(tw - 10)
            PP.Size(ln._tag, tw, 16)
            ln._tag:ClearAllPoints()
            PP.Point(ln._tag, "LEFT", ln, "LEFT", nx + nameW + 8, 0)
            ln._tag:Show()
            ln:SetAlpha(0.45)
            ln:EnableMouse(true)
        else
            ln._key = key
            ln._box:Show()
            ln._apply(dlg._ticked[key] and true or false, false)
            ln:EnableMouse(true)
        end
        ln._name:SetWidth(math.max(1, math.min(nameW + 4, room0 - (it.reason and 38 or 0))))
        ln:Show()
    end

    -- The settings window as the player sees it: its click area (the main
    -- frame also holds the backdrop's shadow margin, 1500 x 1154 against
    -- 1300 x 946 seen).
    function Take.DlgWindow()
        return EllesmereUI._clickArea or EllesmereUI._mainFrame
    end

    -- The columns follow this open's widest name (its reason tag included)
    -- and widest values: the dialog is as wide as they need, at least 640,
    -- at most the settings window less 80; short of room the names give
    -- first (down to 40 %), then the values. GUTTER stays clear on the
    -- right for the scrollbar. entries: { it, kind, short } as OpenDialog lists them.
    function Take.DlgCols(entries, heads)
        -- measured at the scale the dialog shows at (a font measures
        -- differently at another one: names came out a few px short)
        Take.DlgScale()
        local m, mt = dlg._meas, dlg._measTag
        local function Wd(fs, s)
            fs:SetText(esc(s))
            return fs:GetStringWidth() or 0
        end
        local nameMax, aMax, bMax = 0, 0, 0
        for _, e in ipairs(entries) do
            local it, kind = e.it, e.kind
            local nw = Wd(m, e.short or kind and it.basePart or it.part) + (e.short and Take.IND or 0)
            if it.reason then nw = nw + 8 + math.min(Wd(mt, plain(it.reason)) + 10, 220) end
            nameMax = math.max(nameMax, nw)
            aMax = math.max(aMax, Wd(m, it.a) + (it.aR and SW + 4 or 0))
            local bt, bsw = it.b, it.bR
            if kind == "rm" then
                bt = it.baseA ~= nil and (tostring(it.baseA) .. " " .. L("(base)")) or L("Base value")
                bsw = it.baseA ~= nil and it.baseR or nil
            end
            bMax = math.max(bMax, Wd(m, bt) + (bsw and SW + 4 or 0))
        end
        -- a head and its note on one line: "REMOVE FROM OVERRIDE 'X'" (i) ... "Not in 'B'"
        local headNeed = 0
        for _, h in ipairs(heads or {}) do
            local w = 4 + Wd(mt, string.upper(h[1] or "")) + 18 + 24 + Wd(mt, h[2] or "") + 6 + 10
            if w > headNeed then headNeed = w end
        end
        m:SetText(""); mt:SetText("")
        aMax, bMax = math.min(math.ceil(aMax) + 1, 240), math.min(math.ceil(bMax) + 1, 240)
        nameMax = math.ceil(nameMax) + 1
        local G = Take.GUTTER
        -- box and gap, 16 before A's value, the arrow (28 from A's end to B), the gutter
        local fixed = 30 + 16 + 28 + G
        local win = Take.DlgWindow()
        local ww = win and win.GetWidth and win:GetWidth()
        local maxList = ((type(ww) == "number" and ww > 0) and ww - 80 or 900) - 2 * PAD
        local minList = math.min(640 - 2 * PAD, maxList)
        local over = fixed + nameMax + aMax + bMax - maxList
        if over > 0 then
            local cut = math.min(over, math.max(0, nameMax - math.max(120, nameMax * 0.4)))
            nameMax, over = nameMax - cut, over - cut
        end
        if over > 0 then
            local vcut = math.min(over, math.max(0, aMax + bMax - 160))
            local sum = aMax + bMax
            if sum > 0 then aMax, bMax = aMax - vcut * aMax / sum, bMax - vcut * bMax / sum end
            over = over - vcut
        end
        if over > 0 then nameMax = math.max(40, nameMax - over) end
        LIST_W = math.floor(math.max(minList, math.min(maxList, math.max(headNeed, fixed + nameMax + aMax + bMax))))
        DLG_W = LIST_W + 2 * PAD
        Take.VAL_A, Take.VAL_B = aMax, bMax
        -- B's column keeps room for its head pill (up to 110); spare width
        -- goes to the names, the values stay right
        COL_B = LIST_W - G - math.max(bMax, 110)
        COL_A, COL_ARROW = COL_B - 28, COL_B - 20
        Take.DLG_TEXT_W = LIST_W - 2 * 125 - 10 - 16
    end

    -- The dialog's height follows its list (listH): head 88, the list, 16 to
    -- the footer, the footer (its text next to the buttons, room kept for its
    -- longest text so ticking never moves it); at least 260, at most the
    -- settings window less 80 (and 70 % of the screen), past that the list
    -- scrolls and its lines end before the scrollbar. It runs at the
    -- settings window's scale; its width comes from Take.DlgCols.
    -- The settings window's scale; the dialog centred on the window (a
    -- scaled window no longer sits at the screen's centre).
    function Take.DlgScale()
        local f, win = dlg, Take.DlgWindow()
        local pes = f:GetParent() and f:GetParent():GetEffectiveScale()
        if not (win and win.GetEffectiveScale and pes and pes > 0) then return end
        local k = win:GetEffectiveScale() / pes
        if k > 0 then f:SetScale(k) end
        if win.IsShown and win:IsShown() then
            f:ClearAllPoints()
            f:SetPoint("CENTER", win, "CENTER", 0, 0)
        end
    end
    function Take.DlgLayout(listH)
        local f = dlg
        local win = Take.DlgWindow()
        Take.DlgScale()
        local winH
        if win and win.GetEffectiveScale then
            local wh = win:GetHeight()
            if type(wh) == "number" and wh > 0 then winH = wh * win:GetEffectiveScale() / f:GetEffectiveScale() - 80 end
        end
        local nOv, nRm = 0, 0
        for _ in pairs(f._ovKeys) do nOv = nOv + 1 end
        for _ in pairs(f._rmKeys) do nRm = nRm + 1 end
        f._msg:SetWidth(Take.DLG_TEXT_W)
        f._note:SetWidth(Take.DLG_TEXT_W)
        local keep = f._msg:GetText()
        if f._msgStd then f._msg:SetText(Take.FootText(nOv, nRm)) end
        local textH = f._msg:GetStringHeight() or 14
        f._msg:SetText(keep or "")
        local nt = f._note:GetText()
        if nt and nt ~= "" then textH = textH + 4 + (f._note:GetStringHeight() or 14) end
        local footH = math.max(27, textH) + 26
        local es, ues = f:GetEffectiveScale(), UIParent:GetEffectiveScale()
        local maxH = (es and es > 0) and UIParent:GetHeight() * ues / es * 0.7 or 600
        if winH and winH < maxH then maxH = winH end
        -- 2 spare when it fits: pixel snapping at the dialog's own scale left the
        -- list a fraction taller than its view, a scrollbar showed over the blocks
        local need = 88 + listH + 16 + footH
        local h = math.max(260, need <= maxH and need + 2 or maxH)
        PP.Size(f, DLG_W, h)
        if f._brd and f._brd.Fit then f._brd:Fit() end
        -- the widths of this open
        PP.Size(f._hr, DLG_W, 1)
        PP.Size(f._footRule, DLG_W, 1)
        PP.Size(f._cols, LIST_W, 24)
        PP.Size(f._hr2, LIST_W, 1)
        f._sub:SetWidth(LIST_W)
        f._colA:ClearAllPoints()
        f._colA:SetPoint("RIGHT", f._cols, "LEFT", COL_A, 0)
        f._colB:ClearAllPoints()
        f._colB:SetPoint("LEFT", f._cols, "LEFT", COL_B - 8, 0)
        -- scrolling: lines, rules and blocks end before the scrollbar
        local rowW = LIST_W - ((need > h) and 10 or 0)
        PP.Width(f._list, rowW)
        for _, ln in ipairs(f._lines) do
            if ln:IsShown() then PP.Width(ln, rowW); PP.Width(ln._sep, rowW) end
        end
        for _, box in pairs(f._boxes) do
            if box:IsShown() then PP.Width(box, rowW); if box._brd and box._brd.Fit then box._brd:Fit() end end
        end
        f._footRule:ClearAllPoints()
        PP.Point(f._footRule, "BOTTOMLEFT", f, "BOTTOMLEFT", 0, footH)
        f._msg:ClearAllPoints()
        PP.Point(f._msg, "TOPLEFT", f, "BOTTOMLEFT", PAD, footH - 13 - math.max(0, (27 - textH) / 2))
        f._sf:ClearAllPoints()
        PP.Point(f._sf, "TOPLEFT", f, "TOPLEFT", PAD, -88)
        PP.Point(f._sf, "BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, footH + 16)
        -- the client keeps the scroll range from the last layout: after a
        -- new scale or size SetVerticalScroll stopped short of the list's end
        if f._sf.UpdateScrollChildRect then f._sf:UpdateScrollChildRect() end
        if f._thumb then f._thumb() end
    end

    local function BuildDialog()
        local Close
        local dimmer, f = EllesmereUI.BuildPopupShell("EUIProfileCompareImport", {
            w = DLG_W, h = 500,
            onEscape = function() Close() end,
            onDimmerDown = function() Close() end,
        })
        dimmer:Hide()
        Close = function() dimmer:Hide() end
        f._dimmer, f._close = dimmer, Close
        -- "Import from [B] into [A]": the names as pills in their colours
        local t1 = EllesmereUI.MakeFont(f, 15, "", 1, 1, 1)
        PP.Point(t1, "TOPLEFT", f, "TOPLEFT", PAD, -17)
        t1:SetText(L("Import from"))
        f._pillB = Take.Pill(f, true, 22, 14)
        f._pillB:SetPoint("LEFT", t1, "RIGHT", 8, 0)
        local t2 = EllesmereUI.MakeFont(f, 15, "", 1, 1, 1)
        t2:SetPoint("LEFT", f._pillB, "RIGHT", 8, 0)
        t2:SetText(L("into"))
        f._pillA = Take.Pill(f, false, 22, 14)
        f._pillA:SetPoint("LEFT", t2, "RIGHT", 8, 0)
        local sub = EllesmereUI.MakeFont(f, 12, nil, 0.54, 0.54, 0.57, 1)
        PP.Point(sub, "TOPLEFT", f, "TOPLEFT", PAD, -40)
        sub:SetJustifyH("LEFT")
        sub:SetWordWrap(false)
        sub:SetWidth(LIST_W)
        f._sub = sub
        local hr = f:CreateTexture(nil, "ARTWORK")
        hr:SetColorTexture(1, 1, 1, 0.1)
        PP.Point(hr, "TOPLEFT", f, "TOPLEFT", 0, -58)
        PP.Size(hr, DLG_W, 1)
        -- column heads over the list: the setting, A's value, B's value
        local cols = CreateFrame("Frame", nil, f)
        PP.Point(cols, "TOPLEFT", f, "TOPLEFT", PAD, -62)
        PP.Size(cols, LIST_W, 24)
        local cs = EllesmereUI.MakeFont(cols, 11, nil, 0.7, 0.7, 0.72, 1)
        cs:SetPoint("LEFT", cols, "LEFT", 30, 0)
        cs:SetText(string.upper(L("Settings")))
        f._cols, f._hr, f._hr2 = cols, hr, nil
        -- the head box ticks every importable line or none; a removal is
        -- only ever ticked on its own line
        local allBtn = CreateFrame("Button", nil, cols)
        PP.Size(allBtn, 26, 24)
        PP.Point(allBtn, "LEFT", cols, "LEFT", 0, 0)
        local allBox, _, _, allApply = EllesmereUI.BuildCheckboxControl(allBtn, allBtn:GetFrameLevel() + 1)
        PP.Point(allBox, "LEFT", allBtn, "LEFT", 4, 0)
        -- some ticked: a short dash in the empty box
        local dash = allBox:CreateTexture(nil, "OVERLAY")
        local eg = EllesmereUI.ELLESMERE_GREEN or { r = 1, g = 1, b = 1 }
        dash:SetColorTexture(eg.r, eg.g, eg.b, 1)
        PP.Size(dash, 8, 2)
        dash:SetPoint("CENTER", allBox, "CENTER", 0, 0)
        dash:Hide()
        allBtn:SetScript("OnClick", function()
            -- every importable line ticked: clear all; else tick them (a
            -- removal stays a choice of its own line)
            local all = true
            for _, ln in ipairs(f._lines) do
                if ln:IsShown() and ln._key and not ln._rm and not f._ticked[ln._key] then all = false end
            end
            for _, ln in ipairs(f._lines) do
                if ln:IsShown() and ln._key and (all or not ln._rm) then
                    f._ticked[ln._key] = (not all) or nil
                    ln._apply(not all, false)
                end
            end
            UpdateCount()
        end)
        f._allBtn, f._allApply, f._allDash = allBtn, allApply, dash
        f._colA = Take.Pill(cols, false, 18, 11)
        f._colA:SetPoint("RIGHT", cols, "LEFT", COL_A, 0)
        f._colB = Take.Pill(cols, true, 18, 11)
        f._colB:SetPoint("LEFT", cols, "LEFT", COL_B - 8, 0)
        local hr2 = f:CreateTexture(nil, "ARTWORK")
        hr2:SetColorTexture(1, 1, 1, 0.14)
        PP.Point(hr2, "TOPLEFT", f, "TOPLEFT", PAD, -86)
        PP.Size(hr2, LIST_W, 1)
        f._hr2 = hr2
        local sf = CreateFrame("ScrollFrame", nil, f)
        PP.Point(sf, "TOPLEFT", f, "TOPLEFT", PAD, -88)
        local child = CreateFrame("Frame", nil, sf)
        PP.Size(child, LIST_W, 1)
        sf:SetScrollChild(child)
        -- the house scrollbar (thumb, smooth wheel)
        f._thumb = EllesmereUI.AttachSmoothScrollbar(sf, { step = ROW_H * 3, child = child })
        f._sf, f._list, f._lines = sf, child, {}
        -- Take.DlgCols measures with these: a line's name/value font and its tag's
        f._meas = EllesmereUI.MakeFont(f, 13, nil, 1, 1, 1, 0)
        f._measTag = EllesmereUI.MakeFont(f, 11, nil, 1, 1, 1, 0)
        -- the override block (gold) and the removal block (red): a tinted
        -- frame under their lines, one level below them
        f._boxes = {}
        for kind, c in pairs({ ov = Take.GOLD, rm = Take.RED }) do
            local box = CreateFrame("Frame", nil, child)
            box:SetFrameLevel(child:GetFrameLevel())
            local bg = box:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints()
            bg:SetColorTexture(c[1], c[2], c[3], kind == "ov" and 0.05 or 0.015)
            if EllesmereUI.PP and EllesmereUI.PP.CreateBorder then
                EllesmereUI.PP.CreateBorder(box, c[1], c[2], c[3], 0.6, 1)
            end
            box:Hide()
            f._boxes[kind] = box
        end
        local fr = f:CreateTexture(nil, "ARTWORK")
        fr:SetColorTexture(1, 1, 1, 0.1)
        PP.Size(fr, DLG_W, 1)
        f._footRule = fr
        local dim = EllesmereUI.TEXT_DIM or { r = 1, g = 1, b = 1, a = 0.7 }
        local msg = EllesmereUI.MakeFont(f, 12, nil, dim.r, dim.g, dim.b, dim.a)
        msg:SetWidth(Take.DLG_TEXT_W)
        msg:SetJustifyH("LEFT")
        f._msg = msg
        local note = EllesmereUI.MakeFont(f, 12, nil, WARN[1], WARN[2], WARN[3], 1)
        note:SetPoint("TOPLEFT", msg, "BOTTOMLEFT", 0, -4)
        note:SetWidth(Take.DLG_TEXT_W)
        note:SetJustifyH("LEFT")
        f._note = note
        local EG = EllesmereUI.ELLESMERE_GREEN or { r = 1, g = 1, b = 1 }
        local import = EllesmereUI.MakePopupButton(f, "BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, 13,
            EG.r, EG.g, EG.b, 0.9, EG.r, EG.g, EG.b, 1, EG.r, EG.g, EG.b, 0.9, EG.r, EG.g, EG.b, 1)
        import:SetScript("OnClick", function() Take.Confirm() end)
        f._import = import
        local cancel = EllesmereUI.MakePopupButton(f, "BOTTOMRIGHT", import, "BOTTOMLEFT", -10, 0,
            1, 1, 1, 0.7, 1, 1, 1, 0.9, 1, 1, 1, 0.5, 1, 1, 1, 0.6)
        cancel._lbl:SetText(L("Cancel"))
        cancel:SetScript("OnClick", function() Close() end)
        EllesmereUI:RegisterOnHide(function() Close() end)
        return f
    end

    -- only: { [bar key] = true } (a bar menu's CompareImportEntry): only those
    -- bars ticked (else a CDM bar is not: it takes spells off A's bars); { list = true }: only the CDM bar's spell list
    function Take.OpenDialog(only)
        if Blocked(true) or IsExcludedPage() then return end
        local slots = MarkAsks(Take.PageSnap())
        dlg = dlg or BuildDialog()
        dlg._ticked, dlg._nImport, dlg._ovKeys, dlg._rmKeys = {}, 0, {}, {}
        -- Keys first, in slot order (Confirm finds them again in that order);
        -- then the lines: base settings, A's override, removals from it.
        local seen, undoable = {}, false
        local lists = { base = {}, ov = {}, rm = {} }
        for _, s in ipairs(slots) do
            local sec = SectionOf(s.frame) or s.title
            for _, it in ipairs(s.items) do
                local e = { sec = sec, it = it, key = Key(s, it, seen), note = s.note, tip = s.tip }
                -- a removal: B holds nothing for it (it.rm); importable ones carry no raw
                local kind = it.ovr and ((it.rm or (not it.reason and it.raw == nil)) and "rm" or "ov") or "base"
                local list = lists[kind]
                list[#list + 1] = e
                if kind == "ov" then dlg._ovKeys[e.key] = true end
                if kind == "rm" then dlg._rmKeys[e.key] = true end
                if not it.reason then
                    -- removing one of A's overrides is never ticked for the user
                    local pick = not it.offByDefault
                    if only then pick = it.tbbKey and only[it.tbbKey] or it.list and only.list end
                    if kind ~= "rm" and pick then dlg._ticked[e.key] = true end
                    dlg._nImport = dlg._nImport + 1
                    if not it.noUndo then undoable = true end
                end
            end
        end
        local all = {}
        for _, kind in ipairs({ "base", "ov", "rm" }) do
            -- a section's lines in a row: a prefix they share is named once
            local run = {}
            for i, e in ipairs(lists[kind]) do
                run[#run + 1] = e
                local nx = lists[kind][i + 1]
                if not nx or nx.sec ~= e.sec then
                    Take.Prefix(run, function(x) return plain(kind ~= "base" and x.it.basePart or x.it.part) end)
                    run = {}
                end
                all[#all + 1] = e
                e.kind = kind ~= "base" and kind or nil
            end
        end
        -- the heads with a note of their own (blocks, a section's first note line)
        local heads = {}
        local G0 = S.ovName or "?"
        if #lists.ov > 0 then heads[#heads + 1] = { Lf("Override '%1$s'", G0), L("Written to the override group") } end
        if #lists.rm > 0 then heads[#heads + 1] = { Lf("Remove from override '%1$s'", G0), Lf("Not in '%1$s'", S.bName or "?") } end
        for _, kind in ipairs({ "base", "ov", "rm" }) do
            for _, e in ipairs(lists[kind]) do
                if e.note then heads[#heads + 1] = { e.sec or "", (e.note:match("^([^\n]*)")) } end
                if e.head then heads[#heads + 1] = { e.head } end
            end
        end
        Take.DlgCols(all, heads)
        local n, y = 0, 0
        local function Run(list, kind)
            local last
            for _, e in ipairs(list) do
                if e.sec ~= last then
                    last = e.sec
                    n = n + 1
                    Dress(Line(n), y, HEAD_H, e.sec, nil, nil, kind and "sub", e.note, e.tip)
                    y = y + HEAD_H
                end
                if e.head then
                    n = n + 1
                    Dress(Line(n), y, HEAD_H, e.head, nil, nil, "pre")
                    y = y + HEAD_H
                end
                n = n + 1
                Dress(Line(n), y, ROW_H, nil, e.it, e.key, kind, nil, nil, nil, e.short)
                if kind == "rm" and not e.it.reason then dlg._lines[n]._apply(false, false) end
                y = y + ROW_H
            end
        end
        Run(lists.base)
        local G = S.ovName or "?"
        for _, kind in ipairs({ "ov", "rm" }) do
            local box = dlg._boxes[kind]
            box:Hide()
            if #lists[kind] > 0 then
                if y > 0 then y = y + 10 end
                local top = y
                n = n + 1
                if kind == "ov" then
                    Dress(Line(n), y + 2, HEAD_H, Lf("Override '%1$s'", G), nil, nil, "ov",
                        L("Written to the override group"))
                else
                    Dress(Line(n), y + 2, HEAD_H, Lf("Remove from override '%1$s'", G), nil, nil, "rm",
                        Lf("Not in '%1$s'", S.bName or "?"), Lf("'%1$s' has no override for these settings.", S.bName or "?"),
                        Lf("Tick a setting to remove its override from '%1$s'; the base value applies again. Nothing is removed unless ticked.",
                            S.aName or "?"))
                end
                y = y + 2 + HEAD_H
                Run(lists[kind], kind)
                -- the block's outline closes it: no rule under its last line
                dlg._lines[n]._sep:Hide()
                y = y + 6
                box:ClearAllPoints()
                PP.Point(box, "TOPLEFT", dlg._list, "TOPLEFT", 0, -top)
                PP.Size(box, LIST_W, y - top)
                box:Show()
            end
        end
        for i = n + 1, #dlg._lines do dlg._lines[i]:Hide(); dlg._lines[i]._key = nil end
        PP.Height(dlg._list, math.max(1, y))
        dlg._sf:SetVerticalScroll(0)
        if dlg._thumb then dlg._thumb() end
        local page = EllesmereUI:GetActivePage()
        -- the title's names share the line ("Import from", "into" ~ 120);
        -- the column pills stay over their values
        local pw = math.max(NAME_MAX_W, math.floor((LIST_W - 140) / 2))
        Take.SetPill(dlg._pillB, S.bName, pw)
        Take.SetPill(dlg._pillA, S.aName, pw)
        Take.SetPill(dlg._colA, S.aName, math.max(60, math.min(240, COL_A - 120)))
        Take.SetPill(dlg._colB, S.bName, math.max(60, math.min(240, LIST_W - Take.GUTTER - COL_B)))
        dlg._sub:SetText(page and esc(L(page)) or "")
        dlg._msgStd = false
        if dlg._nImport == 0 then
            dlg._msg:SetText(L("Nothing on this page can be imported."))
        elseif not undoable then
            -- only one noUndo row is left to import (MarkAsks)
            dlg._msg:SetText(L("The ticked settings cannot be undone."))
        else
            dlg._msgStd = true   -- UpdateCount writes it
        end
        local module = EllesmereUI:GetActiveModule()
        local synced = EllesmereUI.IsProfileSynced
        if module and synced and synced(module, S.aName) then
            dlg._note:SetText(Lf("'%1$s' is synced for this module: the synced profiles get these values at the next logout or profile switch.", S.aName))
        else
            dlg._note:SetText("")
        end
        Take.DlgLayout(y)
        UpdateCount()
        dlg._dimmer:Show()
    end

    -- Tracking Bars, CDM Bars: an entry only in B, picked in the bar menu (a
    -- bar's key, or a group's "g:<bar keys>"). test: whether the page dialog
    -- imports it, and if not why; else opens that dialog with only its bars ticked.
    function EllesmereUI.CompareImportEntry(key, test)
        if type(key) ~= "string" or Blocked(true) or IsExcludedPage() then return false end
        local want = {}
        if key:sub(1, 2) == "g:" then
            for k in key:sub(3):gmatch("[^,]+") do want[k] = true end
        else
            want[key] = true
        end
        local hit, why = false, nil
        for _, s in ipairs(Spells.BarSlots()) do
            for _, it in ipairs(s.items) do
                if want[it.tbbKey] and not it.reason then hit = true end
                if want[it.tbbKey] and it.reason then why = it.reason end
            end
        end
        if test or not hit then return hit, why end
        Take.OpenDialog(want)
        return true
    end

    function Take.Confirm()
        if not dlg then return end
        if InCombatLockdown() then
            dlg._msg:SetText(L("Not in combat. Nothing was changed."))
            return
        end
        if Blocked(true) then dlg._close(); return end
        local slots = MarkAsks(Take.PageSnap())
        local before = TakeableKeys(slots)
        local items, seen = {}, {}
        for _, s in ipairs(slots) do
            for _, it in ipairs(s.items) do
                local key = Key(s, it, seen)
                if not it.reason and dlg._ticked[key] then items[#items + 1] = it end
            end
        end
        dlg._close()
        if #items == 0 then return end
        local page = EllesmereUI:GetActivePage()
        local n, rebuild, wrote = Apply(items, items[1].frame, page and L(page) or nil,
            Lf("Import from '%1$s'", ShortName(S.bName)))
        if wrote then After(before, n, rebuild, n == 0 and #items == 1 and items[1].asks) end
    end

    Take.Why = Blocked
    -- the page's dialog holds a CDM bar's spell list
    function Take.HasList()
        for _, s in ipairs(Spells.PageSlots()) do
            if s.items[1] and s.items[1].list then return true end
        end
        return false
    end

    function Take.Close()
        if dlg then dlg._close() end
        if banner and banner._takeNote then banner._takeNote:Hide() end
    end
end

-------------------------------------------------------------------------------
--  Peek: the page is built again under B (RefreshPage(true) in one swap, its
--  widgets read once more under B), so rows only B has show too; the real
--  profiles are back while the build keeps showing B, its rows marked against
--  A (Walk with S.peekBuild: no counts). Release builds the page under A
--  again. An entry only in A has nothing to build: its name is struck.
-------------------------------------------------------------------------------
local function CanFastRefresh()
    local list = EllesmereUI._widgetRefreshList
    return type(list) == "table" and #list > 0
end

-- One pcall per widget: a refresher that cannot read B's data leaves that
-- one widget on A instead of skipping the rest of the page.
local function RefreshWidgetsQuietly()
    local list = EllesmereUI._widgetRefreshList
    for i = 1, #list do pcall(list[i]) end
    local repaint = PreviewRepaint(EllesmereUI:GetActiveModule())
    if repaint then pcall(repaint) end
end

-- What a peek's rebuild would lose: the page's shown scroll frames (pooled
-- frames come back at 0) and in-page editors registered with
-- EllesmereUI.CompareKeepOpen(key, isOpen, open). Snap before the rebuild,
-- Put after it (again a frame later, for a height set on the next frame).
local PeekKeep = { open = {} }
-- True while Hold to Peek is held: no gold override borders (RequestGoldWalk).
function EllesmereUI.ComparePeeking() return S.peeking and true or false end
function PeekKeep.GoldBack()
    if EllesmereUI.SpecOverrides_RequestGoldWalk then EllesmereUI.SpecOverrides_RequestGoldWalk() end
end
-- True while Hold to Peek shows an entry only A has (StartPeek).
function EllesmereUI.ComparePeekGone()
    return (S.peeking and S.peekGone) and true or false
end
function EllesmereUI.CompareKeepOpen(key, isOpen, open)
    if EllesmereUI._prebuilding or key == nil then return end
    PeekKeep.open[key] = { isOpen = isOpen, open = open }
end
do
    local function Scrolls(f, out)
        if f.GetObjectType and f:GetObjectType() == "ScrollFrame" and f:IsShown() then out[#out + 1] = f end
        for _, kid in ipairs({ f:GetChildren() }) do Scrolls(kid, out) end
        return out
    end
    local function ReadScroll(sf)
        local ok, v = pcall(sf.GetVerticalScroll, sf)
        if not ok or type(v) ~= "number" or (issecretvalue and issecretvalue(v)) then return nil end
        return v
    end
    function PeekKeep.Snap()
        local root = EllesmereUI._scrollFrame
        local s = { scroll = {}, open = {} }
        if root then
            for i, sf in ipairs(Scrolls(root, {})) do s.scroll[i] = ReadScroll(sf) or 0 end
        end
        for k, e in pairs(PeekKeep.open) do
            local ok, on = pcall(e.isOpen)
            if ok and on then s.open[k] = true end
        end
        return s
    end
    local function PutScroll(s)
        local root = EllesmereUI._scrollFrame
        if not root then return end
        for i, sf in ipairs(Scrolls(root, {})) do
            local v = s.scroll[i]
            if v and v > 0 then
                local child = sf:GetScrollChild()
                local maxV = child and math.max(0, child:GetHeight() - sf:GetHeight()) or v
                sf:SetVerticalScroll(math.min(v, maxV))
                local fn = sf:GetScript("OnScrollRangeChanged")
                if fn then pcall(fn, sf) end
            end
        end
    end
    function PeekKeep.PutOpen(s)
        for k in pairs(s.open) do
            local e = PeekKeep.open[k]
            if e then pcall(e.open) end
        end
    end
    function PeekKeep.PutScroll(s)
        PutScroll(s)
        C_Timer.After(0, function() PutScroll(s) end)
    end
end

-- Strikes follow the peek: the slots whose values are all unset in B
-- and the selector button of an entry only in A.
local function ApplyStrikes()
    for region in pairs(marked) do
        local m = region._euiCmpMark
        local want = m and m._gone and S.peeking or false
        if m and (want or m._struck) then StrikeSlot(region, want) end
        if m then m._struck = want or nil end
    end
    UpdateSelectorBadges()
end

-- An entry B lacks (inB false): the widgets stay on A, the peek only strikes
-- its name, since B has nothing to show for it.
StartPeek = function()
    if not S.active or S.peeking or IsExcludedPage() then return end
    S.peeking = true
    Ov.PeekSwap(true)
    Spells.ClearMarks()   -- the preview may repaint B's icons in the same slots
    UpdateShows()
    S.peekBuild = true
    local keep = PeekKeep.Snap()
    local ok, inB = UnderBKey(EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage(), function()
        -- The build reports its own errors (RunPagePass); the re-read runs anyway.
        S.peekBuilding = true
        pcall(EllesmereUI.RefreshPage, EllesmereUI, true)
        S.peekBuilding = nil
        RefreshWidgetsQuietly()
        PeekKeep.PutOpen(keep)   -- an editor reopened reads B too
    end)
    PeekKeep.PutScroll(keep)
    if inB == false then S.peekBuild = nil end
    if not ok then StopPeek(); return end
    if inB == false and not S.onlyInA then StopPeek(); return end
    if inB == false then
        -- An entry only A has: the page is built again on A, where pages that
        -- ask EllesmereUI.ComparePeekGone() leave out the entry's settings and
        -- preview; its name stays, struck.
        S.peekGone, S.peekBuild = true, true
        pcall(EllesmereUI.RefreshPage, EllesmereUI, true)
    end
    if S.peekBuild then
        S.filterPending = true
        WalkNow()
        -- A build that shows its preview a frame later (Raid Frames:
        -- C_Timer.After(0, ShowPreview)) paints it under A: repainted under B
        -- after that frame and the next, while the peek still shows B.
        local repaint = PreviewRepaint(EllesmereUI:GetActiveModule())
        if repaint then
            local function Again(more)
                if not S.peekBuild then return end
                UnderBKey(EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage(), repaint)
                if more then C_Timer.After(0, function() Again(false) end) end
            end
            C_Timer.After(0, function() Again(true) end)
        end
    end
    ApplyStrikes()
end

StopPeek = function()
    if not S.peeking then return end
    S.peeking, S.peekGone = false, nil
    Ov.PeekSwap(false)
    ApplyStrikes()
    if EllesmereUI.SetStrike then ClearStrikes() end
    UpdateShows()
    if S.peekBuild then
        local keep = PeekKeep.Snap()
        EllesmereUI:RefreshPage(true)
        PeekKeep.PutOpen(keep)
        PeekKeep.PutScroll(keep)
        S.peekBuild = nil
        S.filterPending = true
        WalkNow()
    elseif CanFastRefresh() then
        EllesmereUI:RefreshPage()
    end
    local repaint = PreviewRepaint(EllesmereUI:GetActiveModule())
    if repaint then pcall(repaint) end
    PeekKeep.GoldBack()   -- also when the page was not built again
    RequestWalk()   -- the spell marks come back on A's icons
end

-------------------------------------------------------------------------------
--  Unlock Mode ghosts: a mover whose stored B position differs by a whole
--  pixel gets a dashed frame at B's own point (A's size, a line to the
--  mover); links, pinned and one-sided elements get a label. Read only. A
--  ghost is a child of its mover (fades, hides, leaves in combat with it);
--  only its tag takes the mouse, for hover. Not MakeGhostSet: those ghosts
--  are dragged and write link offsets.
-------------------------------------------------------------------------------
do   -- Ghosts (declared with the forwards of the strip)
    local bT              -- { pos = key -> flat|false, anchors, hidden, pinned }
    local ghosts, labels = {}, {}   -- key -> frame, reused across sessions
    local ticker, rebuildQueued = nil, false
    local DASH, GAP = 6, 4
    local PIN_TYPES = { mouse = true, partyframe = true, playerframe = true }

    local function Flat(p)
        if type(p) ~= "table" or not p.point then return nil end
        return { point = p.point, relPoint = p.relPoint or p.point,
                 x = tonumber(p.x) or 0, y = tonumber(p.y) or 0 }
    end

    local function FlatAnchor(a)
        if type(a) ~= "table" or not a.target then return nil end
        return { target = a.target, side = a.side,
                 x = tonumber(a.offsetX) or 0, y = tonumber(a.offsetY) or 0 }
    end

    -- Elements a spec layer neither banks nor restores (LayerSkipsKey in
    -- EUI_SpecOverrides_Layers.lua; CDM and Action Bars come from cdmPos/abPos).
    local function LayerSkips(key, elem)
        return key:sub(1, 4) == "TBB_" or key:sub(1, 5) == "TBBG_"
            or (elem and elem.noSpecLayout) and true or false
    end

    -- The stored position of one element: CDM and Action Bars from their raw
    -- position stores, the rest from the element's own load function (its
    -- raw form where it has one, as the layer harvest banks it). layer/base:
    -- the layer that would apply, with the baseline as fallback (nil = the
    -- module stores are live).
    local function PosFor(key, elem, cdm, ab, layer, base)
        local sub, store, bk
        if key:sub(1, 4) == "CDM_" then
            sub, bk = "cdmPos", key:sub(5)
            store = cdm and cdm.cdmBarPositions
        elseif EllesmereUI._abBarKeys and EllesmereUI._abBarKeys[key] then
            sub, bk = "abPos", key
            store = ab and ab.barPositions
        end
        if sub then
            local lp = layer and layer[sub]
            local bp = base and base[sub]
            return Flat((lp and lp[bk]) or (bp and bp[bk]) or (store and store[bk]))
        end
        if layer and not LayerSkips(key, elem) then
            local e = (layer.elems and layer.elems[key]) or (base and base.elems and base.elems[key])
            if e then return Flat(e) end
        end
        local fn = elem and (elem.loadRawPosition or elem.loadPosition)
        if not fn then return nil end
        local ok, p = pcall(fn, key)
        return ok and Flat(p) or nil
    end

    local function CdmBar(prof, bk)
        local bars = prof and prof.cdmBars and prof.cdmBars.bars
        for _, bar in ipairs(bars or {}) do
            if bar.key == bk then return bar end
        end
    end

    -- The layout a switch to B would apply: its layer, the base layout and
    -- the links.
    function Ghosts.BLayout()
        local bRoot = S.bRoot
        local Eff = EllesmereUI.SpecOverrides_EffectiveUnlockLayer
        local layer, base
        if Eff then layer, base = Eff(bRoot, S.bGid) end
        if not layer then
            -- B was left with a layer live: its module stores hold that layer,
            -- the baseline is what a switch to B would apply now.
            local s = bRoot.specUnlockOverrides
            if s and s.active and type(s.baselineLayout) == "table" then layer = s.baselineLayout end
        end
        -- Links: the layer's, else B's snapshot. No snapshot: a switch would
        -- stamp A's links onto B, so there is nothing to compare (nil).
        local links = layer and layer.anchors
        if not links and type(bRoot.unlockLayout) == "table" then links = bRoot.unlockLayout.anchors end
        return layer, base, links
    end
    function Ghosts.BLinked(bk)
        local _, _, links = Ghosts.BLayout()
        return type(links) == "table" and links["CDM_" .. bk] ~= nil
    end
    -- The stored place of one of B's CDM bars (cdm: B's module profile). From
    -- a layout, third value true, its grow direction comes from there too: a
    -- place is stored at the grow edge.
    function Ghosts.BPos(bk, cdm)
        local layer, base = Ghosts.BLayout()
        local lp, bp = layer and layer.cdmPos, base and base.cdmPos
        local pos = PosFor("CDM_" .. bk, nil, cdm, nil, layer, base)
        if not (lp and lp[bk] or bp and bp[bk]) then return pos end
        local g = layer and layer.cdmPos and layer.cdmGrow and layer.cdmGrow[bk]
        if g == nil and bp and base.cdmGrow then g = base.cdmGrow[bk] end
        return pos, g, true
    end

    -- B's side, read once per Unlock Mode session (and again after a restart
    -- or a late element registration). Each read runs under B's copies.
    local function Build()
        bT = nil
        local bRoot = S.bRoot
        if not (S.active and bRoot) then return end
        local t = { pos = {}, hidden = {}, pinned = {} }
        local layer, base, links = Ghosts.BLayout()
        if type(links) == "table" then
            t.anchors = {}
            for k, v in pairs(links) do t.anchors[k] = FlatAnchor(v) end
        end
        local cdm, ab = S.copies["EllesmereUICooldownManager"], S.copies["EllesmereUIActionBars"]
        local elems = EllesmereUI._unlockRegisteredElements or {}
        -- Registered elements A hides (no mover there): a ghost of their own
        -- where B shows them.
        local hiddenA = {}
        for key, elem in pairs(elems) do
            if type(key) == "string" and key:sub(1, 4) ~= "CDM_" and elem.isHidden then
                local ok, h = pcall(elem.isHidden, key)
                hiddenA[key] = (ok and h) and true or nil
            end
        end
        t.extra = {}
        UnderB(function()
            -- Elements of B without a registration in A (a Data Bar, a CDM
            -- bar, a tracking bar or meter window only B has): the modules'
            -- plain geometry (EllesmereUI._compareUnlockElements).
            for _, fn in pairs(EllesmereUI._compareUnlockElements or {}) do
                local ok, list = pcall(fn)
                for _, e in ipairs(ok and type(list) == "table" and list or {}) do
                    if type(e) == "table" and type(e.key) == "string" and not elems[e.key] then
                        local lp = PosFor(e.key, nil, cdm, ab, layer, base)
                        if lp then e.point, e.relPoint, e.x, e.y = lp.point, lp.relPoint, lp.x, lp.y end
                        if e.point and (e.w or 0) > 0 and (e.h or 0) > 0 then t.extra[e.key] = e end
                    end
                end
            end
            for key, elem in pairs(elems) do
                if type(key) == "string" then
                    t.pos[key] = PosFor(key, elem, cdm, ab, layer, base) or false
                    if key:sub(1, 4) == "CDM_" then
                        -- The CDM element reads A's bar cache: B's bar list instead.
                        local bar = CdmBar(cdm, key:sub(5))
                        t.hidden[key] = (not bar or bar.enabled == false or bar.isGhostBar) and true or nil
                        local at = bar and bar.anchorTo
                        t.pinned[key] = (type(at) == "string" and (PIN_TYPES[at] or at:sub(1, 4) == "erb_")) and true or nil
                    else
                        if elem.isHidden then
                            local ok, h = pcall(elem.isHidden, key)
                            t.hidden[key] = (ok and h) and true or nil
                        end
                        if elem.isAnchored then
                            local ok, p = pcall(elem.isAnchored, key)
                            t.pinned[key] = (ok and p) and true or nil
                        end
                    end
                end
            end
            for key in pairs(EllesmereUI._abBarKeys or {}) do
                if t.pos[key] == nil then t.pos[key] = PosFor(key, nil, cdm, ab, layer, base) or false end
            end
            for key in pairs(hiddenA) do
                local p = t.pos[key]
                if p and not t.hidden[key] and not t.pinned[key] then
                    local elem = elems[key]
                    local ok, w, h = false, nil, nil
                    if elem.getSize then ok, w, h = pcall(elem.getSize, key) end
                    if not (ok and type(w) == "number" and w > 0 and type(h) == "number" and h > 0) then w, h = 120, 30 end
                    t.extra[key] = { key = key, w = w, h = h, point = p.point, relPoint = p.relPoint, x = p.x, y = p.y }
                end
            end
        end)
        bT = t
    end

    local function SamePos(a, b)
        return a and b and a.point == b.point and a.relPoint == b.relPoint
            and SamePixels(a.x, b.x) and SamePixels(a.y, b.y) or false
    end

    local function SameLink(a, b)
        if not a or not b then return a == b end
        return a.target == b.target and a.side == b.side
            and SamePixels(a.x, b.x) and SamePixels(a.y, b.y)
    end

    local function Label(key)
        local e = bT and bT.extra[key]
        if e and e.label then return EllesmereUI.L(e.label) end
        local fn = EllesmereUI.GetBarLabel
        local ok, s = pcall(fn or tostring, key)
        return ok and s or tostring(key)
    end

    -- A B-only element's rect from its stored point (UIParent units, from
    -- UIParent's BOTTOMLEFT): left, bottom, width, height.
    local function ExtraRect(e)
        local function XY(pt, w, h)
            pt = pt or "CENTER"
            local x = pt:find("LEFT") and 0 or pt:find("RIGHT") and w or w / 2
            local y = pt:find("BOTTOM") and 0 or pt:find("TOP") and h or h / 2
            return x, y
        end
        local uw, uh = UIParent:GetWidth(), UIParent:GetHeight()
        local rx, ry = XY(e.relPoint or e.point, uw, uh)
        local px, py = XY(e.point, e.w, e.h)
        return rx + (e.x or 0) - px, ry + (e.y or 0) - py, e.w, e.h
    end

    -- Where B's link puts an element of size cw x ch (UIParent units) on a
    -- B-only target: the side rule of Unlock Mode's anchor apply
    -- (EUI_UnlockMode.lua, read only), as a CENTER point.
    local function LinkPlace(link, cw, ch)
        local e = bT and bT.extra[link.target]
        if not e then return nil end
        local l, b, w, h = ExtraRect(e)
        local side, ox, oy = link.side, link.x or 0, link.y or 0
        local cx, cy = l + w / 2 + ox, b + h / 2 + oy
        if side == "LEFT" then cx = l + ox - cw / 2
        elseif side == "RIGHT" then cx = l + w + ox + cw / 2
        elseif side == "TOP" then cy = b + h + oy + ch / 2
        elseif side == "BOTTOM" then cy = b + oy - ch / 2 end
        local uw, uh = UIParent:GetWidth(), UIParent:GetHeight()
        return { point = "CENTER", relPoint = "CENTER", x = cx - uw / 2, y = cy - uh / 2 }
    end

    -- One physical pixel in the frame's own units.
    local function Px(f)
        local mult = EllesmereUI.PP and EllesmereUI.PP.mult or 1
        local fs = f:GetEffectiveScale()
        return (fs and fs > 0) and mult * UIParent:GetEffectiveScale() / fs or mult
    end

    local function Dash(g, n, x, y, w, h)
        local t = g._dash[n]
        if not t then
            t = g:CreateTexture(nil, "OVERLAY")
            t:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.95)
            g._dash[n] = t
        end
        t:ClearAllPoints()
        t:SetPoint("TOPLEFT", g, "TOPLEFT", x, -y)
        t:SetSize(w, h)
        t:Show()
    end

    -- The ghost's frame: dashed, or solid while the view shows only B
    -- (solid nil: as it was).
    local function Dashes(g, w, h, solid)
        local px = Px(g)
        if solid == nil then solid = g._solid or false end
        if g._dw == w and g._dh == h and g._dpx == px and g._solid == solid then return end
        g._dw, g._dh, g._dpx, g._solid = w, h, px, solid
        local n, step, len = 0, (DASH + GAP) * px, DASH * px
        if solid then len = math.max(w, h); step = len end
        local x = 0
        while x < w do
            local l = math.min(len, w - x)
            n = n + 1; Dash(g, n, x, 0, l, px)
            n = n + 1; Dash(g, n, x, h - px, l, px)
            x = x + step
        end
        local y = px
        while y < h - px do
            local l = math.min(len, h - px - y)
            n = n + 1; Dash(g, n, 0, y, px, l)
            n = n + 1; Dash(g, n, w - px, y, px, l)
            y = y + step
        end
        for i = n + 1, #g._dash do g._dash[i]:Hide() end
    end

    -- Offset from the mover to the ghost, centre to centre, in the stored
    -- (UIParent) units; read on hover, so a dragged mover reads its new spot.
    local function ShowOffset(tag)
        local g = tag:GetParent()
        local m = g and g:GetParent()
        if g._extra then
            EllesmereUI.ShowWidgetTooltip(tag, Take.OnlyTag(true, true),
                { justify = "LEFT", footer = Lf("'%1$s' has no such element.", S.aName or "?") })
            return
        end
        local gx, gy = g:GetCenter()
        local mx, my = m:GetCenter()
        if not (gx and mx) then return end
        local ui = UIParent:GetEffectiveScale()
        local gs, ms = g:GetEffectiveScale() / ui, m:GetEffectiveScale() / ui
        local dx, dy = gx * gs - mx * ms, gy * gs - my * ms
        EllesmereUI.ShowWidgetTooltip(tag, Lf("Position in '%1$s'", S.bName or "?"), { justify = "LEFT",
            footer = Lf("Offset from '%1$s': %2$d, %3$d", S.aName or "?", math.floor(dx + 0.5), math.floor(dy + 0.5)) })
    end

    local function MakeGhost(m)
        local g = CreateFrame("Frame", nil, m)
        g:EnableMouse(false)
        g._dash = {}
        local fill = g:CreateTexture(nil, "BACKGROUND")
        fill:SetAllPoints()
        fill:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.10)
        -- The anchor line's look (EUI_UnlockMode_Session.lua): soft texture,
        -- off the pixel grid, so a slanted line stays smooth.
        local ln = g:CreateLine(nil, "ARTWORK")
        ln:SetThickness(3)
        ln:SetSnapToPixelGrid(false)
        ln:SetTexelSnappingBias(0)
        ln:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\textures\\soft-line")
        ln:SetVertexColor(CMP_R, CMP_G, CMP_B, 0.8)
        ln:SetStartPoint("CENTER", m, 0, 0)
        ln:SetEndPoint("CENTER", g, 0, 0)
        g._line = ln
        -- Name tag: the only part that takes the mouse, and only to hover
        -- (clicks reach the mover under it).
        local tag = CreateFrame("Frame", nil, g)
        tag:SetMouseClickEnabled(false)
        tag:SetMouseMotionEnabled(true)
        tag:SetPoint("CENTER", g, "CENTER")
        -- The mover's own name look (EUI_UnlockMode_Movers.lua), centred,
        -- with the profile under it in the compare colour.
        local function Text(size, r, gg, b, a)
            local fs = tag:CreateFontString(nil, "OVERLAY")
            if EllesmereUI.PrimeFontShadow then EllesmereUI.PrimeFontShadow(fs, true) end
            local path = m._label and m._label:GetFont()
            fs:SetFont(path or STANDARD_TEXT_FONT, size, "")
            fs:SetTextColor(r, gg, b, a)
            fs:SetWordWrap(false)
            return fs
        end
        local small = UIParent:GetEffectiveScale() < 0.6 and 1 or 0
        local fs = Text(10 + small, 1, 1, 1, 0.75)
        fs:SetPoint("TOP", tag, "TOP")
        local sub = Text(8 + small, CMP_R, CMP_G, CMP_B, 0.9)
        sub:SetPoint("TOP", fs, "BOTTOM", 0, -3)
        tag._fs, tag._sub = fs, sub
        tag:SetScript("OnEnter", ShowOffset)
        tag:SetScript("OnLeave", function() EllesmereUI.HideWidgetTooltip() end)
        g._tag = tag
        return g
    end

    local function MakeLabel(m)
        local f = CreateFrame("Frame", nil, m)
        f:EnableMouse(false)
        f:SetFrameLevel(m:GetFrameLevel() + 4)
        f:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", 2, 2)
        f:SetPoint("BOTTOMRIGHT", m, "BOTTOMRIGHT", -2, 2)
        f:SetHeight(14)
        local fs = EllesmereUI.MakeFont(f, 11, nil, CMP_R, CMP_G, CMP_B, 1)
        fs:SetShadowOffset(1, -1)
        fs:SetShadowColor(0, 0, 0, 0.9)
        fs:SetWordWrap(false)
        fs:SetAllPoints()
        fs:SetJustifyH("CENTER")
        f._fs = fs
        return f
    end

    -- What B shows for one element: text (a label), place (B's own point
    -- for a ghost) and kind (the sidebar card's note). Shared by the ghosts
    -- and the Unlock Mode count, so both name the same elements.
    local function Decide(key, elem)
        local text, place, kind
        if bT.hidden[key] then
            text, kind = Lf("Only in '%1$s'", ShortName(S.aName)), "onlyA"
        elseif bT.pinned[key] then
            text, kind = Lf("%s: attached to another frame", S.bName or "?"), "pinned"
        else
            local live = EllesmereUIDB and EllesmereUIDB.unlockAnchors
            local aL = FlatAnchor(live and live[key])
            local bL = aL
            if bT.anchors then bL = bT.anchors[key] end
            if aL or bL then
                -- Linked in A or B: a label. Not linked in B: B's own stored
                -- point is where it sits there, so the ghost shows it too.
                if not SameLink(aL, bL) then
                    text = bL and Lf("%1$s: anchored to %2$s", S.bName or "?", Label(bL.target))
                        or Lf("%s: not anchored", S.bName or "?")
                    kind = "anchor"
                    if not bL and bT.pos[key] then place = bT.pos[key] end
                    -- Linked to an element only B has: placed on its ghost.
                    if bL and bT.extra[bL.target] then place = { link = bL } end
                end
            else
                local b = bT.pos[key]
                local a = PosFor(key, elem, LiveProfileOf("EllesmereUICooldownManager"),
                    LiveProfileOf("EllesmereUIActionBars"))
                if b and not SamePos(a, b) then
                    place, kind = b, "moved"
                elseif not b and a then
                    text, kind = Lf("%s: default position", S.bName or "?"), "default"
                end
            end
        end
        return text, place, kind
    end

    local function SyncKey(key, m)
        if bT.extra[key] then return end   -- A hides it: its ghost stands alone (SyncExtras)
        local elem = EllesmereUI._unlockRegisteredElements and EllesmereUI._unlockRegisteredElements[key]
        local text, place, kind = Decide(key, elem)
        -- Linked onto an element only B has: the link's text sits on the
        -- ghost (where B puts it), not on A's mover.
        local ghostText = place and place.link and text or nil
        if ghostText then text = nil end
        local lab = labels[key]
        if lab and lab:GetParent() ~= m then lab:Hide(); lab = nil end
        if text then
            if not lab then lab = MakeLabel(m); labels[key] = lab end
            lab._fs:SetText(text)
            lab._onlyA = kind == "onlyA" or nil
            lab:Show()
        elseif lab then
            lab:Hide()
        end
        local g = ghosts[key]
        if g and g:GetParent() ~= m then g:Hide(); g = nil end
        if not place then
            if g then g:Hide() end
            return
        end
        g = g or MakeGhost(m)
        ghosts[key] = g
        -- Size: the element's live frame (the mover grows on hover), else the mover.
        local w, h
        local frame = elem and elem.getFrame and select(2, pcall(elem.getFrame, key))
        if type(frame) == "table" and frame.GetWidth then
            local r = (frame:GetEffectiveScale() or 1) / g:GetEffectiveScale()
            w, h = (frame:GetWidth() or 0) * r, (frame:GetHeight() or 0) * r
        end
        if not (w and w > 0 and h and h > 0) then w, h = m:GetWidth(), m:GetHeight() end
        g:SetSize(w, h)
        -- Stored coordinates are UIParent units; offsets apply in the ghost's own.
        local r = UIParent:GetEffectiveScale() / g:GetEffectiveScale()
        if place.link then
            place = LinkPlace(place.link, w / r, h / r)
            if not place then g:Hide(); return end
        end
        g:ClearAllPoints()
        g:SetPoint(place.point, UIParent, place.relPoint, place.x * r, place.y * r)
        Dashes(g, w, h)
        local tag = g._tag
        tag._fs:SetText(Label(key))
        tag._sub:SetText(ghostText or Lf("Profile: %1$s", S.bName or "?"))
        tag:SetSize(math.min(w - 6, math.max(tag._fs:GetStringWidth(), tag._sub:GetStringWidth()) + 2),
            (tag._fs:GetStringHeight() or 10) + (tag._sub:GetStringHeight() or 8) + 3)
        g:Show()
        -- Different stored points that land on the same spot: no ghost.
        local gx, gy = g:GetCenter()
        local mx, my = m:GetCenter()
        if gx and mx then
            local ui = UIParent:GetEffectiveScale()
            local gs, ms = g:GetEffectiveScale() / ui, m:GetEffectiveScale() / ui
            if SamePixels(gx * gs, mx * ms) and SamePixels(gy * gs, my * ms) then g:Hide() end
        end
    end

    -- Elements only B shows (bT.extra): a ghost without a mover, on the
    -- Unlock Mode frame, at B's point and size (or on its B link), no line.
    local function SyncExtras(uf)
        for key, g in pairs(ghosts) do
            if g._extra and not bT.extra[key] then g:Hide() end
        end
        for key, e in pairs(bT.extra) do
            local g = ghosts[key]
            if g and g:GetParent() ~= uf then g:Hide(); g = nil end
            if not g then
                g = MakeGhost(uf)
                g._line:Hide()
                g._extra = true
                g:SetFrameLevel(uf:GetFrameLevel() + 5)
                ghosts[key] = g
            end
            local r = UIParent:GetEffectiveScale() / g:GetEffectiveScale()
            local w, h = e.w * r, e.h * r
            local link = bT.anchors and bT.anchors[key]
            local place = (link and LinkPlace(link, e.w, e.h)) or e
            g:SetSize(w, h)
            g:ClearAllPoints()
            g:SetPoint(place.point, UIParent, place.relPoint or place.point, (place.x or 0) * r, (place.y or 0) * r)
            Dashes(g, w, h)
            local tag = g._tag
            tag._fs:SetText(Label(key))
            tag._sub:SetText(Lf("Only in '%1$s'", ShortName(S.bName)))
            tag:SetSize(math.max(20, math.min(w - 6, math.max(tag._fs:GetStringWidth(), tag._sub:GetStringWidth()) + 2)),
                (tag._fs:GetStringHeight() or 10) + (tag._sub:GetStringHeight() or 8) + 3)
            g:Show()
        end
    end

    -- A bar docked under the Unlock Mode top bar (its public anchor,
    -- GetUnlockModeTopBarAnchor), in the top bar's strata so movers never
    -- cover it: "Comparing", a three-way view switch and Only differences.
    --   A:    the active profile only (ghosts and labels hidden)
    --   Both: movers and ghosts (default)
    --   B:    ghosts at full alpha, their movers faded, "Only in A" movers too
    -- Only differences fades movers without ghost or label; alphas come back.
    -- A compare-colour frame runs round the screen while it shows.
    local bar, screenFrame
    local view = { mode = "both", only = false }
    local saved = {}   -- mover -> its alpha before the view faded it

    local function RestoreAlpha()
        for m, a in pairs(saved) do m:SetAlpha(a) end
        wipe(saved)
        for _, g in pairs(ghosts) do g:SetIgnoreParentAlpha(false) end
    end

    local function ApplyView()
        RestoreAlpha()
        local uf = _G.EllesmereUnlockMode
        if not (bT and S.active and uf) then return end
        local hideB = view.mode == "a"
        for _, g in pairs(ghosts) do
            g:SetAlpha(hideB and 0 or 1)
            if g._dw then Dashes(g, g._dw, g._dh, view.mode == "b") end
            g._tag:SetMouseMotionEnabled(not hideB)
        end
        for _, l in pairs(labels) do l:SetAlpha(hideB and 0 or 1) end
        local kids = { uf:GetChildren() }
        for i = 1, #kids do
            local m = kids[i]
            local key = m._barKey
            if key then
                local g, l = ghosts[key], labels[key]
                local hasG = g and g:IsShown() and g:GetParent() == m
                local diff = hasG or (l and l:IsShown() and l:GetParent() == m)
                local a
                if view.only and not diff then
                    a = 0.15
                elseif view.mode == "b" and hasG then
                    a = 0.25
                    g:SetIgnoreParentAlpha(true)
                elseif view.mode == "b" and l and l._onlyA and l:IsShown() and l:GetParent() == m then
                    a = 0.25   -- B lacks it: faded like the movers B moved
                end
                if a then saved[m] = m:GetAlpha(); m:SetAlpha(a) end
            end
        end
    end

    local function PaintBar()
        if not bar then return end
        for _, seg in ipairs(bar._segs) do
            local on = seg._mode == view.mode
            seg._bg:SetColorTexture(CMP_R, CMP_G, CMP_B, on and 0.22 or 0)
            if on then seg._fs:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
            else seg._fs:SetTextColor(1, 1, 1, 0.75) end
        end
        local t = bar._only
        if view.only then
            t._track:SetFill(CMP_R, CMP_G, CMP_B, 0.55)
            t._knob:SetFill(1, 1, 1, 1)
        else
            t._track:SetFill(0.2, 0.2, 0.22, 1)
            t._knob:SetFill(0.67, 0.67, 0.67, 1)
        end
        t._knob:ClearAllPoints()
        PP.Point(t._knob, "LEFT", t._track, "LEFT", view.only and 22 or 2, 0)
    end

    local SEG_TIPS = {
        a = "Shows only the active profile.",
        both = "Shows both profiles: the other profile's positions as dashed frames.",
        b = "Shows the other profile's positions; the active profile's movers fade.",
    }

    -- The top bar's frame: the Unlock Mode child that owns the public anchor
    -- (read only, no Unlock Mode file changed). A child of it shares its
    -- strata above every mover and its slide, hover and Shift fades.
    local function TopBar(uf, anchor)
        if not anchor then return nil end
        local kids = { uf:GetChildren() }
        for i = 1, #kids do
            if kids[i]._hoverZone == anchor then return kids[i] end
        end
    end

    local function EnsureBar(parent)
        if bar then
            if bar:GetParent() ~= parent then bar:SetParent(parent) end
            bar:SetFrameLevel(parent:GetFrameLevel() + 20)
            return bar
        end
        bar = CreateFrame("Frame", nil, parent)
        bar:SetFrameLevel(parent:GetFrameLevel() + 20)
        bar:EnableMouse(true)
        PP.Height(bar, 40)
        local bg = bar:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(0.03, 0.035, 0.04, 0.95)
        EllesmereUI.MakeRoundedBorder(bar, CMP_R, CMP_G, CMP_B, 0.9, bg)
        local lbl = EllesmereUI.MakeFont(bar, 13, nil, CMP_R, CMP_G, CMP_B, 1)
        lbl:SetPoint("LEFT", bar, "LEFT", 14, 0)
        lbl:SetText(L("Comparing"))
        -- The switch: three cells in one rounded frame.
        local sw = CreateFrame("Frame", nil, bar)
        PP.Height(sw, 26)
        sw:SetPoint("LEFT", lbl, "RIGHT", 12, 0)
        local swBg = sw:CreateTexture(nil, "BACKGROUND")
        swBg:SetAllPoints()
        swBg:SetColorTexture(1, 1, 1, 0.04)
        EllesmereUI.MakeRoundedBorder(sw, 1, 1, 1, 0.18, swBg)
        bar._segs = {}
        local prev
        for _, mode in ipairs({ "a", "both", "b" }) do
            local seg = CreateFrame("Button", nil, sw)
            seg._mode = mode
            seg:SetFrameLevel(sw:GetFrameLevel() + 2)
            seg._bg = seg:CreateTexture(nil, "ARTWORK")
            seg._bg:SetAllPoints()
            seg._fs = EllesmereUI.MakeFont(seg, 12, nil, 1, 1, 1, 0.75)
            seg._fs:SetPoint("CENTER")
            seg._fs:SetWordWrap(false)
            if prev then seg:SetPoint("LEFT", prev, "RIGHT", 0, 0)
            else seg:SetPoint("LEFT", sw, "LEFT", 0, 0) end
            PP.Height(seg, 26)
            seg:SetScript("OnClick", function()
                view.mode = mode
                PaintBar()
                ApplyView()
            end)
            seg:SetScript("OnEnter", function(self)
                if EllesmereUI.ShowWidgetTooltip then EllesmereUI.ShowWidgetTooltip(self, L(SEG_TIPS[mode]), { justify = "LEFT" }) end
            end)
            seg:SetScript("OnLeave", function()
                if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
            end)
            bar._segs[#bar._segs + 1] = seg
            prev = seg
        end
        bar._sw = sw
        local only = BannerToggle(bar, L("Only differences"))
        only:SetPoint("LEFT", sw, "RIGHT", 16, 0)
        only:SetFrameLevel(bar:GetFrameLevel() + 2)
        only:SetScript("OnClick", function()
            view.only = not view.only
            PaintBar()
            ApplyView()
        end)
        only:HookScript("OnEnter", function(self)
            if EllesmereUI.ShowWidgetTooltip then
                EllesmereUI.ShowWidgetTooltip(self, L("Fades every element that is the same in both profiles."), { justify = "LEFT" })
            end
        end)
        only:HookScript("OnLeave", function()
            if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
        end)
        bar._only, bar._lbl = only, lbl
        return bar
    end

    -- The segment labels (profile names cut short) and the bar's width.
    local function LayoutBar()
        local segW = 0
        local texts = { a = ShortName(S.aName), both = L("Both"), b = ShortName(S.bName) }
        for _, seg in ipairs(bar._segs) do
            seg._fs:SetText(texts[seg._mode])
            local w = math.floor((seg._fs:GetStringWidth() or 40) + 22.5)
            PP.Width(seg, w)
            segW = segW + w
        end
        PP.Width(bar._sw, segW)
        PP.Width(bar, 14 + (bar._lbl:GetStringWidth() or 70) + 12 + segW + 16 + (bar._only:GetWidth() or 150) + 14)
    end

    local function ShowBar()
        local uf = _G.EllesmereUnlockMode
        if not (uf and S.active) then return end
        local top = EllesmereUI.GetUnlockModeTopBarAnchor and EllesmereUI:GetUnlockModeTopBarAnchor()
        local hud = TopBar(uf, top)
        local b = EnsureBar(hud or uf)
        if not hud then b:SetFrameStrata("FULLSCREEN_DIALOG") end
        LayoutBar()
        PaintBar()
        b:ClearAllPoints()
        -- Under the top bar's visible edge, right of the logo that hangs
        -- below its middle.
        if top then b:SetPoint("TOPLEFT", top, "BOTTOM", 56, -4)
        else b:SetPoint("TOP", UIParent, "TOP", 0, -72) end
        b:Show()
        if not screenFrame then
            screenFrame = CreateFrame("Frame", nil, uf)
            screenFrame:SetAllPoints(UIParent)
            screenFrame:EnableMouse(false)
            screenFrame:SetFrameStrata("FULLSCREEN_DIALOG")
            EllesmereUI.PP.CreateBorder(screenFrame, CMP_R, CMP_G, CMP_B, 0.9, 2)
        end
        if screenFrame:GetParent() ~= uf then screenFrame:SetParent(uf) end
        screenFrame:Show()
    end

    local KIND_NOTE = { moved = "moved", anchor = "anchor", pinned = "attached", default = "default position" }

    -- The Unlock Mode row's count and card rows, by the ghosts' rules: every
    -- registered element shown in A (not hidden there) that B moves, links,
    -- attaches, leaves at default or lacks. B is read for this (Build) and
    -- the session's own table is put back.
    -- What B's side (Build) depends on besides B itself: the session, the
    -- copies, the elements and what A hides.
    function Ghosts.Sig(elems)
        local n, ab, hid = 0, 0, {}
        for key, elem in pairs(elems) do
            n = n + 1
            if type(key) == "string" and key:sub(1, 4) ~= "CDM_" and elem.isHidden then
                local ok, h = pcall(elem.isHidden, key)
                if ok and h then hid[#hid + 1] = key end
            end
        end
        for _ in pairs(EllesmereUI._abBarKeys or {}) do ab = ab + 1 end
        table.sort(hid)
        return table.concat({ tostring(S.token), tostring(S.bGid), tostring(EllesmereUI._specID),
            tostring(S.copies), S.copyGen or 0,
            n, ab, table.concat(hid, ",") }, ";")
    end

    function Ghosts.Count()
        local elems = EllesmereUI._unlockRegisteredElements
        if not (S.active and elems) then return nil end
        local keep = bT
        -- Unlock Mode closed: B's side is kept until its signature changes
        local sig = not keep and not Ghosts.UnlockOpen() and Ghosts.Sig(elems)
        if sig and Ghosts.countSig == sig and Ghosts.countB then
            bT = Ghosts.countB
        else
            Build()
            Ghosts.countB, Ghosts.countSig = sig and bT or nil, sig or nil
        end
        local rows = {}
        if bT then
            local cdmA = LiveProfileOf("EllesmereUICooldownManager")
            for key, elem in pairs(elems) do
                if type(key) == "string" then
                    local shownA = true
                    if key:sub(1, 4) == "CDM_" then
                        local bar = CdmBar(cdmA, key:sub(5))
                        shownA = bar and bar.enabled ~= false and not bar.isGhostBar and true or false
                    elseif elem.isHidden then
                        local ok, h = pcall(elem.isHidden, key)
                        shownA = not (ok and h)
                    end
                    if shownA then
                        local _, _, kind = Decide(key, elem)
                        if kind then
                            rows[#rows + 1] = { text = Label(key), only = kind == "onlyA" and S.aName or nil,
                                note = kind ~= "onlyA" and L(KIND_NOTE[kind]) or nil }
                        end
                    end
                end
            end
        end
        for key in pairs(bT and bT.extra or {}) do
            rows[#rows + 1] = { text = Label(key), only = S.bName }
        end
        if keep or Ghosts.UnlockOpen() then bT = bT or keep else bT = keep end
        table.sort(rows, function(x, y) return x.text < y.text end)
        return rows
    end

    function Ghosts.Sync()
        if not (bT and S.active) then return end
        local uf = _G.EllesmereUnlockMode
        if not uf then return end
        ShowBar()
        local kids = { uf:GetChildren() }
        for i = 1, #kids do
            local m = kids[i]
            if m._barKey then SyncKey(m._barKey, m) end
        end
        SyncExtras(uf)
        ApplyView()
    end

    function Ghosts.UnlockOpen()
        return EllesmereUI.IsUnlockModeActive and EllesmereUI:IsUnlockModeActive() and true or false
    end

    function Ghosts.Hide()
        bT, Ghosts.countB, Ghosts.countSig = nil, nil, nil
        RestoreAlpha()
        view.mode, view.only = "both", false
        if bar then bar:Hide() end
        if screenFrame then screenFrame:Hide() end
        if ticker then ticker:Cancel(); ticker = nil end
        for _, g in pairs(ghosts) do g:Hide() end
        for _, l in pairs(labels) do l:Hide() end
    end

    -- B read again and every mover synced: on open, after a restart, after
    -- an element registers late (a bar created in Unlock Mode). Movers appear
    -- during the open animation and late CDM bars up to ten seconds later
    -- (the unlock retry ticker): a short ticker of our own picks them up.
    function Ghosts.Refresh()
        if not (S.active and Ghosts.UnlockOpen()) then return end
        Build()
        Ghosts.Sync()
        if ticker then return end
        local n, tk = 0, nil
        tk = C_Timer.NewTicker(0.5, function()
            n = n + 1
            Ghosts.Sync()
            if n >= 24 or not bT then
                tk:Cancel()
                if ticker == tk then ticker = nil end
            end
        end)
        ticker = tk
    end

    function Ghosts.QueueRefresh()
        if rebuildQueued or not bT then return end
        rebuildQueued = true
        C_Timer.After(0, function()
            rebuildQueued = false
            if bT then Build(); Ghosts.Sync() end
        end)
    end

    -- Unlock Mode listener (registered on the first start). Compare keeps
    -- running while the session is open; on close the ghosts go, positions
    -- and links count again, and compare ends if the panel did not return.
    function Ghosts.OnUnlock(active)
        if active then Ghosts.Refresh(); return end
        Ghosts.Hide()
        if not S.active then return end
        for folder in pairs(S.copies) do S.dirty[folder] = true end
        S.dirty["_EUIGlobal"] = true
        C_Timer.After(0, function()
            local root = _G.EllesmereUIFrame
            if S.active and not (root and root:IsShown()) then End() end
        end)
    end
end

-------------------------------------------------------------------------------
--  Hooks, installed on the first start; every one is a no-op while the mode
--  is off.
-------------------------------------------------------------------------------
local hooked = false
local function InstallHooks()
    if hooked then return end
    hooked = true
    -- A page refresh follows writes that skip the widget setter (undo, redo,
    -- page reset): the shown module's raw count is recomputed too.
    -- A built page with Only differences pending is walked in the same frame
    -- (SelectPage and RefreshPage build synchronously): the rows it hides are
    -- never drawn first.
    local function onPage()
        if not S.active then return end
        local module = EllesmereUI:GetActiveModule()
        if module and (S.copies[module] or ROOT_MODULES[module]) then S.dirty[module] = true end
        if S.onlyDiff and S.filterPending then WalkNow() else RequestWalk() end
    end
    -- A new page: Only differences is applied to it, and modules written on
    -- a variant page count again.
    local function onNewPage()
        if S.active then
            S.filterPending = true
            for folder in pairs(S.passDirty) do
                S.passDirty[folder] = nil
                RunPass(folder)
            end
        end
        onPage()
    end
    if EllesmereUI.SelectModule then hooksecurefunc(EllesmereUI, "SelectModule", onNewPage) end
    if EllesmereUI.SelectPage then hooksecurefunc(EllesmereUI, "SelectPage", onNewPage) end
    if EllesmereUI.RefreshPage then
        hooksecurefunc(EllesmereUI, "RefreshPage", function(_, force)
            -- The peek's own builds (StartPeek, StopPeek) walk by themselves.
            if S.peekBuild then return end
            if force then
                S.filterPending = true
                -- Undo, a page or module reset: other pages may have changed too.
                local module = S.active and EllesmereUI:GetActiveModule()
                if module then S.passDirty[module] = true end
            end
            onPage()
        end)
    end
    if EllesmereUI.SpecOverrides_Apply then
        hooksecurefunc(EllesmereUI, "SpecOverrides_Apply", RequestRestart)
    end
    -- A jump to one setting (search result, "Open Settings" notice) lands on
    -- a row Only differences may hide: the filter goes off first.
    local nav = EllesmereUI.NavigateToElementSettings
    if nav then
        EllesmereUI.NavigateToElementSettings = function(...)
            if S.active and S.onlyDiff then
                S.onlyDiff = false
                UpdateOnlyButton()
                if EllesmereUI.SetInlineRowFilter then EllesmereUI.SetInlineRowFilter(nil) end
            end
            return nav(...)
        end
    end
    if EllesmereUI.SpecOverrides_CondTransition then
        hooksecurefunc(EllesmereUI, "SpecOverrides_CondTransition", RequestRestart)
    end
    -- A context change (party, instance, keybind tier) that flips only B's
    -- ladder never transitions A: B's group is resolved again on every
    -- recheck. In combat the recheck defers and its regen drain lands here.
    if EllesmereUI.Conditions_Recheck then
        hooksecurefunc(EllesmereUI, "Conditions_Recheck", function()
            if S.active and not InCombatLockdown() and ResolveBGid() ~= S.bGid then
                RequestRestart()
            end
        end)
    end
    -- A write can reach other pages (shared keys, other selections): once
    -- the writes go quiet for a second, the written modules are counted
    -- again, so tab pills and the sidebar follow without a page change.
    local flushGen = 0
    local function RequestPassFlush()
        flushGen = flushGen + 1
        local gen = flushGen
        C_Timer.After(1, function()
            if gen ~= flushGen or not S.active then return end
            if S.peeking or EllesmereUI._sliderDragging then RequestPassFlush(); return end
            for folder in pairs(S.passDirty) do
                S.passDirty[folder] = nil
                RunPass(folder)
            end
        end)
    end
    -- A slider drag writes without a page refresh: every widget write
    -- re-marks, and the written module's raw count is recomputed.
    local function OnWrite()
        if not S.active then return end
        local module = EllesmereUI:GetActiveModule()
        if module and (S.copies[module] or ROOT_MODULES[module]) then S.dirty[module] = true end
        -- The live walk recounts only the page on screen; the module's
        -- other pages follow with the quiet flush (or the next page change).
        if module then S.passDirty[module] = true; RequestPassFlush() end
        RequestWalk()
    end
    if EllesmereUI._NotifySettingWrite then
        hooksecurefunc(EllesmereUI, "_NotifySettingWrite", OnWrite)
    end
    -- Checklist clicks and drops skip _NotifySettingWrite (opt-in there,
    -- opts.notifyWrites): the list widgets tell Compare directly.
    EllesmereUI.CompareWrite = OnWrite
    if EllesmereUI.SwitchProfile then
        hooksecurefunc(EllesmereUI, "SwitchProfile", function() if S.active then End() end end)
    end
    if EllesmereUI.DeleteProfile then
        hooksecurefunc(EllesmereUI, "DeleteProfile", function(name)
            if S.active and (name == S.bName or name == S.aName) then End() end
        end)
    end
    if EllesmereUI.RenameProfile then
        hooksecurefunc(EllesmereUI, "RenameProfile", function(old)
            if S.active and (old == S.bName or old == S.aName) then End() end
        end)
    end
    -- Unconditional: a start still building (S.active not yet set) ends too.
    -- Not while Unlock Mode opens (it hides the panel): compare keeps running
    -- and shows its ghosts there (Ghosts.OnUnlock ends it if the panel stays shut).
    EllesmereUI:RegisterOnHide(function()
        if not Ghosts.UnlockOpen() then End() end
    end)
    if EllesmereUI.RegisterUnlockModeListener then
        EllesmereUI:RegisterUnlockModeListener("EUI_ProfileCompare", Ghosts.OnUnlock)
    end
    -- A bar created in Unlock Mode registers its element late: B is read again.
    if EllesmereUI.RegisterUnlockElements then
        hooksecurefunc(EllesmereUI, "RegisterUnlockElements", Ghosts.QueueRefresh)
    end
end

-------------------------------------------------------------------------------
--  Start / End
-------------------------------------------------------------------------------
-- keep: a restart (Start right after) keeps the shown counts, the row
-- filter and the expanded sections until the new pass has finished.
End = function(keep)
    local wasPeeking = S.peeking
    local peekBuilt = S.peekBuild
    Ov.PeekSwap(false)
    S.peeking, S.onlyInA, S.peekBuild, S.peekGone = false, false, nil, nil
    Take.Close()
    Spells.ClearMarks()
    if EllesmereUI.SetStrike then ClearStrikes() end
    S.active = false
    if EllesmereUI._specOvBtnPageState then EllesmereUI._specOvBtnPageState() end
    S.token = S.token + 1
    if S.cancelPass then S.cancelPass(); S.cancelPass = nil end
    S.passDone, S.filterPending = false, false
    wipe(S.rows); wipe(S.passDirty); wipe(passQueue)
    S.listSig = nil
    wipe(S.copies); wipe(S.raw); wipe(S.rawN); wipe(S.dirty)
    S.aRoot, S.bRoot, S.bGid, S.root, S.spellB = nil, nil, nil, nil, nil
    S.ovA, S.ovB, S.ovName = nil, nil, nil
    wipe(S.ovCand); wipe(S.ovCond); wipe(S.ovSig); wipe(S.peekCopies)
    for region in pairs(marked) do HideMark(region) end
    if previewHint then previewHint:Hide() end
    InvalidateMenus(true)
    UpdateSelectorBadges()
    -- A restart keeps the strip in place (no layout jump) until Start shows it.
    if not keep then
        Ghosts.Hide()
        if banner then
            if EllesmereUI.SetCompareStrip then EllesmereUI.SetCompareStrip(nil) end
            banner:Hide()
        end
        WindowFrame(false)
        PushCounts(true)
        if EllesmereUI.SetInlineRowFilter then EllesmereUI.SetInlineRowFilter(nil) end
        if EllesmereUI.SetCompareExpand then EllesmereUI.SetCompareExpand(false) end
    end
    -- A peek showing B's build: the page is built under A again.
    if peekBuilt then EllesmereUI:RefreshPage(true)
    elseif wasPeeking and CanFastRefresh() then EllesmereUI:RefreshPage() end
    if wasPeeking then PeekKeep.GoldBack() end
    -- the CDM preview gives up the places it kept for B's spells
    local pf = EllesmereUI._cdmHeaderPreview
    local kept = not keep and pf and (pf._extraAsked or 0) > 0
    local repaint = (wasPeeking or kept) and PreviewRepaint(EllesmereUI:GetActiveModule())
    if repaint then pcall(repaint) end
end

Start = function(bName, keep)
    local profiles = ProfilesDB()
    local aName = EllesmereUIDB and (EllesmereUIDB.activeProfile or "Default")
    if not (profiles and aName and bName and profiles[bName]) or bName == aName then return end
    if SessionActive() then return end
    if S.active then End(keep) end
    InstallHooks()
    S.token = S.token + 1
    local token = S.token
    S.aName, S.bName = aName, bName
    S.aRoot, S.bRoot = profiles[aName], profiles[bName]

    local folders, seen = {}, {}
    for _, db in ipairs(Registry() or {}) do
        if db.folder and not seen[db.folder] and type(db.profile) == "table" then
            seen[db.folder] = true
            folders[#folders + 1] = db.folder
        end
    end
    -- Pass 1 builds every copy; pass 2 needs them all (B's Dark Mode tier
    -- reads several modules) to resolve B's conditional, then lays B's
    -- overrides over each copy and counts the raw differences.
    local build, finish = {}, {}
    for i = 1, #folders do
        local folder = folders[i]
        build[i] = function()
            if token ~= S.token then return end
            S.copies[folder] = BuildCopy(folder)
        end
        finish[i] = function()
            if token ~= S.token then return end
            ApplyOverrides(folder)
            Ov.PeekCopy(folder)
            ComputeRaw(folder)
        end
    end
    EllesmereUI.RunBudgeted(build, 8, function()
        if token ~= S.token then return end
        S.bGid = ResolveBGid()
        S.view = EllesmereUI.SpecOverrides_ViewActive
            and EllesmereUI.SpecOverrides_ViewActive() or false
        S.ovOn = Ov.OnNow()
        S.ovShow = S.view or S.ovOn
        BuildRootCopies()
        BuildSpellCopy()
        EllesmereUI.RunBudgeted(finish, 8, function()
            if token ~= S.token then return end
            if not StillValid() then End(); return end
            ComputeRootRaw()
            Ov.Refresh()
            S.active = true
            -- the Settings Overrides button is locked while this runs
            if EllesmereUI._specOvBtnPageState then EllesmereUI._specOvBtnPageState() end
            InvalidateMenus()
            S.filterPending = S.onlyDiff
            if EllesmereUI.SetCompareExpand then EllesmereUI.SetCompareExpand(true) end
            RunPass()
            PushCounts()
            EnsureBanner()
            if EllesmereUI.SetCompareStrip then EllesmereUI.SetCompareStrip(banner, STRIP_H) end
            WindowFrame(true)
            UpdateBanner(IsExcludedPage())
            RequestWalk()
            Ghosts.Refresh()
        end)
    end)
end

-------------------------------------------------------------------------------
--  Picker popup: "Compare '<active>' with [profile]" plus Start. Built once.
-------------------------------------------------------------------------------
local picker, pickerChoice
-- The dropdown's lists, refilled on every open (the profile list changes).
local pickValues, pickKeys = { _noLoc = true }, {}

-- On the shared popup shell (dimmer, Escape, popup scale) in the look of
-- the house confirm popup (EllesmereUI_Popups.lua): title, dim message, a
-- dim Cancel and an accent Start (MakePopupButton). picker is the popup
-- frame; picker._close hides its dimmer.
local function BuildPicker()
    local Close
    local dimmer, f = EllesmereUI.BuildPopupShell("EUIProfileCompare", {
        w = 390, h = 196,
        onEscape = function() Close() end,
        onDimmerDown = function() Close() end,
    })
    dimmer:Hide()
    Close = function() dimmer:Hide() end
    f._dimmer, f._close = dimmer, Close
    local title = EllesmereUI.MakeFont(f, 16, "", 1, 1, 1)
    title:SetPoint("TOP", f, "TOP", 0, -20)
    title:SetText(L("Compare Profiles"))
    local dim = EllesmereUI.TEXT_DIM or { r = 1, g = 1, b = 1, a = 0.7 }
    local msg = EllesmereUI.MakeFont(f, 12, nil, dim.r, dim.g, dim.b, dim.a)
    msg:SetPoint("TOP", title, "BOTTOM", 0, -10)
    msg:SetWidth(330)
    msg:SetJustifyH("CENTER")
    f._msg = msg

    local EG = EllesmereUI.ELLESMERE_GREEN or { r = 1, g = 1, b = 1 }
    local start = EllesmereUI.MakePopupButton(f, "BOTTOMLEFT", f, "BOTTOM", 8, 13,
        EG.r, EG.g, EG.b, 0.9, EG.r, EG.g, EG.b, 1, EG.r, EG.g, EG.b, 0.9, EG.r, EG.g, EG.b, 1)
    start._lbl:SetText(L("Start"))
    start:SetScript("OnClick", function()
        if not pickerChoice then return end
        local b = pickerChoice
        Close()
        Start(b)
    end)
    f._start = start
    local cancel = EllesmereUI.MakePopupButton(f, "BOTTOMRIGHT", f, "BOTTOM", -8, 13,
        1, 1, 1, 0.7, 1, 1, 1, 0.9, 1, 1, 1, 0.5, 1, 1, 1, 0.6)
    cancel._lbl:SetText(L("Cancel"))
    cancel:SetScript("OnClick", function() Close() end)
    EllesmereUI:RegisterOnHide(function() Close() end)
    return f
end

local function SetStartEnabled(on)
    if not picker then return end
    picker._start:SetAlpha(on and 1 or 0.3)
    picker._start:EnableMouse(on)
end

local function OpenPicker()
    local order, profiles = EllesmereUI.GetProfileList()
    local aName = EllesmereUI.GetActiveProfileName()
    for k in pairs(pickValues) do if k ~= "_noLoc" then pickValues[k] = nil end end
    wipe(pickKeys)
    for _, name in ipairs(order or {}) do
        if name ~= aName and profiles and profiles[name] then
            pickValues[name] = name
            pickKeys[#pickKeys + 1] = name
        end
    end
    if #pickKeys == 0 then
        EllesmereUI:ShowConfirmPopup({
            title = L("Compare Profiles"),
            message = L("Create a second profile first."),
            confirmText = L("OK"),
            hideCancel = true,
            onConfirm = function() end,
        })
        return
    end
    if SessionActive() then return end
    picker = picker or BuildPicker()
    pickerChoice = nil
    picker._msg:SetText(Lf("Compare '%1$s' with:", aName))
    if not picker._dd then
        local dd, ddLbl = EllesmereUI.BuildDropdownControl(picker, 240, picker:GetFrameLevel() + 5,
            pickValues, pickKeys,
            function() return pickerChoice end,
            function(v) pickerChoice = v; SetStartEnabled(true) end)
        PP.Point(dd, "TOP", picker._msg, "BOTTOM", 0, -14)
        picker._dd, picker._ddLbl = dd, ddLbl
    elseif picker._dd._invalidateMenu then
        picker._dd._invalidateMenu()
    end
    if picker._ddLbl then picker._ddLbl:SetText(L("Choose a profile")) end
    SetStartEnabled(false)
    picker._dimmer:Show()
end

-- Read by the Settings Overrides button (EUI_SpecOverrides_Popups.lua).
function EllesmereUI.ProfileCompareActive() return S.active end

EllesmereUI.NewInternals(ns, "_profileCompare", {
    OpenPicker = OpenPicker,
    IsActive = function() return S.active end,
    End = function() if S.active then End() end end,
    SpellsBar = function(barKey) return Spells.Bar(barKey) end,
})

-- DEV ONLY: drop before PR. Internals for the in-game self check (the
-- local EllesmereUICompareCheck addon, .claude/tools/cmpcheck).
EllesmereUI._compareDev = {
    S = S, UnderB = UnderB, ReadCfgs = ReadCfgs, RowDiffs = RowDiffs, RowTitle = RowTitle,
    CountRows = CountRows, CollectCfgs = CollectCfgs, CollectSlots = CollectSlots,
    IsExcludedPage = IsExcludedPage, EXCLUDED = EXCLUDED, ROOT_MODULES = ROOT_MODULES,
    SpellsCount = function(...) return Spells.Count(...) end, Spells = Spells,
    WalkNow = function() WalkNow() end, StartPeek = function() StartPeek() end, StopPeek = function() StopPeek() end,
    menuButtons = menuButtons, SelectorEntries = SelectorEntries, Take = Take,
}
