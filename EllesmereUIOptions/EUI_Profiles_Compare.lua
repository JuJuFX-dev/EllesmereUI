if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_Profiles_Compare.lua -- Compare Profiles: rows whose value differs in
--  profile B (picked on the Profiles page) are tinted teal with a bar and a
--  badge whose tooltip lists A's and B's values; a strip under the preview counts
--  them, Hold to Peek shows B on the page, Only differences hides the rest.
--  B is a throwaway copy per module folder. db.profile points at it only inside
--  one synchronous call under pcall (UnderB) and is restored on every path: a
--  swap that outlived the call would let logout, harvest or sync save B as A.
-------------------------------------------------------------------------------
local _, ns = ...
local PP = EllesmereUI.PanelPP
local L, Lf = EllesmereUI.L, EllesmereUI.Lf

-- Marker colour: teal, set apart from the override gold, the conflict red, the
-- default accent (#0CD29D) and the Mage class colour (#3FC7EB, the "Class
-- Colored" accent). The left bar's shape is the main tell, not the hue.
local CMP_R, CMP_G, CMP_B = 0.18, 0.91, 0.82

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

-- Copy of PRIVATE_ADDON_KEYS (EllesmereUI_Profiles.lua, file-local there):
-- per-character data parked in a profile, never compared.
local PRIVATE_KEYS = {
    ["EllesmereUIDataBars"] = { characters = true },
    ["EllesmereUIQoL"]      = { chars = true },
}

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
    root = nil,          -- B's profile-root data swapped in by UnderB (BuildRootCopies)
    peeking = false,
    onlyInA = false,     -- the selected entry of the shown page exists in A only
    onlyDiff = false,    -- Only differences: same rows hidden (kept for the session)
    filterPending = false, -- the next walk applies or lifts that filter
    rows = {},           -- folder -> page -> { n, labels[, variants] } (row counts)
    passDirty = {},      -- folder -> true: written to, count its pages again
    covered = {},        -- folder -> { [fkey] = true }: stored keys some walked row reads
    coveredBy = {},      -- folder -> owner id -> { page, key, keys = { [fkey] = true } }
    restCache = {},      -- folder -> RestMap result (gen = restGen)
    restGen = 0,         -- bumped when covered keys or raw differences change
    entryRest = {},      -- folder -> owner id -> { n, names }: lists of an array entry (EntryRest)
    entryRoots = {},     -- folder -> { [fkey prefix] = true }: arrays compared per entry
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

local function ApplyOverrides(folder)
    local Peek = EllesmereUI.SpecOverrides_PeekEffectiveValues
    local copy = S.copies[folder]
    if not (Peek and copy and S.bRoot) then return end
    local ok, map = pcall(Peek, folder, S.bRoot, S.bGid, S.view)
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
-- pixels) and every other key. The keys no walked row reads become the
-- sidebar's "+" (settings behind another selection, lists, rows the
-- frameless build cannot see); bookkeeping and per-character keys are left out.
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
    S.restGen = S.restGen + 1
end

-- B's profile-root data as the game would load it on a switch. Fonts: B's
-- snapshot, or none (a switch then keeps the current fonts). Colors: only
-- sections set per profile come from B; a shared section reads the same
-- table for both profiles, so it keeps A's (it may pull from A's root).
local ROOT_FIELDS = { "numberFormat", "darkMode", "customColors", "euiAccent" }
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
    -- Profile-root data: the same rule, put back before UnderB returns.
    local r, aRoot = S.root, S.aRoot
    local savedFields, savedFonts
    if r and aRoot then
        savedFields = {}
        for _, f in ipairs(ROOT_FIELDS) do
            savedFields[f] = aRoot[f]
            aRoot[f] = r.fields[f]
        end
        if r.fonts then
            savedFonts = EllesmereUIDB.fonts
            EllesmereUIDB.fonts = r.fonts
            -- Under pcall: nothing between the swap and the put-back may raise.
            if EllesmereUI.InvalidateFontCache then pcall(EllesmereUI.InvalidateFontCache) end
        end
        -- The palette rebuilds lazily from the root fields: drop it so a read
        -- under B rebuilds from B, never from a palette A left behind.
        if r.colorDiff and EllesmereUI.InvalidateColorCache then pcall(EllesmereUI.InvalidateColorCache) end
    end
    local ok, err = pcall(fn, ...)
    for db, real in pairs(saved) do db.profile = real end
    if savedFields then
        for _, f in ipairs(ROOT_FIELDS) do aRoot[f] = savedFields[f] end
    end
    if savedFonts then EllesmereUIDB.fonts = savedFonts end
    S.swapped = nil
    -- Caches filled from B during the call are dropped (each rebuilds from A).
    if savedFields then
        if savedFonts and EllesmereUI.InvalidateFontCache then pcall(EllesmereUI.InvalidateFontCache) end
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
        fn()
    end)
    if v.restore then pcall(v.restore) else pcall(v.setter, key) end
    return ok, inB, key
end

-------------------------------------------------------------------------------
--  Row values and the chip text (briefing 5a.4)
-------------------------------------------------------------------------------
local function Pack(ok, ...)
    if not ok then return nil end
    return { n = select("#", ...), ... }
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
        if gamePP and gamePP.ToPixels then v = gamePP.ToPixels(v) end
    end
    if t == "dropdown" and acc.values ~= nil then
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
    if v == nil then return L("(not set)") end
    return "{...}"
end

-- A row differs only where its control would show something else: a slider
-- value both sides round to the same box text, a pixel slider at the same
-- screen pixel, a dropdown key both resolve to the same entry read as equal.
-- Multi-value getters other than colours compare by value only.
local function AccDiffers(acc, pa, pb)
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
--  The marker: the slot tinted teal (0.2), a 2px teal bar inside its left
--  edge, and a badge in its top-right corner with the number of differing
--  settings. Hovering the badge lists each one with A's and B's value (the
--  house widget tooltip). Its own frame field (_euiCmpMark), one level under
--  the gold override border so both stay visible; the tint is a texture of
--  the slot itself, so it sits under the slot's controls. On a region of the
--  options page pool it rides on the region like SetSlotMark's marks (hidden
--  at the region's reset, re-levelled at its next dress).
-------------------------------------------------------------------------------
local ShowCard, HideCard   -- forward (the table card, below)
local function EnsureMark(region)
    local m = region._euiCmpMark
    if m then
        if m._stale then m._stale = nil; m:SetFrameLevel(region:GetFrameLevel() + 28) end
        return m
    end
    m = CreateFrame("Frame", nil, region)
    m:SetAllPoints()
    m:SetFrameLevel(region:GetFrameLevel() + 28)
    local tint = region:CreateTexture(nil, "BACKGROUND", nil, 7)
    tint:SetAllPoints()
    tint:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.08)
    local bar = m:CreateTexture(nil, "OVERLAY", nil, 6)
    bar:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.95)
    PP.Point(bar, "TOPLEFT", m, "TOPLEFT", 3, -5)
    PP.Point(bar, "BOTTOMLEFT", m, "BOTTOMLEFT", 3, 5)
    PP.Width(bar, 2)
    -- Badge: a round count (EllesmereUI.MakeCountPill, Panel), motion-only
    -- and click-through, as the gold override info badge
    -- (EUI_SpecOverrides_Borders.lua); the slot's top-right corner is empty.
    local badge = EllesmereUI.MakeCountPill(m, 14, 10, { CMP_R, CMP_G, CMP_B, 0.9 }, { 0.02, 0.06, 0.06, 1 })
    badge:SetPoint("TOPRIGHT", m, "TOPRIGHT", -4, -3)
    badge:SetScript("OnEnter", function()
        badge:SetFill(CMP_R, CMP_G, CMP_B, 1)
        if m._diffs then ShowCard(badge, m._title, m._diffs) end
    end)
    badge:SetScript("OnLeave", function()
        badge:SetFill(CMP_R, CMP_G, CMP_B, 0.9)
        HideCard()
    end)
    badge:SetMouseClickEnabled(false)
    m._tint, m._count = tint, badge
    region._euiCmpMark = m
    local Pool = EllesmereUI._Pool
    if Pool and Pool.Gen and Pool.Gen(region) then
        Pool.Attach(region, m, "_euiCmpMark", function(h)
            h._stale = true
            if h._tint then h._tint:Hide() end
        end)
    end
    return m
end

-- Every region with a shown mark, so the end of the mode clears cached
-- (hidden) pages too, not only the one on screen.
local marked = setmetatable({}, { __mode = "k" })

local function HideMark(region)
    local m = region._euiCmpMark
    if m then
        m:Hide()
        m._tint:Hide()
        m._diffs = nil
    end
    marked[region] = nil
end

local GREY, TEAL = "|cffb4b4bc", "|cff2ee8d1"

-- Card lines: the setting, then A's and B's value under each profile's name.
-- A slot with one setting named like the slot skips the setting line.
local function CardText(title, diffs)
    local esc = function(s) return (tostring(s or ""):gsub("|", "||")) end
    local lines = { "|cffffffff" .. esc(title) .. "|r" }
    local aName, bName = esc(S.aName or "A"), esc(S.bName or "B")
    for i = 1, #diffs do
        local d = diffs[i]
        if #diffs > 1 or d.part ~= title then
            lines[#lines + 1] = esc(d.part)
        end
        lines[#lines + 1] = "   " .. GREY .. aName .. ":|r  " .. esc(d.a)
        lines[#lines + 1] = "   " .. TEAL .. bName .. ":  " .. esc(d.b) .. "|r"
    end
    return table.concat(lines, "\n")
end

-- diffs: { { part, a, b }, ... } in the slot's accessor order.
local function ShowMark(region, title, diffs)
    local m = EnsureMark(region)
    m._diffs, m._title = diffs, title
    m._count:SetCount(tostring(#diffs))
    m._card = CardText(title, diffs)
    m._cardFoot = Lf("'%1$s' is the active profile.", S.aName or "?")
    m._tint:Show()
    m:Show()
    marked[region] = true
end

-- The badge's card: a table (setting | A | B) in the house tooltip look
-- (MakeTooltipLook / PaintTooltipLook), under the badge. Its own frame: the
-- widget tooltip holds one text block. Built once, cells pooled; parented to
-- the panel body so it follows the Window Scale.
local card, cardCells, cardFoot = nil, {}, nil
local CARD_PAD, CARD_GAP, CARD_ROW = 8, 14, 15

local function CardCell(i)
    local fs = cardCells[i]
    if not fs then
        fs = EllesmereUI.MakeFont(card, 11, nil, 1, 1, 1, 0.85)
        fs:SetJustifyH("LEFT")
        fs:SetWordWrap(false)
        cardCells[i] = fs
    end
    return fs
end

-- header: the column names (default Setting | A | B).
ShowCard = function(owner, title, diffs, header)
    if not card then
        card = CreateFrame("Frame", nil, EllesmereUI._panelBody or UIParent)
        card:SetFrameStrata("TOOLTIP")
        card:SetFrameLevel(200)
        EllesmereUI.MakeTooltipLook(card)
        cardFoot = EllesmereUI.MakeFont(card, 9, nil, 1, 1, 1, 0.5)
        cardFoot:SetJustifyH("LEFT")
    end
    -- rows: the title, the header, one per setting
    local rows = { { title or "", "", "" }, header or { L("Setting"), S.aName or "A", S.bName or "B" } }
    for i = 1, #diffs do
        local d = diffs[i]
        rows[#rows + 1] = { tostring(d.part or ""), tostring(d.a or ""), tostring(d.b or "") }
    end
    local colW, n = { 0, 0, 0 }, 0
    for r = 1, #rows do
        for c = 1, 3 do
            n = n + 1
            local fs = CardCell(n)
            fs:SetText((rows[r][c]:gsub("|", "||")))
            if r == 1 then fs:SetTextColor(1, 1, 1, 1)
            elseif r == 2 then fs:SetTextColor(1, 1, 1, 0.5)
            elseif c == 3 then fs:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
            else fs:SetTextColor(1, 1, 1, 0.85) end
            -- the title spans the row: it does not widen the first column
            if r > 1 then colW[c] = math.max(colW[c], math.min(fs:GetStringWidth() or 0, 160)) end
        end
    end
    for i = n + 1, #cardCells do cardCells[i]:Hide() end
    local x = { CARD_PAD, CARD_PAD + colW[1] + CARD_GAP, CARD_PAD + colW[1] + colW[2] + 2 * CARD_GAP }
    local w = x[3] + colW[3] + CARD_PAD
    n = 0
    for r = 1, #rows do
        local y = -CARD_PAD - (r - 1) * CARD_ROW - (r > 2 and 4 or 0)
        for c = 1, 3 do
            n = n + 1
            local fs = cardCells[n]
            fs:ClearAllPoints()
            fs:SetPoint("TOPLEFT", card, "TOPLEFT", x[c], y)
            if r == 1 then fs:SetWidth(0) else fs:SetWidth(colW[c] + 1) end
            fs:SetShown(rows[r][c] ~= "")
        end
    end
    local h = CARD_PAD + #rows * CARD_ROW + 4
    cardFoot:ClearAllPoints()
    cardFoot:SetPoint("TOPLEFT", card, "TOPLEFT", CARD_PAD, -h - 2)
    cardFoot:SetText(Lf("'%1$s' is the active profile.", S.aName or "?"))
    w = math.max(w, (cardCells[1]:GetStringWidth() or 0) + 2 * CARD_PAD, (cardFoot:GetStringWidth() or 0) + 2 * CARD_PAD)
    card:SetSize(w, h + 14 + CARD_PAD)
    card:ClearAllPoints()
    card:SetPoint("TOPRIGHT", owner, "BOTTOMRIGHT", 0, -4)
    card:SetClampedToScreen(true)
    card:Show()
    if EllesmereUI.PaintTooltipLook then EllesmereUI.PaintTooltipLook(card) end
end

HideCard = function()
    if card then card:Hide() end
end

-------------------------------------------------------------------------------
--  Strip: one line in the page stack under the preview (or the tabs), placed
--  by EllesmereUI.SetCompareStrip (Panel): "Comparing", a pill per profile
--  (a dot on the one the page shows, B while peeking), the status line, Only
--  differences, Hold to Peek and Close. A "Preview: <profile>" hint sits at
--  the top right of the content header when the page has one.
-------------------------------------------------------------------------------
local STRIP_H, STRIP_BOX_H, NAME_MAX_W = 46, 32, 170
local banner, bannerText, bannerStatus, previewHint
local End, RequestWalk, Start   -- forward

local function BannerButton(parent, w, text)
    local btn = CreateFrame("Button", nil, parent)
    btn:SetSize(w, 24)
    local bg = EllesmereUI.SolidTex(btn, "BACKGROUND", 0.10, 0.10, 0.11, 0.9)
    bg:SetAllPoints()
    local brd = EllesmereUI.MakeRoundedBorder(btn, 1, 1, 1, 0.22, bg)
    local lbl = EllesmereUI.MakeFont(btn, 11, nil, 1, 1, 1, 0.9)
    lbl:SetPoint("CENTER")
    lbl:SetText(text)
    -- _rest: the border colour off hover (a toggle keeps teal while on).
    btn._rest = { 1, 1, 1, 0.22 }
    btn:SetScript("OnEnter", function() if brd and brd.SetColor then brd:SetColor(CMP_R, CMP_G, CMP_B, 0.8) end end)
    btn:SetScript("OnLeave", function()
        local c = btn._rest
        if brd and brd.SetColor then brd:SetColor(c[1], c[2], c[3], c[4]) end
    end)
    btn._lbl, btn._brd, btn._bg = lbl, brd, bg
    return btn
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

-- Modules whose content-header preview re-reads through the widget refresh
-- list, so a peek shows B there too. Empty until checked in game per module:
-- the hint never claims B for a preview that keeps A.
local PEEK_PREVIEW = {}

local function UpdatePreviewHint()
    if not previewHint then return end
    local hdr = EllesmereUI._contentHeader
    if not (S.active and hdr and hdr:IsShown() and hdr:GetHeight() > 2) then
        previewHint:Hide()
        return
    end
    local onB = S.peeking and PEEK_PREVIEW[EllesmereUI:GetActiveModule() or ""]
    previewHint._name = onB and S.bName or S.aName or "?"
    previewHint._text:SetText(Lf("Preview: %1$s", previewHint._name))
    previewHint._text:SetTextColor(onB and CMP_R or 1, onB and CMP_G or 1, onB and CMP_B or 1, onB and 1 or 0.8)
    previewHint:SetPillWidth(math.min(previewHint._text:GetStringWidth() or 0, NAME_MAX_W + 50) + 16)
    previewHint:ClearAllPoints()
    previewHint:SetPoint("TOPRIGHT", hdr, "TOPRIGHT", -12, -8)
    previewHint:SetFrameLevel(hdr:GetFrameLevel() + 40)
    previewHint:Show()
end

-- A profile pill: the name cut to NAME_MAX_W (full name in the tooltip),
-- a small dot while the page shows this profile.
local function SetProfilePill(p, name, shown)
    p._name = name or "?"
    p._text:SetWidth(0)
    p._text:SetText(p._name)
    local w = math.min(p._text:GetStringWidth() or 0, NAME_MAX_W)
    p._text:SetWidth(w)
    p._dot:SetShown(shown)
    p._text:ClearAllPoints()
    p._text:SetPoint("LEFT", p, "LEFT", shown and 18 or 9, 0)
    p:SetPillWidth(w + (shown and 27 or 18))
    local r, g, b = 1, 1, 1
    if p._isB then r, g, b = CMP_R, CMP_G, CMP_B end
    p:SetFill(r, g, b, shown and 0.16 or 0.06)
end

local function UpdateShows()
    if not banner then return end
    SetProfilePill(banner._pillA, S.aName, not S.peeking)
    SetProfilePill(banner._pillB, S.bName, S.peeking)
    UpdatePreviewHint()
end

-- Only differences: a switch (a pill track with a round knob, teal while on)
-- and its label; the whole width clicks. Not BuildToggleControl: that one
-- reports a setting write and an undo step, and this writes no setting.
local function BannerToggle(parent, text)
    local btn = CreateFrame("Button", nil, parent)
    btn:SetHeight(24)
    local track = EllesmereUI.MakePill(btn, 14)
    track:SetPillWidth(28)
    track:SetPoint("LEFT", btn, "LEFT", 0, 0)
    local knob = EllesmereUI.MakePill(track, 10, "OVERLAY", 7)
    btn._track, btn._knob = track, knob
    local lbl = EllesmereUI.MakeFont(btn, 11, nil, 1, 1, 1, 0.9)
    lbl:SetPoint("LEFT", track, "RIGHT", 7, 0)
    lbl:SetText(text)
    btn:SetWidth(28 + 7 + (lbl:GetStringWidth() or 90) + 2)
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
    btn._knob:SetPoint("LEFT", btn._track, "LEFT", on and 16 or 2, 0)
end

local function HoverTip(f, textFn)
    f:EnableMouse(true)
    if f.SetMouseClickEnabled then f:SetMouseClickEnabled(false) end
    f:SetScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then EllesmereUI.ShowWidgetTooltip(self, textFn()) end
    end)
    f:SetScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
end

local function ProfilePill(parent, isB)
    local p = EllesmereUI.MakePill(parent, 20, "ARTWORK", 1)
    p._isB = isB
    local fs = EllesmereUI.MakeFont(p, 12, nil, 1, 1, 1, 0.9)
    if isB then fs:SetTextColor(CMP_R, CMP_G, CMP_B, 1) end
    fs:SetWordWrap(false)
    fs:SetJustifyH("LEFT")
    p._text = fs
    local dot = EllesmereUI.MakePill(p, 6, "OVERLAY", 7)
    dot:SetPoint("LEFT", p, "LEFT", 8, 0)
    if isB then dot:SetFill(CMP_R, CMP_G, CMP_B, 1) else dot:SetFill(1, 1, 1, 1) end
    p._dot = dot
    HoverTip(p, function() return p._name or "" end)
    return p
end

local function EnsureBanner()
    if banner then return banner end
    banner = CreateFrame("Frame", nil, EllesmereUI._panelBody or UIParent)
    banner:SetSize(800, STRIP_H)
    local pad = EllesmereUI.CONTENT_PAD or 45
    local box = CreateFrame("Frame", nil, banner)
    box:SetPoint("TOPLEFT", banner, "TOPLEFT", pad - 12, -10)
    box:SetPoint("TOPRIGHT", banner, "TOPRIGHT", -(pad - 12), -10)
    box:SetHeight(STRIP_BOX_H)
    local bg = box:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.06, 0.065, 0.92)
    EllesmereUI.MakeRoundedBorder(box, CMP_R, CMP_G, CMP_B, 0.55, bg)
    banner._box = box
    bannerText = EllesmereUI.MakeFont(box, 13, nil, CMP_R, CMP_G, CMP_B, 1)
    bannerText:SetPoint("LEFT", box, "LEFT", 12, 0)
    bannerText:SetText(L("Comparing"))
    HoverTip(box, function()
        return Lf("Comparing '%1$s' with '%2$s'", S.aName or "?", S.bName or "?") .. "\n"
            .. L("Hover a badge for both values; positions show in the sidebar tooltip.")
    end)
    local pillA = ProfilePill(box, false)
    pillA:SetPoint("LEFT", bannerText, "RIGHT", 10, 0)
    local vs = EllesmereUI.MakeFont(box, 11, nil, 1, 1, 1, 0.45)
    vs:SetPoint("LEFT", pillA, "RIGHT", 6, 0)
    vs:SetText(L("vs"))
    local pillB = ProfilePill(box, true)
    pillB:SetPoint("LEFT", vs, "RIGHT", 6, 0)
    banner._pillA, banner._pillB = pillA, pillB

    local close = BannerButton(box, 74, L("Close"))
    close:SetPoint("RIGHT", box, "RIGHT", -6, 0)
    close:SetScript("OnClick", function() End() end)

    -- Press and hold: the page shows B while the button is down. Every
    -- release path (mouse up anywhere, the banner hiding) shows A again.
    local peek = BannerButton(box, 96, L("Hold to Peek"))
    peek:SetPoint("RIGHT", close, "LEFT", -8, 0)
    peek:SetScript("OnMouseDown", function() StartPeek() end)
    peek:SetScript("OnMouseUp", function() StopPeek() end)
    peek:SetScript("OnHide", function() StopPeek() end)
    peek:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            EllesmereUI.ShowWidgetTooltip(self, L("Shows the other profile's values on this page while held. Nothing is changed."))
        end
    end)
    peek:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._peek = peek

    local only = BannerToggle(box, L("Only differences"))
    only:SetPoint("RIGHT", peek, "LEFT", -14, 0)
    only:SetScript("OnClick", function()
        S.onlyDiff = not S.onlyDiff
        UpdateOnlyButton()
        S.filterPending = true
        RequestWalk()
    end)
    only:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            EllesmereUI.ShowWidgetTooltip(self, L("Hides every row that is the same in both profiles."))
        end
    end)
    only:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._only = only
    UpdateOnlyButton()

    -- One line, cut at the controls; the whole text in the tooltip.
    local status = CreateFrame("Frame", nil, box)
    status:SetPoint("LEFT", pillB, "RIGHT", 14, 0)
    status:SetPoint("RIGHT", only, "LEFT", -14, 0)
    status:SetHeight(STRIP_BOX_H)
    bannerStatus = EllesmereUI.MakeFont(status, 12, nil, 1, 1, 1, 0.75)
    bannerStatus:SetPoint("LEFT", status, "LEFT", 0, 0)
    bannerStatus:SetPoint("RIGHT", status, "RIGHT", 0, 0)
    bannerStatus:SetJustifyH("LEFT")
    bannerStatus:SetWordWrap(false)
    HoverTip(status, function() return bannerStatus:GetText() or "" end)

    previewHint = EllesmereUI.MakePill(banner, 20, "ARTWORK", 1)
    previewHint:SetFill(1, 1, 1, 0.08)
    previewHint._text = EllesmereUI.MakeFont(previewHint, 11, nil, 1, 1, 1, 0.8)
    previewHint._text:SetPoint("LEFT", previewHint, "LEFT", 8, 0)
    previewHint._text:SetPoint("RIGHT", previewHint, "RIGHT", -8, 0)
    previewHint._text:SetWordWrap(false)
    HoverTip(previewHint, function()
        return Lf("The preview shows '%1$s'.", previewHint._name or "?")
    end)
    previewHint:Hide()
    banner:Hide()
    return banner
end

-- Unlock Mode anchors that differ, by name (Global Settings counts them).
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

-- lists: names of the stored lists without a row that differ on this page
-- (RestMap); they are in pageN and named after the count.
local function UpdateBanner(excluded, pageN, restN, grayN, lists)
    if not banner then return end
    UpdateShows()
    local s
    local module = EllesmereUI:GetActiveModule()
    local rootN = excluded and module and ROOT_MODULES[module] and S.rawN[module] or 0
    if rootN > 0 then
        local names = AnchorNames(S.raw[module])
        if #names > 0 then
            s = Lf("Unlock Mode anchors differ: %1$s", table.concat(names, ", "))
        else
            s = Lf("%1$d Unlock Mode layout differences.", rootN)
        end
    elseif excluded then
        s = L("Pick a module in the sidebar to compare its settings.")
    elseif S.onlyInA then
        s = Lf("This entry exists only in '%1$s'.", S.aName or "?")
    elseif restN and restN > 0 then
        s = Lf("%1$d rows differ here, %2$d more elsewhere in this module.", pageN, restN)
    else
        s = Lf("%1$d rows differ on this page.", pageN)
    end
    if lists and #lists > 0 and not excluded and not S.onlyInA then
        s = s .. "  " .. Lf("Stored without a row: %1$s", table.concat(lists, ", "))
    end
    if grayN and grayN > 0 then
        s = s .. "  " .. Lf("%1$d rows not compared.", grayN)
    end
    if not S.passDone and not excluded then
        s = s .. "  " .. L("Counting the other pages...")
    end
    bannerStatus:SetText(s)
    if banner._peek then banner._peek:SetShown(not excluded) end
    if banner._only then banner._only:SetShown(not excluded) end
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

-- Visible slots with a capture cfg, in walk order; every other visible frame
-- loses a stale marker on the way (pooled regions change use).
local function CollectSlots(frame, out, forceOff)
    local cfg = frame._captureCfg
    if cfg and not cfg.noCapture and not forceOff then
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
-- accessors also read their gate (GatedOff).
local function ReadCfgs(cfgs)
    local vals = {}
    for i = 1, #cfgs do
        local accs = Accessors(cfgs[i])
        local row = {}
        for j = 1, #accs do
            local acc = accs[j]
            row[j] = ReadAccessor(acc)
            if acc.cmpGate then
                local ok, on = pcall(acc.cmpGate)
                row.gate = row.gate or {}
                row.gate[j] = ok and on == true
            end
        end
        vals[i] = row
    end
    return vals
end

local function RowTitle(cfg)
    local accs = Accessors(cfg)
    return L(cfg.text or (accs[1] and accs[1].text) or "Setting")
end

-- The settings of one row that differ ({ part, a, b } in accessor order), or nil.
local function RowDiffs(cfg, aRow, bRow)
    local accs = Accessors(cfg)
    local diffs
    for j = 1, #accs do
        local acc = accs[j]
        if not GatedOff(acc, j, aRow, bRow) and AccDiffers(acc, aRow[j], bRow[j]) then
            diffs = diffs or {}
            diffs[#diffs + 1] = {
                part = L(acc.text or cfg.text or "Value"),
                a = ChipText(acc, aRow[j]) or "?",
                b = ChipText(acc, bRow[j]) or "?",
            }
        end
    end
    return diffs
end

-- The stored keys a set of rows reads (one trace for all of them), added to
-- S.covered per module, and per owner (the page and selector entry the rows
-- are on) for RestMap.
local function CoverReads(cfgs, ownerFolder, page, key)
    local SlotReads = EllesmereUI.SpecOverrides_SlotReads
    if not SlotReads or #cfgs == 0 then return end
    local owned
    if ownerFolder and page then
        local by = S.coveredBy[ownerFolder]
        if not by then by = {}; S.coveredBy[ownerFolder] = by end
        local oid = page .. PS .. tostring(key)
        owned = by[oid]
        if not owned then owned = { page = page, key = key, keys = {} }; by[oid] = owned end
    end
    S.restGen = S.restGen + 1
    local accs = {}
    for i = 1, #cfgs do
        local list = Accessors(cfgs[i])
        for j = 1, #list do accs[#accs + 1] = list[j] end
    end
    for fkey in pairs(SlotReads({ accessors = accs })) do
        local folder = fkey:match("^([^" .. FS .. "]+)" .. FS)
        if folder then
            local set = S.covered[folder]
            if not set then set = {}; S.covered[folder] = set end
            set[fkey] = true
            -- colour leaves are one raw entry above their r/g/b reads
            local parent = fkey:match("^(.*)" .. PS .. "[rgba]$")
            if parent then set[parent] = true end
            if owned and folder == ownerFolder then
                owned.keys[fkey] = true
                if parent then owned.keys[parent] = true end
            end
        end
    end
end

-- Slots whose getters read no traced key (the banner's "not compared"):
-- needs the public SlotReads. Kept until the page or the selection changes
-- (a forced refresh), not rebuilt every walk.
local coveredCache = nil
local function SlotInfo(slots, module, page, key)
    local SlotReads = EllesmereUI.SpecOverrides_SlotReads
    if not SlotReads then return nil end
    if not coveredCache then
        local noReads, cfgs = {}, {}
        coveredCache = { noReads = noReads }
        for i = 1, #slots do
            local cfg = slots[i]._captureCfg
            cfgs[i] = cfg
            if next(SlotReads(cfg)) == nil then noReads[cfg] = true end
        end
        CoverReads(cfgs, module, page, key)
    end
    return coveredCache
end

-------------------------------------------------------------------------------
--  Stored differences no row reads (lists), mapped to the page whose rows
--  read most keys under the deepest read path above them. A top-level path
--  read by several pages maps nowhere; a key with no read path above it is
--  not counted. Each group (segment below that path) counts one row there.
-------------------------------------------------------------------------------
local PARENT = "^(.*)" .. PS .. "[^" .. PS .. "]*$"
local NO_REST = { n = 0, names = {} }

local function RestMap(folder)
    local c = S.restCache[folder]
    if c and c.gen == S.restGen then return c end
    c = { gen = S.restGen, owners = {} }
    S.restCache[folder] = c
    local raw, set, by = S.raw[folder], S.covered[folder], S.coveredBy[folder]
    if not (raw and by) then return c end
    local pos = POSITION_KEYS[folder]
    local roots = S.entryRoots[folder]
    local pre = {}   -- read path -> owner id -> keys read under it
    for oid, rec in pairs(by) do
        for fkey in pairs(rec.keys) do
            local p = fkey
            while p do
                local t = pre[p]
                if not t then t = {}; pre[p] = t end
                t[oid] = (t[oid] or 0) + 1
                p = p:match(PARENT)
            end
        end
    end
    local topPat = "^[^" .. FS .. "]+" .. FS .. "([^" .. PS .. "]+)"
    local segPat = "^([^" .. PS .. "]+)"
    for fkey in pairs(raw) do
        local top = fkey:match(topPat)
        local inRoot = false
        if roots then
            local q = fkey:match(PARENT)
            while q and not inRoot do inRoot = roots[q] or false; q = q:match(PARENT) end
        end
        if not (set and set[fkey]) and not (pos and top and pos[top]) and not inRoot then
            local p = fkey:match(PARENT)
            while p do
                local t = pre[p]
                if t then
                    local best, bn, owners = nil, -1, 0
                    for oid, n in pairs(t) do
                        owners = owners + 1
                        if n > bn or (n == bn and oid < best) then best, bn = oid, n end
                    end
                    if p:find(PS, 1, true) or owners == 1 then
                        local group = fkey:sub(#p + 2):match(segPat)
                        local o = c.owners[best]
                        if not o then
                            o = { page = by[best].page, key = by[best].key, n = 0, names = {}, seen = {} }
                            c.owners[best] = o
                        end
                        if group and not o.seen[group] then
                            o.seen[group] = true
                            o.n = o.n + 1
                            o.names[#o.names + 1] = group
                        end
                    end
                    break
                end
                p = p:match(PARENT)
            end
        end
    end
    for _, o in pairs(c.owners) do table.sort(o.names) end
    return c
end

-- One page's (or selector entry's) mapped groups: { n, names }.
local function RestOf(folder, page, key)
    if not (folder and page) then return NO_REST end
    local oid = page .. PS .. tostring(key)
    local er = S.entryRest[folder]
    if er and er[oid] then return er[oid] end
    return RestMap(folder).owners[oid] or NO_REST
end

-- A page's mapped groups over all its entries: n, labels.
local function RestSum(folder, page)
    local n, labels = 0, {}
    local function add(o)
        n = n + o.n
        for i = 1, #o.names do labels[#labels + 1] = Lf("%1$s (stored, no row)", o.names[i]) end
    end
    for _, o in pairs(RestMap(folder).owners) do
        if o.page == page then add(o) end
    end
    for _, o in pairs(S.entryRest[folder] or {}) do
        if o.page == page then add(o) end
    end
    return n, labels
end

-- A selector whose entries sit in an array (CDM bars, Data Bars: the
-- variants' entryPath(key)): the raw walk pairs them by index, so their
-- row-less fields are compared here entry by entry, A's entry against B's
-- entry with the same key. Each first-level field of the entry that no row
-- of this entry reads and that differs is one group. The array itself is
-- left out of RestMap (S.entryRoots). An entry in A only has none.
local function TableAt(root, path)
    local t = root
    for _, seg in ipairs(path) do
        if type(t) ~= "table" then return nil end
        t = t[seg]
    end
    return t
end

local function EntryRest(folder, page, key, inB)
    local PV = EllesmereUI.PageVariants
    local va = PV and PV(folder, page)
    if not (va and va.entryPath) or key == nil then return end
    local pathA = va.entryPath(key)
    if not pathA then return end
    local oid = page .. PS .. tostring(key)
    local er = S.entryRest[folder]
    if not er then er = {}; S.entryRest[folder] = er end
    local segs = {}
    for i = 1, #pathA do segs[i] = tostring(pathA[i]) end
    local prefix = folder .. FS .. table.concat(segs, PS)
    local roots = S.entryRoots[folder]
    if not roots then roots = {}; S.entryRoots[folder] = roots end
    local rootKey = prefix:match(PARENT)
    if rootKey and not roots[rootKey] then roots[rootKey] = true; S.restGen = S.restGen + 1 end
    local o = { page = page, key = key, n = 0, names = {} }
    er[oid] = o
    if inB == false then return end
    local pathB
    UnderB(function()
        local vb = PV(folder, page)
        pathB = vb and vb.entryPath and vb.entryPath(key)
    end)
    if va.restore then pcall(va.restore) elseif va.currentKey ~= nil then pcall(va.setter, va.currentKey) end
    local a = TableAt(LiveProfileOf(folder), pathA)
    local b = pathB and TableAt(S.copies[folder], pathB)
    if type(a) ~= "table" or type(b) ~= "table" then return end
    local read = {}
    local by = S.coveredBy[folder]
    local rec = by and by[oid]
    local cut = #prefix + 2
    for fkey in pairs(rec and rec.keys or {}) do
        if fkey:sub(1, #prefix + 1) == prefix .. PS then
            local seg = fkey:sub(cut):match("^([^" .. PS .. "]+)")
            if seg then read[seg] = true end
        end
    end
    local seen = {}
    for pass = 1, 2 do
        for k in pairs(pass == 1 and a or b) do
            local ks = tostring(k)
            if not seen[ks] and not read[ks] and not (type(k) == "string" and k:sub(1, 1) == "_") then
                seen[ks] = true
                local out = {}
                RawWalk({ v = a[k] }, { v = b[k] }, folder, nil, out, 0)
                if next(out) then
                    o.n = o.n + 1
                    o.names[#o.names + 1] = ks
                end
            end
        end
    end
    table.sort(o.names)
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
    local aVals = ReadCfgs(cfgs)
    local bVals
    local _, inB = UnderBKey(folder, page, function() bVals = ReadCfgs(cfgs) end)
    if inB == false then return OnlyInA() end
    if #cfgs == 0 or not bVals then return n, labels end
    for i = 1, #cfgs do
        if RowDiffs(cfgs[i], aVals[i], bVals[i]) then
            n = n + 1
            labels[#labels + 1] = RowTitle(cfgs[i])
        end
    end
    return n, labels
end

local function CollectCfgs(frame, out)
    local cfg = frame._captureCfg
    if cfg and not cfg.noCapture then out[#out + 1] = cfg end
    local kids = { frame:GetChildren() }
    for i = 1, #kids do
        if kids[i]:IsShown() then CollectCfgs(kids[i], out) end
    end
end

-- Entries of a selector that exist in B only, by the rule of UnderBKey
-- (same key, same identity): { key, text } each, nil without a selector.
-- B's list is read under B; A's selection is put back after (reading the
-- CDM variants clamps the shared bar index to B's bar count).
local function OnlyInBEntries(folder, page)
    local PV = EllesmereUI.PageVariants
    local va = PV and PV(folder, page)
    if not (va and va.keys) then return nil end
    local idA = {}
    for _, k in ipairs(va.keys) do idA[k] = va.identity and va.identity(k) or true end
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
                out[#out + 1] = { key = k, text = text }
            end
        end
    end)
    if va.restore then pcall(va.restore) elseif va.currentKey ~= nil then pcall(va.setter, va.currentKey) end
    return out
end

-- One selector entry's count; the page holds the sum of its entries.
-- keys: the selector's entries now; an entry not counted yet (a cached
-- page whose module allows no hidden build) is listed in r.uncounted until
-- the player selects it (the live walk counts it then). onlyA: the entry
-- exists in A only. Entries in B only count one each (r.onlyB, read again
-- when A's entries change).
local function SetVariant(folder, page, key, n, labels, onlyA)
    local pages = S.rows[folder]
    if not pages then pages = {}; S.rows[folder] = pages end
    local r = pages[page]
    if not (r and r.variants) then r = { variants = {} }; pages[page] = r end
    r.variants[key] = { n = n, labels = labels, onlyA = onlyA or nil }
    local PV = EllesmereUI.PageVariants
    local v = PV and PV(folder, page)
    local keys = v and v.keys or {}
    local sum, all, unc, sig = 0, {}, {}, {}
    for _, k in ipairs(keys) do
        sig[#sig + 1] = tostring(k) .. FS .. tostring(v.identity and v.identity(k))
        local e = r.variants[k]
        if e then
            sum = sum + e.n
            for i = 1, #e.labels do all[#all + 1] = e.labels[i] end
        else
            unc[#unc + 1] = k
        end
    end
    sig = table.concat(sig, PS)
    if r.onlyBSig ~= sig then
        r.onlyB, r.onlyBSig = OnlyInBEntries(folder, page) or {}, sig
    end
    for _, e in ipairs(r.onlyB) do
        sum = sum + 1
        all[#all + 1] = Lf("%1$s (only in '%2$s')", e.text, S.bName or "?")
    end
    r.n, r.labels, r.uncounted = sum, all, unc
end

-------------------------------------------------------------------------------
--  Selector menus: a note pill per entry (its differing rows, or "only in
--  <A>") and greyed entries at the end for B's entries missing in A. UF and
--  Action Bars pass their dropdown button to CompareSelectorMenu (the options
--  ride on ddBtn._menuOpts, EllesmereUI_Widgets.lua BuildDropdownMenu); CDM and
--  Data Bars build their own menus and ask CompareMenuNote/CompareMenuExtras.
--  Every tracked button's _invalidateMenu runs at Start, End and pass end.
-------------------------------------------------------------------------------
local function ShortName(name)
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
    if e.onlyA then return Lf("only in %1$s", ShortName(S.aName)) end
    local n = e.n + RestOf(folder, page, key).n
    if n > 0 then return tostring(n) end
    return nil
end

local function MenuExtras(folder, page)
    if not (S.active and S.passDone) then return nil end
    local r = S.rows[folder] and S.rows[folder][page]
    if not (r and r.onlyB and #r.onlyB > 0) then return nil end
    local out, note = {}, Lf("only in %1$s", ShortName(S.bName))
    for i, e in ipairs(r.onlyB) do out[i] = { text = e.text, note = note } end
    return out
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
-- { text, n (rows + lists; nil: not counted yet), only = profile name }.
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
                out[#out + 1] = { text = text, n = e.n + RestOf(folder, page, k).n }
            else
                out[#out + 1] = { text = text }
            end
        end
    end
    for _, e in ipairs(r.onlyB or {}) do out[#out + 1] = { text = e.text, n = 1, only = S.bName } end
    return out
end

-- The selector's badge: a count of differing entries at the dropdown
-- button's top right corner, motion only; its card lists them (entry | rows
-- | only in). On a pooled button it rides on the button as the row marks do.
local function SelectorBadge(btn)
    local b = btn._euiCmpSel
    if b then
        if b._stale then b._stale = nil; b:SetFrameLevel(btn:GetFrameLevel() + 6) end
        return b
    end
    b = EllesmereUI.MakeCountPill(btn, 16, 10, { CMP_R, CMP_G, CMP_B, 0.9 }, { 0.02, 0.06, 0.06, 1 })
    b:SetPoint("CENTER", btn, "TOPRIGHT", -2, -1)
    b:SetFrameLevel(btn:GetFrameLevel() + 6)
    b:SetScript("OnEnter", function()
        b:SetFill(CMP_R, CMP_G, CMP_B, 1)
        if b._rows then ShowCard(b, b._title, b._rows, { L("Entry"), L("Rows"), L("Only in") }) end
    end)
    b:SetScript("OnLeave", function()
        b:SetFill(CMP_R, CMP_G, CMP_B, 0.9)
        HideCard()
    end)
    b:SetMouseClickEnabled(false)
    btn._euiCmpSel = b
    local Pool = EllesmereUI._Pool
    if Pool and Pool.Gen and Pool.Gen(btn) then
        Pool.Attach(btn, b, "_euiCmpSel", function(h) h._stale = true; h._rows = nil end)
    end
    return b
end

-- Every tracked selector still dressed as one (btn._cmpSel, a Lua key the
-- options pool clears when the button is dressed for something else).
local function UpdateSelectorBadges()
    for btn, info in pairs(menuButtons) do
        if btn._cmpSel == info then
            local entries = S.active and S.passDone and SelectorEntries(info.folder, info.page)
            local n, rows = 0, {}
            for _, e in ipairs(entries or {}) do
                if e.n == nil or e.n > 0 then
                    if e.n then n = n + 1 end
                    local cnt = e.n and (e.only and "-" or tostring(e.n)) or L("not counted yet")
                    rows[#rows + 1] = { part = e.text, a = cnt, b = e.only or "" }
                end
            end
            if n > 0 then
                local b = SelectorBadge(btn)
                b:SetCount(tostring(n))
                b._rows, b._title = rows, Lf("%1$d entries differ", n)
                b:Show()
            elseif btn._euiCmpSel then
                btn._euiCmpSel:Hide()
                btn._euiCmpSel._rows = nil
            end
        end
    end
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
        extraItems = function() return MenuExtras(folder, page) end,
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
EllesmereUI.CompareMenuNote = MenuNote
EllesmereUI.CompareMenuExtras = MenuExtras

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
    CoverReads(cfgs, folder, page, key)
    EntryRest(folder, page, key, not onlyA)
    if key == nil then
        local pages = S.rows[folder]
        if not pages then pages = {}; S.rows[folder] = pages end
        pages[page] = { n = n, labels = labels }
        return
    end
    SetVariant(folder, page, key, n, labels, onlyA)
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
            local rn, rl = RestSum(folder, page)
            local total = (r.n or 0) + rn
            if total > 0 then
                n = n + total
                local labels = {}
                for i = 1, #(r.labels or {}) do labels[#labels + 1] = r.labels[i] end
                for i = 1, #rl do labels[#labels + 1] = rl[i] end
                pn[page], pl[page] = total, labels
            end
        end
        counts[folder] = n
        details[folder] = { pages = pn, labels = pl }
    end
    -- Per selector entry (the sidebar tooltip lists them under the tabs).
    for folder, pages in pairs(S.rows) do
        for page, r in pairs(pages) do
            if r.variants then
                local parts = SelectorEntries(folder, page)
                local line = {}
                for _, e in ipairs(parts or {}) do
                    if e.n and e.n > 0 then line[#line + 1] = e.text .. ": " .. e.n end
                end
                if #line > 0 then
                    local d = details[folder]
                    d.extra = d.extra or {}
                    d.extra[#d.extra + 1] = L(page) .. " - " .. table.concat(line, ", ")
                end
            end
        end
    end
    -- Selector entries of a cached page that could not be built hidden.
    for folder, pages in pairs(S.rows) do
        for page, r in pairs(pages) do
            if r.uncounted and #r.uncounted > 0 then
                local d = details[folder] or { pages = {}, labels = {} }
                details[folder] = d
                d.extra = d.extra or {}
                d.extra[#d.extra + 1] = Lf("%1$s: %2$d entries not counted yet (select them to count).", L(page), #r.uncounted)
            end
        end
    end
    for folder in pairs(POSITION_KEYS) do
        local m = PositionCount(folder)
        if m > 0 then
            local d = details[folder] or { pages = {}, labels = {} }
            details[folder] = d
            d.extra = d.extra or {}
            d.extra[#d.extra + 1] = Lf("Positions differ for %1$d frames (Unlock Mode).", m)
            counts[folder] = counts[folder] or 0
        end
    end
    local names = AnchorNames(S.raw["_EUIGlobal"])
    local gN = S.rawN["_EUIGlobal"] or 0
    if gN > 0 then
        counts["_EUIGlobal"] = #names > 0 and #names or gN
        details["_EUIGlobal"] = { pages = {}, labels = {}, extra = {
            #names > 0 and Lf("Unlock Mode anchors differ: %1$s", table.concat(names, ", "))
                or Lf("%1$d Unlock Mode layout differences.", gN) } }
    end
    fn(counts, details)
    UpdateSelectorBadges()
end

-- Rows that differ in the shown module outside the shown page.
local function ModuleRest(module, page)
    local pages = module and S.rows[module]
    if not (S.passDone and pages) then return nil end
    local n = 0
    for p, r in pairs(pages) do
        if p ~= page then n = n + (r.n or 0) + RestSum(module, p) end
    end
    return n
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
    local recount = next(S.dirty) ~= nil and not EllesmereUI._sliderDragging
    if recount then
        local rebuilt = false
        for folder in pairs(S.dirty) do
            local sm = EllesmereUIDB.syncedModules
            local t = sm and sm[folder]
            if type(t) == "table" and t[S.aName] and t[S.bName] then
                S.copies[folder] = BuildCopy(folder)
                ApplyOverrides(folder)
                rebuilt = true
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
    if ViewActive() ~= S.view then RequestRestart() end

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
    for i = 1, #slots do cfgs[i] = slots[i]._captureCfg end
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    local aVals = ReadCfgs(cfgs)
    local bVals
    local _, inB, selKey = UnderBKey(module, page, function() bVals = ReadCfgs(cfgs) end)
    S.onlyInA = inB == false
    -- Appearance rows also read profile-root data, which the swap reaches but
    -- the trace cannot see: no "not compared" count there.
    local info = (not ROOT_MODULES[module]) and SlotInfo(slots, module, page, selKey) or nil
    if selKey ~= nil then EntryRest(module, page, selKey, inB) end
    local noReads = info and info.noReads

    local pageN, grayN, labels = 0, 0, {}
    for i = 1, #slots do
        local region, cfg = slots[i], cfgs[i]
        local diffs = bVals and RowDiffs(cfg, aVals[i], bVals[i])
        if diffs then
            pageN = pageN + 1
            local title = RowTitle(cfg)
            labels[#labels + 1] = title
            ShowMark(region, title, diffs)
        else
            -- A row whose getters read nothing the swap reaches (account data,
            -- a CVar, a table kept from the page build): counted, not marked.
            if noReads and noReads[cfg] then grayN = grayN + 1 end
            HideMark(region)
        end
    end
    -- An entry in A only: no marks, it counts as one row (the strip says so).
    if S.onlyInA then pageN, labels = OnlyInA() end
    S.pageCount = pageN
    -- Lists without a row mapped to this entry (RestMap): named on the strip.
    local rest = (S.passDone and not S.onlyInA) and RestOf(module, page, selKey) or NO_REST
    -- The page on screen replaces its pass count; on a selector page the
    -- selected entry's count, and the page sum follows.
    if S.passDone and module and page then
        if selKey ~= nil then
            SetVariant(module, page, selKey, pageN, labels, S.onlyInA)
        else
            local pages = S.rows[module]
            if not pages then pages = {}; S.rows[module] = pages end
            pages[page] = { n = pageN, labels = labels }
        end
    end
    PushCounts()
    -- Only differences: applied after the marks of a new page are known, never
    -- on a write (a row would vanish under the control being dragged).
    if S.filterPending then
        S.filterPending = false
        if EllesmereUI.SetInlineRowFilter then
            EllesmereUI.SetInlineRowFilter(S.onlyDiff and RowShowsDiff or nil)
        end
    end
    UpdateBanner(false, pageN + rest.n, ModuleRest(module, page), grayN, rest.names)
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
--  Peek: one synchronous re-read of the page's widgets under B (RefreshPage's
--  fast path, never the forced rebuild), then the real profiles are back
--  while the widgets keep showing B. Release re-reads them under A.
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
end

StartPeek = function()
    if not S.active or S.peeking or IsExcludedPage() or not CanFastRefresh() then return end
    S.peeking = true
    UpdateShows()
    local ok, inB = UnderBKey(EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage(), RefreshWidgetsQuietly)
    if not ok or not inB then StopPeek() end
end

StopPeek = function()
    if not S.peeking then return end
    S.peeking = false
    UpdateShows()
    if CanFastRefresh() then EllesmereUI:RefreshPage() end
end

-------------------------------------------------------------------------------
--  Unlock Mode ghosts: a mover whose stored B position differs by a whole
--  pixel gets a dashed teal frame at B's own point (A's size, a line to the
--  mover); links, pinned and one-sided elements get a label. Read only. A
--  ghost is a child of its mover (fades, hides, leaves in combat with it);
--  only its tag takes the mouse, for hover. Not MakeGhostSet: those ghosts
--  are dragged and write link offsets.
-------------------------------------------------------------------------------
local Ghosts = {}
do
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

    -- B's side, read once per Unlock Mode session (and again after a restart
    -- or a late element registration). Each read runs under B's copies.
    local function Build()
        bT = nil
        local bRoot = S.bRoot
        if not (S.active and bRoot) then return end
        local t = { pos = {}, hidden = {}, pinned = {} }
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
        -- stamp A's links onto B, so there is nothing to compare (anchors nil).
        local links = layer and layer.anchors
        if not links and type(bRoot.unlockLayout) == "table" then links = bRoot.unlockLayout.anchors end
        if type(links) == "table" then
            t.anchors = {}
            for k, v in pairs(links) do t.anchors[k] = FlatAnchor(v) end
        end
        local cdm, ab = S.copies["EllesmereUICooldownManager"], S.copies["EllesmereUIActionBars"]
        local elems = EllesmereUI._unlockRegisteredElements or {}
        UnderB(function()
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
        local fn = EllesmereUI.GetBarLabel
        local ok, s = pcall(fn or tostring, key)
        return ok and s or tostring(key)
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

    local function Dashes(g, w, h)
        local px = Px(g)
        if g._dw == w and g._dh == h and g._dpx == px then return end
        g._dw, g._dh, g._dpx = w, h, px
        local n, step, len = 0, (DASH + GAP) * px, DASH * px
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
        local gx, gy = g:GetCenter()
        local mx, my = m:GetCenter()
        if not (gx and mx) then return end
        local ui = UIParent:GetEffectiveScale()
        local gs, ms = g:GetEffectiveScale() / ui, m:GetEffectiveScale() / ui
        local dx, dy = gx * gs - mx * ms, gy * gs - my * ms
        EllesmereUI.ShowWidgetTooltip(tag, Lf("%1$s puts this element here: %2$d, %3$d from its spot in %4$s.",
            S.bName or "?", math.floor(dx + 0.5), math.floor(dy + 0.5), S.aName or "?"))
    end

    local function MakeGhost(m)
        local g = CreateFrame("Frame", nil, m)
        g:EnableMouse(false)
        g._dash = {}
        local fill = g:CreateTexture(nil, "BACKGROUND")
        fill:SetAllPoints()
        fill:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.10)
        local ln = g:CreateLine(nil, "ARTWORK")
        ln:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.7)
        ln:SetStartPoint("CENTER", m, 0, 0)
        ln:SetEndPoint("CENTER", g, 0, 0)
        g._line = ln
        -- Name tag: the only part that takes the mouse, and only to hover
        -- (clicks reach the mover under it).
        local tag = CreateFrame("Frame", nil, g)
        tag:SetMouseClickEnabled(false)
        tag:SetMouseMotionEnabled(true)
        tag:SetPoint("TOPLEFT", g, "TOPLEFT", 3, -3)
        local fs = tag:CreateFontString(nil, "OVERLAY")
        fs:SetFont(EllesmereUI.EXPRESSWAY or STANDARD_TEXT_FONT, 10, "OUTLINE")
        fs:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
        fs:SetWordWrap(false)
        fs:SetPoint("TOPLEFT")
        tag._fs = fs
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
        f:SetHeight(12)
        local fs = f:CreateFontString(nil, "OVERLAY")
        fs:SetFont(EllesmereUI.EXPRESSWAY or STANDARD_TEXT_FONT, 9, "OUTLINE")
        fs:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
        fs:SetWordWrap(false)
        fs:SetAllPoints()
        fs:SetJustifyH("CENTER")
        f._fs = fs
        return f
    end

    local function SyncKey(key, m)
        local text, place
        local elem = EllesmereUI._unlockRegisteredElements and EllesmereUI._unlockRegisteredElements[key]
        if bT.hidden[key] then
            text = Lf("Only in %s", S.aName or "?")
        elseif bT.pinned[key] then
            text = Lf("%s: attached to another frame", S.bName or "?")
        else
            local live = EllesmereUIDB and EllesmereUIDB.unlockAnchors
            local aL = FlatAnchor(live and live[key])
            local bL = aL
            if bT.anchors then bL = bT.anchors[key] end
            if aL or bL then
                -- Linked in A or B: the link owns the spot, no ghost.
                if not SameLink(aL, bL) then
                    text = bL and Lf("%1$s: anchored to %2$s", S.bName or "?", Label(bL.target))
                        or Lf("%s: not anchored", S.bName or "?")
                end
            else
                local b = bT.pos[key]
                local a = PosFor(key, elem, LiveProfileOf("EllesmereUICooldownManager"),
                    LiveProfileOf("EllesmereUIActionBars"))
                if b and not SamePos(a, b) then
                    place = b
                elseif not b and a then
                    text = Lf("%s: default position", S.bName or "?")
                end
            end
        end
        local lab = labels[key]
        if lab and lab:GetParent() ~= m then lab:Hide(); lab = nil end
        if text then
            if not lab then lab = MakeLabel(m); labels[key] = lab end
            lab._fs:SetText(text)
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
        g:ClearAllPoints()
        g:SetPoint(place.point, UIParent, place.relPoint, place.x * r, place.y * r)
        g._line:SetThickness(math.max(1, 1.5 * Px(g) / (EllesmereUI.PP and EllesmereUI.PP.mult or 1)))
        Dashes(g, w, h)
        g._tag._fs:SetText(S.bName or "")
        g._tag:SetSize(math.min(w - 6, g._tag._fs:GetStringWidth() + 2), 12)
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

    function Ghosts.Sync()
        if not (bT and S.active) then return end
        local uf = _G.EllesmereUnlockMode
        if not uf then return end
        local kids = { uf:GetChildren() }
        for i = 1, #kids do
            local m = kids[i]
            if m._barKey then SyncKey(m._barKey, m) end
        end
    end

    function Ghosts.UnlockOpen()
        return EllesmereUI.IsUnlockModeActive and EllesmereUI:IsUnlockModeActive() and true or false
    end

    function Ghosts.Hide()
        bT = nil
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
    -- A new page: its "not compared" set is traced again, Only differences
    -- is applied to it, and modules written on a variant page count again.
    local function onNewPage()
        coveredCache = nil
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
            if force then
                coveredCache = nil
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
    -- A slider drag writes without a page refresh: every widget write
    -- re-marks, and the written module's raw count is recomputed.
    if EllesmereUI._NotifySettingWrite then
        hooksecurefunc(EllesmereUI, "_NotifySettingWrite", function()
            if not S.active then return end
            local module = EllesmereUI:GetActiveModule()
            if module and (S.copies[module] or ROOT_MODULES[module]) then S.dirty[module] = true end
            -- The live walk recounts only the page on screen; a write can reach
            -- other pages (shared keys, other selections): the module's pages
            -- are counted again at the next page change.
            if module then S.passDirty[module] = true end
            RequestWalk()
        end)
    end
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
    S.peeking, S.onlyInA = false, false
    S.active = false
    S.token = S.token + 1
    if S.cancelPass then S.cancelPass(); S.cancelPass = nil end
    S.passDone, S.filterPending = false, false
    wipe(S.rows); wipe(S.passDirty); wipe(passQueue); wipe(S.covered)
    wipe(S.coveredBy); wipe(S.restCache); wipe(S.entryRest); wipe(S.entryRoots)
    wipe(S.copies); wipe(S.raw); wipe(S.rawN); wipe(S.dirty)
    S.aRoot, S.bRoot, S.bGid, S.root = nil, nil, nil, nil
    coveredCache = nil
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
        PushCounts(true)
        if EllesmereUI.SetInlineRowFilter then EllesmereUI.SetInlineRowFilter(nil) end
        if EllesmereUI.SetCompareExpand then EllesmereUI.SetCompareExpand(false) end
    end
    if wasPeeking and CanFastRefresh() then EllesmereUI:RefreshPage() end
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
            ComputeRaw(folder)
        end
    end
    EllesmereUI.RunBudgeted(build, 8, function()
        if token ~= S.token then return end
        S.bGid = ResolveBGid()
        S.view = EllesmereUI.SpecOverrides_ViewActive
            and EllesmereUI.SpecOverrides_ViewActive() or false
        BuildRootCopies()
        EllesmereUI.RunBudgeted(finish, 8, function()
            if token ~= S.token then return end
            if not StillValid() then End(); return end
            ComputeRootRaw()
            S.active = true
            InvalidateMenus()
            S.filterPending = S.onlyDiff
            if EllesmereUI.SetCompareExpand then EllesmereUI.SetCompareExpand(true) end
            RunPass()
            PushCounts()
            EnsureBanner()
            if EllesmereUI.SetCompareStrip then EllesmereUI.SetCompareStrip(banner, STRIP_H) end
            UpdateBanner(IsExcludedPage(), 0)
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

-- On the shared popup shell (dimmer, Escape, popup scale), as the New
-- Profile popup in EUI_Profiles_Options.lua. picker is the popup frame;
-- picker._close hides its dimmer.
local function BuildPicker()
    local Close
    local dimmer, f = EllesmereUI.BuildPopupShell("EUIProfileCompare", {
        w = 420, h = 170, bump = 1.15,
        onEscape = function() Close() end,
        onDimmerDown = function() Close() end,
    })
    dimmer:Hide()
    Close = function() dimmer:Hide() end
    f._dimmer, f._close = dimmer, Close
    local title = EllesmereUI.MakeFont(f, 15, nil, 1, 1, 1, 1)
    PP.Point(title, "TOP", f, "TOP", 0, -18)
    title:SetText(L("Compare Profiles"))
    local msg = EllesmereUI.MakeFont(f, 12, nil, 1, 1, 1, 0.7)
    PP.Point(msg, "TOP", title, "BOTTOM", 0, -10)
    PP.Width(msg, 380)
    msg:SetJustifyH("CENTER")
    f._msg = msg

    local start = BannerButton(f, 120, L("Start"))
    PP.Point(start, "BOTTOMLEFT", f, "BOTTOM", 8, 16)
    start:SetScript("OnClick", function()
        if not pickerChoice then return end
        local b = pickerChoice
        Close()
        Start(b)
    end)
    f._start = start
    local cancel = BannerButton(f, 120, L("Cancel"))
    PP.Point(cancel, "BOTTOMRIGHT", f, "BOTTOM", -8, 16)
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

EllesmereUI.NewInternals(ns, "_profileCompare", {
    OpenPicker = OpenPicker,
    IsActive = function() return S.active end,
    End = function() if S.active then End() end end,
})
