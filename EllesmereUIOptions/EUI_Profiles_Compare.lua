if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_Profiles_Compare.lua -- Compare Profiles: marks the rows whose value
--  differs in profile B (picked on the Profiles page) and imports them.
--  B is a throwaway copy per module folder. db.profile points at it only inside
--  one synchronous call under pcall (UnderB) and is restored on every path: a
--  swap that outlived the call would let logout, harvest or sync save B as A.
-------------------------------------------------------------------------------
--  For module authors: what a page tells Compare  -- eui-style: allow comment-budget
--  Factory rows, their cogs, inline swatches and gradients count by
--  themselves. Everything below is for the rest; without it a setting is
--  silently not compared (/run EllesmereUI.CompareUnread() while comparing
--  lists those). Each function is described where it is defined.
--
--  A setting no factory control holds:
--    CompareCheckItems   a checklist             CompareGridCell   a checkbox grid's box
--    CompareSetting      behind a button         CompareItems      entries a profile may lack
--    row.cmpRows, opts.cmpRows   the rows of a cog's own popup
--    region._cmpCfg      a cfg (or a function making it) in the place of the
--                        slot's _captureCfg, which stays Spec Overrides'
--    cfg.cmpCfg          the same for one setting inside a cfg
--
--  Fields of a setting's cfg (the first three run under each profile):
--    cmpShown()    false: not on screen there, reads as unset
--    cmpGate()     compared while true in A or B, imported only where true in A
--    cmpUsed()     colors: false: stored but without effect, counts only where B
--                  uses it (CompareColorUsed for an inline swatch)
--    cmpGone(v)    this value means "nothing here"
--    cmpOrder()    a checklist row's drag order: only keys both profiles have count
--    cmpPre        the name before the setting's own on the card
--    cmpNoImport   a reason, or function(bValue) -> reason or nil
--    cmpAsks       true, or function(bValue): the setter opens a question
--    cmpWhole      the setter writes several keys: undo covers the profile
--  The other cmp* and _cmp* names are set by the widgets and by this file.
--
--  A page:
--    CompareRebind(fn)   the getters keep a profile table in an upvalue
--    CompareRowMark, CompareGateRows   rows of an entry that is off or missing
--    CompareTrackMenu    its own selector menu; its rows: CompareMenuNote, -Tip,
--                        -Extras, -Strike, CompareExtraRow
--    _comparePrebuild    true in Compare's hidden build. Skip a part with
--                        "_prebuilding and not _comparePrebuild", never with
--                        _prebuilding alone, or its rows count only once opened
--    RegisterModule: accountWide (true or { [page] = true }: locked),
--    compareRootPages, compareReadPage (EllesmereUI_GlobalSearch.lua)
--
--  Tables on EllesmereUI, by module folder, all optional:
--    _comparePreview     repaints the page's preview (Hold to Peek);
--                        _comparePreviewPages: { [page] = true }, only these
--    _compareAlign       (copy, live, bRoot): numbers B's entries as A does
--    _compareAfter       refills runtime tables from A after a read under B
--    _compareBars        entries only in B, for the import dialog
--    _compareCards, _compareTiles   [folder][page]: the same drawn on the page
--    _compareUnlockElements   (any key) the frames of the profile in use for the
--      map, as a list, read only, UIParent units. key; label, w, h; est: the size is an
--      estimate; point, relPoint, x, y; off: no frame in this profile; own: the
--      spot is this line's, not the registered element's; scale: the frame's
--      own scale; ins: { left, right, top, bottom } between frame and visible
--      art; place(pos): pos moved to where the module really puts the frame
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

-- Pages the mode cannot compare, greyed and locked while it runs
-- (EllesmereUI.CompareLocked): every row is account-wide or per character, or
-- the page has no row Compare reads (Talent Reminders). Appearance is locked as
-- a whole: its settings span every module and are not imported. A page with
-- only some account-wide rows is not listed. A module that is account-wide as a
-- whole says so itself (accountWide in its RegisterModule).
local EXCLUDED = {
    ["_EUIProfiles"] = true,
    ["_EUIPatchNotes"] = true,
    ["_EUIGlobal"] = true,
    ["_EUIAppearance"] = true,
    ["EllesmereUIRaidFrames"] = { ["HoverCast"] = true },
    ["EllesmereUIBlizzardSkin"] = { ["Blizzard Window Skins"] = true, ["Tooltips, Menus & Popups"] = true },
    ["EllesmereUIQoL"] = { ["Shifter"] = true },
    ["EllesmereUIAuraBuffReminders"] = { ["Talent Reminders"] = true, ["Loadout Manager"] = true },
}

local function Excluded(module)
    if not module then return nil end
    return EXCLUDED[module] or (EllesmereUI.ModuleAccountWide and EllesmereUI.ModuleAccountWide(module)) or nil
end

-- Modules whose raw differences sit on the profile root (the unlock anchor
-- links, counted for Global Settings): the trace cannot see those reads.
local ROOT_MODULES = { ["_EUIGlobal"] = true }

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
    renum = setmetatable({}, { __mode = "k" }), -- B copy -> { map, prefixes } (AlignCopy)
    raw = {},            -- folder -> { [fkey] = true } raw differences
    rawN = {},           -- folder -> count
    dirty = {},          -- folder -> true: raw diff to recompute
    bGid = nil,          -- B's conditional group that would apply now
    bGidOpen = nil,      -- Start has not resolved bGid yet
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
    same = false,        -- and it found no difference anywhere (PushCounts)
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
--  Value comparison: numbers with a tolerance, colours as one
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

EllesmereUI.CompareSameDeep = SameDeep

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

-- Gives B's entries A's numbers, where each profile counts its own. groups:
-- { a, b (the lists), same(a, b), pin(a, b) } sharing one number space. Same
-- number first (same, or pin: shipped starters), then same alone; what is only
-- in B gets a number A never used (nextId: A's counter, dead: numbers A still
-- names somewhere). Writes B's lists; returns old number -> new.
function EllesmereUI.CompareRenumber(groups, nextId, dead)
    local used, new, claimed, map = {}, {}, {}, {}
    local top = type(nextId) == "number" and nextId - 1 or 0
    local function Num(id) if type(id) == "number" and id > top then top = id end end
    for id in pairs(dead or {}) do used[id] = true; Num(id) end
    for _, g in ipairs(groups) do
        for _, a in ipairs(g.a or {}) do if a.id ~= nil then used[a.id] = true; Num(a.id) end end
    end
    local first = top + 1   -- above every number A has had
    for _, g in ipairs(groups) do
        for _, b in ipairs(g.b or {}) do Num(b.id) end
    end
    for pass = 1, 2 do
        for _, g in ipairs(groups) do
            for _, b in ipairs(g.b or {}) do
                for _, a in ipairs(not new[b] and g.a or {}) do
                    if not new[b] and not claimed[a] and a.id ~= nil and (pass == 2 or a.id == b.id)
                        and (g.same(a, b) or (pass == 1 and g.pin and g.pin(a, b))) then
                        new[b], claimed[a] = a.id, true
                    end
                end
            end
        end
    end
    for _, g in ipairs(groups) do
        for _, b in ipairs(g.b or {}) do
            local id = new[b] or b.id
            if not new[b] and (id == nil or used[id] or (type(id) == "number" and id < first)) then
                top = top + 1
                id = top
            end
            if b.id ~= nil then map[b.id] = id end
            b.id = id
        end
    end
    return map
end

-- The override layer (Buff / Debuff Manager) B would show for the current spec
-- and conditional, by the core's own order (SpecOverrides_ApplyBm): the layer
-- and its name, or nil when B's stored data is that layer already, or while
-- B's conditional is not resolved yet (Start aligns every copy again then).
function EllesmereUI.CompareLayer(specKey, condKey)
    if S.bGidOpen then return nil end
    local root = S.bRoot
    local s, c = root and root[specKey], root and root[condKey]
    if type(s) ~= "table" then return nil end
    local layouts, want, layer = type(s.layouts) == "table" and s.layouts or {}, nil, nil
    -- the current spec as B's groups hold it (WoW Forever: a class has several)
    local Layer, sid = EllesmereUI.SpecOverrides_OverrideLayer, nil
    if Layer then sid = select(4, Layer("EllesmereUIRaidFrames", root)) end
    for _, g in ipairs(sid and root.specOverrideGroups or {}) do
        for _, id in ipairs(not want and layouts[g.id] and g.specs or {}) do
            if id == sid then want, layer = g.id, layouts[g.id] end
        end
    end
    local cl = type(c) == "table" and type(c.layouts) == "table" and S.bGid and c.layouts[S.bGid]
    if not want and cl then want, layer = "cond:" .. S.bGid, cl end
    if want == s.active then return nil end
    layer = layer or s.baselineLayout
    if type(layer) ~= "table" then return nil end
    return layer, tostring(want or "baseline")
end

-- What an entry only in B needs of B's filters (numbered per profile too), by
-- name, a shipped one by its key: new = filters A lacks, other = A's of the
-- same name with other spells. Put(v, make): v's fields on A's numbers, make(f)
-- adds a missing one to A.
function EllesmereUI.CompareFilters(cfg, fields, bList, aList)
    local plan, hit, seen = { new = {}, other = {} }, {}, {}
    local function Same(a, b)
        if type(a.preset) == "string" or type(b.preset) == "string" then return a.preset == b.preset end
        return a.name == b.name
    end
    local function Differs(a, b)
        local shipped = type(b.preset) == "string"
        for _, p in ipairs({ { a.spells or {}, b.spells or {} }, { b.spells or {}, a.spells or {} } }) do
            for id, on in pairs(p[1]) do
                -- a shipped list grows with the addon: only what both know counts
                if (on and true or false) ~= (p[2][id] and true or false) and not (shipped and p[2][id] == nil) then return true end
            end
        end
        return false
    end
    for _, field in ipairs(fields) do
        for id in pairs(type(cfg[field]) == "table" and cfg[field] or {}) do seen[id] = true end
    end
    for _, b in ipairs(bList or {}) do
        if seen[b.id] then
            for _, a in ipairs(aList or {}) do
                if not hit[b.id] and Same(a, b) then hit[b.id] = a end
            end
            local a = hit[b.id]
            if not a then plan.new[#plan.new + 1] = b
            elseif Differs(a, b) then plan.other[#plan.other + 1] = a.name end
        end
    end
    function plan.Put(v, make)
        for _, b in ipairs(plan.new) do
            local f = make(b)
            for k, x in pairs(f and b or {}) do
                if k ~= "id" then f[k] = type(x) == "table" and EllesmereUI.Lite.DeepCopy(x) or x end
            end
            hit[b.id] = f
        end
        for _, field in ipairs(fields) do
            local t = type(v[field]) == "table" and v[field]
            if t then
                v[field] = {}
                for id, x in pairs(t) do if hit[id] then v[field][hit[id].id] = x end end
            end
        end
    end
    return plan
end

-- The spells B's filter adds (+) and drops (-) against A's, by name: the
-- tooltip of a "Filter 'X': spells" line.
function EllesmereUI.CompareSpellDiff(a, b)
    local function Names(from, minus)
        local out = {}
        for id, on in pairs(from or {}) do
            if on and not (minus and minus[id]) then
                local nm = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(id)
                out[#out + 1] = nm or tostring(id)
            end
        end
        table.sort(out)
        if #out > 8 then
            local n = #out - 8
            for i = #out, 9, -1 do out[i] = nil end
            out[9] = EllesmereUI.Lf and EllesmereUI.Lf("and %1$d more", n) or ("and " .. n .. " more")
        end
        return out
    end
    local add, drop = Names(b, a), Names(a, b)
    local lines = {}
    if #add > 0 then lines[#lines + 1] = "|cff0cd29d+ " .. table.concat(add, ", ") .. "|r" end
    if #drop > 0 then lines[#lines + 1] = "|cffd97070- " .. table.concat(drop, ", ") .. "|r" end
    return table.concat(lines, "\n")
end

-- The one-time steps a module runs at login on the profile in use only (style
-- seeds, conversions): B's copy gets them from the module's own functions, or
-- a profile not used since would show them as differences. A step added to a
-- module's login belongs here too. Each is stamped or can run again.
S.login = {
    EllesmereUIRaidFrames = function(ns, p)
        if ns.RF_Stock() then ns.RF_SeedStock(p, ns.RF_Style()) end
        ns.RF_MigrateSmRaidBar(p)
        ns._NormalizePartySyncSections()
        ns._NormalizeTierOffsetAnchors()
    end,
    EllesmereUIUnitFrames = function(ns, p)
        if ns.UF_Blizz() then ns.UF_SeedStock(p, ns.UF_Style(), ns.UF_Forever()) end
        -- Player Aura Bars' first start (CreateBars): Blizzard's Edit Mode
        -- layout, the same for every profile, and the older module's look
        local s, I = p.playerAuraBars, rawget(ns, "_pabInternals")
        if type(s) ~= "table" or not I then return end
        if not s.pabEnableSeeded then
            s.pabEnableSeeded = true
            local old = p.playerAuras
            if s.enabled == nil and type(old) == "table" and old.enabled == true then s.enabled = true end
        end
        if s.enabled == true then I.SeedDefaultBuffsDebuffsFromLegacySources(s) end
    end,
    EllesmereUINameplates = function(ns, p)
        if ns.NP_Blizz() then ns.NP_SeedStock(p) end
        if ns.NP_Classic() then ns.NP_SeedClassic(p) end
        if ns.NP_Forever() then ns.NP_SeedForever(p) end
    end,
    EllesmereUIResourceBars = function(ns, p)
        if ns.ERB_CastBlizz() then ns.ERB_SeedStockCast(p.castBar) end
        if ns.ERB_BarsClassic() then ns.ERB_SeedStockBars(p, "classic") end
    end,
    EllesmereUIDamageMeters = function(ns, p)
        if ns.DMClassic() then ns.DMSeedClassic(p.dm) end
    end,
    EllesmereUICooldownManager = function(ns, p)
        if not (p.cdmBars and p.cdmBars.enabled) then return end
        ns.MigrateAlwaysShowBuffsToPerBar()
        ns.MigrateCustomBuffBarsToBuffBars()
        for _, bd in ipairs(p.cdmBars.bars or {}) do ns.MigrateGlowModes(bd) end
    end,
    EllesmereUIAuraBuffReminders = function(ns, p)
        ns.MigrateProfile(p)
        ns._abrInternals.EnsureGlowModeMigrated(p.display)
    end,
}
-- Runs them with the module's profile, look and Unlock Mode links on B
-- (S.latches: Latch below); all of it is put back, an error included.
function S.RunLogin(folder, copy)
    local fn, ns = S.login[folder], EllesmereUI._ModuleNS and EllesmereUI._ModuleNS[folder]
    if not (fn and copy and type(ns) == "table") or S.swapped then return end
    local saved, links = {}, {}
    for _, db in ipairs(Registry() or {}) do
        if db.folder == folder and type(db.profile) == "table" then
            saved[db] = db.profile
            db.profile = copy
        end
    end
    local I = rawget(ns, "_npInternals")
    local setNP = type(I) == "table" and rawget(I, "SetProfile")
    if setNP then pcall(setNP, copy) end
    local layout = folder == "EllesmereUIResourceBars" and S.bRoot and S.bRoot.unlockLayout
    if type(layout) == "table" then
        for k, from in pairs({ unlockAnchors = "anchors", unlockWidthMatch = "widthMatch", unlockHeightMatch = "heightMatch",
            unlockWidthMatchExtra = "widthMatchExtra", unlockHeightMatchExtra = "heightMatchExtra" }) do
            links[k] = EllesmereUIDB[k] or false
            EllesmereUIDB[k] = layout[from] or {}
        end
    end
    local latch = S.latches.Take(saved)
    local ok, err = pcall(fn, ns, copy)
    S.latches.Put(latch)
    for k, v in pairs(links) do EllesmereUIDB[k] = v or nil end
    for db, real in pairs(saved) do
        db.profile = real
        if setNP then pcall(setNP, real) end
    end
    -- Raid Frames keeps per-section flags read from the profile
    if folder == "EllesmereUIRaidFrames" and ns._RefreshProxyModes then ns._RefreshProxyModes() end
    if not ok then geterrorhandler()(err) end
end

-- A module whose profiles number their entries themselves (Data Bars) gives
-- B's copy A's numbers (EllesmereUI._compareAlign[folder](copy, live, B's root)):
-- on every build of a copy, and again after a change in A. fn returns old
-- number -> new and the Unlock Mode key prefixes these numbers follow; the
-- runs add up in S.renum, from B's stored number to the current one.
local function AlignCopy(folder, copy)
    S.RunLogin(folder, copy)
    local fn = copy and EllesmereUI._compareAlign and EllesmereUI._compareAlign[folder]
    if not fn then return end
    local ok, map, prefixes = pcall(fn, copy, LiveProfileOf(folder), S.bRoot)
    if not ok then geterrorhandler()(map); return end
    if not (map and prefixes) then return end
    local sum = S.renum[copy]
    if not sum then S.renum[copy] = { map = map, prefixes = prefixes }; return end
    for old, id in pairs(sum.map) do
        if map[id] and map[id] ~= id then
            sum.map[old] = map[id]
            S.copyGen = (S.copyGen or 0) + 1   -- the kept Unlock Mode count is stale
        end
    end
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
    AlignCopy(folder, copy)
    return copy
end

-- B's spec and conditional overrides for the current spec and context, laid
-- over its copy (B was saved in the state of its last spec and conditional).
-- Written by the core's own writer (SpecOverrides_WriteInto); a deletion
-- marker on a key with a registered default is skipped, as the apply sites do.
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
    if v == nil and HasDefault(folder, Segments(path)) then return end
    EllesmereUI.SpecOverrides_WriteInto(copy, folder .. FS .. path, v)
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
local ROOT_FIELDS = { "numberFormat", "darkMode", "customColors", "euiAccent", "chatBubbles" }
local BuildSpellCopy   -- below
local function BuildRootCopies()
    local DeepCopy = EllesmereUI.Lite and EllesmereUI.Lite.DeepCopy
    local a, b = S.aRoot, S.bRoot
    if not (DeepCopy and a and b) then S.root = nil; return end
    local r = { fields = {} }
    r.fields.numberFormat = DeepCopy(b.numberFormat)
    r.fields.darkMode = DeepCopy(b.darkMode)
    r.fields.euiAccent = DeepCopy(b.euiAccent)
    -- nil reads as the module's defaults, as in the game
    r.fields.chatBubbles = DeepCopy(b.chatBubbles)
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
    -- the Tracking Bars' Smooth Bars, beside the specs (GetTBBSmoothSettings)
    local sm = type(bucket) == "table" and bucket.tbbSmooth
    S.smoothB = (DeepCopy and type(sm) == "table") and DeepCopy(sm) or {}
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
    S.latches = Latch
end

-------------------------------------------------------------------------------
--  The swap. fn runs with every db.profile of a copied folder pointing at its
--  B copy; the real tables are put back on every path before UnderB returns.
--  No nesting, and never while the gold walk's trace holds the profiles
--  (that one is synchronous too, so the two never overlap).
-------------------------------------------------------------------------------
UnderB = function(fn, ...)
    local reg = Registry()
    local spells = S.spellDraw or S.spellB   -- Spells.Scratch: for this one call
    S.spellDraw = nil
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
    S.held = rebind and rebind()   -- none is collected before the swap back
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
    if spells then EllesmereUI._cdmCompareSpecProfiles, EllesmereUI._cdmCompareTbbSmooth = spells, S.smoothB end
    local okL, latch = pcall(Latch.Take, saved)
    S.latch = okL and latch or nil
    local ok, err = pcall(fn, ...)
    EllesmereUI._cdmCompareSpecProfiles, EllesmereUI._cdmCompareTbbSmooth = nil, nil
    pcall(Latch.Put, S.latch)
    S.latch = nil
    for db, real in pairs(saved) do db.profile = real end
    if npSet then pcall(npSet, npDB.profile) end
    if rebind then rebind() end
    S.held = nil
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
    -- A module that keeps values worked out from its profile (Raid Frames)
    -- works them out from A again: its live frames read them.
    for db in pairs(saved) do
        local after = EllesmereUI._compareAfter and EllesmereUI._compareAfter[db.folder]
        if after then
            local okA, errA = pcall(after)
            if not okA then geterrorhandler()(errA) end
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
-- not run) and the key (nil on a page without a selector). scratch
-- (optional): Spells.Scratch, for a build or a redraw.
local function UnderBKey(folder, page, fn, scratch)
    local PV = EllesmereUI.PageVariants
    local v = PV and folder and page and PV(folder, page)
    local key = v and v.currentKey
    if scratch then S.spellDraw = scratch() end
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
--  Row values and the chip text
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
        EllesmereUI._cdmCompareTbbSmooth = not toReal and S.smoothB or nil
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

-- B's copy of a module's profile while Compare runs, with both profiles'
-- names. Read only: never written, and a caller keeps none of its tables
-- (an import deep-copies what it takes). Nil outside Compare.
function EllesmereUI.CompareOtherProfile(folder)
    if not (S.active and S.passDone) then return nil end
    return S.copies[folder], S.aName, S.bName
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
            if type(a) == "number" and a < 1 - EPS and acc.hasAlpha ~= false then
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
    if type(v) == "boolean" then return v and EllesmereUI.L("On") or EllesmereUI.L("Off") end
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
    if v == nil then return (t == "toggle" or t == "checkbox") and EllesmereUI.L("Off") or EllesmereUI.L("None") end
    return "{...}"
end

-- A row differs only where its control would show something else (the same box
-- text, screen pixel or dropdown entry reads as equal). A swatch without opacity
-- (hasAlpha false) counts by its colour alone. An order (cmpOrder): only the
-- keys both lists hold, nil in either profile is no difference; returns true
-- and both shared lists when they differ.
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
    if color and acc.hasAlpha == false then
        local r, g, b = ColorOf(pa)
        local r2, g2, b2 = ColorOf(pb)
        if r and r2 and Same(r, r2) and Same(g, g2) and Same(b, b2) then return false end
    end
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

    -- A colour is one value: the channel keys (r g b a in a table, or
    -- <name>R/G/B/A) of the colour a getter reads, with an opacity key of its
    -- own (<name>Alpha, <name>Opacity). A getter that reads several colours:
    -- the one the differing keys belong to. Returns nil without one, else its
    -- keys and whether every differing key is one of them.
    function Ov.Colour(all, cand)
        local has, fams, n, pick = {}, {}, 0, nil
        for _, fk in ipairs(all) do has[fk] = true end
        local function Fam(fk)
            local p, c = fk:match("^(.*" .. PS .. ")([rgba])$")
            if p and has[p .. "r"] and has[p .. "g"] and has[p .. "b"] then return p end
            p, c = fk:match("^(.*)([RGBA])$")
            if p and has[p .. "R"] and has[p .. "G"] and has[p .. "B"] then return p end
        end
        for _, fk in ipairs(all) do
            local p = Fam(fk)
            if p then
                if not fams[p] then fams[p] = {}; n, pick = n + 1, p end
                fams[p][#fams[p] + 1] = fk
            end
        end
        if n > 1 then
            pick = nil
            for _, fk in ipairs(cand) do pick = pick or Fam(fk) end
        end
        local col = pick and fams[pick]
        if not col then return nil end
        if n == 1 and not (has[pick .. "a"] or has[pick .. "A"]) then
            local own, more = nil, false
            for _, fk in ipairs(all) do
                if fk:find("Alpha$") or fk:find("Opacity$") then own, more = fk, own ~= nil end
            end
            if own and not more then col[#col + 1] = own end
        end
        local mine, ok = {}, true
        for _, fk in ipairs(col) do mine[fk] = true end
        for _, fk in ipairs(cand) do ok = ok and mine[fk] == true end
        return col, ok
    end

    -- The stored keys an accessor reads ({ [fkey] = true }). A builder's kept
    -- table (EllesmereUI.CompareRebind) is pointed at the traced profile for it.
    function Ov.Reads(acc)
        local Reads, rebind = EllesmereUI.SpecOverrides_AccessorReads, EllesmereUI.RunCompareRebinds
        if not (Reads and acc.getValue) then return nil end
        local held   -- none is collected before the way back
        local ok, reads = pcall(Reads, { getValue = function()
            held = rebind and rebind()
            return acc.getValue()
        end })
        if rebind then rebind() end
        held = nil
        return ok and type(reads) == "table" and reads or nil
    end

    -- The keys behind one accessor that matter here, traced once per read of
    -- a page (tr: shared by its A and B read): { all, cand, cond, and for a
    -- colour col, colOk (Ov.Colour) } or false.
    function Ov.Keys(acc, folder, tr)
        local k = tr[acc]
        if k ~= nil then return k end
        k = false
        local reads = Ov.Reads(acc)
        local cs, cd = S.ovCand[folder] or {}, S.ovCond[folder] or {}
        if reads then
            local all, cand, cname = {}, {}, nil
            -- a colour A never set reads as its missing table only: its
            -- channels join where a layer holds one
            local colour = acc.type == "colorpicker"
            if colour then
                local more = {}
                for fk in pairs(reads) do
                    local t = fk .. PS
                    if cs[t .. "r"] or cs[t .. "g"] or cs[t .. "b"] or cs[t .. "a"] then more[#more + 1] = t end
                end
                for _, t in ipairs(more) do
                    for c in ("rgba"):gmatch(".") do reads[t .. c] = true end
                end
            end
            for fk in pairs(reads) do
                all[#all + 1] = fk
                if cs[fk] then cand[#cand + 1] = fk end
                if cd[fk] then cname = cname or cd[fk] end
            end
            if #cand > 0 or cname then
                table.sort(all); table.sort(cand)
                k = { all = all, cand = cand, cond = cname }
                if colour and #cand > 0 then k.col, k.colOk = Ov.Colour(all, cand) end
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
            local t, up, upKey = root, nil, nil
            for i = 1, #segs - 1 do
                local k = SegKey(t, segs[i])
                -- a missing table is made, as the core's write does
                if t[k] == nil and v ~= NIL and not tonumber(k) then
                    t[k] = {}
                    mine[t[k]] = true
                end
                if type(t[k]) ~= "table" then t = nil; break end
                t[k] = Own(t[k])
                up, upKey = t, k
                t = t[k]
            end
            if t then
                if v == NIL then v = DefaultAt(folder, segs) end
                t[SegKey(t, segs[#segs])] = v
                if v == nil and up and next(t) == nil and segs[#segs]:find("^[rgba]$") and not tonumber(upKey) then up[upKey] = nil end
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
        local _held = rebind and rebind()   -- none is collected before the way back
        local p = ReadAccessor(acc)
        db.profile = saved
        if npSet then pcall(npSet, saved) end
        if rebind then rebind() end
        return p
    end

    -- One accessor's override state in the profile read now: its layer's
    -- values for the keys, the getter's value with them, B's conditional.
    function Ov.Read(acc, folder, keys)
        local function Vals(layer)
            local vals, any, has = {}, false, false
            for _, fk in ipairs(keys.all) do
                if layer[fk] ~= nil then vals[fk], any = layer[fk], true end
            end
            for _, fk in ipairs(keys.col or keys.all) do has = has or layer[fk] ~= nil end
            return vals, any, has
        end
        local vals, any, has = Vals((S.swapped and S.ovB or S.ovA) or {})
        local x = { keys = keys, has = has }
        if any and #keys.cand > 0 then x.p = Through(acc, folder, vals) end
        if S.swapped then
            x.cond = keys.cond
            -- A's override over B's base: what A shows once the base is imported
            if #keys.all > 1 then
                local va, anyA = Vals(S.ovA or {})
                x.q = anyA and Through(acc, folder, va) or nil
            end
        end
        return x
    end

    -- Both profiles show the same with their overrides, now and after an
    -- import of the base value: no line, whatever keys hold it. A row that
    -- also reads another setting (Shift X reads Border Style) has none for
    -- that setting's override; it shows at the setting itself.
    function Ov.Same(acc, xa, xb, pa, pb)
        if #xa.keys.all < 2 then return false end
        local a, b, q = xa.p or pa, xb.p or pb, xb.q or pb
        if not (a and b and q) then return false end
        return not AccDiffers(acc, a, b) and not AccDiffers(acc, q, b)
    end

    -- A key's base value in A (live) or in B's copy.
    local function BaseOf(folder, fk, inB)
        local t
        if inB then
            t = (S.baseCopies or S.copies)[folder]
        else
            for _, d in ipairs(Registry() or {}) do
                if d.folder == folder and type(d.profile) == "table" then t = d.profile; break end
            end
        end
        for _, seg in ipairs(Segments(fk:sub(#folder + #FS + 1))) do
            if type(t) ~= "table" then return nil end
            t = t[SegKey(t, seg)]
        end
        if type(t) == "table" then return nil end
        return t
    end

    -- B's colour is not whole: a channel that neither its override nor its
    -- base holds.
    function Ov.Partial(col)
        for _, fk in ipairs(col) do
            if fk:find(PS .. "[rgb]$") and (S.ovB or {})[fk] == nil and BaseOf(FolderOf(fk), fk, true) == nil then
                return true
            end
        end
        return false
    end

    -- A's current override values of a colour's keys (key -> value).
    function Ov.Now(col)
        local Layer = EllesmereUI.SpecOverrides_OverrideLayer
        local out = {}
        local ok, l = false, nil
        if Layer then ok, l = pcall(Layer, FolderOf(col[1])) end
        if ok and type(l) == "table" then
            for _, fk in ipairs(col) do out[fk] = l[fk] end
        end
        return out
    end

    -- What A's group must hold so that it shows B's colour: B's own value of
    -- a channel; where B holds none, its base value if A's base differs, else
    -- nothing. Empty when B overrides no channel (a removal).
    function Ov.Plan(col)
        local folder, lb, out, any = FolderOf(col[1]), S.ovB or {}, {}, false
        for _, fk in ipairs(col) do any = any or lb[fk] ~= nil end
        if not any then return out end
        for _, fk in ipairs(col) do
            out[fk] = lb[fk]
            if lb[fk] == nil then
                local b = BaseOf(folder, fk, true)
                if b ~= BaseOf(folder, fk) then
                    if b == nil then b = EllesmereUI.SPECOV_NIL end
                    out[fk] = b
                end
            end
        end
        return out
    end

    -- Values first, then the keys that leave: a new entry is made by a value.
    function Ov.Write(col, vals, meta)
        for _, fk in ipairs(col) do
            if vals[fk] ~= nil then EllesmereUI.SpecOverrides_ImportOverride(fk, vals[fk], meta) end
        end
        for _, fk in ipairs(col) do
            if vals[fk] == nil then EllesmereUI.SpecOverrides_ImportOverride(fk, nil, meta) end
        end
    end
end

-------------------------------------------------------------------------------
--  The marker: the slot lightly tinted (Take.TINT), a 2px bar inside its left
--  edge. Its own frame field (_euiCmpMark), one level under the gold override
--  border so both stay visible; the tint is a texture of the slot itself, under
--  its controls. On a pooled region it rides on the region like SetSlotMark's
--  marks (hidden at the region's reset, re-levelled at its next dress).
-------------------------------------------------------------------------------
local ShowCard, HideCard   -- forward (the docked card, below)
local Take = {}            -- take values from B (filled below the walk)
-- Text for a font string: pipes shown as typed, except a label's own colour
-- pair around plain text (a class name), which keeps its colour.
function Take.Esc(s)
    s = tostring(s or ""):gsub("|", "||")
    return (s:gsub("||c(%x%x%x%x%x%x%x%x)([^|]*)||r", "|c%1%2|r"))
end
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
    -- also EllesmereUI.COMPARE_BTN (a page's own Import buttons)
    Take.BTN_COLOURS = {
        0.05, 0.06, 0.065, 0.96,  0.07, 0.08, 0.085, 0.98,
        CMP_R, CMP_G, CMP_B, 0.55,  CMP_R, CMP_G, CMP_B, 0.95,
        CMP_R, CMP_G, CMP_B, 0.9,  CMP_R, CMP_G, CMP_B, 1,
    }
    EllesmereUI.COMPARE_BTN = Take.BTN_COLOURS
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
        -- (m._acts: a row whose import is not its own setting, Spells.MarkGlows)
        local acts = m._acts and m._acts(hit) or Take.CardActs(region, m._diffs, hit) or { dock = region, hit = hit }
        -- (a grid's cell is too narrow for it: as wide as its text)
        if rawget(region, "_cmpCell") then acts.slim = true else acts.exact = true end
        ShowCard(region, m._diffs, Take.WithNote(Take.Footer(m._acts and m or region, true, acts.locked), acts), acts)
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
-- Hold to Peek shows B, its label is struck through (EllesmereUI.SetStrike)
-- and its control pale. Outside the peek the page shows A, where it exists.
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

-- diffs: { { part, a, b }, ... } in the slot's accessor order.
-- own (Spells.MarkGlows): { bar, key, acts }, a row imported with its button.
local function ShowMark(region, title, diffs, own)
    local m = EnsureMark(region)
    m._diffs, m._title = diffs, title
    own = own or {}
    m._acts, m._cmpSpellBar, m._cmpSpellKey = own.acts, own.bar, own.key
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

-- A card's footer with the note of its acts (what its button does).
function Take.WithNote(foot, acts)
    if not (acts and acts.note) then return foot end
    foot = foot or {}
    foot[#foot + 1] = { acts.note, 0.7, 0.7, 0.72 }
    return foot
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
        if ln.hit and not on then ln.hit:Hide() end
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
        f:SetFrameLevel(150)   -- under the shared tooltip (200), which its lines show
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
        local esc = Take.Esc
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
            if lock == EllesmereUI.Lf("Only in '%1$s'", S.aName or "?") and d.bGone and not d.onlyText then
                -- locked as only in A (B has none): that in B's place, no arrow
                r[3], r.bOnly, r.bR = esc(EllesmereUI.Lf("Only in '%1$s'", ShortName(S.aName))), true, nil
            elseif d.ovr and d.rm then
                -- B holds no override: its import leaves A's base value (as the dialog)
                r[3] = bs and (esc(bs.a) .. " |cff8a8a91" .. esc(EllesmereUI.L("(base)")) .. "|r") or esc(EllesmereUI.L("Base value"))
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
            if cardAll._lbl then cardAll._lbl:SetText(acts.allText or EllesmereUI.Lf("Import all (%1$d)", acts.allN or 0)) end
            allW = cardAll._lbl and (cardAll._lbl:GetStringWidth() or 0) + 24 or 110
        end
        local nFoot = footer and #footer or 0
        local w
        if acts.exact then
            w = acts.dock:GetWidth() or 0
        else
            -- (a lone line, a glow's: its name whole)
            w = PAD + math.min(nameNat, acts.slim and #rows == 1 and 260 or NAME_W) + GAP + math.min(valMax, 260) + btnW + PAD
            for i = 1, nFoot do
                local fs = Foot(i)
                fs:SetWidth(0)
                fs:SetText(footer[i][1])
                w = math.max(w, math.min(fs:GetUnboundedStringWidth() or 0, 260) + 2 * PAD + (allW > 0 and allW + GAP or 0))
            end
            if allW > 0 then w = math.max(w, allW + 2 * PAD) end
            if acts.title then
                local tfs = Cont(1)
                tfs:SetWidth(0); tfs:SetText(esc(acts.title))
                w = math.max(w, math.min(tfs:GetUnboundedStringWidth() or 0, 260) + 2 * PAD)
            end
            if not acts.slim then w = math.max(w, acts.dock:GetWidth() or 0) end
        end
        -- lines: name | A -> B | button, centred on their 25px row
        -- names as wide as the longest, values first when both do not fit
        -- (the names keep 40% of the room)
        local avail = math.max(0, w - 2 * PAD - btnW - GAP)
        local nameW = math.max(1, math.floor(math.min(nameNat, math.max(avail - valMax, avail * 0.4)) + 0.5))
        local xv = PAD + nameW + GAP
        local valW = math.max(0, w - PAD - btnW - xv)
        local nBtn, top, nCont = 0, 4, 0
        local y = top
        if acts.title then
            nCont = 1
            local tfs = Cont(1)
            tfs:SetText(esc(acts.title))
            tfs:SetTextColor(1, 1, 1, 1)
            tfs:ClearAllPoints()
            tfs:SetPoint("LEFT", f, "TOPLEFT", PAD, -(y + 2 + HEAD / 2))
            tfs:SetWidth(math.max(1, w - 2 * PAD))
            tfs:Show()
            y = y + HEAD + 2
        end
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
            -- a line with a detail of its own (d.tip): its tooltip on hover
            if d.tip and not ln.hit then
                ln.hit = CreateFrame("Frame", nil, f)
                ln.hit:EnableMouse(true)
                if ln.hit.SetMouseClickEnabled then ln.hit:SetMouseClickEnabled(false) end
                ln.hit:SetScript("OnEnter", function(self)
                    if ln._tip and EllesmereUI.ShowWidgetTooltip then EllesmereUI.ShowWidgetTooltip(self, ln._tip, { justify = "LEFT" }) end
                end)
                ln.hit:SetScript("OnLeave", function() if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end end)
            end
            if ln.hit then
                ln._tip = d.tip and (Take.TipLine(Take.TIP_NAME, d.cardPart or d.part) .. "\n" .. d.tip) or nil
                ln.hit:ClearAllPoints()
                PP.Point(ln.hit, "LEFT", f, "TOPLEFT", PAD, yc)
                PP.Size(ln.hit, math.max(1, w - 2 * PAD - (r.act and 70 or 0)), ROW)
                ln.hit:SetShown(d.tip and true or false)
            end
            if r.act then
                nBtn = nBtn + 1
                local b = Take.cardBtns[nBtn]
                if not b then b = Take.CardButton(EllesmereUI.L("Import")); Take.cardBtns[nBtn] = b end
                b._fn = r.act
                b:ClearAllPoints()
                PP.Point(b, "RIGHT", f, "TOPRIGHT", -PAD, yc)
                b:Show()
            end
            y = y + ROW + more * CONT
        end
        f._moreText = moreN > 0 and EllesmereUI.Lf("and %1$d more in Import", moreN) or nil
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
        local headL = NextCell(opts and opts.head or EllesmereUI.L("Tab"), 1, 1, 1, 0.45)
        local headR = NextCell(EllesmereUI.L("Rows"), 1, 1, 1, 0.45)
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
                right = NextCell(EllesmereUI.Lf("Only in '%1$s'", ShortName(row.only)), r, g, b, 1)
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
            local fs = NextCell(EllesmereUI.Lf("and %1$d more", more), 1, 1, 1, 0.45)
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
-- slots carries a shown mark (EllesmereUI.SetInlineRowFilter, Panel), a
-- checkbox grid's row while one of its cells does.
local function RowShowsDiff(member)
    for _, r in ipairs({ member, member._leftRegion or false, member._midRegion or false,
                         member._rightRegion or false }) do
        local m = r and r._euiCmpMark
        if m and m:IsShown() then return true end
    end
    for _, c in ipairs({ member:GetChildren() }) do
        local m = rawget(c, "_cmpCell") and c._euiCmpMark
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

-- A note in the look of the strip's profile names: a 2px stroke left of the
-- text, no fill. n:SetTextWidth(w) sizes it round its text.
function Take.StrokeNote(parent, size)
    local n = CreateFrame("Frame", nil, parent)
    PP.Height(n, 18)
    local stroke = n:CreateTexture(nil, "OVERLAY")
    PP.Point(stroke, "TOPLEFT", n, "TOPLEFT", 0, 0)
    PP.Point(stroke, "BOTTOMLEFT", n, "BOTTOMLEFT", 0, 0)
    PP.Width(stroke, 2)
    stroke:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
    n._stroke = stroke
    n._text = EllesmereUI.MakeFont(n, size or 12, nil, CMP_R, CMP_G, CMP_B, 1)
    n._text:SetPoint("LEFT", n, "LEFT", 8, 0)
    n._text:SetWordWrap(false)
    n._text:SetJustifyH("LEFT")
    function n:SetTextWidth(w) PP.Width(self, math.ceil(w) + 8) end
    return n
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
    -- as in the strip: A's name white on the accent, B's in the compare colour
    local r, g, b = AccentRGB()
    if onB then r, g, b = CMP_R, CMP_G, CMP_B end
    previewHint._stroke:SetColorTexture(r, g, b, 1)
    local hex = onB and string.format("%02x%02x%02x", r * 255 + 0.5, g * 255 + 0.5, b * 255 + 0.5) or "ffffff"
    previewHint._text:SetWidth(0)
    previewHint._text:SetText(EllesmereUI.Lf("Preview: %1$s", "|cff" .. hex .. previewHint._name:gsub("|", "||") .. "|r"))
    local w = math.min(math.ceil(previewHint._text:GetUnboundedStringWidth() or 0), NAME_MAX_W + 50)
    previewHint._text:SetWidth(w)
    previewHint:SetTextWidth(w)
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
    -- The box starts near the header's left edge and ends before the notch
    -- in the header art's line (measured in game: at about 905 of 1005).
    local LEFT, RIGHT = 12, 105
    local box = CreateFrame("Frame", nil, banner)
    PP.Point(box, "TOPLEFT", banner, "TOPLEFT", LEFT, 0)
    PP.Height(box, STRIP_BOX_H)
    -- One row, every control after the last; the box is only as wide as its
    -- content and ends before the header art's notch at the latest (FitBox).
    local bg = box:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.06, 0.065, 0.92)
    EllesmereUI.MakeRoundedBorder(box, CMP_R, CMP_G, CMP_B, 0.55, bg)
    banner._box = box
    bannerText = EllesmereUI.MakeFont(box, 14, nil, CMP_R, CMP_G, CMP_B, 1)
    bannerText:SetPoint("LEFT", box, "LEFT", 14, 0)
    bannerText:SetText(EllesmereUI.L("Comparing"))
    HoverTip(box, function()
        return EllesmereUI.Lf("Comparing '%1$s' with '%2$s'", S.aName or "?", S.bName or "?"),
            EllesmereUI.L("Hover a marked setting to see and import values. Positions are listed at Unlock Mode in the sidebar.")
                .. "\n" .. EllesmereUI.L("Closing this window ends the comparison.")
    end)
    local pillA = ProfilePill(box, false)
    pillA:SetPoint("LEFT", bannerText, "RIGHT", 12, 0)
    local vs = EllesmereUI.MakeFont(box, 13, nil, 1, 1, 1, 0.45)
    vs:SetPoint("LEFT", pillA, "RIGHT", 10, 0)
    vs:SetText(EllesmereUI.L("with"))
    local pillB = ProfilePill(box, true)
    pillB:SetPoint("LEFT", vs, "RIGHT", 10, 0)
    banner._pillA, banner._pillB = pillA, pillB

    local close = BannerButton(box, 90, EllesmereUI.L("Close"), function() End() end)
    banner._close = close

    -- Press and hold: the page shows B while the button is down. Every
    -- release path (mouse up anywhere, the banner hiding) shows A again.
    local peek = BannerButton(box, 120, EllesmereUI.L("Hold to Peek"))
    peek:SetScript("OnMouseDown", function()
        if Take.Pv then return end   -- the page shows B already
        PeekGlow(peek, true)
        StartPeek()
    end)
    peek:SetScript("OnMouseUp", function() PeekGlow(peek, false); StopPeek() end)
    peek:SetScript("OnHide", function() PeekGlow(peek, false); StopPeek() end)
    peek:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            EllesmereUI.ShowWidgetTooltip(self, Take.Pv and EllesmereUI.L("Not available during a preview. Click Back first.")
                or EllesmereUI.L("Shows the other profile's values on this page while held."),
                { justify = "LEFT", footer = not Take.Pv and EllesmereUI.L("Nothing is changed.") or nil })
        end
    end)
    peek:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._peek = peek

    -- Import B's values on this page (Take.OpenDialog): icon, text and the
    -- page's difference count; dimmed at 0.
    local function Empty()
        return S.passDone and (S.pageCount or 0) == 0 and not (Take.HasList and Take.HasList())
    end
    local take = BannerButton(box, 32, EllesmereUI.L("Import"), function() if not Empty() then Take.OpenDialog() end end)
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
    take._ico = ico
    take:HookScript("OnEnter", function() Tint(true) end)
    take:HookScript("OnLeave", function() Tint(false) end)
    -- the Profiles page's import icon: eui-download.png is drawn at 25 % alpha
    ico:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\icons\\import.png")
    Tint(false)
    PP.Point(take, "LEFT", peek, "RIGHT", 8, 0)
    take:HookScript("OnEnter", function(self)
        if EllesmereUI.ShowWidgetTooltip then
            local why = Take.Why and Take.Why() or Empty() and EllesmereUI.L("No differences on this page") or nil
            EllesmereUI.ShowWidgetTooltip(self, why or EllesmereUI.Lf("Import values from '%1$s'...", S.bName or "?"),
                { justify = "LEFT", footer = not why and Take.HasList and Take.HasList()
                    and EllesmereUI.L("Includes this bar's spells and their order") or nil })
        end
    end)
    take:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._take = take

    local only = BannerToggle(box, EllesmereUI.L("Only differences"))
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
            EllesmereUI.ShowWidgetTooltip(self, EllesmereUI.L("Hides every row that is the same in both profiles."), { justify = "LEFT" })
        end
    end)
    only:HookScript("OnLeave", function()
        if EllesmereUI.HideWidgetTooltip then EllesmereUI.HideWidgetTooltip() end
    end)
    banner._only = only
    UpdateOnlyButton()

    -- Close follows the last shown control; the box ends 9 px after it. Past
    -- its room (or with the only-in-B hint past the window's edge) the names
    -- give way, the longer one first, down to 60 px each.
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
        local over = math.ceil(w) + LEFT + RIGHT - W(banner)
        if hint and hint:IsShown() then over = math.max(over, over - RIGHT + 10 + W(hint) + 12) end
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

    previewHint = Take.StrokeNote(banner)
    previewHint._text:SetTextColor(1, 1, 1, 0.55)
    HoverTip(previewHint, function()
        return EllesmereUI.Lf("The preview shows '%1$s'.", previewHint._name or "?")
    end)
    -- A page whose selector lists nothing in A: B's entries (names in the tip).
    local obh = Take.StrokeNote(banner)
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
    r = r and r.emptyA and r or nil
    if r then
        local names = {}
        for i, e in ipairs(r.onlyB) do
            if i > 12 then names[i] = EllesmereUI.Lf("and %1$d more", #r.onlyB - 12); break end
            names[i] = e.text
        end
        h._tip = Take.OnlyTag(true, true) .. "\n" .. table.concat(names, "\n")
        h._tipFoot = #r.onlyB == 1 and EllesmereUI.L("1 entry") or EllesmereUI.Lf("%1$d entries", #r.onlyB)
        h._text:SetText(EllesmereUI.Lf("%1$d only in '%2$s'", #r.onlyB, ShortName(S.bName)))
        h._text:SetTextColor(CMP_R, CMP_G, CMP_B, 1)
    elseif h then
        -- Beside a page that is not compared (the start is on one): what to do
        -- next. Two equal profiles say so on every page.
        local text = S.passDone and S.same and EllesmereUI.L("No differences found")
            or excluded and (S.passDone and EllesmereUI.L("Open a module on the left: the numbers show where the profiles differ.")
                or EllesmereUI.L("Counting differences...")) or nil
        h._tip, h._tipFoot = EllesmereUI.L("Closing this window ends the comparison."), nil
        h._text:SetText(text or "")
        h._text:SetTextColor(S.passDone and CMP_R or 1, S.passDone and CMP_G or 1, S.passDone and CMP_B or 1, S.passDone and 1 or 0.55)
        r = text
    end
    if h then
        h:SetTextWidth(h._text:GetUnboundedStringWidth() or 0)
        h:SetShown(r and true or false)
    end
    if banner.FitBox then banner.FitBox() end   -- after the hint: it takes room
end

-------------------------------------------------------------------------------
--  The walk
-------------------------------------------------------------------------------
local function IsExcludedPage()
    local module = EllesmereUI:GetActiveModule()
    local ex = Excluded(module)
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
    -- A Compare-only cfg over a placeholder slot (a checklist's stand-in
    -- dropdown): the slot's other settings (inline swatches, added
    -- accessors) join it, only the placeholder is left out.
    local held = setmetatable({}, { __mode = "k" })
    local function OverPlaceholder(cfg, cap)
        local accs = type(cap) == "table" and cap.accessors
        local base = accs and accs[1]
        local vals = type(base) == "table" and base.values
        if not (type(vals) == "table" and (vals.__placeholder ~= nil or vals._placeholder ~= nil)) then return cfg end
        local j = held[cfg]
        if j and j.cap == cap and j.n == #accs then return j.cfg end
        local out = {}
        for k, v in pairs(cfg) do out[k] = v end
        out.type, out.accessors = "multi", {}
        for _, a in ipairs(cfg.accessors or { cfg }) do out.accessors[#out.accessors + 1] = a end
        for i = 2, #accs do out.accessors[#out.accessors + 1] = accs[i] end
        held[cfg] = { cap = cap, n = #accs, cfg = out }
        return out
    end
    local function SlotCfg(region)
        local cfg = rawget(region, "_cmpCfg")
        if type(cfg) == "function" then   -- left by a build while Compare was off
            cfg = cfg()
            rawset(region, "_cmpCfg", cfg)
        end
        if type(cfg) == "table" then cfg = OverPlaceholder(cfg, rawget(region, "_captureCfg")) end
        cfg = cfg or rawget(region, "_captureCfg")
        if type(cfg) ~= "table" or cfg.noCapture then cfg = nil end
        -- a widget whose value is more than its choice (Max Duration's seconds,
        -- Visibility's checklist), alone or with other settings in its slot
        -- (a function: made now, so a build without Compare costs nothing)
        local function Own(a)
            if type(a.cmpCfg) == "function" then a.cmpCfg = a.cmpCfg() end
            return a.cmpCfg or a
        end
        cfg = cfg and Own(cfg)
        local own = cfg and cfg.accessors
        for i = 1, own and #own or 0 do
            if own[i].cmpCfg then
                local k = held[own]
                if not (k and k.n == #own) then
                    local accs = {}
                    for x, a in ipairs(own) do accs[x] = Own(a) end
                    k = { n = #own, cfg = { type = "multi", text = cfg.text, accessors = accs } }
                    held[own] = k
                end
                cfg = k.cfg
                break
            end
        end
        -- a swatch list's chosen swatch (EllesmereUI.CompareSwatchChoice)
        local ch = rawget(region, "_cmpChoice")
        for i = type(ch) == "table" and #ch or 0, 1, -1 do
            if type(ch[i]) == "function" then
                local acc = ch[i]()
                if acc then ch[i] = acc else table.remove(ch, i) end
            end
        end
        if type(ch) == "table" and #ch > 0 then
            local k = held[ch]
            if not (k and k.base == cfg and k.n == #ch) then
                local accs = {}
                for _, a in ipairs(cfg and (cfg.accessors or { cfg }) or {}) do accs[#accs + 1] = a end
                for _, a in ipairs(ch) do accs[#accs + 1] = a end
                k = { base = cfg, n = #ch, cfg = { type = "multi", text = cfg and cfg.text or ch[1].text, accessors = accs } }
                held[ch] = k
            end
            cfg = k.cfg
        end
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
    -- CompareItems: elements a profile may have or lack, read under A and B.
    -- fn() -> { { key, text, value, chip, copy, idle, pairOnly, diffTip }, ... }
    -- (idle: no effect there; pairOnly: only where both have it; diffTip(a, b):
    -- the line's tooltip). Each differing one counts a row. put(key, data) writes
    -- B's into A (nil removes it, for undo; put = true: the checklist on rgn ticks
    -- its box). ready(key): why A cannot take it now. menu: the dropdown lists what
    -- only B has (CompareListExtras). after: run by an import's undo and redo.
    function EllesmereUI.CompareItems(rgn, label, fn, put, ready, menu, after)
        if type(rgn) ~= "table" or type(fn) ~= "function" then return end
        rawset(rgn, "_cmpItems", { text = label, fn = fn, put = put, ready = ready, menu = menu and true or nil, after = after })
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
            -- hid: a setting this profile does not show (RowDiffs' bundle); was: what it holds
            row[j] = (okS and shown == false) and { n = 1, hid = true, was = not rowOff and ReadAccessor(acc) or nil } or ReadAccessor(acc)
            if acc.cmpGate then
                local ok, on = pcall(acc.cmpGate)
                row.gate = row.gate or {}
                row.gate[j] = ok and on == true
            end
            -- a swatch of a choice list (cmpSwatch): is it the chosen one
            local sc = acc.cmpSwatch
            if sc and type(sc.onClick) == "function" and type(sc.refreshAlpha) == "function" then
                local ok, a = pcall(sc.refreshAlpha)
                row.lit = row.lit or {}
                if ok and type(a) == "number" then row.lit[j] = a >= 0.99 end
            end
            -- a color a switch beside it turns off (cmpUsed): as one not chosen
            if acc.cmpUsed then
                local ok, on = pcall(acc.cmpUsed)
                row.lit = row.lit or {}
                if ok then row.lit[j] = on and true or false end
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

-- A read value (p, packed) that is not there. A switch never touched reads
-- as off, unless the profile does not show it (p.hid).
function Take.Unset(acc, p)
    return p[1] == nil and (p.hid or not (acc.type == "toggle" or acc.type == "checkbox")) and true or false
end

-- A setting's name on the card; a cog's setting: its cog or list name
-- first, each translated.
local function PartOf(acc, cfg)
    return (acc.cmpPre and acc.text) and EllesmereUI.Lf("%1$s: %2$s", L(acc.cmpPre), L(acc.text))
        or L(acc.text or cfg.text or "Value")
end

-- A color B stores without having chosen it (Class Colored is on) shows
-- nothing there, only its opacity may (a border keeps it in every mode):
-- A's color with B's opacity, or nil where the swatch has none.
function Take.OpacityOnly(acc, pa, pb)
    if not (acc.hasAlpha and pa and pb and type(pa[1]) == "number" and type(pb[1]) == "number") then return nil end
    return { n = 4, pa[1], pa[2], pa[3], pb[4] or 1 }, pa[4] or 1
end
-- The swatches of acc's choice list in cfg, and the lit one clicked: again
-- where a click on it switched it off.
function Take.SwatchesOf(cfg, acc)
    for _, c in ipairs(acc.cmpSwatch and Accessors(cfg) or {}) do
        for _, sc in ipairs(c.cmpSwatches or {}) do
            if sc == acc.cmpSwatch then return c.cmpSwatches end
        end
    end
end
function Take.Lit(sc)
    if type(sc.onClick) ~= "function" or type(sc.refreshAlpha) ~= "function" then return false end
    local ok, a = pcall(sc.refreshAlpha)
    return ok and type(a) == "number" and a >= 0.99
end
function Take.ClickLit(sc)
    for _ = 1, 2 do
        sc.onClick({ _eabOrigClick = function() end })
        if Take.Lit(sc) then return end
    end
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
    -- A list's boxes (cmpGroup) show as the list's one line, never by their
    -- own names: a swatch named like a box keeps its plain name.
    local parts, used, sec = {}, {}, {}
    for j = 1, #accs do
        if not accs[j].cmpGroup then
            local p, s = PartOf(accs[j], cfg), accs[j].cmpSec or false
            if sec[p] == nil then sec[p] = s elseif sec[p] ~= s then sec[p] = true end
        end
    end
    for j = 1, #accs do
        local p = PartOf(accs[j], cfg)
        if not accs[j].cmpGroup then
            if sec[p] == true and accs[j].cmpSec then p = EllesmereUI.Lf("%1$s (%2$s)", p, L(accs[j].cmpSec)) end
            if used[p] then
                local base = EllesmereUI.Lf("%1$s: %2$s", p, L(accs[j].type == "colorpicker" and "Color" or "Value"))
                local n = 1
                p = base
                while used[p] do n = n + 1; p = base .. " " .. n end
            end
            used[p] = true
        end
        parts[j] = p
    end
    for j = 1, #accs do
        local acc = accs[j]
        local differs, sa, sb = false, nil, nil
        local only, was   -- a color B has not chosen: its opacity alone
        if GatedOff(acc, j, aRow, bRow) then differs = false
        elseif bRow.lit and bRow.lit[j] == false then   -- B does not use this color
            only, was = Take.OpacityOnly(acc, aRow[j], bRow[j])
            differs = only ~= nil and not Same(was, only[4])
        else
            differs, sa, sb = AccDiffers(acc, aRow[j], bRow[j])
        end
        -- one A only hides, set as in B: nothing to import, no difference (not a
        -- slot's content, cmpGone; one only B hides stays: A shows a row B lacks)
        local pa, pb = aRow[j], bRow[j]
        if differs and pa.hid and pa.was and not acc.cmpGone and not pb.hid and not AccDiffers(acc, pa.was, pb) then differs = false end
        if differs then
            diffs = diffs or {}
            -- colour values also hand the card their rgb (its swatch)
            local ta, ar, ag, ab = ChipText(acc, aRow[j])
            local tb, br, bg, bb = ChipText(acc, bRow[j])
            if only then
                ta, tb = math.floor(was * 100 + 0.5) .. "%", math.floor(only[4] * 100 + 0.5) .. "%"
                ar, br = nil, nil
            end
            local av, bv = aRow[j][1], bRow[j][1]
            local bGone = (Take.Unset(acc, bRow[j]) and av ~= nil) or (GoneIn(acc, bv) and not GoneIn(acc, av))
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
                part = only and EllesmereUI.Lf("%1$s: %2$s", parts[j], EllesmereUI.L("Opacity")) or parts[j], opacity = only,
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
                            elseif v == "hide" then off[#off + 1] = EllesmereUI.Lf("%1$s: %2$s", EllesmereUI.L("Hide"), name) end
                        end
                    end
                    for _, s in ipairs(off) do on[#on + 1] = s end
                    if #on == 0 then on[1] = EllesmereUI.L("None") end
                    return on
                end
                local aL, bL, first = Side(aRow), Side(bRow), accs[list[1]]
                -- the list's own import (CompareCheckItems' group): every box at once
                local function Changes(t)
                    local out = {}
                    for j, v in pairs(t) do out[accs[j].cmpKey] = v end
                    return out
                end
                local ref = { type = "list", cmpList = true, cmpRow = first.cmpRow, cmpNoImport = noImp,
                    cmpAsks = g.asks and function(t) return g.asks(Changes(t)) end or nil,
                    cmpClosed = first.cmpClosed,
                    getValue = function()
                        local t = {}
                        for _, j in ipairs(list) do t[j] = accs[j].getValue() end
                        return t
                    end,
                    -- cleared boxes first: a radio pair's setter (Match Any /
                    -- Match All) takes the row it is given, whatever the value
                    setValue = g.set and function(t) g.set(Changes(t)) end or canSet and function(t)
                        for j, v in pairs(t) do if v == false or v == "off" then accs[j].setValue(v) end end
                        for j, v in pairs(t) do if not (v == false or v == "off") then accs[j].setValue(v) end end
                    end or nil }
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
            if cand and #cand > 0 and (xa.keys.col == nil or xa.has or xb.has)
               and not Ov.Same(accs[j], xa, xb, aRow[j], bRow[j]) then
                local acc = accs[j]
                local function Text(x, layer)
                    if not x.has then return EllesmereUI.L("None") end
                    if x.p then return ChipText(acc, x.p) end
                    local v = layer and layer[cand[1]]
                    return (v == nil or v == EllesmereUI.SPECOV_NIL) and EllesmereUI.L("None") or tostring(v)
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
                    own.cardPart = pre .. EllesmereUI.L("Base value")
                else
                    local t, r, g, b = ChipText(acc, aRow[j])
                    base = { part = pre .. EllesmereUI.L("Base value"), a = t or "?", b = t or "?", eq = true,
                        aR = r, aG = g, aB = b, bR = r, bG = g, bB = b }
                end
                diffs = diffs or {}
                diffs[#diffs + 1] = { part = EllesmereUI.Lf("%1$s (override '%2$s')", part, S.ovName or "?"),
                    cardPart = pre .. EllesmereUI.Lf("Override '%1$s'", S.ovName or "?"), baseOwn = own, base = base,
                    basePart = part, ovr = true, rm = not xb.has or nil, aNone = not xa.has or nil, fks = cand, acc = j, accRef = acc,
                    col = xa.keys.col, colOk = xa.keys.colOk,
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
            -- pairOnly: compared only where both profiles have it; idle: it
            -- takes no effect in that profile, so two idle ones never differ
            if not (ea and eb) and ((ea and ea.pairOnly) or (eb and eb.pairOnly)) then return end
            if ea and eb and ea.idle and eb.idle then return end
            local e = ea or eb
            local ar, ag, ab = Hex(ea)
            local br, bg, bb = Hex(eb)
            diffs = diffs or {}
            -- in one profile only: one card line naming it (only, onlyText)
            local only = not eb and "a" or not ea and "b" or nil
            -- diffTip(aValue, bValue): what differs in detail, the line's tooltip
            local tipFn, tip = (eb and eb.diffTip) or (ea and ea.diffTip), nil
            if type(tipFn) == "function" then
                local ok, t = pcall(tipFn, ea and ea.value, eb and eb.value)
                if ok and type(t) == "string" and t ~= "" then tip = t end
            end
            diffs[#diffs + 1] = { part = L(e.text or tostring(k)), item = true, key = k,
                bData = eb and (eb.copy ~= nil and eb.copy or eb.value) or nil,
                a = ea and (ea.chip or EllesmereUI.L("On")) or EllesmereUI.L("None"), b = eb and (eb.chip or EllesmereUI.L("On")) or EllesmereUI.L("None"),
                aR = ar, aG = ag, aB = ab, bR = br, bG = bg, bB = bb,
                only = only, onlyText = only and EllesmereUI.Lf("Only in '%1$s'", ShortName(only == "a" and S.aName or S.bName)),
                bGone = (eb == nil) or nil, tip = tip }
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
--  Row counts per page: one pass over every page (EllesmereUI.WalkPageRows),
--  each page's rows read under A, then under B in one swap, by the rules of the
--  row marks. The page on screen replaces its count after every walk (it sees
--  inline extras the frameless build cannot); a page with selector variants
--  keeps their sum. A write counts its module again at the next page change.
-------------------------------------------------------------------------------
-- An entry of a selector that exists in A only counts as one row.
local function OnlyInA()
    return 1, { EllesmereUI.Lf("Only in '%1$s'", S.aName or "?") }, true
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
        .. (cap and EllesmereUI.Lf("Only in '%1$s'", nm) or EllesmereUI.Lf("only in '%1$s'", nm)) .. "|r"
end

-- Tooltip lines: a name in white, what stands before a value in grey, a
-- warning in orange (the house tooltip has no title of its own).
function Take.TipLine(hex, s) return "|cff" .. hex .. (tostring(s or ""):gsub("|", "||")) .. "|r" end
Take.TIP_NAME, Take.TIP_DIM, Take.TIP_WARN = "ffffff", "a0a4a8", "e0a140"
-- The orange warning mark, after a spell and before its tooltip line.
function Take.WarnIcon()
    return "|T" .. (EllesmereUI.MEDIA_PATH or "") .. "icons\\eui-warning.png:12:12:0:0:30:30:0:30:0:30:224:161:64|t"
end

-- A page without a selector entry in A: its rows, plus one per entry only
-- in B where its module has a selector (r.emptyA: the strip says so).
local function SetPageRows(folder, page, n, labels)
    local pages = S.rows[folder]
    if not pages then pages = {}; S.rows[folder] = pages end
    local r = { n = n, labels = labels, bars = Take.GlowBars and Take.GlowBars(folder, page) or nil }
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
    local e = r and (r.variants or r.bars)
    e = e and e[key]
    if not e then return nil end
    -- an entry only in A: a dim note naming A (struck as well while peeking)
    if e.onlyA then return EllesmereUI.Lf("Only in '%1$s'", ShortName(S.aName)) end
    if e.n > 0 then return tostring(e.n) end
    return nil
end

-- A menu count's card: the entry's differing rows by name, a repeated name
-- once with its count, at most 12 lines.
local function MenuTip(folder, page, key)
    if not (S.active and S.passDone) then return nil end
    local r = S.rows[folder] and S.rows[folder][page]
    local e = r and (r.variants or r.bars)
    e = e and e[key]
    if not (e and e.labels and #e.labels > 0) then return nil end
    local seen, order = {}, {}
    for _, n in ipairs(e.labels) do
        if not seen[n] then seen[n] = 0; order[#order + 1] = n end
        seen[n] = seen[n] + 1
    end
    local lines = {}
    for i, n in ipairs(order) do
        if i > 12 then lines[#lines + 1] = EllesmereUI.Lf("and %1$d more", #order - 12); break end
        lines[#lines + 1] = seen[n] > 1 and (n .. " (" .. seen[n] .. ")") or n
    end
    return table.concat(lines, "\n"), not e.onlyA and e.n or nil, r.bars ~= nil
end

-- "1 entry differs" / "N entries differ" (the selector and group cards' title)
function Take.Differ(n)
    return n == 1 and EllesmereUI.L("1 entry differs") or EllesmereUI.Lf("%1$d entries differ", n)
end

-- The menu list as a tooltip: left-aligned, its count (the pill's) in the
-- footer. Returns a pill tip (function) or nil.
function Take.MenuTipFn(folder, page, key)
    local text, n, buttons = MenuTip(folder, page, key)
    if not text then return nil end
    local foot = n and (n == 1 and EllesmereUI.L("1 setting differs") or EllesmereUI.Lf("%1$d settings differ", n)) or nil
    if buttons then foot = n == 1 and EllesmereUI.L("1 button differs") or EllesmereUI.Lf("%1$d buttons differ", n) end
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
    note:SetText(EllesmereUI.Lf("Only in '%1$s'", ShortName(S.bName)))
    note:Show()
    lbl:SetPoint("RIGHT", note, "LEFT", -6, 0)
    local btn = row._cmpImport
    if not btn and onImport then
        btn = CreateFrame("Button", nil, row)
        PP.Size(btn, 56, 16)
        PP.Point(btn, "RIGHT", row, "RIGHT", -6, 0)
        btn:SetFrameLevel(row:GetFrameLevel() + 2)
        EllesmereUI.MakeStyledButton(btn, EllesmereUI.L("Import"), 11, Take.BTN_COLOURS, function()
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
        -- a menu closed under the cursor sends no leave
        row:HookScript("OnHide", function() Hover(false) end)
        row._cmpImport, row._cmpHover = btn, Hover
    end
    row._cmpImportFn = onImport
    if btn then row._cmpHover(false) end   -- a reused row starts at rest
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
local function SelectorEntries(folder, page, side)
    local r = S.rows[folder] and S.rows[folder][page]
    if r and r.bars then   -- Bar Glows: its bars with differing buttons
        local t = {}
        for i, b in ipairs(r.bars.order) do t[i] = { text = b.text, n = r.bars[b.key].n } end
        -- the sidebar's card adds up to the tab: the glows on no bar too
        if side and (r.bars.off or 0) > 0 then t[#t + 1] = { text = EllesmereUI.L("Not on your bars"), n = r.bars.off } end
        return t
    end
    if r and r.emptyA then   -- A lists nothing here: B's entries
        local t = {}
        for i, e in ipairs(r.onlyB) do t[i] = { text = e.text, n = 1, only = S.bName } end
        return t
    end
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
        fs:SetText(EllesmereUI.Lf("%1$d differ", n))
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
            EllesmereUI.ShowCompareList(b, b._title, b._rows, { head = EllesmereUI.L("Entry"), up = true })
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
Take.ghosts = setmetatable({}, { __mode = "k" })   -- tiles dressed as ghosts (Take.DressGhost)

-- "Only in '<profile>'" as a tile's last line. isB: B's name in its colour;
-- isA: A's; neither: no line. right: the room kept at the tile's right.
function Take.OnlyLine(tile, isB, right, isA)
    local o = tile._euiCmpOnly
    if not (isB or isA) then
        if o then o:Hide() end
        return
    end
    if not o then
        o = CreateFrame("Frame", nil, tile)
        o:SetAllPoints(tile)
        o._fs = EllesmereUI.MakeFont(o, 11, nil, 1, 1, 1, 1)
        o._fs:SetJustifyH("LEFT")
        o._fs:SetWordWrap(false)
        tile._euiCmpOnly = o
        local Pool = EllesmereUI._Pool
        if Pool and Pool.Gen and Pool.Gen(tile) then
            Pool.Attach(tile, o, "_euiCmpOnly", function(h) h:Hide() end)
        end
    end
    local sub, fs = tile._cmpSub, o._fs
    local path = sub and sub:GetFont()
    if path then fs:SetFont(path, 11, "") end
    fs:ClearAllPoints()
    if sub then fs:SetPoint("TOPLEFT", sub, "BOTTOMLEFT", 0, -3) end
    fs:SetPoint("RIGHT", tile, "RIGHT", right, 0)
    fs:SetText(Take.OnlyTag(isB and true or false, true))
    o:SetFrameLevel(tile:GetFrameLevel() + 1)
    o:Show()
end

-- A tile only A has, while Hold to Peek is held: its name struck, its icon pale.
function Take.StrikeTile(tile, on)
    local title, ico = tile._cmpTitle, tile._cmpIcon
    if not title or not (on or title._cmpStruck) then return end
    title._cmpStruck = on or nil
    Strike(title, on and true or false)
    if ico then ico:SetAlpha(on and 0.35 or 1) end
end

-- A list's lower edge: a green arrow and "N more" while tiles that differ, or
-- are on one side only, lie more than half below it; a click scrolls to the
-- next. It rides on the scroll frame and looks again when that scrolled.
function Take.MoreMark(sf)
    local m = sf._euiCmpMore
    if m then return m end
    m = CreateFrame("Frame", nil, sf)
    m:SetPoint("BOTTOMLEFT", sf, "BOTTOMLEFT", 0, 0)
    m:SetPoint("BOTTOMRIGHT", sf, "BOTTOMRIGHT", 0, 0)
    PP.Height(m, 34)
    m._shade = m:CreateTexture(nil, "BACKGROUND")
    m._shade:SetAllPoints()
    m._shade:SetColorTexture(1, 1, 1, 1)
    if CreateColor and m._shade.SetGradient then
        m._shade:SetGradient("VERTICAL", CreateColor(0.02, 0.03, 0.03, 0.96), CreateColor(0.02, 0.03, 0.03, 0))
    end
    local btn = CreateFrame("Button", nil, m)
    PP.Size(btn, 80, 20)
    btn:SetPoint("BOTTOM", m, "BOTTOM", 0, 2)
    local ico = btn:CreateTexture(nil, "OVERLAY")
    ico:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-arrow-down3.png")
    ico:SetVertexColor(CMP_R, CMP_G, CMP_B, 1)
    PP.Size(ico, 14, 14)
    ico:SetPoint("LEFT", btn, "LEFT", 0, 0)
    m._fs = EllesmereUI.MakeFont(btn, 12, nil, CMP_R, CMP_G, CMP_B, 1)
    m._fs:SetPoint("LEFT", ico, "RIGHT", 6, 0)
    m._btn = btn
    function m.Look()
        m._at = Take.ScrollOf(sf)
        local child, view, below = sf:GetScrollChild(), sf:GetHeight() or 0, {}
        Take.EachTile(function(tile, key, e)
            if tile:GetParent() ~= child or not (e or tile._cmpHit) then return end
            local _, _, _, _, ty = tile:GetPoint(1)
            local h = tile:GetHeight() or 0
            if type(ty) == "number" and -ty + h / 2 > m._at + view then
                below[#below + 1] = { y = -ty, h = h, tile = tile, name = e and e.name }
            end
        end)
        table.sort(below, function(a, b) return a.y < b.y end)
        m._below = below
        local on = S.active and #below > 0
        -- the next tile whole, clear of the arrow
        m._to = on and below[1].y + below[1].h - view + 34 or nil
        m._shade:SetShown(on)
        btn:SetShown(on)
        if on then
            m._fs:SetText(EllesmereUI.Lf("%1$d more", #below))
            PP.Width(btn, 20 + math.ceil(m._fs:GetUnboundedStringWidth() or 40))
        end
    end
    function m.Go()
        if not m._to then return end
        Take.ScrollList(sf, m._to)
        m.Look()
    end
    btn:SetScript("OnClick", m.Go)
    btn:SetScript("OnEnter", function(self)
        local names = {}
        for i, b in ipairs(m._below or {}) do
            if i > 12 then names[i] = EllesmereUI.Lf("and %1$d more", #m._below - 12); break end
            names[i] = (tostring(b.name or Take.TileName(b.tile)):gsub("|", "||"))
        end
        EllesmereUI.ShowWidgetTooltip(self, table.concat(names, "\n"), { justify = "LEFT" })
    end)
    btn:SetScript("OnLeave", function() EllesmereUI.HideWidgetTooltip() end)
    sf:HookScript("OnVerticalScroll", function()
        if sf._euiCmpMore == m and m:IsShown() and Take.ScrollOf(sf) ~= m._at then m.Look() end
    end)
    sf._euiCmpMore = m
    local Pool = EllesmereUI._Pool
    if Pool and Pool.Gen and Pool.Gen(sf) then
        Pool.Attach(sf, m, "_euiCmpMore", function(h) h:Hide() end)
    end
    Take.moreMarks[m] = true
    return m
end
Take.moreMarks = setmetatable({}, { __mode = "k" })
function Take.TileName(tile)
    local info = tile._cmpTile
    local v = info and EllesmereUI.PageVariants and EllesmereUI.PageVariants(info.folder, info.page)
    return v and v.label and v.label(info.key) or info and tostring(info.key) or ""
end
function Take.MoreMarks()
    if not S.active then
        for m in pairs(Take.moreMarks) do m:Hide() end
        return
    end
    for _, sf in ipairs(Take.Lists()) do
        local m = Take.MoreMark(sf)
        m:SetFrameLevel(sf:GetFrameLevel() + 30)
        m:Show()
        m.Look()
    end
end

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
            -- the button is struck; a button that names a group of entries is
            -- not (the entry's tile is, Take.StrikeTile).
            local struck = not info.group and S.active and S.peeking and S.onlyInA and info.folder == module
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
            if show then HideCard(); EllesmereUI.ShowCompareList(pill, Take.Differ(n), rows, { head = EllesmereUI.L("Entry") })
            else EllesmereUI.HideCompareList() end
        end
    end
    if not menuOpts then ddBtn._menuOpts = o end
    Track(ddBtn, folder, page)
    ddBtn._cmpSel.group = true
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
        -- an entry on one side only: said in words, no number
        local onlyA = not onlyB and e and e.onlyA or false
        local n = not (onlyA or onlyB) and e and e.n or 0
        local p = tile._euiCmpTile
        tile._cmpHit = n > 0 or onlyA or onlyB or nil
        Take.OnlyLine(tile, onlyB, -52, onlyA)
        Take.StrikeTile(tile, onlyA and S.peeking)
        -- while peeking, a tile only B has is tinted like a marked row
        MarkTint(tile, "_euiCmpTileTint", onlyB and S.peeking)
        if n <= 0 then
            if p then p:Hide() end
            return
        end
        if not p then
            p = EllesmereUI.MakeCountPill(tile, EllesmereUI.COMPARE_COUNT_D or 20, 12, { CMP_R, CMP_G, CMP_B, 0.9 })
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
        p._tip = Take.MenuTipFn(info.folder, info.page, info.key)
        p:Show()
    end
    UpdateManagerTiles = function()
        for tile, info in pairs(tiles) do
            if tile._cmpTile == info then Update(tile, info)
            else
                if tile._euiCmpTile then tile._euiCmpTile:Hide() end
                if tile._euiCmpTileTint then tile._euiCmpTileTint:Hide() end
                if tile._euiCmpOnly then tile._euiCmpOnly:Hide() end
            end
        end
        Take.MoreMarks()
    end
    -- Every list tile on screen: A's (and B's while peeking) and the ghosts.
    -- fn(tile, entry key, ghost entry or nil)
    function Take.EachTile(fn)
        for tile, info in pairs(tiles) do
            if tile._cmpTile == info and tile:IsVisible() then fn(tile, info.key, nil) end
        end
        for tile in pairs(Take.ghosts) do
            local g = tile._euiCmpGhost
            if g and g._e and g:IsShown() and tile:IsVisible() then fn(tile, g._e.key, g._e) end
        end
    end
    -- The lists those tiles sit in, top one first.
    function Take.Lists()
        local out, seen = {}, {}
        Take.EachTile(function(tile)
            local child = tile:GetParent()
            local sf = child and child:GetParent()
            if sf and sf.SetVerticalScroll and not seen[sf] then
                seen[sf] = true
                out[#out + 1] = sf
            end
        end)
        table.sort(out, function(a, b) return (a:GetTop() or 0) > (b:GetTop() or 0) end)
        return out
    end
    function Take.ScrollOf(sf)
        local v = sf:GetVerticalScroll()
        if type(v) ~= "number" or (issecretvalue and issecretvalue(v)) then return 0 end
        return v
    end
    function Take.ScrollList(sf, v)
        local child = sf:GetScrollChild()
        sf:SetVerticalScroll(math.max(0, math.min(v, child and math.max(0, child:GetHeight() - sf:GetHeight()) or v)))
        local fn = sf:GetScript("OnScrollRangeChanged")   -- its scrollbar follows
        if fn then pcall(fn, sf) end
    end
    -- A rebuild that keeps the page's lists where they stand (again a frame
    -- later, for a height set then).
    function Take.KeepLists(fn)
        local at = {}
        for i, sf in ipairs(Take.Lists()) do at[i] = Take.ScrollOf(sf) end
        fn()
        local function Put() for i, sf in ipairs(Take.Lists()) do if at[i] then Take.ScrollList(sf, at[i]) end end end
        Put()
        C_Timer.After(0, Put)
    end
    -- Scrolls the page's list to an entry's tile.
    function Take.ScrollToTile(key)
        local done = false
        Take.EachTile(function(tile, k)
            if k == key and not done then
                done = true
                local child = tile:GetParent()
                local sf = child and child:GetParent()
                local _, _, _, _, ty = tile:GetPoint(1)
                if sf and sf.SetVerticalScroll and type(ty) == "number" then
                    local h, view = tile:GetHeight(), sf:GetHeight()
                    local at, maxV = sf:GetVerticalScroll(), math.max(0, child:GetHeight() - view)
                    if -ty < at then at = -ty elseif -ty + h > at + view then at = -ty + h - view end
                    sf:SetVerticalScroll(math.max(0, math.min(at, maxV)))
                end
            end
        end)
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
        procGlow = GLOW, activeGlow = GLOW, buffGlow = GLOW, frigidGlowStyle = GLOW, maxStacksGlow = GLOW,
        frigidGlow = { always = "Always", instance = "Only in Dungeons and Raids", combat = "Only in Combat" },
        activeSwipeMode = { custom = "CD Swipe Color", class = "CD Swipe Class Colored", none = "Hide Active State" },
        cdStateEffect = { lowerAlphaOnCD = "Lower Alpha (On CD)", hiddenOnCD = "Hidden (On CD)",
            hiddenReady = "Hidden (CD Ready)", hiddenUnusable = "Hidden (Until Usable)",
            hiddenCastable = "Hidden (Until Castable)", hiddenForm = "Hidden (Outside Form/Stance)",
            hiddenOnCDShift = "Hidden on CD (Shift Icons)", hiddenReadyShift = "Hidden CD Ready (Shift Icons)",
            hiddenUnusableShift = "Hidden Until Usable (Shift Icons)",
            hiddenCastableShift = "Hidden Until Castable (Shift Icons)",
            hiddenFormShift = "Hidden Outside Form/Stance (Shift Icons)" },
        hideCDSwipe = { reverse = "Reverse Swipe", hide = "Hide CD Swipe" },
        alwaysShow = { on = "Show", off = "Hide", missing = "Show When Missing" },
        hostedMissingVis = { hidden = "Hidden", hiddenShift = "Hidden (Shift Icons)" },
        glowColor = { class = "Class Color", custom = "Custom" },
        buffGlowColor = { class = "Class Color", custom = "Custom" },
        cdSwipeColor = { class = "Class Color", custom = "Custom", none = "None" },
        buffGlowStackOperator = { lt = "Below (<)", lte = "At Most (<=)", eq = "Exactly (=)", gte = "At Least (>=)", gt = "Above (>)" },
    }
    ENUMS.cooldownTextPosition = { bottomright = "Bottom Right", bottom = "Bottom", bottomleft = "Bottom Left", left = "Left",
        topleft = "Top Left", top = "Top", topright = "Top Right", right = "Right", center = "Center" }
    ENUMS.stackCountPosition = ENUMS.cooldownTextPosition
    -- A setting's name as the icon's menu has it (SpellPicker_Options.lua); a
    -- pair is a popup's title and its row. A color goes by its stem.
    local NAMES = {
        procGlow = "Proc Glow", activeGlow = "Active State Glow", maxStacksGlow = "Max Charges Glow",
        buffGlow = "Buff Glow", glowWhenVisible = "Glow When Visible", glowColor = "Glow Effect Color",
        buffGlowColor = "Glow Effect Color", frigidGlow = "Frigid Power Glow",
        frigidGlowStyle = { "Frigid Power Glow", "Glow Style" }, frigidSoundKey = "Frigid Power Audio",
        activeSwipeMode = "Active State", activeSwipeClassColor = "CD Swipe Class Colored", activeSwipe = "CD Swipe Color",
        activeBorderEnabled = { "Active State", "Border Color" }, activeBorder = { "Active State", "Border Color" },
        cdStateEffect = "Cooldown State Effect", desatInactive = "Desaturate Inactive", desatNotActive = "Non Active State",
        noDesatOnCD = "Cooldown Saturation", noResourceTint = "Ignore Resource Cost",
        outOfRangeColoring = "Out of Range Coloring", hideCDSwipe = "Cooldown Swipe", reverseSwipe = "Reverse Swipe",
        cdSwipeColor = "Cooldown Swipe", alwaysShow = "Always Show Buff", missingShowBelow = "Also Show Below",
        hostedMissingVis = "Visibility When Missing", stanceBarHide = "Stance Bar", showSwingTimer = "Swing Timer",
        showBuffStacks = "Buff Stacks", thresholdSeconds = "Threshold Seconds", thresholdDecimals = "Threshold Decimals",
        thresholdColorEnabled = "Threshold Color", thresholdColor = "Threshold Color",
        showCooldownText = { "Duration Text", "Show Duration" }, cooldownFontSize = { "Duration Text", "Size" },
        cooldownText = { "Duration Text", "Color" }, cooldownTextPosition = { "Duration Text", "Position" },
        cooldownTextX = { "Duration Text", "X Offset" }, cooldownTextY = { "Duration Text", "Y Offset" },
        showChargeStackText = { "Stack Text and Glows", "Show Stack Text" }, stackCountSize = { "Stack Text and Glows", "Size" },
        stackCount = { "Stack Text and Glows", "Color" }, stackCountPosition = { "Stack Text and Glows", "Position" },
        stackCountX = { "Stack Text and Glows", "X Offset" }, stackCountY = { "Stack Text and Glows", "Y Offset" },
        buffGlowStackEnabled = { "Stack Text and Glows", "Glow at Stacks" },
        buffGlowStackOperator = { "Stack Text and Glows", "Comparison" },
        buffGlowStackThreshold = { "Stack Text and Glows", "Stack Count" },
        borderSize = { "Border", "Size" }, border = { "Border", "Color" },
        suppressGCD = "Suppress GCD", hideChargeText = "Hide Charge Text",
        chargeHideSwipe = "Hide Swipe (Charges)", hideRechargeEdge = "Hide Recharge Edge",
        chargeHideCdText = "Hide Duration (Charges > 0)",
        chargeHideUntilSpent = "Stay Hidden While Charges Remain",
        cdReadySoundKey = "Audio Effect on CD Ready", buffActiveSoundKey = "Audio on Buff Gain",
        buffLostSoundKey = "Audio on Buff Loss", talentConditions = "Talent Conditions",
        customIcon = "Custom Icon",
    }
    -- translated; a key without a name: "someNewKey" -> "Some New Key"
    local function Human(k)
        local n = NAMES[k]
        if type(n) == "table" then return EllesmereUI.Lf("%1$s: %2$s", L(n[1]), L(n[2])) end
        if n then return L(n) end
        local t = k:gsub("(%l)(%u)", "%1 %2")
        return L((t:gsub("^%l", string.upper)))
    end
    Spells.Label = Human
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
        .. " reverseSwipe hideCDSwipe showSwingTimer stanceBarHide cdStateGlowStyle"
        .. " frigidGlowStyle glowColor buffGlowColor cdSwipeColor cdReadySoundKey buffActiveSoundKey"
        .. " buffLostSoundKey frigidSoundKey desatInactive desatNotActive noDesatOnCD noResourceTint"
        .. " glowWhenVisible maxStacksGlow missingShowBelow suppressGCD hideChargeText chargeHideSwipe"
        .. " hideRechargeEdge chargeHideCdText chargeHideUntilSpent outOfRangeColoring hostedMissingVis activeBorderEnabled"):gmatch("%S+") do
        CLEAR[k] = true
    end
    -- Unset is on for this one: false is its Off, and true stands where a tier's
    -- Off would show through.
    local UNSET_ON = { showBuffStacks = true }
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
        -- an empty slot shows none of the bar's (its own: Talent Conditions)
        local tier = not e.empty
        for _, src in ipairs({ tier and e.all or false, tier and e.bar or false, e.own or false, e.cas or false }) do
            if type(src) == "table" then for k, v in pairs(src) do t[k] = v end end
        end
        for k, v in pairs(t) do
            if (v == false and CLEAR[k]) or (v == true and UNSET_ON[k]) then t[k] = nil end
        end
        return t
    end
    -- A Forever slot: { key = own spell, read = the entry the icon reads }, as
    -- the options open it (B by its stored entries: no live icon of B's).
    function Spells.RankOf(ns, RS, prof, bs, barKey, id, i, isB)
        if type(id) ~= "number" or id <= 0 then return nil end
        local store = type(prof.spellSettingsCD) == "table" and prof.spellSettingsCD or {}
        local ok, st = pcall(RS.Open, barKey, bs, store, id, i, isB and prof or nil)
        return ok and st and { key = st.own, read = st.readKey, listed = id, slot = i } or nil
    end
    -- One side of a bar: { order = { key, ... }, eff = { [key] = entry } }.
    local function Side(ns, prof, barKey, isB)
        local out = { order = {}, eff = {} }
        local bs = prof and prof.barSpells and prof.barSpells[barKey]
        if type(bs) ~= "table" then
            if not prof or barKey ~= "buffs" then return out end
            bs = {}
        end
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
        if barKey == "buffs" then Spells.ViewerSide(ns, prof, bs, bd, out, isB) end
        return out
    end
    -- The default buff bar lists no spells: the buffs it shows (A's, for both
    -- profiles) with their settings, keyed as the icon menu does
    -- (ResolveBuffSettingsKey, SpellPicker_Options.lua). viewer: which of them a
    -- profile shows is the order's matter (Spells.ListSlot), not a spell's.
    function Spells.ViewerSide(ns, prof, bs, bd, out, isB)
        local ok, list = pcall(ns.CollectDefaultBuffTrackEntries or function() end)
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        local pa = okA and Spec(spA) or {}
        local storeA = type(pa.spellSettingsBuff) == "table" and pa.spellSettingsBuff or {}
        local store = type(prof.spellSettingsBuff) == "table" and prof.spellSettingsBuff or {}
        local held = isB and Spells.HeldBy(ns, prof, true)
        for i, v in ipairs(ok and type(list) == "table" and list or {}) do
            local ck = v.cdID and ("c" .. v.cdID)
            if ck and v.sid and not (held and held(ck)) then
                local twin = ns.IsCollidedBuffSid and ns.IsCollidedBuffSid(v.sid)
                local key = (storeA[ck] ~= nil or twin) and ck or v.sid
                if out.eff[key] == nil then
                    local own, ownKey = store[ck], ck
                    if own == nil and not twin then own, ownKey = OwnOf(ns, store, v.sid) end
                    local e = { own = type(own) == "table" and own or nil, ownKey = ownKey, fam = "spellSettingsBuff",
                        bar = bs.barSettings or nil, all = type(bd) == "table" and bd.barSpellSettings or nil,
                        idx = i, id = v.sid, viewer = true }
                    e.flat = Flat(e)
                    out.order[#out.order + 1], out.eff[key] = key, e
                end
            end
        end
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
        if v == nil then return EllesmereUI.L("Default") end
        local e = ENUMS[k]
        if e and e[v] then return L(e[v]) end
        if type(v) == "string" and k:find("SoundKey$") then
            local names = CDM() and CDM().FOCUSKICK_SOUND_NAMES
            return v == "none" and EllesmereUI.L("None") or type(names) == "table" and names[v] or v
        end
        if k == "showBuffStacks" and v == false then return EllesmereUI.L("Off") end
        if v == true then return EllesmereUI.L("On") elseif v == false then return EllesmereUI.L("Off") end
        if type(v) == "number" then return (string.format("%.2f", v):gsub("%.?0+$", "")) end
        if type(v) == "table" then return EllesmereUI.L("Custom") end
        return tostring(v)
    end
    -- The settings that differ ({ part, a, b, aR.. } as the row card takes).
    -- What a bar's icons show where they set nothing of their own (the icon
    -- menu's valChanged fallbacks, SpellPicker_Options.lua).
    local BASE = { showCooldownText = true, cooldownFontSize = 12, cooldownTextPosition = "center", cooldownTextX = 0,
        cooldownTextY = 0, cooldownTextR = 1, cooldownTextG = 1, cooldownTextB = 1, showChargeStackText = true,
        stackCountSize = 11, stackCountPosition = "bottomright", stackCountX = 0, stackCountY = 0, stackCountR = 1,
        stackCountG = 1, stackCountB = 1, borderSize = 1, borderR = 0, borderG = 0, borderB = 0 }
    local function BaseOf(ns, barKey, isB)
        local copy, bd = S.copies[CDM_FOLDER], nil
        if not isB then bd = BarData(ns, barKey)
        else
            for _, x in ipairs(copy and type(copy.cdmBars) == "table" and copy.cdmBars.bars or {}) do
                if type(x) == "table" and x.key == barKey then bd = x end
            end
        end
        local t = {}
        for k, v in pairs(BASE) do
            local own = bd and bd[k]
            if own == nil then t[k] = v else t[k] = own end
        end
        return t
    end
    -- baseA, baseB (optional): BaseOf each bar. One side set to what the other
    -- shows from its bar is no difference.
    local function Diffs(a, b, baseA, baseB)
        local keys, seen, out = {}, {}, {}
        local function Eff(t, base, k)
            if t[k] == nil and base then return base[k] end
            return t[k]
        end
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
                        local x, y = Eff(a, baseA, stem .. c), Eff(b, baseB, stem .. c)
                        if not (x == y or (type(x) == "number" and type(y) == "number" and math.abs(x - y) < 0.002)) then
                            same = false
                        end
                    end
                    if not same then
                        local function Hex(t)
                            if t[stem .. "R"] == nil then return EllesmereUI.L("Default") end
                            return string.format("#%02X%02X%02X", (t[stem .. "R"] or 0) * 255 + 0.5,
                                (t[stem .. "G"] or 0) * 255 + 0.5, (t[stem .. "B"] or 0) * 255 + 0.5)
                        end
                        out[#out + 1] = { part = Human(stem), a = Hex(a), b = Hex(b), stem = stem,
                            aR = a[stem .. "R"], aG = a[stem .. "G"], aB = a[stem .. "B"],
                            bR = b[stem .. "R"], bG = b[stem .. "G"], bB = b[stem .. "B"] }
                    end
                end
            elseif not SameDeep(Eff(a, baseA, k), Eff(b, baseB, k)) then
                out[#out + 1] = { part = Human(k), a = Text(k, a[k]), b = Text(k, b[k]), k = k }
            end
        end
        return out
    end

    local function CdsText(t)
        if not (t and (t.h or t.g)) then return EllesmereUI.L("None") end
        local s = t.h and Text("cdStateEffect", t.h) or nil
        if t.g then
            local g = L(CDS_GLOW[t.g] or tostring(t.g))
            if t.st and GLOW[t.st] then g = g .. " (" .. L(GLOW[t.st]) .. ")" end
            s = s and (s .. " + " .. g) or g
        end
        return s
    end

    local function SpellName(key)
        if type(key) == "string" then return Spells.BuffName(key) end   -- "c<id>": a Cooldown Manager entry, no spell
        if CDM() and CDM().IsEmptySlotMarker and CDM().IsEmptySlotMarker(key) then return EllesmereUI.L("Empty Slot") end
        local id = key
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
        if not (ns and S.spellB and barKey and ns.GetActiveSpecProfiles) or barKey == Spells.GLOWS then return nil end
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        if not okA then return nil end
        local A = Side(ns, Spec(spA), barKey, false)
        local B = Side(ns, Spec(S.spellB), barKey, true)
        -- a spell each side keeps under another variant's id (WoW Forever: or
        -- another rank's) is one spell: under A's
        local buff = ns.IsBarBuffFamily and ns.IsBarBuffFamily(barKey)
        local RankName = EllesmereUI.IS_FOREVER and ns.CDMRankName
        local function One(ka, kb)
            if ns.IsVariantOf(ka, kb) then return true end
            local rn = RankName and RankName(ka)
            return rn and rn == RankName(kb) or false
        end
        for i, kb in ipairs(ns.IsVariantOf and not buff and B.order or {}) do
            if A.eff[kb] == nil and type(kb) == "number" and kb > 0 then
                for _, ka in ipairs(A.order) do
                    if type(ka) == "number" and ka > 0 and B.eff[ka] == nil and One(ka, kb) then
                        B.order[i], B.eff[ka], B.eff[kb] = ka, B.eff[kb], nil
                        -- WoW Forever: B's icon reads the own spell's entry first,
                        -- also where the menu keeps it under the bar's rank
                        local eb, st = B.eff[ka], A.eff[ka].rank and (Spec(S.spellB) or {})[B.eff[ka].fam]
                        if type(st) == "table" and type(st[ka]) == "table" then
                            -- only Replace with Buff is read under the bar's rank
                            local bar = type(eb.own) == "table" and eb.own or {}
                            eb.own, eb.ownKey = EllesmereUI.Lite.DeepCopy(st[ka]), ka
                            eb.own.replaceBuffID, eb.own.replaceBuffCdID = rawget(bar, "replaceBuffID"), rawget(bar, "replaceBuffCdID")
                            eb.flat = Flat(eb)
                        end
                        break
                    end
                end
            end
        end
        local res, n = {}, 0
        local baseA, baseB = BaseOf(ns, barKey), BaseOf(ns, barKey, true)
        for i, key in ipairs(A.order) do
            local ea, eb = A.eff[key], B.eff[key]
            if eb == nil then
                if not ea.empty and not ea.viewer then
                    res[key] = { name = SpellName(key), onlyA = true, ord = i, diffs = { { part = EllesmereUI.L("Spell"),
                        a = EllesmereUI.L("Tracked"), b = EllesmereUI.L("None"), bGone = true,
                        only = "a", onlyText = EllesmereUI.Lf("Only in '%1$s'", ShortName(S.aName)) } } }
                    n = n + 1
                end
            else
                local d = Diffs(ea.flat, eb.flat, baseA, baseB)
                local ca, cb = Cds(ns, CdsTable(ea)), Cds(ns, CdsTable(eb))
                if not SameDeep(ca, cb) then
                    d[#d + 1] = { part = EllesmereUI.L("Cooldown State Effect"), a = CdsText(ca), b = CdsText(cb), cds = true }
                end
                if #d > 0 then res[key] = { name = SpellName(key), diffs = d, ea = ea, eb = eb, ord = i }; n = n + 1 end
            end
        end
        for i, key in ipairs(B.order) do
            if A.eff[key] == nil and not B.eff[key].empty and not B.eff[key].viewer then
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
                local r, d = res[key], { part = EllesmereUI.L("Position"), a = tostring(mv.a), b = tostring(mv.b), pos = true }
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
        if barKey == Spells.GLOWS then return Spells.GlowSlot(only) end
        local res, ns, slots = Spells.Bar(barKey), CDM(), {}
        if not res then return slots end
        local keys = {}
        for key, r in pairs(res) do
            if r.ea and not r.movedOnly and (only == nil or key == only) then keys[#keys + 1] = key end
        end
        table.sort(keys, function(x, y) return res[x].ord < res[y].ord end)
        local DC = EllesmereUI.Lite.DeepCopy
        local blocked = (EllesmereUI.IS_FOREVER and ns.CDMRankName and not rawget(ns, "_cdmRankSlot"))
            and EllesmereUI.L("WoW Forever ranks: not importable yet") or nil
        for _, key in ipairs(keys) do
            local r = res[key]
            local ea, eb = r.ea, r.eb
            -- a preset's settings sit in the module profile (every spec); RPT
            -- sync copies racials, trinkets and potions into the synced specs
            local note = ea.casKey ~= nil and EllesmereUI.L("Applies to every spec of this profile") or EllesmereUI.L("Applies to every bar with this spell")
            if ea.casKey == nil and ns.IsRPTSyncId and ns.HasRPTSync and ns.IsRPTSyncId(key) and ns.HasRPTSync() then
                note = note .. "\n" .. EllesmereUI.L("Synced specs follow this setting")
            end
            local slot = { title = EllesmereUI.Lf("Spell: %1$s", r.name), frame = _G.EllesmereUIFrame, items = {}, note = note }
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
                local why = EllesmereUI.Lf("Set by Apply to Bar in '%1$s'", S.aName or "?")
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
                    if eb.flat[k] == nil and not toCas and TierHas(k) and not (CLEAR[k] or UNSET_ON[k]) then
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
                        if v == nil and not toCas and (rawget(t, k) == nil) and t[k] ~= nil then t[k] = UNSET_ON[k] or false end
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
    -- added (AddTrackedSpell).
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
    -- like, more (optional): the other profile's order and its held; without a
    -- stored order the bar shows Blizzard's, which the game stores on first sight.
    function Spells.BuffOrder(ns, bs, held, like, more)
        local out = {}
        for i, k in ipairs(type(bs.buffDisplayOrder) == "table" and bs.buffDisplayOrder or {}) do out[i] = k end
        local fresh = like and not bs._buffDisplayOrderUserModified and type(out[1]) ~= "string"
        if fresh then
            out = {}
            for _, k in ipairs(like) do if not held(k) then out[#out + 1] = k end end
        end
        if bs._buffDisplayOrderUserModified then return out end
        local rank, n = {}, 0
        local ok, pool = pcall(ns.EnumerateCDMViewerSpells, true)
        for _, e in ipairs(ok and type(pool) == "table" and pool or {}) do
            local k = type(e.cdID) == "number" and ("c" .. e.cdID) or (type(e.sid) == "number" and ("s" .. e.sid)) or nil
            if k and rank[k] == nil and not held(k) then
                n = n + 1; rank[k] = n
                if fresh and more(k) then out[#out + 1] = k end
            end
        end
        local pres = {}
        for _, k in ipairs(out) do if rank[k] then pres[#pres + 1] = k end end
        table.sort(pres, function(x, y) return rank[x] < rank[y] end)
        local j = 0
        for i, k in ipairs(out) do if rank[k] then j = j + 1; out[i] = pres[j] end end
        return out
    end
    -- barKey (a cooldown bar on WoW Forever): a rank reads as its slot's own
    -- spell, so a list the menu moved to the own spell matches B's rank.
    -- ref (a cooldown bar's lists compared with each other share one): a
    -- variant of a spell in it reads as that spell
    function Spells.ListSig(ns, list, barKey, ref)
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
                if ref and ns.IsVariantOf and type(k) == "number" and k > 0 then
                    local at
                    for _, x in ipairs(ref) do if ns.IsVariantOf(x, k) then at = x; break end end
                    if at then k = at else ref[#ref + 1] = k end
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
        -- a variant counts as the spell: hidden under one id it hides them all
        local FindVar = ns.FindVariantIndexInList or Has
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
                    if not Has(g, id) and not FindVar(src, id) then g[#g + 1] = id end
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
                local gl = all[GK].assignedSpells
                local gi = FindVar(gl, nid)
                while gi do table.remove(gl, gi); gi = FindVar(gl, nid) end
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
    -- How many of ids B gives settings of their own on that bar: a list's import
    -- brings the spells, their settings differ from then on.
    function Spells.OwnCount(ns, pb, barKey, ids)
        if #ids == 0 then return 0 end
        local n, eff = 0, Side(ns, pb, barKey, true).eff
        for _, id in ipairs(ids) do
            local e = eff[(EntryKey(ns, id))]
            if e and ((type(e.own) == "table" and next(e.own)) or (type(e.cas) == "table" and next(e.cas))) then n = n + 1 end
        end
        return n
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
                    moves[#moves + 1] = EllesmereUI.Lf("'%1$s' moves from bar '%2$s'", type(key) == "string" and Spells.BuffName(key)
                        or SpellName(key), Spells.BarName(false, holdA[id]))
                end
                if not (def and holdA[id]) then src[#src + 1] = id end
            end
        end
        local ref = not buff and {} or nil
        local sigB, nB, tB, idB = Spells.ListSig(ns, src, barKey, ref)
        local nA
        local function SigA()
            local okL, spL = pcall(ns.GetActiveSpecProfiles)
            local pl = okL and Spec(spL)
            local bl = pl and type(pl.barSpells) == "table" and pl.barSpells[barKey]
            if type(bl) ~= "table" then return nil end
            local s, n, t, ids = Spells.ListSig(ns, bl.assignedSpells, barKey, ref)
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
            order = Spells.BuffOrder(ns, bb, heldB, oA, heldA)
            flag = bb._buffDisplayOrderUserModified and true or nil
            sigB, nB = sigB .. "|" .. table.concat(order, ",") .. "|" .. (flag and "1" or "0"), #order
            for _, k in ipairs(order) do
                local on = heldA(k)
                if on then
                    tips[#tips + 1] = EllesmereUI.Lf("'%1$s' is on bar '%2$s' in '%3$s': import that bar too",
                        Spells.BuffName(k), Spells.BarName(false, on), S.aName or "?")
                end
            end
            for _, k in ipairs(Spells.BuffOrder(ns, ba, heldA)) do
                local on = not heldA(k) and heldB(k)
                if on then
                    tips[#tips + 1] = EllesmereUI.Lf("'%1$s' is on bar '%2$s' in '%3$s': import that bar too",
                        Spells.BuffName(k), Spells.BarName(true, on), S.bName or "?")
                end
            end
        end
        if sigA == nil or sigA == sigB then return nil end
        if ns.HasRPTSync and ns.HasRPTSync() then
            tips[#tips + 1] = EllesmereUI.L("Synced specs follow this bar's racials, trinkets, potions and buff presets")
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
                if nm then adds[#adds + 1] = EllesmereUI.Lf("'%1$s' is added", nm) end
            end
            for _, i in ipairs(d.rem) do rems[#rems + 1] = EllesmereUI.Lf("'%1$s' is removed from this bar", nameA(i)) end
            for _, mv in ipairs(d.moved) do
                movs[#movs + 1] = EllesmereUI.Lf("'%1$s' moves from slot %2$d to slot %3$d", nameB(mv.b, true), mv.a, mv.b)
            end
        end
        local diff, added = Spells.ListDiff(tA, tB), {}
        for _, j in ipairs(diff.add) do added[#added + 1] = idB[j] end
        Absorb(diff, tA, tB, function(i) return Name(idA[i]) end,
            function(j, any) return (any or not holdA[idB[j]]) and Name(idB[j]) or nil end)
        if def then
            Absorb(Spells.ListDiff(oA, order), oA, order, function(i) return Spells.BuffName(oA[i]) end,
                function(j) return Spells.BuffName(order[j]) end)
        end
        local content = plus + minus > 0
        local title, aText, bText = EllesmereUI.L("Spells"), EllesmereUI.Lf("%1$d spells", nA or 0), nil
        if def and not content and same then
            title, aText, bText = EllesmereUI.L("Spell order"), fA and EllesmereUI.L("Custom order") or EllesmereUI.L("Default order"),
                flag and EllesmereUI.L("Custom order") or EllesmereUI.L("Default order")
        elseif not content then
            title, bText = EllesmereUI.L("Spell order"), nMoved > 0 and EllesmereUI.Lf("%1$d moved", nMoved) or EllesmereUI.L("Empty slot moved")
        else
            -- only what there is: "+1", "-1", "1 moved"
            local parts = {}
            if plus > 0 then parts[#parts + 1] = "+" .. plus end
            if minus > 0 then parts[#parts + 1] = "-" .. minus end
            if nMoved > 0 then
                title = EllesmereUI.L("Spells and order")
                parts[#parts + 1] = EllesmereUI.Lf("%1$d moved", nMoved)
            end
            bText = EllesmereUI.Lf("%1$d spells (%2$s)", nB, table.concat(parts, ", "))
        end
        local lines = {}
        for _, set in ipairs({ moves, adds, rems, movs }) do for _, l in ipairs(set) do lines[#lines + 1] = l end end
        if #lines > 8 then
            local more = #lines - 8
            for i = #lines, 9, -1 do lines[i] = nil end
            lines[9] = EllesmereUI.Lf("and %1$d more", more)
        end
        local again = Spells.OwnCount(ns, pb, barKey, added)
        if again > 0 then
            lines[#lines + 1] = EllesmereUI.Lf("New spells with settings of their own in '%1$s': %2$d. Import again for these settings.", S.bName or "?", again)
        end
        local head = content and EllesmereUI.L("Replaces the spell list of this bar") or EllesmereUI.L("Sets the spell order of this bar")
        local slot = { title = title, frame = _G.EllesmereUIFrame, items = {},
            note = head .. (#lines > 0 and ("\n" .. table.concat(lines, "\n")) or ""), tip = #tips > 0 and table.concat(tips, "\n") or nil }
        slot.items[1] = { part = title, a = aText, b = bText,
            spell = true, list = true, frame = slot.frame, kind = "dropdown", reason = reason,
            rows = Spells.HiddenRows(ns, buff, added, bb),
            val = { n = 1, sigB },
            get = function() return (SigA()) end,
            -- runs only with B's list (undo's record and repaint pass other values)
            set = function(v) if v == sigB then Spells.WriteList(barKey, src, bb, pb, order, flag) end end,
            after = function() Spells.ListTouch(barKey) end,
            settle = function() Spells.ListSettle(barKey) end }
        return slot
    end
    function Spells.PageSlots()
        if EllesmereUI:GetActiveModule() == CDM_FOLDER and EllesmereUI:GetActivePage() == Spells.GLOW_PAGE then
            return Spells.GlowSlots()
        end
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

    -- Tracking Bars: the groups of both profiles for the current spec and which
    -- of B's is which of A's: the same own name and a bar in common, else A's
    -- only group that holds nothing but bars of B's. The menu, the counts and
    -- the import all go by it. { a, b } = { bars, keys, has (key -> index),
    -- byId, groups = { gid, own (its name), name, keys, set, key, mate, quiet (no
    -- mate, but the other side has every bar of it: nothing to compare) } }.
    function Spells.TbbPairs()
        local ns = CDM()
        if not (S.active and S.spellB and ns and ns._TBBCompareKeys and ns.TBBBarGroupID and ns.GetActiveSpecProfiles) then return nil end
        local over = EllesmereUI._cdmCompareSpecProfiles
        EllesmereUI._cdmCompareSpecProfiles = nil   -- A's store, also inside a swap
        local ok, sp = pcall(ns.GetActiveSpecProfiles)
        EllesmereUI._cdmCompareSpecProfiles = over
        local mpA
        for _, db in ipairs(Registry() or {}) do
            if db.folder == CDM_FOLDER then mpA = S.swapped and S.swapped[db] or db.profile end
        end
        local function Side(p, mp)
            local tb = type(p) == "table" and type(p.trackedBuffBars) == "table" and p.trackedBuffBars or {}
            local bars = type(tb.bars) == "table" and tb.bars or {}
            local x = { bars = bars, keys = ns._TBBCompareKeys(bars), has = {}, byId = {}, groups = {} }
            for i, b in ipairs(bars) do
                local g, k = ns.TBBBarGroupID(b), x.keys[i]
                x.has[k] = i
                if g ~= 0 then
                    local e = x.byId[g]
                    if not e then
                        local own = Spells.TbbGroupVals(ns, p, tb, g, mp).name
                        if own == "" then own = nil end
                        e = { gid = g, own = own, name = own or (EllesmereUI.L("Group") .. " " .. g), keys = {}, set = {} }
                        x.byId[g], x.groups[#x.groups + 1] = e, e
                    end
                    e.keys[#e.keys + 1], e.set[k] = k, true
                end
            end
            for _, e in ipairs(x.groups) do
                local l = {}
                for i, k in ipairs(e.keys) do l[i] = k end
                table.sort(l)
                e.key = "g:" .. table.concat(l, ",")
            end
            return x
        end
        local P = { a = Side(ok and Spec(sp), mpA), b = Side(Spec(S.spellB), ModProf(true)) }
        local function Common(x, y) for k in pairs(x.set) do if y.set[k] then return true end end end
        local function Within(x, y) for k in pairs(x.set) do if not y.set[k] then return false end end return true end
        for _, e in ipairs(P.b.groups) do
            for _, a in ipairs(P.a.groups) do
                if e.own and not e.mate and not a.mate and a.own == e.own and Common(a, e) then e.mate, a.mate = a, e end
            end
        end
        for _, e in ipairs(P.b.groups) do
            local hit, n = nil, 0
            for _, a in ipairs(not e.mate and P.a.groups or {}) do
                if not a.mate and Within(a, e) then hit, n = a, n + 1 end
            end
            if n == 1 then e.mate, hit.mate = hit, e end
        end
        local keys = {}
        for _, a in ipairs(P.a.groups) do keys[a.key] = true end
        for _, e in ipairs(P.b.groups) do
            if e.mate then e.key = e.mate.key
            elseif keys[e.key] then e.key = e.key .. "," end   -- never A's key by chance
        end
        for x, y in pairs({ [P.a] = P.b, [P.b] = P.a }) do
            for _, e in ipairs(x.groups) do
                e.quiet = not e.mate
                for k in pairs(e.set) do if k:sub(1, 2) ~= "n:" and not y.has[k] then e.quiet = false end end
            end
        end
        -- the bars both have, by group and in its order: only told, never counted
        local function Shape(x, y)
            local l = {}
            for _, e in ipairs(x.groups) do
                local t = {}
                for _, k in ipairs(e.keys) do if k:sub(1, 2) ~= "n:" and y.has[k] then t[#t + 1] = k end end
                if #t > 0 then l[#l + 1] = table.concat(t, ",") end
            end
            table.sort(l)
            return table.concat(l, ";")
        end
        P.arranged = Shape(P.a, P.b) ~= Shape(P.b, P.a)
        local aN = ShortName(S.aName)
        P.already, P.allBars = EllesmereUI.Lf("Already in '%1$s'", aN), EllesmereUI.Lf("All bars in '%1$s'", aN)
        P.allWhy = EllesmereUI.Lf("'%1$s' has all these bars, grouped differently.", aN) .. "\n" .. EllesmereUI.L("Nothing to import.")
        return P
    end
    function EllesmereUI.CompareTbbPairs() return Spells.TbbPairs() end
    -- A group's name with a paler "(group)" behind it, in the colour r, g, b.
    function EllesmereUI.CompareGroupLabel(name, r, g, b)
        local pre, post = EllesmereUI.Lf("%1$s (group)", "\1"):match("^(.-)\1(.*)$")
        local hex = string.format("|cff%02x%02x%02x", math.floor(r * 153 + 0.5), math.floor(g * 153 + 0.5), math.floor(b * 153 + 0.5))
        local function Pale(t) return (t and t:find("%S")) and (t:match("^%s*") .. hex .. t:match("^%s*(.-)%s*$") .. "|r" .. t:match("%s*$")) or "" end
        return Pale(pre) .. (tostring(name):gsub("|", "||")) .. Pale(post)
    end
    -- What the dialog's line of B's group e says (Take.GroupLine): its name,
    -- what becomes of it, its notes, and the bars of it A has elsewhere (gone).
    function Spells.TbbGroupInfo(ns, pb, P, e)
        local aN, bN, mate = ShortName(S.aName), ShortName(S.bName), e.mate
        local g = { mode = mate and "join" or "new", name = e.name, own = e.own ~= nil, miss = 0, have = 0, notes = {}, gone = {} }
        local function Note(text, warn) g.notes[#g.notes + 1] = { text = text, warn = warn } end
        for _, k in ipairs(e.keys) do
            local i = P.a.has[k]
            if k:sub(1, 2) == "n:" then i = nil
            elseif not i then g.miss = g.miss + 1 end
            if i and not (mate and mate.set[k]) then
                local b = P.a.bars[i]
                local at = P.a.byId[ns.TBBBarGroupID(b)]
                g.gone[#g.gone + 1] = { part = ns._TBBCompareLabel and ns._TBBCompareLabel(b) or tostring(b.name), a = "", b = P.already,
                    icon = ns._TBBBarIcon and ns._TBBBarIcon(b) or nil, gone = true,
                    reason = (at and EllesmereUI.Lf("'%1$s' has this bar already, in the group '%2$s'.", aN, at.name)
                        or EllesmereUI.Lf("'%1$s' has this bar already, without a group.", aN)) .. " " .. EllesmereUI.L("It stays where it is.") }
            end
        end
        if mate then
            g.have, g.own = #mate.keys, mate.own ~= nil
            if mate.name ~= e.name then g.from = EllesmereUI.Lf("Group '%1$s' in '%2$s'.", e.name, bN) end
            g.name = mate.name
            g.tip = EllesmereUI.L("Takes width, height, orientation and strata from your group.")
            return g
        end
        g.tip = EllesmereUI.L("Comes with its name, grow direction, spacing and place on screen.")
        local tb = pb.trackedBuffBars
        local raw = type(tb.groups) == "table" and tb.groups[tostring(e.gid)] or nil
        if raw and raw.globalKey then Note(EllesmereUI.Lf("Shared by all specs in '%1$s', here for this spec only", bN)) end
        local same = false
        for _, a in ipairs(P.a.groups) do same = same or (e.own ~= nil and a.own == e.own) end
        if same then Note(EllesmereUI.Lf("'%1$s' has another group of this name", aN), true)
        elseif not e.own and P.a.byId[e.gid] then Note(EllesmereUI.Lf("Gets a new number: '%1$s' has a '%2$s' already", aN, e.name)) end
        return g
    end
    -- B's group values, read raw: a global group's from B's registry.
    function Spells.TbbGroupVals(ns, pb, tb, gB, mp)
        local g = type(tb.groups) == "table" and tb.groups[tostring(gB)] or nil
        mp = mp or ModProf(true)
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
    -- Tracking Bars: B's bars that A lacks (by the page's keys; none without a
    -- spell), one dialog line each. A copy of B's bar and position goes to the
    -- end of A's list: A's bars, indices and Unlock links stay. Its group: A's
    -- that is B's (Spells.TbbPairs), else a new local one, one for the whole
    -- import (into: B's gid -> A's). Nothing where A has its key by now.
    -- Returns true when the bar was added.
    function Spells.TbbAdd(bi, want, into)
        local ns, DeepCopy = CDM(), EllesmereUI.Lite and EllesmereUI.Lite.DeepCopy
        local pb = Spec(S.spellB)
        local tb = pb and type(pb.trackedBuffBars) == "table" and pb.trackedBuffBars or nil
        local b = tb and type(tb.bars) == "table" and tb.bars[bi]
        if not (ns and DeepCopy and type(b) == "table") then return end
        local t = ns.GetTrackedBuffBars()
        t.bars = t.bars or {}
        local bars = t.bars
        -- by how many of its like each profile has: the second of two like bars
        -- may come first (a group's), and then holds the first's key
        local function Like(list)
            local n, base = 0, want:gsub("#%d+$", "")
            for _, k in ipairs(ns._TBBCompareKeys(list)) do if k:gsub("#%d+$", "") == base then n = n + 1 end end
            return n
        end
        if Like(bars) >= Like(tb.bars) then return end
        local gB = ns.TBBBarGroupID(b)
        local P, gA = gB ~= 0 and Spells.TbbPairs() or nil, nil
        if P then
            local e = P.b.byId[gB]
            gA = into and P.a.byId[into[gB] or false] and into[gB] or e and e.mate and e.mate.gid or nil
        end
        local nb = DeepCopy(b)
        if nb.stylePresetName and not (ns.FindTBBStylePreset and ns.FindTBBStylePreset(nb.stylePresetName)) then nb.stylePresetName = nil end
        local new = gB ~= 0 and not gA
        if new then
            gA = ns.TBBFreeGroupID()
            if into then into[gB] = gA end
        end
        ns.AddTrackedBuffBarCopy(nb, type(pb.tbbPositions) == "table" and pb.tbbPositions[tostring(bi)] or nil,
            gA or 0, new and Spells.TbbGroupVals(ns, pb, tb, gB) or nil)
        return true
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
        local slot = { title = EllesmereUI.L("New bars"), frame = _G.EllesmereUIFrame, items = {}, note = EllesmereUI.L("Added to this spec only") }
        -- the groups with their bars first, then the loose bars, as in the menu
        local order, groups, rank, into, P = {}, {}, {}, {}, Spells.TbbPairs()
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
                local gB = ns.TBBBarGroupID(b)
                if gB ~= 0 and not order[gB] then
                    rank[#rank + 1] = gB
                    groups[gB] = P and P.b.byId[gB] and Spells.TbbGroupInfo(ns, pb, P, P.b.byId[gB]) or nil
                    order[gB] = {}
                end
                order[gB] = order[gB] or {}
                order[gB][#order[gB] + 1] = bi
            end
        end
        rank[#rank + 1] = 0
        for _, gB in ipairs(rank) do
            for _, bi in ipairs(order[gB] or {}) do
                local b, k = tb.bars[bi], bKeys[bi]
                local it
                it = { part = ns._TBBCompareLabel and ns._TBBCompareLabel(b) or tostring(b.name),
                    a = EllesmereUI.L("None"), b = EllesmereUI.L("New bar"), grp = groups[gB], icon = ns._TBBBarIcon and ns._TBBBarIcon(b) or nil,
                    tbbKey = k, spell = true, frame = slot.frame, kind = "toggle", val = { n = 1, true },
                    get = function() return Has(k) end,
                    -- runs only with true (undo's record passes false), and
                    -- adds once: the second of two like bars has the first's
                    -- key where A lacks that one, so Has never says yes
                    set = function(v)
                        if v == true and not it.held and Spells.TbbAdd(bi, k, into) then it.held = true end
                    end,
                    deepFn = Spells.tbbRoot,
                    after = function() if ns.BuildTrackedBuffBars then ns.BuildTrackedBuffBars() end end }
                slot.items[#slot.items + 1] = it
            end
        end
        if #slot.items == 0 then return {} end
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
        -- all bars are there now: an overflow onto one that did not come goes
        for key in pairs(Spells.cdmAdded) do
            local _, bd = Spells.CdmBarAt(key)
            if bd and bd.overflowTarget and not Spells.CdmBarAt(bd.overflowTarget) then bd.overflowTarget = nil end
        end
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
        if not (ns and DC and pa and ns.BuildAllCDMBars) or Spells.CdmBarAt(key) or ns.CustomBarRoom() < 1 then return end
        local copy, def = BuildCopy(CDM_FOLDER), nil
        if copy then ApplyOverrides(CDM_FOLDER, copy, true) end
        for _, bd in ipairs(copy and copy.cdmBars and copy.cdmBars.bars or {}) do
            if type(bd) == "table" and bd.key == key then def = bd; break end
        end
        if not def then return end
        local nb = DC(def)
        nb.visibilityOverride = nil   -- B's override marker; no override comes along
        -- the old Auras type, left where B has the module off (S.login)
        if nb.barType == "custom_buff" then nb.barType = "buffs" end
        -- nb.overflowTarget: maybe a bar of the same import (CdmBarsSettle)
        if type(nb.anchorTo) == "string" and not CDM_FIXED[nb.anchorTo] and nb.anchorTo:sub(1, 4) ~= "erb_" then nb.anchorTo = "none" end
        local pos, grow, layered = Ghosts.BPos(key, copy)
        if layered then nb.growDirection = grow end
        Spells.cdmAdded[key] = true
        Spells.cdmTouched = Spells.cdmTouched or {}
        Spells.cdmTouched[key] = true
        local ba = ns.AddCDMBarCopy(nb, pos)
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
    -- Spells Blizzard's Cooldown Manager keeps in Not Displayed for this spec
    -- ({ [id] = true }): no icon of theirs shows in game. nil: not readable now.
    function Spells.BlizzHidden(ns, buff)
        local st, evc = _G.CooldownViewerSettings, Enum and Enum.CooldownViewerCategory
        if not (st and st.GetDataProvider and evc and ns.CDMGetProviderDisplayData) then return nil end
        local ok, provider = pcall(st.GetDataProvider, st)
        local _, info = ns.CDMGetProviderDisplayData(ok and provider or nil)
        if not info then return nil end
        return Spells.HiddenSet(ns, buff, info)
    end
    -- From Blizzard's entries ({ spellID, overrideSpellID, category }): spell
    -- -> hidden there (true) or shown (false), for one family (buff or not).
    function Spells.HiddenSet(ns, buff, info)
        local evc = Enum.CooldownViewerCategory
        local set, hid = {}, buff and evc.HiddenPassive or evc.HiddenActive
        local function Add(v, h)
            if type(v) ~= "number" or (issecretvalue and issecretvalue(v)) or v <= 0 then return end
            for _, k in ipairs({ v, ns.NormalizeToBase and ns.NormalizeToBase(v) or v }) do
                if set[k] ~= false then set[k] = h end
            end
        end
        for _, x in pairs(info) do
            local h = x.category == hid
            -- the other family's hidden entries say nothing about this one
            if h or (x.category ~= evc.HiddenActive and x.category ~= evc.HiddenPassive) then
                Add(x.spellID, h)
                Add(x.overrideSpellID, h)
            end
        end
        return set
    end
    -- What a bar's list takes in one spec: groups { from = A's bar name (nil:
    -- on no list, so maybe shown on a default bar), names, texts (icon and
    -- name) }, the number of spells that leave a listed bar, and all spells.
    function Spells.CdmMoves(ns, prof, bd, src)
        local buff = ns.IsBarBuffFamily(bd) and true or false
        local hold = Spells.Holders(ns, prof, false, bd.key, buff, true)
        local groups, at, n, all = {}, {}, 0, 0
        for _, id in ipairs(src) do
            if not ns.IsEmptySlotMarker(id) then
                all = all + 1
                local from = hold[id] or false
                local g = at[from]
                if not g then
                    g = { from = from and L(Spells.BarName(false, from)) or nil, names = {}, texts = {}, ids = {} }
                    at[from] = g
                    if from then table.insert(groups, at[false] and #groups or #groups + 1, g) else groups[#groups + 1] = g end
                end
                local k = EntryKey(ns, id)
                local name = type(k) == "string" and Spells.BuffName(k) or SpellName(k)
                local okT, tex = pcall(Spells.Icon, ns, bd.key, id)
                g.names[#g.names + 1] = name
                g.ids[#g.ids + 1] = id
                g.texts[#g.texts + 1] = (okT and tex and ("|T" .. tex .. ":15:15:0:0:64:64:5:59:5:59|t ") or "")
                    .. (tostring(name):gsub("|", "||"))
                if from then n = n + 1 end
            end
        end
        return groups, n, all
    end
    -- The same for another spec of the class, from the layout Blizzard keeps for
    -- it (its order and the player's changes, a default hidden by its flag); nil
    -- where it keeps none with an order (that spec never opened its settings).
    function Spells.BlizzHiddenSpec(ns, buff, specKey)
        local st, evc, CV = _G.CooldownViewerSettings, Enum and Enum.CooldownViewerCategory, _G.C_CooldownViewer
        if not (st and st.GetLayoutManager and evc and CV and CV.GetCooldownViewerCooldownInfo) then return nil end
        local ok, lm = pcall(st.GetLayoutManager, st)
        if not (ok and lm and lm.EnumerateLayouts) then return nil end
        local idx
        for i = 1, (GetNumSpecializations and GetNumSpecializations() or 0) do
            if tostring(C_SpecializationInfo.GetSpecializationInfo(i)) == tostring(specKey) then idx = i end
        end
        local class = select(3, UnitClass("player"))
        if not (idx and class) then return nil end
        local tag, layout = class * 10 + idx, nil
        local okP, id = pcall(lm.GetPreviouslyActiveLayoutIDForSpec, lm, tag)
        if okP and id and id ~= 0 and lm.GetLayout then layout = lm:GetLayout(id) end
        if not layout and not (okP and id == 0) then
            for _, l in lm:EnumerateLayouts() do
                if type(l) == "table" and l.classAndSpecTag == tag then layout = l; break end
            end
        end
        local order = type(layout) == "table" and layout.orderedCooldownIDs
        if type(order) ~= "table" or #order == 0 then return nil end
        local own = type(layout.cooldownInfo) == "table" and layout.cooldownInfo or {}
        local flag = Enum.CooldownSetSpellFlags and Enum.CooldownSetSpellFlags.HideByDefault
        local HIDE = { [evc.Essential or false] = evc.HiddenActive, [evc.Utility or false] = evc.HiddenActive,
            [evc.TrackedBuff or false] = evc.HiddenPassive, [evc.TrackedBar or false] = evc.HiddenPassive }
        local info = {}
        for _, cd in ipairs(order) do
            local okI, x = pcall(CV.GetCooldownViewerCooldownInfo, cd)
            if okI and type(x) == "table" and not (issecretvalue and issecretvalue(cd)) then
                local cat = x.category
                if flag and type(x.flags) == "number" and bit.band(x.flags, flag) ~= 0 then cat = HIDE[cat] or cat end
                local o = type(own[cd]) == "table" and tonumber(own[cd].category)
                info[#info + 1] = { spellID = x.spellID, overrideSpellID = x.overrideSpellID, category = o or cat }
            end
        end
        return Spells.HiddenSet(ns, buff, info)
    end
    -- The names of src's spells a hidden set hides (bb: the bar's own lists in
    -- B: a spell added by its ID draws its own icon).
    function Spells.IsNotShown(ns, set, id, bb)
        if not set then return false end
        local own = ns._myRacialsSet and ns._myRacialsSet[id]
        for _, t in ipairs({ "customSpellIDs", "customSpellDurations", "spellDurations", "customSpellGroups" }) do
            own = own or (type(bb) == "table" and type(bb[t]) == "table" and bb[t][id])
        end
        local h = set[id]
        if h == nil and id > 0 and ns.NormalizeToBase then h = set[ns.NormalizeToBase(id)] end
        return h and not own or false
    end
    -- Such spells in a spec's groups get the warning mark and go first (never cut
    -- by "and N more"); their names, for the line's tooltip.
    function Spells.MarkHidden(ns, groups, set, bb)
        local out = {}
        for _, g in ipairs(groups) do
            local hid, rest = { names = {}, texts = {}, ids = {} }, { names = {}, texts = {}, ids = {} }
            for i, id in ipairs(g.ids or {}) do
                local t = Spells.IsNotShown(ns, set, id, bb) and hid or rest
                if t == hid then out[#out + 1] = g.names[i] end
                t.names[#t.names + 1], t.ids[#t.ids + 1] = g.names[i], id
                t.texts[#t.texts + 1] = g.texts[i] .. (t == hid and (" " .. Take.WarnIcon()) or "")
            end
            for _, k in ipairs({ "names", "texts", "ids" }) do
                for _, v in ipairs(rest[k]) do hid[k][#hid[k] + 1] = v end
                g[k] = hid[k]
            end
        end
        return out
    end
    -- A spec line's tooltip says only what its lines do not: what the tick
    -- does (head), the spells Blizzard hides and what to do, or that its
    -- layout could not be read. A group cut by "and N more" is added by SubLines.
    function Spells.SpecTip(head, names, unread)
        local t
        local function Add(s) t = t and (t .. "\n" .. s) or s end
        if head then Add(Take.TipLine(Take.TIP_NAME, head)) end
        if #names > 0 then
            Add(Take.WarnIcon() .. " " .. Take.TipLine(Take.TIP_WARN, #names > 1
                and EllesmereUI.Lf("%1$s are not displayed in Blizzard CDM. Add them there to show them.", table.concat(names, ", "))
                or EllesmereUI.Lf("%1$s is not displayed in Blizzard CDM. Add it there to show it.", names[1])))
        end
        if unread then Add(Take.TipLine(Take.TIP_DIM, EllesmereUI.L("Spells not displayed in Blizzard CDM will not show"))) end
        return t
    end
    -- The dialog line under a spell list's import: which of the spells it adds
    -- (ids) Blizzard's Cooldown Manager does not display, or that this could not
    -- be read; nil when there is nothing to say.
    function Spells.HiddenRows(ns, buff, ids, bb)
        if #ids == 0 then return nil end
        local set, names = Spells.BlizzHidden(ns, buff), {}
        if not set then return { { text = EllesmereUI.L("Spells not displayed in Blizzard CDM will not show") } } end
        for _, id in ipairs(ids) do
            if not ns.IsEmptySlotMarker(id) and Spells.IsNotShown(ns, set, id, bb) then
                local k = EntryKey(ns, id)
                names[#names + 1] = type(k) == "string" and Spells.BuffName(k) or SpellName(k)
            end
        end
        if #names == 0 then return nil end
        return { { warn = true, text = #names > 1
            and EllesmereUI.Lf("%1$s are not displayed in Blizzard CDM. Add them there to show them.", table.concat(names, ", "))
            or EllesmereUI.Lf("%1$s is not displayed in Blizzard CDM. Add it there to show it.", names[1]) } }
    end
    -- The words before a group's spells, and the whole group for a tooltip.
    function Spells.CdmFrom(g)
        return g.from and EllesmereUI.Lf("Moves from CDM Bar '%1$s':", g.from) or EllesmereUI.L("From Blizzard CDM:")
    end
    function Spells.CdmGroupTip(g)
        return Take.TipLine(Take.TIP_DIM, Spells.CdmFrom(g)) .. " " .. Take.TipLine(Take.TIP_NAME, table.concat(g.names, ", "))
    end
    function Spells.CdmBarSlots()
        if EllesmereUI:GetActiveModule() ~= CDM_FOLDER or EllesmereUI:GetActivePage() ~= CDM_PAGE or S.peekBuild then return {} end
        local ns = CDM()
        if not (ns and ns.BuildAllCDMBars and ns.GetBarSpellData and ns.GetActiveSpecProfiles and ns.IsBarBuffFamily
            and ns.IsEmptySlotMarker and S.spellB) then
            return {}
        end
        local names, slot = {}, { title = EllesmereUI.L("New bars"), frame = _G.EllesmereUIFrame, items = {} }
        for _, bd in ipairs(Spells.CdmBars(false)) do if bd.name then names[bd.name] = true end end
        local okA, spA = pcall(ns.GetActiveSpecProfiles)
        local pa, pb = okA and Spec(spA), Spec(S.spellB)
        local specName = "?"
        local okI, info = pcall(ns.GetCDMSpecInfo or function() end)
        for _, x in ipairs(okI and type(info) == "table" and info or {}) do
            if x.key == ns.GetActiveSpecKey() then specName = x.name end
        end
        local room, n, hidden = ns.CustomBarRoom(), 0, {}
        for i, bd in ipairs(Spells.CdmBars(true)) do
            local key = type(bd) == "table" and bd.key
            if key and not bd.isGhostBar and key ~= ns.GHOST_CD_BAR_KEY and key ~= ns.FOCUSKICK_BAR_KEY
                and key ~= "cooldowns" and key ~= "utility" and key ~= "buffs" and not Spells.CdmBarAt(key) then
                n = n + 1
                -- the old Auras type reads as the buff bar CdmBarAdd makes of it
                if bd.barType == "custom_buff" then
                    local v = {}
                    for f, x in pairs(bd) do v[f] = x end
                    v.barType, bd = "buffs", v
                end
                local name, off = L(bd.name or key), bd.enabled == false
                local never = not off and bd.barVisibility == "never"
                local reason = room < 1 and EllesmereUI.Lf("Maximum of %1$d custom bars reached", ns.MAX_CUSTOM_BARS or 20) or nil
                local src, bb = Spells.CdmSrc(pb, key)
                local groups, moves, count = {}, 0, 0
                if not off then groups, moves, count = Spells.CdmMoves(ns, pa, bd, src) end
                local others = Spells.CdmOthers(ns, key, bd)
                -- behind the bar's name, on hover
                local tips = {}
                if names[bd.name or key] then tips[#tips + 1] = EllesmereUI.Lf("'%1$s' has a bar of this name already", S.aName or "?") end
                if Ghosts.BLinked(key) then tips[#tips + 1] = EllesmereUI.L("Comes free-standing: its Unlock Mode link stays behind") end
                if Spells.CdmBarOv(S.bRoot, i) > 0 then
                    tips[#tips + 1] = EllesmereUI.Lf("Comes without the overrides '%1$s' has on it", S.bName or "?")
                end
                if not off and #src > 0 and ns.HasRPTSync and ns.HasRPTSync() then
                    tips[#tips + 1] = EllesmereUI.L("Synced specs follow this bar's racials, trinkets, potions and buff presets")
                end
                local again = not off and pb and Spells.OwnCount(ns, pb, key, src) or 0
                if again > 0 then
                    tips[#tips + 1] = EllesmereUI.Lf("New spells with settings of their own in '%1$s': %2$d. Import again for these settings.", S.bName or "?", again)
                end
                -- the lines under it: warnings, then the current spec's spells
                local rows, unread = {}, false
                if reason then
                    others = {}
                elseif off then
                    if #src > 0 then rows[1] = { warn = true, text = EllesmereUI.L("Arrives disabled and without its spells") } end
                else
                    -- a spell Blizzard hides in a spec: the warning mark after it, the tooltip says why
                    -- (the other specs from Blizzard's layout of each, where it keeps one)
                    local buff = ns.IsBarBuffFamily(bd) and true or false
                    if hidden[buff] == nil then hidden[buff] = Spells.BlizzHidden(ns, buff) or false end
                    unread = not hidden[buff] and count > 0
                    local not_ = Spells.MarkHidden(ns, groups, hidden[buff] or nil, bb)
                    for _, o in ipairs(others) do
                        o.set = Spells.BlizzHiddenSpec(ns, buff, o.key)
                    end
                    rows[#rows + 1] = { spec = #others > 0 and EllesmereUI.Lf("%1$s (current)", specName) or nil, lock = #others > 0, groups = groups,
                        text = count == 0 and EllesmereUI.Lf("No spells on this bar in '%1$s'", S.bName or "?") or nil,
                        tip = Spells.SpecTip(#others > 0 and EllesmereUI.L("The current spec always comes with the bar.") or nil, not_, unread) }
                end
                local at, ov0
                local bar = { part = name, a = EllesmereUI.L("None"),
                    b = off and EllesmereUI.L("Disabled") or EllesmereUI.L("New bar"), bWarn = off or nil,
                    -- hidden by its Visibility: said after the value, the tooltip says what it means
                    bTail = never and (" |cffe0a140(" .. EllesmereUI.L("Hidden") .. ")|r") or nil, bTailText = never and (" (" .. EllesmereUI.L("Hidden") .. ")") or nil,
                    tipWarn = never and EllesmereUI.L("Bar visibility is \"Never\": the bar stays hidden until you change it.") or nil,
                    tbbKey = key, cdmBar = true, never = never, moves = moves, count = count, specName = specName,
                    rows = rows, tip = #tips > 0 and table.concat(tips, "\n") or nil,
                    spell = true, frame = slot.frame, kind = "toggle", offByDefault = true, reason = reason,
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
                slot.items[#slot.items + 1] = bar
                -- a line per other spec, never ticked for the user: that spec's bars change
                for j, o in ipairs(others) do
                    local og, om, oc = Spells.CdmMoves(ns, o.prof, bd, o.src)
                    local oh = Spells.MarkHidden(ns, og, o.set, o.bb)
                    slot.items[#slot.items + 1] = { part = EllesmereUI.Lf("%1$s: %2$s spells", name, o.name), a = EllesmereUI.L("None"), b = "",
                        withBar = key, moves = om, count = oc, specName = o.name,
                        row = { spec = o.name, groups = og,
                            tip = Spells.SpecTip(EllesmereUI.Lf("Ticked: your %1$s bars change too.", o.name), oh, not o.set) },
                        spell = true, frame = slot.frame, kind = "toggle", offByDefault = true, val = { n = 1, true },
                        get = function() return Spells.CdmBarAt(key) ~= nil and Spells.CdmHasOther(o, key) end,
                        set = function(v)
                            if v ~= true then return end
                            bar.set(true)
                            if not Spells.CdmBarAt(key) or Spells.CdmHasOther(o, key) then return end
                            Spells.WriteOther(ns, key, o)
                            if ns.MaybePropagateRPT then pcall(ns.MaybePropagateRPT) end
                        end,
                        guard = bar.guard, deepFn = bar.deepFn, after = bar.after, settle = bar.settle }
                end
            end
        end
        if n == 0 then return {} end
        slot.note = room > 0 and room < n and EllesmereUI.Lf("Room for %1$d more", room) or EllesmereUI.L("Each spell can be on one bar only")
        slot.tip = EllesmereUI.L("Goes to the end of your bar list.") .. "\n" .. EllesmereUI.Lf("Keeps its place on screen from '%1$s'.", S.bName or "?")
            .. "\n" .. EllesmereUI.L("Its spells leave the bars they are on now.")
        slot.tipFoot = EllesmereUI.L("One undo takes everything back.")
        return { slot }
    end
    -- B's bars A lacks, as dialog lines: a module's own (Data Bars:
    -- EllesmereUI._compareBars[folder]() -> { key, text, has, add, after, keep }
    -- or { key, text, why } each), Tracking Bars or CDM Bars, by page.
    function Spells.BarSlots()
        local tiles = Take.TileSlots()
        if tiles then return tiles end
        local own = EllesmereUI._compareBars and EllesmereUI._compareBars[EllesmereUI:GetActiveModule()]
        if own then
            local slot = { title = EllesmereUI.L("New bars"), frame = _G.EllesmereUIFrame, items = {} }
            for _, e in ipairs(not S.peekBuild and own() or {}) do
                slot.items[#slot.items + 1] = { part = e.text, a = EllesmereUI.L("None"), b = EllesmereUI.L("New bar"),
                    tbbKey = e.key, reason = e.why, item = true, spell = true, frame = slot.frame, kind = "toggle",
                    val = { n = 1, true }, get = e.has, after = e.after, keep = e.keep,
                    -- runs only with true (undo's record passes false)
                    set = function(v) if v == true and not e.has() then e.add() end end }
            end
            return #slot.items > 0 and { slot } or {}
        end
        local t = Spells.TbbSlots()
        return #t > 0 and t or Spells.CdmBarSlots()
    end

    -- Labels for the tab tooltip: one per spell.
    function Spells.Count(folder, page, key)
        if folder == CDM_FOLDER and page == Spells.GLOW_PAGE then return Spells.GlowCount() end
        if folder ~= CDM_FOLDER or page ~= CDM_PAGE or key == nil then return 0, nil end
        local res, n = Spells.Bar(key)
        local labels = {}
        for _, e in pairs(res or {}) do
            if not e.movedOnly then
                labels[#labels + 1] = EllesmereUI.Lf("Spell: %1$s", e.name)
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
        return EllesmereUI.L("Spell list: select the bar, then Import at the top")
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
        -- at rest a 2px line in a 1px black frame at the icon's bottom edge and
        -- a 14px fade above it, on every bar alike, under the icon's texts
        -- (m._low); hovered, a 1px outline 1px outside the
        -- icon and the card docked under it (the slot's own hover and
        -- clicks pass through the gate, as on a row). Physical pixels of the
        -- preview's own scale (UIParent's, not the panel's): m._seat.
        m._low = CreateFrame("Frame", nil, m)
        m._low:SetAllPoints()
        m._low:EnableMouse(false)
        m._edge = m._low:CreateTexture(nil, "OVERLAY", nil, 7)
        m._edge:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
        m._edgeDark = m._low:CreateTexture(nil, "OVERLAY", nil, 6)
        m._edgeDark:SetColorTexture(0, 0, 0, 1)
        m._fade = m._low:CreateTexture(nil, "OVERLAY", nil, 5)
        -- a spell that only changed place (m._dashed): the line in four dashes
        m._dash = {}
        for i = 1, 4 do
            m._dash[i] = m._low:CreateTexture(nil, "OVERLAY", nil, 7)
            m._dash[i]:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
        end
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
            -- a glow's row (Bar Glows), as wide as the page: at its left edge
            local left = m._vert and m._cmpSpellBar == Spells.GLOWS
            -- under the text overlay and its keybind badge (two levels below it)
            local txt = slot._pvTextOverlay
            m._low:SetFrameLevel(txt and math.max(1, txt:GetFrameLevel() - 3) or m:GetFrameLevel())
            local w, h = m:GetWidth() or 0, m:GetHeight() or 0
            local e, dk, fd = m._edge, m._edgeDark, m._fade
            e:ClearAllPoints(); dk:ClearAllPoints(); fd:ClearAllPoints()
            -- a small icon keeps half of the rest of its picture clear
            local side = math.floor((left and w or h) / px + 0.5)
            local deep = math.max(1, math.min(14, math.floor((side - 4) / 2))) * px
            if left then
                dk:SetPoint("TOPLEFT", m, "TOPLEFT", 0, 0)
                dk:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", 0, 0)
                dk:SetWidth(4 * px)
                e:SetPoint("TOPLEFT", m, "TOPLEFT", px, -px)
                e:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", px, px)
                e:SetWidth(2 * px)
                fd:SetPoint("TOPLEFT", m, "TOPLEFT", 4 * px, 0)
                fd:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", 4 * px, 0)
                fd:SetWidth(deep)
            else
                dk:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", 0, 0)
                dk:SetPoint("BOTTOMRIGHT", m, "BOTTOMRIGHT", 0, 0)
                dk:SetHeight(4 * px)
                e:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", px, px)
                e:SetPoint("BOTTOMRIGHT", m, "BOTTOMRIGHT", -px, px)
                e:SetHeight(2 * px)
                fd:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", 0, 4 * px)
                fd:SetPoint("BOTTOMRIGHT", m, "BOTTOMRIGHT", 0, 4 * px)
                fd:SetHeight(deep)
            end
            if CreateColor and fd.SetGradient then
                fd:SetColorTexture(1, 1, 1, 1)
                fd:SetGradient(left and "HORIZONTAL" or "VERTICAL",
                    CreateColor(CMP_R, CMP_G, CMP_B, 0.95), CreateColor(CMP_R, CMP_G, CMP_B, 0))
            else
                fd:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.4)
            end
            local on = not m._ghost
            dk:SetShown(on); fd:SetShown(on)
            e:SetShown(on and not m._dashed)
            -- the dashes 3px apart, centred in the frame
            local wide = math.floor(w / px + 0.5)
            local len = math.max(1, math.floor((wide - 2 - 9) / 4))
            local x0 = math.max(1, math.floor((wide - 4 * len - 9) / 2))
            for i, t in ipairs(m._dash) do
                t:ClearAllPoints()
                t:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", (x0 + (len + 3) * (i - 1)) * px, px)
                t:SetSize(len * px, 2 * px)
                t:SetShown(on and m._dashed and true or false)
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
            local glow = m._cmpSpellBar == Spells.GLOWS
            local acts = glow and Spells.GlowActs(m, hit) or Take.CardActs(m, m._diffs, hit)
            if acts and not glow then
                local n = 0
                for _ in pairs(acts.take) do n = n + 1 end
                if not acts.all and n == 1 then
                    acts.all, acts.allN = function() Take.Badge(m, nil, true) end, 1
                end
                if acts.all then acts.take = nil end
            end
            -- nothing to import on the icon itself (moved, or in one profile only): the
            -- page's dialog, with only the bar's spell list ticked
            if not glow and not (acts and (acts.all or (acts.take and next(acts.take) ~= nil))) and not Take.Why() then
                local res = Spells.Bar(m._cmpSpellBar)
                local r = res and res[m._cmpSpellKey]
                if r and (r.movedOnly or r.onlyA or r.onlyB) and Spells.ListSlot(m._cmpSpellBar) then
                    acts = { dock = m, hit = hit, allText = EllesmereUI.L("Open Import"),
                        all = function() HideCard(); Take.OpenDialog({ list = true }) end }
                end
            end
            if glow then
                acts.slim = true   -- as wide as its text: a glow's bar spans the page
                if not m._vert then acts.title = m._title end
            end
            ShowCard(m, m._diffs, Take.WithNote(Take.Footer(m, true, acts and acts.locked), acts), acts or { dock = m, hit = hit })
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
    -- Those places' pale icons, with framed corners.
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
    -- g's frame: its four corners, arms 8 px long and 1 px wide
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
        local l = math.min(8 * px, w / 3, h / 3)
        for _, y in ipairs({ 0, h - px }) do Put(0, y, l, px); Put(w - l, y, l, px) end
        for _, x in ipairs({ 0, w - px }) do Put(x, 0, px, l); Put(x, h - l, px, l) end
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
            Spells.Dress(g, barKey, e.key, e.r.name, { { part = e.r.name, a = EllesmereUI.L("None"), b = EllesmereUI.L("Tracked"), only = "b",
                onlyText = EllesmereUI.Lf("Only in '%1$s'", ShortName(S.bName)) } }, nil, vert, true)
        end
    end
    -- slot's mark for a spell; ghost: its own frame is the sign, no line
    function Spells.Dress(slot, barKey, key, name, diffs, dashed, vert, ghost)
        local m = Mark(slot)
        m._diffs, m._title, m._dashed, m._vert, m._ghost = diffs, name, dashed, vert, ghost
        m._cmpSpellBar, m._cmpSpellKey = barKey, key
        m:SetIgnoreParentAlpha(barKey == Spells.GLOWS)   -- a button without a glow is drawn faded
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
                if key ~= nil and not res[key] and slot._previewCdID then key = "c" .. slot._previewCdID end
                local e = key ~= nil and res[key]
                if e and e.diffs then
                    Spells.Dress(slot, barKey, key, e.name, e.diffs, e.movedOnly or nil, vert)
                end
            end
        end
        Spells.MarkGhosts(pf, ns, barKey, bd, only, vert)
    end

    ---------------------------------------------------------------------------
    --  Bar Glows: the glow lists of the current spec's buttons
    --  (barGlows.assignments[key]), compared button by button and imported as
    --  whole lists. A live, B from S.spellB, where the runtime's own
    --  conversions of old entries run first. Nothing is created in A to read.
    ---------------------------------------------------------------------------
    Spells.GLOW_PAGE, Spells.GLOWS = "Bar Glows", "\31glows"
    function Spells.InitGlows()
        local STATE = { ACTIVE = "Active", MISSING = "Missing", USABLE = "Usable" }
        local OPS = { lt = "Below (<)", lte = "At Most (<=)", eq = "Exactly (=)", gte = "At Least (>=)", gt = "Above (>)" }
        -- not settings: what pairs the glows, the page's own state, the note of
        -- the button's ability, what colorMode replaced
        local SKIP = { spellID = true, collapsed = true, actionSpellID = true, classColor = true }
        local function Off(v) return v or EllesmereUI.L("Off") end
        local function Cond(e)
            local c = e.andMode == "and" and type(e.conditions) == "table" and e.conditions[1]
            return type(c) == "table" and c or nil
        end
        local function Hex(c) return math.floor(c * 255 + 0.5) end
        -- In the page's order: fields, label, and the shown value of an entry
        -- (nil: has no effect there); a colour also returns its channels.
        local FIELDS = {
            { { "mode" }, "Glow When", function(e) return L(STATE[e.mode] or STATE.ACTIVE) end },
            { { "andMode", "conditions" }, "And", function(e)
                local c = Cond(e)
                if not (c and tonumber(c.spellID)) then return EllesmereUI.L("Off") end
                return SpellName(c.spellID) .. ": " .. L(c.state == "missing" and "Missing" or "Active")
            end },
            { { "swingWindow" }, "Glow Late in Swing", function(e)
                if not EllesmereUI.IS_FOREVER then return nil end
                return Off(tonumber(e.swingWindow) and e.swingWindow .. " s")
            end },
            { { "healthBelow", "healthAbove" }, "Health", function(e)
                local hi, lo = tonumber(e.healthAbove), tonumber(e.healthBelow)
                if hi then return EllesmereUI.L("Above (>)") .. " " .. hi .. "%" end
                return lo and (EllesmereUI.L("Below (<)") .. " " .. lo .. "%") or EllesmereUI.L("Ignore")
            end },
            { { "stackEnabled", "stackOperator", "stackThreshold" }, "At Stacks", function(e)
                if e.mode == "MISSING" or e.mode == "USABLE" then return nil end
                return Off(e.stackEnabled and (L(OPS[e.stackOperator] or OPS.gte) .. " " .. (tonumber(e.stackThreshold) or 2)))
            end },
            { { "requirePower" }, "Require Resource", function(e)
                if e.mode ~= "USABLE" then return nil end
                return Off(e.requirePower and EllesmereUI.L("On"))
            end },
            { { "glowStyle" }, "Glow Type", function(e, x)
                if x.shaped then return nil end
                local st = e.glowStyle or 1
                return tostring(x.names[st] or st)
            end },
            { { "glowAlpha" }, "Opacity", function(e, x)
                if x.shaped or e.glowStyle ~= 8 then return nil end
                return math.floor((e.glowAlpha or 1) * 100 + 0.5) .. "%"
            end },
            { { "onlyInCombat" }, "Only In Combat", function(e) return Off(e.onlyInCombat and EllesmereUI.L("On")) end },
            { { "heroTree" }, "Hero Talent", function(e, x)
                if EllesmereUI.IS_FOREVER then return nil end
                local t = tonumber(e.heroTree)
                return t and (x.trees[t] or ("Hero Tree " .. t)) or EllesmereUI.L("Any")
            end },
            { { "colorMode", "glowColor" }, "Glow Color", function(e)
                if e.colorMode == "class" then return EllesmereUI.L("Class Color") end
                if e.colorMode ~= "custom" or type(e.glowColor) ~= "table" then return EllesmereUI.L("Default") end
                local r, g, b = e.glowColor.r or 1, e.glowColor.g or 0.788, e.glowColor.b or 0.137
                return string.format("#%02X%02X%02X", Hex(r), Hex(g), Hex(b)), r, g, b
            end },
            { { "anyStance" }, "Show Regardless of Form/Stance", function(e)   -- as ns.BarGlowStanceCfg
                local class = EllesmereUI._playerClass
                if not EllesmereUI.IS_FOREVER or e.mode ~= "USABLE" or (class ~= "WARRIOR" and class ~= "DRUID") then return nil end
                return Off(e.anyStance and EllesmereUI.L("On"))
            end },
        }
        local KNOWN = {}
        for _, f in ipairs(FIELDS) do for _, k in ipairs(f[1]) do KNOWN[k] = true end end

        -- A table as text, its keys sorted: equal text, equal content.
        local function AsText(v, skip)
            if type(v) ~= "table" then return type(v) .. ":" .. tostring(v) end
            local t = {}
            for k, x in pairs(v) do
                if not (skip and skip[k]) then t[#t + 1] = tostring(k) .. "=" .. AsText(x) end
            end
            table.sort(t)
            return "{" .. table.concat(t, ";") .. "}"
        end
        local NO_FOLD = { collapsed = true }
        local function ListSig(list)
            local t = {}
            for i, e in ipairs(type(list) == "table" and list or {}) do t[i] = AsText(e, NO_FOLD) end
            return table.concat(t, "|")
        end
        -- An entry as the page shows it: { label, text, r, g, b } per setting in
        -- effect; a field this build does not know counts under its own name.
        local function Shown(e, x)
            local out, sig = {}, {}
            local function Put(label, text, r, g, b)
                out[#out + 1] = { label, text, r, g, b }
                out[label] = out[#out]
                sig[#sig + 1] = label .. "=" .. text
            end
            for _, f in ipairs(FIELDS) do
                local text, r, g, b = f[3](e, x)
                if text then Put(L(f[2]), text, r, g, b) end
            end
            local more = {}
            for k, v in pairs(e) do
                if type(k) == "string" and not KNOWN[k] and not SKIP[k] and v ~= false then more[#more + 1] = k end
            end
            table.sort(more)
            for _, k in ipairs(more) do
                Put(Human(k), type(e[k]) == "table" and AsText(e[k]) or e[k] == true and EllesmereUI.L("On") or tostring(e[k]))
            end
            local usable = e.mode == "USABLE"
            return out, {
                mode = e.mode or "ACTIVE", sid = not usable and tonumber(e.spellID) or 0, sig = table.concat(sig, "|"),
                name = usable and EllesmereUI.L("Glow When Usable") or SpellName(tonumber(e.spellID) or 0),
            }
        end
        -- Pairs two lists: equal glows in any place, then the same buff and
        -- state, then the same buff. Returns the card's lines and the lines of
        -- each glow by its place in A's list.
        local function Pair(la, lb, x)
            local a, b, with, used = {}, {}, {}, {}
            for i, e in ipairs(la) do local rows, id = Shown(e, x); id.rows = rows; a[i] = id end
            for j, e in ipairs(lb) do local rows, id = Shown(e, x); id.rows = rows; b[j] = id end
            for round = 1, 3 do
                for i, ea in ipairs(a) do
                    for j, eb in ipairs(b) do
                        if not with[i] and not used[j] and ea.sid == eb.sid
                            and (round == 3 or (round == 2 and ea.mode == eb.mode) or ea.sig == eb.sig) then
                            with[i], used[j] = j, true
                        end
                    end
                end
            end
            -- per glow of each side, for the page built under A or (peek) under B
            local diffs, atA, atB = {}, {}, {}
            for i, ea in ipairs(a) do
                local eb, own = b[with[i] or 0], {}
                if not eb then
                    own[1] = { part = ea.name, a = EllesmereUI.L("Glow"), b = EllesmereUI.L("None"), only = "a",
                        onlyText = EllesmereUI.Lf("Only in '%1$s'", ShortName(S.aName)) }
                elseif ea.sig ~= eb.sig then
                    local OFF = { nil, EllesmereUI.L("Off") }
                    local function Line(label, va, vb)
                        va, vb = va or OFF, vb or OFF
                        if va[2] ~= vb[2] then
                            -- the page's row: "Below (<) 30%" against "50%" is its slider
                            local row = label
                            local cut = va[2]:match("^(.+ )%d+%%$")
                            if cut and cut == vb[2]:match("^(.+ )%d+%%$") then row = label .. " %" end
                            -- two swing windows: its seconds
                            local sec = "^[%d%.]+ s$"
                            if va[2]:match(sec) and vb[2]:match(sec) then row = EllesmereUI.L("Seconds Before Swing") end
                            own[#own + 1] = { part = ea.name .. ": " .. label, a = va[2], b = vb[2],
                                aR = va[3], aG = va[4], aB = va[5], bR = vb[3], bG = vb[4], bB = vb[5],
                                label = label, row = row, glow = i, name = ea.name }
                        end
                    end
                    for _, v in ipairs(ea.rows) do Line(v[1], v, eb.rows[v[1]]) end
                    for _, v in ipairs(eb.rows) do if not ea.rows[v[1]] then Line(v[1], nil, v) end end
                end
                if #own > 0 then atA[i] = own; if eb then atB[with[i]] = own end end
                for _, d in ipairs(own) do diffs[#diffs + 1] = d end
            end
            for j, eb in ipairs(b) do
                if not used[j] then
                    diffs[#diffs + 1] = { part = eb.name, a = EllesmereUI.L("None"), b = EllesmereUI.L("New glow"), only = "b",
                        onlyText = EllesmereUI.Lf("Only in '%1$s'", ShortName(S.bName)) }
                    atB[j] = { diffs[#diffs] }
                end
            end
            return diffs, atA, atB
        end

        -- The glow data of a profile's spec bucket; nil where it has none.
        local function Data(prof)
            local bg = type(prof) == "table" and prof.barGlows
            return type(bg) == "table" and type(bg.assignments) == "table" and bg or nil
        end
        local function DataA()
            local ns = CDM()
            local ok, sp = pcall(ns and ns.GetActiveSpecProfiles)
            return ok and Data(Spec(sp)) or nil
        end
        -- B's, with the old entries converted as a switch to B would.
        local function DataB()
            local ns, bg = CDM(), Data(Spec(S.spellB))
            if bg then
                if ns.BarGlowMigrateColors then pcall(ns.BarGlowMigrateColors, bg) end
                if ns.BarGlowMigrateKeys then pcall(ns.BarGlowMigrateKeys, bg) end
            end
            return bg
        end
        -- The spell a key names; nil for a place on an action bar.
        local function KeySpell(key)
            local id = tonumber(key:match("^spell_(%d+)$"))
            local cd = not id and tonumber(key:match("^cdm_(%d+)$"))
            if cd and C_CooldownViewer and C_CooldownViewer.GetCooldownViewerCooldownInfo then
                local ok, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cd)
                id = ok and type(info) == "table" and info.spellID or nil
                if id and issecretvalue and issecretvalue(id) then id = nil end
            end
            return id
        end

        -- Every button whose glows differ: { list (in the bars' order), byKey,
        -- bars = { { value, label, items } }, off = those on no bar }. Kept in
        -- S.glows; kept true reads the last one (the walk's own count made it).
        function Spells.Glows(kept)
            if kept and S.glows then return S.glows end
            local ns, res = CDM(), { list = {}, byKey = {}, bars = {}, off = {} }
            S.glows = res
            if not (ns and S.spellB and ns.BarGlowCompareTargets) then return res end
            local bgA, bgB = DataA(), DataB()
            local A, B = bgA and bgA.assignments or {}, bgB and bgB.assignments or {}
            local keys = {}
            for _, t in ipairs({ A, B }) do
                for key, list in pairs(t) do
                    -- only what the runtime draws (BindOverlays' three key forms)
                    if type(key) == "string" and type(list) == "table" and #list > 0
                        and (key:find("^cdm_%d+$") or key:find("^spell_%d+$") or key:find("^[1-8]_%d+$")) then
                        keys[key] = true
                    end
                end
            end
            if next(keys) == nil then return res end
            local names = ns.BarGlowStyleNames and ns.BarGlowStyleNames() or {}
            local trees = {}
            for _, t in ipairs(ns.BarGlowHeroTrees and ns.BarGlowHeroTrees() or {}) do trees[t.id] = t.name end
            local okT, targets = pcall(ns.BarGlowCompareTargets)
            targets = okT and targets or {}
            local at = {}
            for _, t in ipairs(targets) do
                for _, key in ipairs(t.keys) do
                    if keys[key] then at[key] = at[key] or {}; table.insert(at[key], t) end
                end
            end
            for key in pairs(keys) do
                -- a custom-shaped bar always draws the shape's own glow
                local shaped = at[key] ~= nil
                for _, t in ipairs(at[key] or {}) do shaped = shaped and t.shaped end
                local la, lb = A[key] or {}, B[key] or {}
                local diffs, atA, atB = Pair(la, lb, { shaped = shaped, names = names, trees = trees })
                if #diffs > 0 then
                    local id = KeySpell(key)
                    local bar, btn = key:match("^(%d)_(%d+)$")
                    res.byKey[key] = { key = key, a = la, b = lb, diffs = diffs, atA = atA, atB = atB,
                        onlyA = #lb == 0, onlyB = #la == 0, icon = id and C_Spell.GetSpellTexture(id) or nil,
                        name = id and SpellName(id) or btn and EllesmereUI.Lf("Bar %1$s, button %2$s", bar, btn) or EllesmereUI.L("Unknown spell") }
                end
            end
            for _, t in ipairs(targets) do
                local e = { value = t.value, label = t.label, items = {} }
                for _, key in ipairs(t.keys) do
                    local r = res.byKey[key]
                    if r then
                        e.items[#e.items + 1] = r
                        if not r.placed then r.placed = true; res.list[#res.list + 1] = r end
                    end
                end
                if #e.items > 0 then res.bars[#res.bars + 1] = e end
            end
            for _, r in pairs(res.byKey) do if not r.placed then r.off = true; res.off[#res.off + 1] = r end end
            table.sort(res.off, function(p, q)
                if p.name ~= q.name then return p.name < q.name end
                return p.key < q.key
            end)
            return res
        end

        local function Label(r)
            return r.name .. ((r.onlyA or r.onlyB) and (" " .. Take.OnlyTag(r.onlyB)) or "")
        end
        function Spells.GlowCount()
            local labels = {}
            local res = Spells.Glows()
            for i, r in ipairs(res.list) do labels[i] = Label(r) end
            -- on no bar: counted too, in a row of their own (the strip, the sidebar)
            for _, r in ipairs(res.off) do labels[#labels + 1] = Label(r) end
            return #labels, labels
        end
        -- Per bar for the page's menu: { [bar] = { n, labels }, order = { { key, text } } }.
        function Take.GlowBars(folder, page)
            if folder ~= CDM_FOLDER or page ~= Spells.GLOW_PAGE then return nil end
            local out = { order = {} }
            for _, e in ipairs(Spells.Glows(true).bars) do
                local labels = {}
                for i, r in ipairs(e.items) do labels[i] = Label(r) end
                out[e.value] = { n = #labels, labels = labels }
                out.order[#out.order + 1] = { key = e.value, text = e.label }
            end
            out.off = #Spells.Glows(true).off
            return out
        end

        -- Closes an open buff menu (it writes the list it was opened with) and
        -- lights the buttons anew.
        local function Touch()
            local ns = CDM()
            if ns.BarGlowClosePicker then pcall(ns.BarGlowClosePicker) end
            if ns.RequestBarGlowUpdate then pcall(ns.RequestBarGlowUpdate) end
        end
        local function Glows(n) return n == 0 and EllesmereUI.L("None") or n == 1 and EllesmereUI.L("1 glow") or EllesmereUI.Lf("%1$d glows", n) end
        -- A button's dialog line: the import replaces its whole list in A.
        -- why a glow on no bar cannot come: its key's kind
        local function OffWhy(key)
            if key:find("^cdm_") then return EllesmereUI.L("Import needs the spell on a CDM bar") end
            if key:find("^spell_") then return EllesmereUI.L("Import needs the spell on an action bar") end
            return EllesmereUI.L("Import needs this button on your action bars")
        end
        local function Item(r, off)
            off = off or r.off
            local key, sigB, d = r.key, ListSig(r.b), #r.b - #r.a
            local b = Glows(#r.b)
            if #r.a > 0 and #r.b > 0 then
                b = d == 0 and EllesmereUI.Lf("%1$s, changed", b) or EllesmereUI.Lf("%1$s (%2$s)", b, (d > 0 and "+" or "") .. d)
            end
            -- per glow its name, then its settings: A -> B in the profiles' colours
            local tips, last = {}, nil
            local ar, ag, ab = AccentRGB()
            local cA = string.format("%02x%02x%02x", Hex(ar), Hex(ag), Hex(ab))
            local cB = string.format("%02x%02x%02x", Hex(CMP_R), Hex(CMP_G), Hex(CMP_B))
            for i, x in ipairs(r.diffs) do
                if i > 8 then tips[#tips + 1] = EllesmereUI.Lf("and %1$d more", #r.diffs - 8); break end
                if x.only then
                    tips[#tips + 1] = Take.TipLine(Take.TIP_NAME, x.part) .. " " .. Take.OnlyTag(x.only == "b")
                else
                    if x.glow ~= last then tips[#tips + 1] = Take.TipLine(Take.TIP_NAME, x.name) end
                    last = x.glow
                    tips[#tips + 1] = Take.TipLine(Take.TIP_DIM, x.label) .. "  " .. Take.TipLine(cA, x.a) .. "  |T"
                        .. EllesmereUI.MEDIA_PATH .. "icons\\eui-arrow-long-right.png:10:10:0:0:20:20:0:20:0:20:140:140:140|t  "
                        .. Take.TipLine(cB, x.b)
                end
            end
            -- never ticked for the user: a removal, a glow that would show nowhere yet
            local wait = (off or r.onlyA) and true or nil
            return { part = r.name, a = Glows(#r.a), b = b, icon = r.icon, tipOwn = table.concat(tips, "\n"),
                tipFoot = r.onlyA and EllesmereUI.L("Ticked, the import removes this button's glows") or nil,
                spell = true, item = true, kind = "dropdown", frame = _G.EllesmereUIFrame,
                reason = off and OffWhy(key) or nil, offByDefault = wait, glowOff = wait, glowKey = key, val = { n = 1, sigB },
                get = function()
                    local bg = DataA()
                    return ListSig(bg and bg.assignments[key])
                end,
                -- runs only with B's list (undo's record passes other values)
                set = function(v)
                    if v ~= sigB then return end
                    local bg = CDM().GetBarGlows()
                    local list = #r.b > 0 and EllesmereUI.Lite.DeepCopy(r.b) or nil
                    for _, e in ipairs(list or {}) do e.collapsed = nil end
                    bg.assignments[key] = list
                    Touch()
                end,
                after = Touch }
        end
        -- The page dialog's lines: one section per bar (a button on two bars
        -- under its first), then the glows on none.
        function Spells.GlowSlots()
            if S.peekBuild then return {} end
            local res, slots, seen = Spells.Glows(), {}, {}
            for _, e in ipairs(res.bars) do
                local s = { title = e.label, frame = _G.EllesmereUIFrame, items = {}, note = EllesmereUI.L("Replaces all glows of the button") }
                for _, r in ipairs(e.items) do
                    if not seen[r.key] then
                        seen[r.key] = true
                        s.items[#s.items + 1] = Item(r)
                    end
                end
                if #s.items > 0 then slots[#slots + 1] = s end
            end
            if #res.off > 0 then
                local s = { title = EllesmereUI.L("Not on your bars"), frame = _G.EllesmereUIFrame, items = {} }
                for i, r in ipairs(res.off) do s.items[i] = Item(r, true) end
                slots[#slots + 1] = s
            end
            return slots
        end
        -- One button's slot, for its card.
        function Spells.GlowSlot(key)
            local r = not S.peekBuild and Spells.Glows().byKey[key]
            return r and { { title = r.name, frame = _G.EllesmereUIFrame, items = { Item(r) } } } or {}
        end
        -- The card's button: the whole list at once; a removal only in the dialog.
        function Spells.GlowActs(m, hit)
            local acts = { dock = m, hit = hit }
            local r = Spells.Glows(true).byKey[m._cmpSpellKey]
            if not r or Take.Why() then return acts end
            if r.off then return acts end   -- the footer says why
            if #r.a > 0 and #r.b > 0 then
                acts.note = (#r.a > 1 or #r.b > 1) and EllesmereUI.L("Replaces all glows of this button") or EllesmereUI.L("Replaces this glow with all its settings")
            end
            if r.onlyA then
                acts.note = EllesmereUI.L("The import removes it")
                acts.allText, acts.all = EllesmereUI.L("Open Import"), function() HideCard(); Take.OpenDialog({ glow = r.key }) end
            else
                acts.allText, acts.all = EllesmereUI.L("Import glows"), function() Take.Badge(m, nil, true) end
            end
            return acts
        end

        -- The preview's buttons and, with one selected, the bars of its glows.
        function Spells.MarkGlows()
            Spells.ClearMarks()
            local ns = CDM()
            if not (S.active and ns) then return end
            local res = Spells.Glows(true)
            local by = res.byKey
            -- the row under the preview was laid out for another number of them
            if (Spells.glowRowN or 0) ~= #res.off and ns.BarGlowHeaderRedraw then
                Spells.glowRowN = #res.off
                pcall(ns.BarGlowHeaderRedraw)
            end
            for i, g in ipairs(Spells.offIcons) do
                local r = g:IsShown() and res.off[i]
                if r then Spells.Dress(g, Spells.GLOWS, r.key, r.name, r.diffs, nil, nil, true) end
            end
            for _, bf in pairs(ns._barGlowButtons or {}) do
                local r = bf._assignKey and by[bf._assignKey]
                if r and bf:IsShown() then
                    Spells.Dress(bf, Spells.GLOWS, r.key, r.name, r.diffs)
                end
            end
            local r = ns._barGlowKey and by[ns._barGlowKey]
            for _, h in ipairs(r and ns._barGlowHeads or {}) do
                local own = (S.peekBuild and r.atB or r.atA)[h.idx]
                if own and h.bar and h.bar:IsShown() then
                    -- the bar names the glow: its card only the settings
                    local short = {}
                    for i, d in ipairs(own) do
                        short[i] = {}
                        for k, v in pairs(d) do short[i][k] = v end
                        short[i].part = d.label or d.part
                    end
                    Spells.Dress(h.bar, Spells.GLOWS, r.key, r.name, short, nil, true)
                end
                -- its rows (h.rows: region per setting, two may share one)
                local byRow = {}
                for _, d in ipairs(own or {}) do
                    local rgn = d.row and h.rows and (h.rows[d.row] or h.rows[d.label])
                    if rgn then
                        if not byRow[rgn] then byRow[rgn] = {}; byRow[#byRow + 1] = rgn end
                        local one = {}
                        for k, v in pairs(d) do one[k] = v end
                        one.part = d.label
                        table.insert(byRow[rgn], one)
                    end
                end
                for _, rgn in ipairs(byRow) do
                    -- the card imports the button's whole list, as the bar's card does
                    ShowMark(rgn, byRow[rgn][1].part, byRow[rgn], { bar = Spells.GLOWS, key = r.key, acts = function(hit)
                        local acts = Spells.GlowActs(rgn._euiCmpMark, hit)
                        acts.dock = rgn
                        return acts
                    end })
                end
            end
        end
        -- Under the preview (EUI_CooldownManager_Options.lua, its header): the
        -- glows on none of the bars, pale in a dashed frame, at most 12 and "+N";
        -- the height it takes (0 without any). Kept while Hold to Peek shows B.
        Spells.offIcons = {}
        function EllesmereUI.CompareGlowRow(hf, y, width)
            local row = Spells.offRow
            if row then row:Hide() end
            if not S.active or EllesmereUI._prebuilding or (EllesmereUI._cdmCompareSpecProfiles and not S.peeking) then
                Spells.glowRowN = 0
                return 0
            end
            local off = Spells.Glows(true).off
            Spells.glowRowN = #off
            if #off == 0 then return 0 end
            local SZ, GAP, MAX = 28, 6, 12
            if not row then
                row = CreateFrame("Frame", nil, hf)
                row._lbl = EllesmereUI.MakeFont(row, 11, nil, 1, 1, 1, 0.55)
                row._more = EllesmereUI.MakeFont(row, 12, nil, CMP_R, CMP_G, CMP_B, 1)
                row._moreHit = CreateFrame("Frame", nil, row)
                HoverTip(row._moreHit, function() return row._moreTip end)
                Spells.offRow = row
            end
            row:SetParent(hf)
            row:SetFrameLevel(hf:GetFrameLevel() + 5)
            local Pool = EllesmereUI._Pool
            if Pool and Pool.Attach and Pool.Gen and Pool.Gen(hf) then
                Pool.Attach(hf, row, nil, function(h) h:Hide() end)
            end
            row._lbl:SetText(EllesmereUI.L("Not on your bars"))
            local n = math.min(#off, MAX)
            local more = #off - n
            row._more:SetText(more > 0 and ("+" .. more) or "")
            local lw, mw = row._lbl:GetStringWidth() or 0, more > 0 and (row._more:GetStringWidth() or 0) + GAP or 0
            local total = lw + 10 + n * SZ + (n - 1) * GAP + mw
            local x0 = math.floor(((width or 0) - total) / 2 + 0.5)
            row:ClearAllPoints()
            PP.Point(row, "TOPLEFT", hf, "TOPLEFT", 0, -y)
            PP.Size(row, math.max(1, width or 0), SZ)
            row._lbl:ClearAllPoints()
            row._lbl:SetPoint("LEFT", row, "LEFT", x0, 0)
            local x = x0 + lw + 10
            for i = 1, math.max(n, #Spells.offIcons) do
                local g = Spells.offIcons[i]
                if i <= n then
                    if not g then
                        g = CreateFrame("Frame", nil, row)
                        g._icon = g:CreateTexture(nil, "ARTWORK")
                        g._icon:SetAllPoints()
                        g._icon:SetAlpha(0.38)
                        g._icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
                        g._dash = {}
                        Spells.offIcons[i] = g
                    end
                    g:ClearAllPoints()
                    PP.Point(g, "TOPLEFT", row, "TOPLEFT", x, 0)
                    PP.Size(g, SZ, SZ)
                    g._icon:SetTexture(off[i].icon or 134400)
                    Spells.GhostFrame(g, g:GetWidth() or SZ, g:GetHeight() or SZ)
                    g:Show()
                    x = x + SZ + GAP
                elseif g then
                    g:Hide()
                end
            end
            row._more:ClearAllPoints()
            row._more:SetPoint("LEFT", row, "LEFT", x, 0)
            local names = {}
            for i = n + 1, #off do
                if #names == 12 then names[#names + 1] = EllesmereUI.Lf("and %1$d more", #off - n - 12); break end
                names[#names + 1] = off[i].name
            end
            row._moreTip = table.concat(names, "\n")
            row._moreHit:SetShown(more > 0)
            row._moreHit:ClearAllPoints()
            row._moreHit:SetAllPoints(row._more)
            row:Show()
            return SZ + 12
        end
        -- The page drew its preview again without a build (a paged bar, a mount).
        function EllesmereUI.CompareGlowMarks()
            if S.active and EllesmereUI:GetActiveModule() == CDM_FOLDER
                and EllesmereUI:GetActivePage() == Spells.GLOW_PAGE then
                Spells.MarkGlows()
            end
        end
        -- Hold to Peek keeps the bar on screen: the page reads its pick from the
        -- glow data, so B's copy takes A's for the build.
        function Spells.GlowPeek()
            local ns = CDM()
            local key = ns and S.spellB and ns.GetActiveSpecKey and ns.GetActiveSpecKey()
            if not key or EllesmereUI:GetActiveModule() ~= CDM_FOLDER or EllesmereUI:GetActivePage() ~= Spells.GLOW_PAGE then return end
            DataB()
            local prof = S.spellB[key]
            if type(prof) ~= "table" then prof = { barSpells = {} }; S.spellB[key] = prof end
            local bgA = DataA()
            local bar = bgA and bgA.selectedBar or "cooldowns"
            if Data(prof) then prof.barGlows.selectedBar = bar
            else prof.barGlows = { enabled = true, selectedBar = bar, assignments = {} } end
        end
    end
    Spells.InitGlows()
end

local function OnPassPage(token, folder, page, key, cfgs, entry)
    if token ~= S.token then return end
    local ex = Excluded(folder)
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
        if folder == CDM_FOLDER and page == Spells.GLOW_PAGE then
            local gn, gl = Spells.Count(folder, page)
            n = n + gn
            for _, l in ipairs(gl) do labels[#labels + 1] = l end
        end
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
        local P = folder == CDM_FOLDER and pages["Tracking Bars"] and Spells.TbbPairs()
        if P and P.arranged then
            details[folder].notes = { ["Tracking Bars"] = EllesmereUI.L("The bars are grouped or ordered differently. This is not compared.") }
        end
    end
    -- Per selector entry (the sidebar tooltip lists them under their tab):
    -- details[folder].entries[page] = { { text, n, only }, ... }.
    for folder, pages in pairs(S.rows) do
        for page, r in pairs(pages) do
            local d = details[folder]
            if (r.variants or r.bars) and d then
                local list = {}
                for _, e in ipairs(SelectorEntries(folder, page, true) or {}) do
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
            unlockLines[#unlockLines + 1] = r.text .. ": " .. (r.note or EllesmereUI.Lf("Only in '%1$s'", r.only or "?"))
        end
        unlockN = #byElem
    end
    for folder in pairs(byElem and {} or POSITION_KEYS) do
        local m = PositionCount(folder)
        if m > 0 then
            unlockN = unlockN + m
            local title = EllesmereUI.GetModuleTitle and EllesmereUI:GetModuleTitle(folder)
            unlockLines[#unlockLines + 1] = EllesmereUI.Lf("%1$s: %2$d positions", L(title or folder), m)
            unlockList[#unlockList + 1] = { text = L(title or folder), n = m }
        end
    end
    local names = AnchorNames(S.raw["_EUIGlobal"])
    local gN = not byElem and S.rawN["_EUIGlobal"] or 0
    if gN > 0 then
        unlockN = unlockN + (#names > 0 and #names or gN)
        unlockLines[#unlockLines + 1] = #names > 0
            and EllesmereUI.Lf("Anchors: %1$s", table.concat(names, ", "))
            or EllesmereUI.Lf("%1$d layout differences.", gN)
        unlockList[#unlockList + 1] = { text = EllesmereUI.L("Anchors"), n = #names > 0 and #names or gN }
        for _, nm in ipairs(names) do unlockList[#unlockList + 1] = { text = nm, sub = true } end
    end
    if unlockN > 0 then
        counts["_EUIUnlock"] = unlockN
        details["_EUIUnlock"] = { title = EllesmereUI.L("Unlock Mode"), pages = {}, labels = {}, extra = unlockLines,
            list = unlockList }
    end
    S.same = next(S.rows) ~= nil
    for _, n in pairs(counts) do if n > 0 then S.same = false end end
    for _, d in pairs(details) do if d.entries or d.notes then S.same = false end end
    for _, pages in pairs(S.rows) do for _, r in pairs(pages) do if r.emptyA then S.same = false end end end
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
    S.cancelPass = Walker(function(...)
        -- Counted against the base copies, also while Hold to Peek has the
        -- ones with B's spec values in their place.
        local peek = S.baseCopies ~= nil
        if peek then Ov.PeekSwap(false) end
        local ok, err = pcall(OnPassPage, token, ...)
        if peek then Ov.PeekSwap(true) end
        if not ok then geterrorhandler()(err) end
    end, function()
        if token ~= S.token then return end
        S.cancelPass = nil
        S.passDone = true
        PushCounts()
        InvalidateMenus()
        Take.SyncTiles()
        RequestWalk()
        local nextOne = next(passQueue)
        if nextOne then passQueue[nextOne] = nil; RunPass(nextOne) end
    end, only)
end

-- Development check, called by nothing: the stored differences no row of any
-- page reads, so nothing marks or counts them. /run EllesmereUI.CompareUnread()
-- while comparing. Per page each value of B is set to A's for one read of
-- every row: a value that changes none has no row there. Leaves out positions
-- and what lies outside a module's profile (spells, fonts, colors).
-- report(list) gets the keys, else they go to the chat.
function EllesmereUI.CompareUnread(report)
    local Walker = EllesmereUI.WalkPageRows
    if not (S.active and S.passDone and Walker) or S.cancelPass or S.peeking then return end
    local token, left = S.token, {}
    for folder, keys in pairs(S.raw) do
        local pos, own = POSITION_KEYS[folder], {}
        for fkey in pairs(S.copies[folder] and keys or {}) do
            local segs = Segments(fkey:sub(#folder + #FS + 1))
            if not (pos and pos[segs[1]]) then own[fkey] = segs end
        end
        left[folder] = own
    end
    local function Seen(rows)
        for _, row in ipairs(rows) do
            local vals = {}
            for k, it in pairs(row.items and row.items.map or {}) do vals[k] = it.value == nil or it.value end
            row.items = vals
        end
        return rows
    end
    local function Page(folder, page, _, cfgs, entry)
        local own = left[folder]
        local ex = Excluded(folder)
        if not own or ex == true or (type(ex) == "table" and ex[page]) then return end
        if entry then
            cfgs = {}
            if entry.wrapper then CollectCfgs(entry.wrapper, cfgs) end
        end
        local live = LiveProfileOf(folder)
        UnderBKey(folder, page, function()
            local before = Seen(ReadCfgs(cfgs or {}))
            for fkey, segs in pairs(own) do
                local a, b = live, S.copies[folder]
                for i = 1, #segs - 1 do
                    a, b = type(a) == "table" and a[SegKey(a, segs[i])], type(b) == "table" and b[SegKey(b, segs[i])]
                end
                if type(a) == "table" and type(b) == "table" then
                    local last = segs[#segs]
                    local k = b[SegKey(b, last)] ~= nil and SegKey(b, last) or SegKey(a, last)
                    local was = b[k]
                    b[k] = EllesmereUI.Lite.DeepCopy(a[k])
                    local ok, now = pcall(ReadCfgs, cfgs or {})
                    b[k] = was
                    if ok and not SameDeep(before, Seen(now)) then own[fkey] = nil end
                end
            end
        end)
    end
    S.cancelPass = Walker(function(...)
        if token == S.token then Page(...) end
    end, function()
        if token ~= S.token then return end
        S.cancelPass = nil
        local list = {}
        for _, own in pairs(left) do
            for fkey in pairs(own) do list[#list + 1] = (fkey:gsub("[" .. FS .. PS .. "]", ".")) end
        end
        table.sort(list)
        if report then report(list) else
            for _, k in ipairs(list) do print(k) end
        end
        local nextOne = next(passQueue)
        if nextOne then passQueue[nextOne] = nil; RunPass(nextOne) end
    end)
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
        if S.active and S.bName then Take.OrEnd(function() Start(S.bName, true) end) end
    end)
end

local function Walk()
    local root = _G.EllesmereUIFrame
    if not (root and root:IsShown()) then return end
    -- A slider drag writes every frame; the drag end refreshes the page,
    -- which walks once with the final value.
    if EllesmereUI._sliderDragging then return end
    if not StillValid() or SessionActive() then End(); return end
    if Take.Pv then return end   -- a standing preview shows B: no marks, no counts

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
            AlignCopy(folder, S.copies[folder])
            AlignCopy(folder, S.peekCopies[folder])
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
    local glows = module == CDM_FOLDER and page == Spells.GLOW_PAGE
    if not S.onlyInA and (selKey ~= nil or (glows and not S.peekBuild)) then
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
    elseif glows then
        Spells.MarkGlows()   -- also on B's build: the marks stay, the import waits
    else
        Spells.ClearMarks()
    end
    if not peekBuild then
        -- the import button also counts B's bars A lacks (dialog lines only)
        local tbbN = 0
        for _, s in ipairs(Spells.BarSlots()) do
            for _, it in ipairs(s.items) do if it.tbbKey then tbbN = tbbN + 1 end end
        end
        -- an entry only in A holds nothing to import
        S.pageCount = (S.onlyInA and 0 or pageN) + tbbN
    end
    -- The page on screen replaces its pass count; on a selector page the
    -- selected entry's count, and the page sum follows.
    if S.passDone and module and page and not peekBuild then
        local r = S.rows[module] and S.rows[module][page]
        if selKey ~= nil then
            -- an inherited entry's page holds no rows ("Edit it there"): its
            -- count of the pass stays
            local had = r and r.variants and r.variants[selKey]
            if #slots > 0 or S.onlyInA or spellN > 0 or not had then
                SetVariant(module, page, selKey, pageN, labels, S.onlyInA, spellN)
            end
        elseif not (r and r.variants) or not (EllesmereUI.PageVariants and EllesmereUI.PageVariants(module, page)) then
            -- a selector page with no entry selected (Buff Manager without
            -- a chosen indicator) keeps the pass's entries; one whose last
            -- entry was deleted holds none now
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
    if not peekBuild then Take.SyncTiles() end
end

-- fn(...) with its error handed to the error handler: the caller goes on.
function Take.Try(fn, ...)
    local ok, r = pcall(fn, ...)
    if not ok then geterrorhandler()(r) end
    return ok, r
end

-- Runs fn; when it raises, Compare ends and says so. page: fn read the page
-- on screen, else the profiles.
function Take.OrEnd(fn, page)
    if Take.Try(fn) then return end
    Take.Try(End)
    EllesmereUI:ShowConfirmPopup({
        title = EllesmereUI.L("Compare & Import"),
        message = page and EllesmereUI.L("This page can't be compared. The comparison was closed.")
            or EllesmereUI.L("These profiles can't be compared. The comparison was closed."),
        confirmText = EllesmereUI.L("OK"),
        hideCancel = true,
        onConfirm = function() end,
    })
end

local function WalkNow()
    if S.active then Take.OrEnd(Walk, true) end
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
            return (ok and cond) and EllesmereUI.L("Conditional: set it in the group") or nil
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
            return (ca._label and ca._label:GetText()) or EllesmereUI.Lf("Overridden in '%1$s'", S.aName or "?")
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
        -- a colour goes whole: every channel must be free
        if (d.col and not d.colOk) or (not d.col and #d.fks > 1 and not Ov.Pair(d.fks)) then
            return EllesmereUI.L("Cannot be imported: set it in the override group")
        end
        local Why = EllesmereUI.SpecOverrides_ImportOverrideBlocked
        if not (Why and EllesmereUI.SpecOverrides_ImportOverride and LiveProfileOf(module or "")) then
            return EllesmereUI.L("Cannot be imported: set it by hand")
        end
        local ok, code, text
        for _, fk in ipairs(d.col or { d.fks[1] }) do
            ok, code, text = pcall(Why, fk, SectionKey(region))
            if not ok then return EllesmereUI.L("Cannot be imported: set it by hand") end
            if code then break end
        end
        if not code and d.col and not d.rm and Ov.Partial(d.col) then return EllesmereUI.L("Cannot be imported: set it by hand") end
        if code == "nogroup" then return EllesmereUI.Lf("No override group for this spec in '%1$s'", S.aName or "?") end
        if code == "cond" then return EllesmereUI.L("Conditional: set it in the group") end
        if code then return text or EllesmereUI.L("Cannot be imported: set it by hand") end
        return nil
    end

    -- Why one difference cannot be taken, or nil.
    -- src: the slot's elements (EllesmereUI.CompareItems), or nil.
    local function Reason(d, acc, aRow, bRow, held, src)
        if d.item then
            if d.bData == nil then return EllesmereUI.Lf("Only in '%1$s'", S.aName or "?") end
            if not (src and type(src.put) == "function") then return EllesmereUI.L("This list cannot be imported yet") end
            if held then return held end
            if type(src.ready) == "function" then
                local ok, why = pcall(src.ready, d.key)
                if ok and type(why) == "string" then return L(why) end
            end
            return nil
        end
        if not acc then return EllesmereUI.L("Cannot be imported: set it by hand") end
        -- cmpNoImport: a reason, or function(bValue) -> a reason or nil
        local no = acc.cmpNoImport
        if type(no) == "function" then no = no(bRow[d.acc] and bRow[d.acc][1]) end
        if no then return L(no) end
        if acc.cmpOrder and not acc.setValue then return EllesmereUI.L("Order cannot be imported yet") end
        if acc.cmpList and not acc.setValue then return EllesmereUI.L("This list cannot be imported yet") end
        if not acc.setValue then return EllesmereUI.L("Cannot be imported: set it by hand") end
        if held then return held end
        if d.bGone then return EllesmereUI.Lf("Only in '%1$s'", S.aName or "?") end
        local p = aRow[d.acc]
        local hidden = EllesmereUI.Lf("'%1$s' does not show this: turn on what it belongs to first", S.aName or "?")
        -- a setting A only hides (its slot holds another element) imports on its own
        if aRow.off or not p or (Take.Unset(acc, p) and not p.hid) then
            return hidden
        end
        if acc.cmpGate and not (aRow.gate and aRow.gate[d.acc]) then return hidden end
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
        local root
        -- byContent: a key made of the entry's content (Tracking Bars groups) pairs whatever the names
        if labA and labA ~= labB and not (v.byContent and v.byContent(key)) then
            root = EllesmereUI.Lf("'%1$s' has another entry in this place: set it by hand", S.bName or "?")
        end
        -- The Debuff Manager shows the custom one in effect, but its Base Icons
        -- hold settings of their own outside it, shared by every spec: imported
        -- they would change specs the page does not speak of.
        local own = EllesmereUI.SpecOverrides_DmPageLockInfo and EllesmereUI.SpecOverrides_DmPageLockInfo()
        local function Shared(acc)
            -- (the manager's own data is no override key and never listed)
            if own and acc and next(Ov.Reads(acc) or {}) then
                return EllesmereUI.L("Base Icons are shared by every spec. Your current spec has its own custom Debuff Manager.")
            end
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
                        bCond = d.bCond, onlyA = d.only == "a" or nil, onlyB = d.only == "b" or nil,
                        key = d.item and d.key or nil, tip = d.tip }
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
                        it.reason = root or Reason(d, acc, aRow, bRow, held, src) or Shared(not d.item and acc)
                    end
                    if d.ovr then
                        -- the override store only: B's stored value for the
                        -- current spec's group (nil removes A's)
                        if not it.reason then
                            local fk, px = d.fks[1], d.fks[2]
                            local raw = S.ovB and S.ovB[fk]
                            local cc = rawget(regions[i], "_captureCfg") or cfgs[i]
                            local meta = { slotLabel = tostring(cc.text or "?"), module = module, page = page,
                                section = SectionKey(regions[i]), cfg = cc }
                            it.raw, it.kind = DeepCopy(raw), "dropdown"
                            it.val = { n = px and 2 or 1, it.raw, px and S.ovB and S.ovB[px] or nil }
                            it.get = function() return OvNow(fk), px and OvNow(px) or nil end
                            it.set = function(v, pv)
                                meta.pair, meta.partnerRaw = px ~= nil, pv
                                EllesmereUI.SpecOverrides_ImportOverride(fk, v, meta)
                            end
                            if px and raw == nil then it.raw = S.ovB and S.ovB[px] end
                            if d.col then
                                -- the import (false) asks for B's colour as the
                                -- bases stand then; undo's record passes a map
                                local col = d.col
                                it.raw = not d.rm or nil
                                it.val = { n = 1, false }
                                it.get = function() return Ov.Now(col) end
                                it.set = function(v) Ov.Write(col, v or Ov.Plan(col), meta) end
                                it.same = function() return SameDeep(Ov.Now(col), Ov.Plan(col)) end
                            end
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
                        it.after = src.after
                    elseif not it.reason then
                        local p, v = d.opacity or bRow[d.acc], {}
                        v.n = p.n
                        for k = 1, p.n do v[k] = DeepCopy(p[k]) end
                        if v[1] == nil and (acc.type == "toggle" or acc.type == "checkbox") then v.n, v[1] = math.max(v.n, 1), false end
                        -- a list: B's state of each differing box ({ [index] = value })
                        if d.list then
                            v = { n = 1, {} }
                            for _, j in ipairs(d.list) do v[1][j] = DeepCopy(bRow[j][1]) end
                        end
                        it.val, it.get, it.set, it.acc = v, acc.getValue, acc.setValue, acc
                        it.closed = acc.cmpClosed
                        -- its setter writes other settings too (a swatch A has not
                        -- chosen: the choice): a step over the profile
                        local sws = aRow.lit and aRow.lit[d.acc] == false and Take.SwatchesOf(cfgs[i], acc) or nil
                        it.whole = acc.cmpWhole or (aRow.lit and aRow.lit[d.acc] == false) or nil
                        if sws and d.opacity then
                            -- the opacity alone: A's choice stays what it is
                            it.set = function(...)
                                local lit
                                for _, sc in ipairs(sws) do lit = lit or Take.Lit(sc) and sc or nil end
                                local ok, err = pcall(acc.setValue, ...)
                                if lit and not Take.Lit(lit) then Take.ClickLit(lit) end
                                if not ok then error(err, 0) end
                            end
                        end
                        -- undo where the module has no full refresh: the choice it put back paints
                        it.repaint = sws and function()
                            for _, sc in ipairs(sws) do
                                if Take.Lit(sc) then
                                    if sc == acc.cmpSwatch then acc.setValue(acc.getValue()) else Take.ClickLit(sc) end
                                    return
                                end
                            end
                        end or nil
                        -- what the row's own undo would cover, read before any write
                        local cc = rawget(regions[i], "_captureCfg")
                        local deep = acc.undoDeep or (type(cc) == "table" and cc.undoDeep)
                        it.deepFn = type(deep) == "function" and deep or nil
                        it.after = acc.undoAfter or (type(cc) == "table" and cc.undoAfter)
                            or (acc.cmpList and cfgs[i].cmpItemsSrc and cfgs[i].cmpItemsSrc.after) or nil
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

    -- The texts of a setting that only imports alone (it.waits of MarkAsks:
    -- "asks" or "undo"): its line in the dialog, that line's tooltip ("tip")
    -- and the card ("card"), where its own button imports it.
    function Take.WaitText(kind, where)
        local asks = kind == "asks"
        if where == "card" then
            return asks and EllesmereUI.L("Use its own Import button: it opens a popup") or EllesmereUI.L("Use its own Import button: it cannot be undone")
        elseif where == "tip" then
            return EllesmereUI.L("Ticking it clears the other ticks. Untick it to get them back.")
        end
        return asks and EllesmereUI.L("Imports alone: it opens a popup") or EllesmereUI.L("Imports alone: it cannot be undone")
    end

    -- A row that asks before it writes (cmpAsks: a confirmation popup) or
    -- that undo never records (noUndo) cannot share an undo step: with
    -- other settings to import it waits (it.waits); the dialog's box for it
    -- counts alone (it.alone: what goes together, Take.TickAlone).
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
                    it.reason, it.waits = Take.WaitText("asks"), "asks"
                    it.alone = it
                elseif it.noUndo and not oneRow and not it.reason then
                    it.reason, it.waits = Take.WaitText("undo"), "undo"
                    it.alone = s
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
        if not (S.active and StillValid()) then return EllesmereUI.L("Compare has ended") end
        if Take.Pv then return EllesmereUI.L("Not available during a preview. Click Back first.") end
        if S.peeking then return EllesmereUI.L("Not while peeking") end
        if InCombatLockdown() then return EllesmereUI.L("Not in combat") end
        if S.onlyInA and not (bars and #Spells.BarSlots() > 0) then return EllesmereUI.Lf("Only in '%1$s'", S.aName or "?") end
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
        if it.same then return it.same() end
        if it.ovr then return SameDeep(cur[1], it.val[1]) and SameDeep(cur[2], it.val[2]) end
        if it.spell then return SamePacked(cur, it.val) end
        if it.acc then return not AccDiffers(it.acc, cur, it.val) end
        return SamePacked(cur, it.val) and cur[1] ~= nil
    end

    -- The module's full refresh; false where it has none. One that raises has
    -- run: the step around it still ends.
    local function Refresh(module)
        if not EllesmereUI.RunModuleRefresh then return false end
        local ok, done = Take.Try(EllesmereUI.RunModuleRefresh, module)
        return not ok or done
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
            Refresh(module)
            for _, it in ipairs(items) do
                if it.item then EllesmereUI:RefreshPage(true); break end
            end
        end
        return rec
    end
    local NO_ROOT = function() return nil end

    -- ImportRoot: the module profile and every store a row's own undo names
    -- outside it (undoDeep), as one root table for the import's step; nil
    -- without a module profile (the record stands in, ImportRecord). A single
    -- setting is a step of its own (_UndoWrite), several are one step; the write
    -- is reported inside it (_NotifySettingWrite).
    local function ImportRoot(live, module)
        local root, seen = {}, {}
        for _, db in ipairs(Registry() or {}) do
            if db.folder == module and type(db.profile) == "table" then
                root[1], seen[db.profile] = db.profile, true
                break
            end
        end
        -- a page without a profile of its own (Forever Essentials): only rows
        -- that name the table they write to
        for _, it in ipairs(not root[1] and live or {}) do
            if not it.deepFn then return nil end
        end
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
            if type(bucket) == "table" then
                bucket.tbbSmooth = type(bucket.tbbSmooth) == "table" and bucket.tbbSmooth or {}
                root[#root + 1] = bucket.tbbSmooth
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
        return root[1] and root or nil
    end

    -- Writes items whose value in A still differs from B's. One plain
    -- setting: a step with its value, as a click on its row. More:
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
        -- a list that asks: its popup writes later, as a step of its own
        if #live == 1 and live[1].asks and type(live[1].val[1]) == "table" then
            Run(live[1])
            return 0, false, true
        end
        EllesmereUI._settingsChanged = true
        local Notify = EllesmereUI._NotifySettingWrite
        local one = #live == 1 and not elements and #ovr == 0 and type(live[1].val[1]) ~= "table"
            and not live[1].spell and not live[1].whole
        if one then
            -- over ImportRoot too, so the neighbours its setter resets come
            -- back; not a row that asks first (its prompt records the step)
            local it = live[1]
            local root = not it.asks and ImportRoot(live, module) or nil
            local u = EllesmereUI._UndoInputBegin(nil, it.frame, it.get, it.set, it.kind, it.fmt,
                root and function() return root end, root ~= nil)
            if root and u and u.fresh then
                u.import, u.strictTx = true, true
                local rowAfter = it.after or u.after
                u.after = function()   -- the setter painted before they were back
                    Refresh(module)
                    if it.repaint then pcall(it.repaint) end
                    if type(rowAfter) == "function" then pcall(rowAfter) end
                end
            end
            Run(it)
            Notify(it.frame)
            EllesmereUI._UndoInputEnd(u)
            if u and u.import then u.t = nil end   -- no slider drag merges into it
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
                if not Refresh(module) then
                    for _, it in ipairs(live) do
                        -- (a whole one's setter may write more than its getter reads: its undoAfter applies)
                        local p = not (it.item or it.reload or it.ovr or it.whole) and Pack(pcall(it.get))
                        if p then
                            local ok, err = pcall(it.set, unpack(p, 1, p.n))
                            if not ok then geterrorhandler()(err) end
                        end
                        if it.repaint then pcall(it.repaint) end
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
            -- it.keep (a bar of a module that selects its bars by undo views):
            -- its keys stay out of the step (id counter, selection), and the
            -- page is built inside it, so the step's view is the new bar
            local keep
            for _, it in ipairs(live) do keep = keep or it.keep end
            local u = EllesmereUI._UndoDoBegin(frame, nil, nil, root and Root or NO_ROOT, after, keep,
                not (keep and root) and ImportRecord(live, module) or nil)
            if u then
                u.import, u.strictTx, u.quiet = true, true, keep and true or nil
                u.labelTag = tag
                if label then u.label, u.section = label, nil end
            end
            for _, it in ipairs(live) do Run(it) end
            for _, it in ipairs(live) do
                if not Holds(it) then Run(it) end
            end
            -- counted before the clean-up, which may turn an id of B into its base
            for _, it in ipairs(live) do
                if it.settle then it.held = Holds(it); Take.Try(it.settle) end
            end
            -- A's first override entry: the panel shows the base from now on,
            -- so a hand edit after the import lands in the base, not in the spec.
            -- In that view already: out and back in, which tidies the store (new
            -- defaults, entries no group holds) inside this step instead of when
            -- the window closes, so undo still finds what the import left.
            if #ovr > 0 and EllesmereUI.SpecOverrides_ResumeDefaultView then
                if ViewActive() then pcall(EllesmereUI.SpecOverrides_SuspendDefaultView) end
                pcall(EllesmereUI.SpecOverrides_ResumeDefaultView)
            end
            -- a new element shows only after its module and page are rebuilt
            if elements then Refresh(module) end
            -- without a step (a noUndo row) this notice is the barrier
            Notify(frame)
            if u and keep then Take.Try(EllesmereUI.RefreshPage, EllesmereUI, true) end
            -- a list's menu acts as it closes (a page rebuild, a reload prompt)
            local shut = {}
            for _, it in ipairs(live) do
                if it.closed then shut[it.closed] = shut[it.closed] or it.acc.cmpOrder or false end
            end
            for fn, ordered in pairs(shut) do
                local ok, err = pcall(fn, ordered)
                if not ok then geterrorhandler()(err) end
            end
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
    -- added: the CDM bars this import brought ({ key, name, tip, never }), the
    -- first of them selected by now; withRows: settings came along.
    local function Notice(taken, more, added, withRows, of)
        if not banner then return end
        local n = banner._takeNote
        if not n then
            n = Take.StrokeNote(banner)
            HoverTip(n, function() return n._full, n._foot end)
            banner._takeNote = n
            -- above the strip the note covers "Special thanks to", hidden meanwhile
            function n.Thanks(on)
                local t = EllesmereUI._thanksBtn
                if t then t:SetAlpha(on and 1 or 0); t:EnableMouse(on) end
            end
            n:HookScript("OnHide", function() n.Thanks(true) end)
        end
        local function Compose(name)
            local t
            if added and #added > 1 then t = EllesmereUI.Lf("Added %1$d bars, '%2$s' is selected here", #added, name)
            elseif added and added[1].never then
                t = withRows and EllesmereUI.Lf("Imported values and added '%1$s' (hidden), now selected here", name) or EllesmereUI.Lf("Added '%1$s' (hidden), now selected here", name)
            elseif added then t = withRows and EllesmereUI.Lf("Imported values and added '%1$s', now selected here", name) or EllesmereUI.Lf("Added '%1$s', now selected here", name)
            elseif taken > 0 and (of or 0) > taken then t = EllesmereUI.Lf("Imported %1$d of %2$d settings from '%3$s'", taken, of, name)
            else t = taken > 0 and EllesmereUI.Lf("Imported values from '%1$s'", name) or EllesmereUI.L("Nothing could be imported") end
            if more == 1 then t = t .. "  " .. EllesmereUI.L("1 more row can be imported now")
            elseif more > 1 then t = t .. "  " .. EllesmereUI.Lf("%1$d more rows can be imported now", more) end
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
        local room = (br and ar) and (br - ar - 10 - 12 - 8) or math.huge
        local name = tostring(added and added[1].name or S.bName or "?")
        local full = Compose(name)
        local text = full
        n._text:SetWidth(0)
        n._text:SetText(text)
        if (n._text:GetUnboundedStringWidth() or 0) <= room then
            n:SetPoint("LEFT", anchor, "RIGHT", 10, 0)
            n.Thanks(true)
        else
            n.Thanks(false)
            n:SetPoint("BOTTOMRIGHT", banner._box, "TOPRIGHT", 0, 6)
            local hdr = banner:GetParent()
            local title = hdr and hdr._title
            local l = title and title:GetRight() or banner:GetLeft()
            local r = banner._box:GetRight()
            room = (l and r) and (r - l - 20 - 8) or room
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
        n._full, n._foot = text ~= full and full or nil, nil
        if added then
            -- one block per bar (the note itself is on screen), its warning with it
            local t = {}
            for i, b in ipairs(added) do
                if i > 4 then t[#t + 1] = EllesmereUI.Lf("and %1$d more", #added - 4); break end
                t[#t + 1] = b.tip
            end
            if more > 0 then t[#t + 1] = more == 1 and EllesmereUI.L("1 more row can be imported now") or EllesmereUI.Lf("%1$d more rows can be imported now", more) end
            n._full, n._foot = table.concat(t, "\n\n"), EllesmereUI.L("One undo takes everything back.")
        end
        n:EnableMouse(n._full ~= nil)
        n:SetTextWidth(w)
        n:Show()
        n._gen = (n._gen or 0) + 1
        local gen = n._gen
        C_Timer.After(8, function() if n._gen == gen then n:Hide() end end)
    end

    -- quiet: the import only opened a row's own question (cmpAsks), whose
    -- answer writes later; no "nothing" note meanwhile.
    -- added: new CDM bars: the first is selected, its preview flashes once.
    -- items: what was asked for; taken counts the rows of it that hold B's now.
    local function After(before, taken, items, rebuild, quiet, added, withRows)
        local of, seen = 0, {}
        for _, it in ipairs(items) do
            if not seen[it.frame] then seen[it.frame], of = true, of + 1 end
        end
        if added and EllesmereUI._setCDMBar then
            EllesmereUI._setCDMBar(added[1].key)
            rebuild = true
        end
        Take.Try(EllesmereUI.RefreshPage, EllesmereUI, rebuild and true or nil)
        C_Timer.After(0, function()
            if not S.active or quiet then return end
            local more = 0
            for k in pairs(TakeableKeys(Take.PageSnap())) do
                if not before[k] then more = more + 1 end
            end
            Notice(taken, more, added, withRows, of)
            local pf = added and EllesmereUI._cdmHeaderPreview
            if pf and EllesmereUI.PlayWhiteFlash then EllesmereUI.PlayWhiteFlash(pf) end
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
        local n, rebuild, wrote = Apply(items, region, EllesmereUI.Lf("Import from '%1$s'", ShortName(S.bName)))
        if wrote then After(before, n, items, rebuild, n == 0 and #items == 1 and items[1].asks) end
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
                rm[#rm + 1] = Line(it.basePart, it.a, known and it.baseA or EllesmereUI.L("Base value"),
                    { 0.55, 0.55, 0.55 }, { 1, 1, 1 }, { aR = it.aR, aG = it.aG, aB = it.aB, aHex = Hex(gold),
                        bR = known and it.baseR or nil, bG = it.baseG, bB = it.baseB })
                    .. (known and (" |cff8a8a91" .. EllesmereUI.L("(base)") .. "|r") or "")
            else
                ov[#ov + 1] = Line(it.basePart, it.a, it.b, gold, cmp, it)
            end
        end
        -- one block's lines, at most 8
        local function Join(t)
            local n = #t
            if n <= 8 then return table.concat(t, "\n") end
            return table.concat(t, "\n", 1, 8) .. "\n" .. EllesmereUI.Lf("and %1$d more", n - 8)
        end
        local parts = {}
        local rmOnly = #rm > 0 and #base == 0 and #ov == 0
        if #base > 0 then
            -- next to an override block the plain lines get a head of their own
            local head = (#ov > 0 or #rm > 0) and (Hex({ 0.7, 0.7, 0.72 }) .. EllesmereUI.L("Base value") .. "|r\n") or ""
            parts[#parts + 1] = head .. Join(base)
        end
        if #ov > 0 then
            parts[#parts + 1] = Hex(gold) .. EllesmereUI.Lf("Override '%1$s'", G) .. "|r\n" .. Join(ov)
            if #base == 0 and #rm == 0 then parts[#parts + 1] = EllesmereUI.L("Only the override changes, not the base value.") end
        end
        if rmOnly then
            parts[#parts + 1] = Join(rm) .. "\n" .. (#rm == 1
                and EllesmereUI.Lf("'%1$s' has no override for this setting. The base value applies again.", S.bName or "?")
                or EllesmereUI.Lf("'%1$s' has no override for these settings. The base values apply again.", S.bName or "?"))
        elseif #rm > 0 then
            parts[#parts + 1] = Hex(red) .. EllesmereUI.Lf("Remove from override '%1$s'", G) .. "|r\n" .. Join(rm)
        end
        if noUndo then parts[#parts + 1] = "|cffe0a140" .. EllesmereUI.L("This cannot be undone.") .. "|r" end
        local msg = table.concat(parts, "\n\n")
        EllesmereUI:ShowConfirmPopup({
            title = rmOnly and EllesmereUI.Lf("Remove from override '%1$s'", ShortName(G)) or EllesmereUI.Lf("Import from '%1$s'", ShortName(S.bName)),
            message = msg,
            confirmText = rmOnly and EllesmereUI.L("Remove") or EllesmereUI.L("Import"),
            cancelText = EllesmereUI.L("Cancel"),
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
            local line = r.moved and EllesmereUI.Lf("'%1$s' in the Import dialog sets this position", ls.title)
                or region._cmpSpellBar == "buffs" and EllesmereUI.Lf("See '%1$s' in the Import dialog", ls.title)
                or r.onlyB and EllesmereUI.Lf("'%1$s' in the Import dialog adds it to this bar", ls.title)
                or EllesmereUI.Lf("'%1$s' in the Import dialog removes it from this bar", ls.title)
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
            if it.waits then
                -- no lock: the value's own button works
                local line = Take.WaitText(it.waits, "card")
                if not seen[line] then
                    seen[line] = true
                    out[#out + 1] = { line, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3] }
                end
            elseif it.reason and not it.onlyA then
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
                line = n == 1 and EllesmereUI.Lf("1 setting: %1$s", g.reason) or EllesmereUI.Lf("%1$d settings: %2$s", n, g.reason)
            elseif g.named then
                local nm = g.names
                local list = #nm > 4 and EllesmereUI.Lf("%1$s and %2$d more", table.concat(nm, ", ", 1, 3), #nm - 3)
                    or table.concat(nm, ", ")
                if g.pre then list = EllesmereUI.Lf("%1$s: %2$s", g.pre, list) end
                line = EllesmereUI.Lf("%1$s: %2$s", list, g.reason)
            end
            if not seen[line] then
                seen[line] = true
                out[#out + 1] = { line, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3], lock = true }
            end
        end
        -- B's column from its applied conditional: an import sets the base
        for _, it in ipairs(s.items) do
            if it.bCond then
                local line = EllesmereUI.Lf("'%1$s' shows this from conditional '%2$s'", S.bName or "?", it.bCond)
                if not seen[line] then
                    seen[line] = true
                    out[#out + 1] = { line, GREY_RGB[1], GREY_RGB[2], GREY_RGB[3] }
                end
            end
        end
        -- an override line A's group holds nothing for yet: the import adds it
        for _, it in ipairs(s.items) do
            if it.ovr and it.aNone and not it.reason then
                local line, g = EllesmereUI.Lf("Creates a new override in '%1$s'", S.ovName or "?"), Take.GOLD
                if not seen[line] then
                    seen[line] = true
                    out[#out + 1] = { line, g[1], g[2], g[3] }
                end
            end
        end
        if any and not noClick then
            table.insert(out, 1, { EllesmereUI.Lf("Click to import '%1$s''s value", S.bName or "?"), CMP_R, CMP_G, CMP_B })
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

    -- The elements only B has on rgn's list (EllesmereUI.CompareItems with
    -- menu), for rows of their own in its checklist menu: { text, import,
    -- why } each; import takes the element as its card line does, why is
    -- the reason it cannot. nil outside Compare or without such a list.
    function EllesmereUI.CompareListExtras(rgn)
        local src = type(rgn) == "table" and rawget(rgn, "_cmpItems")
        if not (type(src) == "table" and src.menu and S.active) then return nil end
        local slot = Take.Snap({ rgn })[1]
        if not slot then return nil end
        local out, blocked = {}, Blocked()
        for _, it in ipairs(slot.items) do
            if it.key ~= nil and it.onlyB then
                local key, why = it.key, blocked or it.reason
                out[#out + 1] = { text = it.part, why = why, import = not why and function()
                    Take.Badge(rgn, function(x) return x.key == key end, true)
                end or nil }
            end
        end
        return out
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
    --  The page dialog: every difference of the page by section, one line each.
    --  A setting that cannot be imported here is locked and grey, one that only
    --  goes alone puts the other ticks aside; the reason is a line under it
    --  (Take.WhyLine). Confirm reads the page again and imports the ticked
    --  settings that still differ, as one undo step.
    ---------------------------------------------------------------------------
    local dlg
    -- DLG_W, LIST_W, the columns and the value widths follow each open (Take.DlgCols)
    local DLG_W, ROW_H, HEAD_H, PAD = 690, 28, 24, 16
    local LIST_W = DLG_W - 2 * PAD
    local COL_A, COL_ARROW, COL_B = 440, 448, 468   -- x of A's value end, the arrow's left, B's value
    local SW = 10   -- swatch size
    -- The fonts of the options rows: names and values as a row's label (14),
    -- lines under them 13, heads and tags 12. TOP: the list's start, SUB_H and
    -- NOTE_H: a line with a spec, one without.
    Take.FONT = { row = 14, sub = 13, head = 12, foot = 13, title = 16, pill = 15 }
    Take.TOP, Take.SUB_H, Take.NOTE_H, Take.BOX, Take.BOX_S = 92, 24, 20, 18, 16
    -- sz high on its line, from x on, on whole pixels (centring by LEFT lands
    -- between two of them where the sizes differ by an odd number)
    function Take.Seat(obj, ln, x, sz)
        obj:ClearAllPoints()
        PP.Point(obj, "TOPLEFT", ln, "TOPLEFT", x, -((ln._h or ROW_H) - sz) / 2)
    end
    Take.VAL_A, Take.VAL_B = 144, 144   -- widest value cell of A and of B (swatch included)
    Take.IND = 8   -- a line's indent under its shared prefix
    Take.GUTTER = 14   -- kept clear right of the values: the scrollbar (4 wide, 2 in) and air
    local WARN = { 0.88, 0.63, 0.25 }
    Take.LOCK = { 0.65, 0.69, 0.71 }   -- a locked line, as on the card
    Take.HAVE = { 0.54, 0.56, 0.58 }   -- a bar A has already (g.gone)
    Take.DLG_TEXT_W = LIST_W - 2 * 125 - 10 - 16   -- the footer's text, left of Cancel and Import
    Take.GOLD = EllesmereUI._SPECOV_GOLD or { 0.78, 0.65, 0.35 }
    Take.RED = { 0.90, 0.33, 0.29 }   -- what an import removes
    local esc = Take.Esc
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
        -- a bar's other specs are part of it: the footer names them
        for k in pairs(dlg._ticked) do if not (dlg._items[k] and dlg._items[k].withBar) then n = n + 1 end end
        dlg._import._lbl:SetText(EllesmereUI.Lf("Import %1$d", n))
        dlg._import:SetAlpha(n > 0 and 1 or 0.3)
        dlg._import:EnableMouse(n > 0)
        -- the head box: ticked when every line is (removals too), empty when
        -- none is, else a dash (some ticked)
        local all, none, any = true, true, false
        for _, ln in ipairs(dlg._lines) do
            if ln:IsShown() and ln._key and ln._bar then ln._paint(ln:IsMouseOver()) end
            if ln:IsShown() and (ln._lock or ln._dim) then
                -- the current spec's box follows its bar; its lines are bright with it
                local on = dlg._ticked[ln._lock or ln._dim] and true or false
                if ln._lock then ln._apply(on, false) end
                ln._subT:SetAlpha(on and 1 or 0.6)
                ln._subN:SetAlpha(on and 1 or 0.6)
            end
            if ln:IsShown() and ln._anchor then Take.PaintAnchor(ln) end
            if ln:IsShown() and ln._grp then Take.PaintGroup(ln, ln:IsMouseOver()) end
            if ln:IsShown() and ln._key and not (ln._withBar or ln._alone) then
                any = true
                if dlg._ticked[ln._key] then none = false else all = false end
            end
        end
        dlg._allApply(any and all, false)
        dlg._allDash:SetShown(any and not all and not none)
        dlg._allBtn:SetShown(any)
        -- the usual footer names how many ticked lines go into the override
        -- and how many overrides go
        if dlg._aloneOn then
            dlg._msg:SetText(Take.AloneText(n))
        elseif not dlg._msgStd then
            dlg._msg:SetText(dlg._msgBase or "")
        else
            local nOv, nRm = 0, 0
            for k in pairs(dlg._ticked) do
                if dlg._ovKeys[k] then nOv = nOv + 1 elseif dlg._rmKeys[k] then nRm = nRm + 1 end
            end
            local bars, moves, specs, seen = 0, 0, 0, {}
            for k in pairs(dlg._ticked) do
                local it = dlg._items[k]
                if it and (it.cdmBar or it.withBar) then
                    if it.cdmBar then bars = bars + 1 end
                    moves = moves + it.moves
                    if it.moves > 0 and not seen[it.specName] then seen[it.specName] = true; specs = specs + 1 end
                end
            end
            dlg._msg:SetText(Take.FootText(nOv, nRm, bars, moves, specs))
        end
    end
    -- The footer while a setting that only imports alone is ticked.
    function Take.AloneText(n)
        local asks = false
        for k in pairs(dlg._ticked) do asks = asks or (dlg._items[k] and dlg._items[k].waits == "asks") end
        if asks then return EllesmereUI.L("Imports only this setting. It opens a popup.") end
        return n == 1 and EllesmereUI.L("Imports only this setting. It cannot be undone.")
            or EllesmereUI.L("Imports only these settings. They cannot be undone.")
    end
    -- A click on ln where a setting that only imports alone is ticked or
    -- meant: ticking it puts the other ticks aside, unticking it or ticking
    -- a usual one brings them back. True when that was all the click does.
    function Take.TickAlone(ln)
        local g = ln._alone
        if not (g or dlg._aloneOn) then return false end
        if g and dlg._aloneOn ~= g then
            if not dlg._aloneOn then dlg._aside = dlg._ticked end
            dlg._ticked, dlg._aloneOn = {}, g
            for _, o in ipairs(dlg._lines) do
                if o:IsShown() and o._key and o._alone == g then dlg._ticked[o._key] = true end
            end
        else
            dlg._ticked, dlg._aloneOn, dlg._aside = dlg._aside or {}, nil, nil
        end
        for _, o in ipairs(dlg._lines) do
            if o:IsShown() and o._key then o._paint(o == ln) end
        end
        if not g and not dlg._ticked[ln._key] then return false end
        UpdateCount()
        return true
    end
    -- How many of a new bar's other specs are not ticked.
    function Take.SpecsOff(bar)
        local n = 0
        for _, o in ipairs(dlg._lines) do
            if o:IsShown() and o._key and o._withBar == bar and not dlg._ticked[o._key] then n = n + 1 end
        end
        return n
    end
    -- The short dash of a box that is ticked in part.
    function Take.BoxDash(box)
        local dash = box:CreateTexture(nil, "OVERLAY")
        local eg = EllesmereUI.ELLESMERE_GREEN or { r = 1, g = 1, b = 1 }
        dash:SetColorTexture(eg.r, eg.g, eg.b, 1)
        PP.Height(dash, 2)
        PP.Point(dash, "TOPLEFT", box, "TOPLEFT", 5, -8)
        PP.Point(dash, "TOPRIGHT", box, "TOPRIGHT", -5, -8)
        dash:Hide()
        return dash
    end
    -- bars, moves, specs: what the ticked new CDM bars do (Spells.CdmBarSlots)
    function Take.BarText(bars, moves, specs)
        local b = bars == 1 and EllesmereUI.L("1 bar") or EllesmereUI.Lf("%1$d bars", bars)
        if moves == 0 then return EllesmereUI.Lf("Adds %1$s.", b) end
        local m = moves == 1 and EllesmereUI.L("1 spell") or EllesmereUI.Lf("%1$d spells", moves)
        if specs > 1 then return EllesmereUI.Lf("Adds %1$s and moves %2$s in %3$d specs.", b, m, specs) end
        return EllesmereUI.Lf("Adds %1$s and moves %2$s.", b, m)
    end
    function Take.FootText(nOv, nRm, bars, moves, specs)
        local function Hex(c) return string.format("|cff%02x%02x%02x", math.floor(c[1] * 255 + 0.5),
            math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5)) end
        local G = S.ovName or "?"
        local m = EllesmereUI.L("The ticked settings are imported as one undo step.")
        if bars and bars > 0 then m = m .. "\n" .. Take.BarText(bars, moves, specs) end
        if nOv > 0 then
            local nm = Hex(Take.GOLD) .. G .. "|r"
            m = m .. "\n" .. (nOv == 1 and EllesmereUI.Lf("1 of them is written to override '%1$s'.", nm)
                or EllesmereUI.Lf("%1$d of them are written to override '%2$s'.", nOv, nm))
        end
        if nRm > 0 then
            m = m .. "\n" .. Hex(Take.RED) .. (nRm == 1 and EllesmereUI.Lf("1 override value is removed from '%1$s'.", G)
                or EllesmereUI.Lf("%1$d override values are removed from '%2$s'.", nRm, G)) .. "|r"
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
            if r then Take.Seat(sw, ln, x - w - 4 - SW, SW) end
        else
            if r then Take.Seat(sw, ln, x, SW) end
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
        ln._box, ln._boxBrd = box, brd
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
        -- as ticked; a new bar without all of its specs: a dash
        ln._dash = Take.BoxDash(box)
        ln._paint = function(hov)
            local on = dlg._ticked[ln._key] and true or false
            local part = on and ln._bar ~= nil and Take.SpecsOff(ln._bar) > 0
            ln._apply(on and not part, hov)
            ln._dash:SetShown(part)
        end
        local name = EllesmereUI.MakeFont(ln, Take.FONT.row, nil, 1, 1, 1, 0.9)
        name:SetJustifyH("LEFT")
        name:SetWordWrap(false)
        name:SetPoint("LEFT", ln, "LEFT", 30, 0)
        ln._name = name
        -- a button's spell before its name (Bar Glows)
        local pic = ln:CreateTexture(nil, "ARTWORK")
        PP.Size(pic, 16, 16)
        Take.Seat(pic, ln, 30, 16)
        pic:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        ln._ico = pic
        for _, k in ipairs({ "_a", "_b" }) do
            local fs = EllesmereUI.MakeFont(ln, Take.FONT.row, nil, 1, 1, 1, 1)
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
        -- the lock of a line that cannot be imported, in the box's place
        local lk = ln:CreateTexture(nil, "ARTWORK")
        lk:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-lock-locked.png")
        lk:SetVertexColor(Take.LOCK[1], Take.LOCK[2], Take.LOCK[3], 1)
        PP.Size(lk, 9, 12)
        ln._lockI = lk
        local sep = ln:CreateTexture(nil, "ARTWORK")
        sep:SetColorTexture(1, 1, 1, 0.06)
        PP.Point(sep, "BOTTOMLEFT", ln, "BOTTOMLEFT", 0, 0)
        PP.Size(sep, LIST_W, 1)
        ln._sep = sep
        local head = EllesmereUI.MakeFont(ln, Take.FONT.head, nil, CMP_R, CMP_G, CMP_B, 1)
        head:SetPoint("BOTTOMLEFT", ln, "BOTTOMLEFT", 4, 3)
        ln._head = head
        local headR = EllesmereUI.MakeFont(ln, Take.FONT.head, nil, 0.6, 0.63, 0.65, 1)
        headR:SetPoint("BOTTOMRIGHT", ln, "BOTTOMRIGHT", -6, 4)
        headR:SetWordWrap(false)
        ln._headR = headR
        -- a line under a new bar: the spec, then its text (Take.SubLines)
        for _, k in ipairs({ "_subN", "_subT" }) do
            local fs = EllesmereUI.MakeFont(ln, Take.FONT.sub, nil, 1, 1, 1, 1)
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
            fs:Hide()
            ln[k] = fs
        end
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
        local function Click(self)
            if self._clickAs then return Click(self._clickAs) end
            if self._grp then return Take.TickGroup(self) end
            if not self._key or Take.TickAlone(self) then return end
            local on = not dlg._ticked[self._key]
            -- a bar and its lines for other specs: ticking one ticks the bar;
            -- the bar's box goes from this spec (a dash) to every spec to none
            local fill = not on and self._bar and Take.SpecsOff(self._bar) > 0
            on = on or fill
            dlg._ticked[self._key] = on or nil
            local up = on and not fill
            local want = up and "_bar" or "_withBar"
            local pair = self[up and "_withBar" or "_bar"]
            if pair then
                for _, o in ipairs(dlg._lines) do
                    if o:IsShown() and o._key and o[want] == pair then
                        dlg._ticked[o._key] = on or nil
                        o._paint(false)
                    end
                end
            end
            self._paint(true)
            UpdateCount()
        end
        ln:SetScript("OnClick", Click)
        ln:SetScript("OnEnter", function(self)
            local k = self._clickAs or self
            if k._key then k._paint(true) elseif k._grp then Take.PaintGroup(k, true) end
            if self._tip and not self._tipIdle and EllesmereUI.ShowWidgetTooltip then EllesmereUI.ShowWidgetTooltip(self, self._tip, { justify = "LEFT", footer = self._tipFoot }) end
        end)
        ln:SetScript("OnLeave", function(self)
            local k = self._clickAs or self
            if k._key then k._paint(false) elseif k._grp then Take.PaintGroup(k, false) end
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
        ln._h = h
        ln:SetAlpha(1)
        ln._key, ln._why, ln._tip, ln._tipIdle, ln._clickAs = nil, nil, nil, nil, nil
        ln._alone = it and it.alone
        ln._bar, ln._withBar = it and it.tbbKey, it and it.withBar
        ln._lock, ln._dim, ln._anchor, ln._grp, ln._y = nil, nil, nil, nil, y
        ln._subN:Hide(); ln._subT:Hide()
        if ln._link then ln._link:Hide() end
        for _, f in ipairs({ ln._name, ln._a, ln._b, ln._arrow }) do f:SetAlpha(1) end   -- a group's line dims them
        local gx = it and (it.grp or it.gone) and 32 or 0   -- a bar under its group's line
        if ln._bgT then ln._bgT:Hide() end
        if gx > 0 then Take.SeatBox(ln, 38, 1) else Take.SeatBox(ln) end
        local isHead, gold = it == nil, Take.GOLD
        ln._head:SetShown(isHead)
        ln._headR:SetShown(isHead and right ~= nil)
        ln._info:Hide()
        ln._rm = kind == "rm"
        ln._glowOff = it and it.glowOff
        ln._ico:SetShown(it ~= nil and it.icon ~= nil)
        if it and it.icon then ln._ico:SetTexture(it.icon); Take.Seat(ln._ico, ln, 30 + gx, 16) end
        local have = it ~= nil and it.gone == true
        ln._ico:SetDesaturated(have)
        ln._ico:SetAlpha(have and 0.5 or 1)
        ln._sep:SetShown(not isHead)
        for _, f in ipairs({ ln._name, ln._a, ln._b, ln._arrow }) do f:SetShown(not isHead) end
        ln._box:Hide()
        ln._dash:Hide()
        ln._lockI:Hide()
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
        local grey = it.reason and not it.waits and (it.gone and Take.HAVE or Take.LOCK) or nil
        local tr, tg, tb = 1, 1, 1
        if grey then tr, tg, tb = grey[1], grey[2], grey[3] end
        local aW = ValueCell(ln, "_a", COL_A, true, it.a, it.aR, it.aG, it.aB, tr, tg, tb)
        if kind == "rm" and it.baseA ~= nil then
            -- the value A keeps once its override goes: its base value
            ValueCell(ln, "_b", COL_B, false, it.baseA, it.baseR, it.baseG, it.baseB, tr, tg, tb,
                " |cff8a8a91" .. esc(EllesmereUI.L("(base)")) .. "|r")
        elseif kind == "rm" then
            ValueCell(ln, "_b", COL_B, false, EllesmereUI.L("Base value"), nil, nil, nil, tr, tg, tb)
        else
            local w = grey or it.bWarn and WARN
            ValueCell(ln, "_b", COL_B, false, it.b, it.bR, it.bG, it.bB, w and w[1] or CMP_R, w and w[2] or CMP_G, w and w[3] or CMP_B, it.bTail)
        end
        -- in a block the block names the override; the tooltip keeps it
        ln._name:SetText(esc(short or kind and it.basePart or it.part))
        ln._name:SetTextColor(tr, tg, tb, grey and 1 or 0.9)
        local nx = 30 + gx + (short and Take.IND or 0) + (it.icon and 22 or 0)
        ln._name:ClearAllPoints()
        ln._name:SetPoint("LEFT", ln, "LEFT", nx, 0)
        ln._arrow:SetVertexColor(1, 1, 1, 0.55)
        -- placed on each dress: the columns move with every open's widths
        ln._arrow:ClearAllPoints()
        ln._arrow:SetPoint("LEFT", ln, "LEFT", COL_ARROW, 0)
        -- the full name in the tooltip (a long one is cut on the line)
        local whole = it.tipOwn
        if not whole then
            whole = plain(it.part)
            local tip = it.waits and Take.WaitText(it.waits, "tip") or it.tip
            if tip or it.tipWarn then
                whole = Take.TipLine(Take.TIP_NAME, whole)
                -- a line in its own colour (an element's diffTip) stays as it is
                for s in (tip or ""):gmatch("[^\n]+") do
                    whole = whole .. "\n" .. (s:find("^|c%x%x%x%x%x%x%x%x") and s or Take.TipLine(Take.TIP_DIM, s))
                end
                if it.tipWarn then whole = whole .. "\n" .. Take.TipLine(Take.TIP_WARN, it.tipWarn) end
            end
        end
        ln._tip, ln._tipFoot = whole, it.tipFoot
        -- the name ends 16 before A's value
        local room0 = COL_A - aW - 16 - nx
        local nameW = math.max(0, math.min(ln._name:GetStringWidth() or 0, room0))
        -- no tooltip that says what the line shows whole already
        ln._tipIdle = not (it.tip or it.tipWarn or it.tipOwn or it.reason or short or (kind and it.basePart ~= nil))
            and (ln._name:GetUnboundedStringWidth() or 0) <= room0
        ln._why = it.reason and plain(it.reason) or nil
        if it.reason and not it.waits then
            ln._tipFoot = ln._why
            Take.Seat(ln._lockI, ln, gx > 0 and 42 or 8, 12)
            ln._lockI:Show()
        else
            ln._key = key
            ln._box:Show()
            ln._apply(dlg._ticked[key] and true or false, false)
        end
        ln:EnableMouse(true)
        ln._name:SetWidth(math.max(1, math.min(nameW + 4, room0)))
        ln:Show()
    end

    -- The line of a group of new bars, above them (it.grp, Spells.TbbGroupInfo):
    -- its box ticks its bars, a dash where only some are. It has no key: the
    -- count and the head box never see it. Returns the new n and y.
    function Take.GroupLine(n, y, g)
        n = n + 1
        Dress(Line(n), y, ROW_H, nil, { part = g.own and EllesmereUI.Lf("%1$s (group)", g.name) or g.name, a = "", b = "", tip = g.tip }, nil)
        local ln, one = dlg._lines[n], #dlg._grpKeys[g] == 1
        ln._grp = g
        if g.own then ln._name:SetText(EllesmereUI.CompareGroupLabel(g.name, 1, 1, 1)) end
        y = y + ROW_H
        local notes = {}
        for i, x in ipairs(g.notes) do notes[i] = x end
        if g.mode == "join" then
            local s = one and EllesmereUI.L("The bar takes the size of your group.") or EllesmereUI.L("The bars take the size of your group.")
            notes[1] = { text = g.from and (g.from .. " " .. s) or s }
        elseif #dlg._grpKeys[g] < g.miss then
            table.insert(notes, 1, { text = EllesmereUI.Lf("%1$d of %2$d bars of this group", #dlg._grpKeys[g], g.miss) })
        end
        ln._sep:SetShown(#notes == 0)
        for _, x in ipairs(notes) do
            n, y = Take.SubLines(n, y, x)
            dlg._lines[n]._sep:Hide()
        end
        -- its bars A has elsewhere: grey, locked, never counted
        for _, x in ipairs(g.gone) do
            n = n + 1
            Dress(Line(n), y, ROW_H, nil, x, nil)
            local gl = dlg._lines[n]
            if not gl._bgT then
                gl._bgT = gl:CreateTexture(nil, "BACKGROUND")
                gl._bgT:SetColorTexture(1, 1, 1, 0.05)
                -- from the rule above to the line's own
                PP.Point(gl._bgT, "TOPLEFT", gl, "TOPLEFT", 32, 0)
                PP.Point(gl._bgT, "BOTTOMRIGHT", gl, "BOTTOMRIGHT", 0, 1)
            end
            gl._bgT:Show()
            gl._arrow:Hide()
            y = y + ROW_H
        end
        return n, y
    end
    function Take.PaintGroup(ln, hov)
        local g, on = ln._grp, 0
        local keys = dlg._grpKeys[g]
        for _, k in ipairs(keys) do if dlg._ticked[k] then on = on + 1 end end
        local a, b = EllesmereUI.L("None"), EllesmereUI.L("New group")
        ln._apply(on == #keys, hov)
        ln._dash:SetShown(on > 0 and on < #keys)
        if g.mode == "join" then
            local function Bars(m) return m == 1 and EllesmereUI.L("1 bar") or EllesmereUI.Lf("%1$d bars", m) end
            a, b = Bars(g.have), on > 0 and EllesmereUI.Lf("%1$s (+%2$d)", Bars(g.have + on), on) or Bars(g.have)
        end
        ValueCell(ln, "_a", COL_A, true, a, nil, nil, nil, 1, 1, 1)
        ValueCell(ln, "_b", COL_B, false, b, nil, nil, nil, CMP_R, CMP_G, CMP_B)
        local dim = on > 0 and 1 or 0.6
        for _, f in ipairs({ ln._name, ln._a, ln._b, ln._arrow }) do f:SetAlpha(dim) end
    end
    -- Every bar of the group ticked: none is; else all are.
    function Take.TickGroup(ln)
        local g = ln._grp
        -- a setting that only imports alone gives way
        if dlg._aloneOn then dlg._ticked, dlg._aloneOn, dlg._aside = dlg._aside or {}, nil, nil end
        local all = true
        for _, k in ipairs(dlg._grpKeys[g]) do all = all and dlg._ticked[k] or false end
        for _, k in ipairs(dlg._grpKeys[g]) do dlg._ticked[k] = not all or nil end
        for _, o in ipairs(dlg._lines) do if o:IsShown() and o._key then o._paint(false) end end
        UpdateCount()
        Take.PaintGroup(ln, true)
    end
    -- An entry whose anchor's target has a line too stands right under it.
    function Take.Linked(it) return it.under ~= nil and dlg._tiles[it.under] ~= nil end
    -- The stroke from the box above (ln._linkFrom, its lower edge) down to
    -- ln's box, with a chain halfway where that box is the target's
    -- (ln._linkIcon). state: "on" closed in A's colour, "lost" open and orange,
    -- "off" grey (the entry itself is not ticked).
    Take.LINK = 14
    function Take.PaintLink(ln, state)
        local f = ln._link
        if not ln._linkFrom then if f then f:Hide() end return end
        if not f then
            f = CreateFrame("Frame", nil, ln)
            f:SetAllPoints(ln)
            f._up, f._low, f._ico = f:CreateTexture(nil, "ARTWORK"), f:CreateTexture(nil, "ARTWORK"), f:CreateTexture(nil, "ARTWORK")
            PP.Size(f._ico, Take.LINK, Take.LINK)
            ln._link = f
        end
        local r, g, b = 0.45, 0.47, 0.5
        if state == "lost" then r, g, b = WARN[1], WARN[2], WARN[3] elseif state == "on" then r, g, b = AccentRGB() end
        local from, to = ln._linkFrom - ln._y + 2, (ln._h - Take.BOX) / 2 - 2
        local function Stroke(t, a, z)
            t:SetColorTexture(r, g, b, 1)
            t:ClearAllPoints()
            PP.Point(t, "TOPLEFT", ln, "TOPLEFT", 13, -a)
            PP.Size(t, 1, math.max(1, z - a))
            t:Show()
        end
        f._open = state == "lost"
        f._ico:SetShown(ln._linkIcon)
        f._low:SetShown(ln._linkIcon)
        if ln._linkIcon then
            local at = math.floor((from + to - Take.LINK) / 2)
            f._ico:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\" .. (f._open and "unlinked.png" or "linked.png"))
            f._ico:SetVertexColor(r, g, b, 1)
            f._ico:ClearAllPoints()
            PP.Point(f._ico, "TOPLEFT", ln, "TOPLEFT", 6, -at)
            Stroke(f._up, from, at - 1)
            Stroke(f._low, at + Take.LINK + 1, to)
        else
            Stroke(f._up, from, to)
        end
        f:Show()
    end
    -- What becomes of an anchor, as the boxes stand now.
    function Take.PaintAnchor(ln)
        local r = ln._anchor
        local tKey = dlg._tiles[r.key]
        local tIt = tKey and dlg._items[tKey]
        local on, lost, text = dlg._ticked[ln._dim] and true or false, false, nil
        if not on then text = EllesmereUI.Lf("Anchored to '%1$s'", r.anchor)
        elseif tKey and dlg._ticked[tKey] then text = EllesmereUI.Lf("Stays anchored to '%1$s'", r.anchor)
        elseif tIt and tIt.reason then lost, text = true, EllesmereUI.Lf("Loses its anchor: '%1$s' cannot be imported", r.anchor)
        else lost, text = true, EllesmereUI.Lf("Loses its anchor: '%1$s' is not ticked", r.anchor) end
        ln._subT:SetText(esc(text))
        if lost then ln._subT:SetTextColor(WARN[1], WARN[2], WARN[3], 1) else ln._subT:SetTextColor(0.54, 0.54, 0.57, 1) end
        ln._tip = plain(text)
        ln._tipIdle = (ln._subT:GetUnboundedStringWidth() or 0) <= (ln._subT:GetWidth() or 0)
        if r.line then Take.PaintLink(r.line, lost and "lost" or on and "on" or "off") end
    end
    -- The line's box: at its usual place, or small at x (Take.SubLines).
    function Take.SeatBox(ln, x, alpha)
        local sz = x and Take.BOX_S or Take.BOX
        if ln._boxSz ~= sz then
            ln._boxSz = sz
            PP.Size(ln._box, sz, sz)
            if ln._boxBrd and ln._boxBrd.Fit then ln._boxBrd:Fit() end
        end
        Take.Seat(ln._box, ln, x or 4, sz)
        ln._box:SetAlpha(alpha or 1)
    end
    -- As many of a group's spells as fit into room, then "and N more".
    function Take.FitSpells(fs, lead, texts, room)
        for n = #texts, 1, -1 do
            local t = lead .. table.concat(texts, ", ", 1, n)
            if n < #texts then t = t .. " |cff8a8a91" .. EllesmereUI.Lf("and %1$d more", #texts - n) .. "|r" end
            fs:SetText(t)
            if n == 1 or (fs:GetUnboundedStringWidth() or 0) <= room then return n < #texts end
        end
    end
    -- The lines under a new bar (its rows) or one other spec (its row), from
    -- n and y on: a warning, a plain note, or a spec with its spells, one
    -- line per bar they leave. barKey: the dialog key of the bar's own line;
    -- it, key: another spec's setting. Returns the new n and y.
    function Take.SubLines(n, y, r, barKey, it, key)
        local X = 30 + Take.IND
        local tx = X
        if r.spec then tx = X + Take.BOX_S + 6 + (dlg._specW or 60) + 10 end
        local list = r.groups and #r.groups > 0 and r.groups or { false }
        local head   -- a spec's first line: the next ones click and hover as it
        local made, tip = {}, r.tip
        for gi, g in ipairs(list) do
            n = n + 1
            local ln = Line(n)
            local h = r.spec and Take.SUB_H or Take.NOTE_H
            Dress(ln, y, h, "")
            ln._head:Hide()
            ln._sep:Hide()
            ln._dim = key or barKey
            local first = gi == 1 and r.spec
            if first then head = ln elseif r.spec and not r.lock then ln._clickAs = head end
            if first then
                Take.SeatBox(ln, X, r.lock and 0.45 or 1)
                ln._box:Show()
                ln._subN:ClearAllPoints()
                ln._subN:SetPoint("LEFT", ln, "LEFT", X + Take.BOX_S + 6, 0)
                ln._subN:SetText(esc(r.spec))
                ln._subN:Show()
                if r.lock then
                    ln._lock = barKey
                else
                    ln._key, ln._withBar = key, it.withBar
                    ln._apply(dlg._ticked[key] and true or false, false)
                end
            end
            local fs, room = ln._subT, LIST_W - tx - 10
            fs:SetAlpha(1)   -- UpdateCount fades the ones under a bar
            fs:ClearAllPoints()
            fs:SetPoint("LEFT", ln, "LEFT", tx, 0)
            fs:SetWidth(0)
            if g then
                if Take.FitSpells(fs, "|cff8a8a91" .. esc(Spells.CdmFrom(g)) .. "|r ", g.texts, room) then
                    tip = (tip and (tip .. "\n") or "") .. Spells.CdmGroupTip(g)
                end
                fs:SetTextColor(1, 1, 1, 0.9)
            else
                fs:SetText(esc(r.text))
                if r.warn then fs:SetTextColor(WARN[1], WARN[2], WARN[3], 1) else fs:SetTextColor(0.54, 0.54, 0.57, 1) end
            end
            fs:SetWidth(r.anchor and room or math.max(1, math.min((fs:GetUnboundedStringWidth() or 0) + 4, room)))
            fs:Show()
            ln._anchor = r.anchor and r or nil   -- its text follows the boxes (UpdateCount)
            ln._tip, ln._tipFoot = r.tip or r.text, r.foot
            ln._tipIdle = not (r.tip or r.foot) and (fs:GetUnboundedStringWidth() or 0) <= room
            if g then made[#made + 1] = ln end
            ln:EnableMouse(true)
            y = y + h
        end
        -- a spec's lines share one tooltip, with every group cut short
        for _, ln in ipairs(made) do ln._tip, ln._tipIdle = tip, tip == nil end
        return n, y
    end
    -- The reason under line n: orange where the setting goes alone (a click
    -- on it ticks the setting), else grey. The rule between two settings
    -- moves below it.
    function Take.WhyLine(n, y, it)
        local ln = dlg._lines[n]
        n, y = Take.SubLines(n, y, { text = plain(it.reason), warn = it.waits, tip = it.waits and ln._tip or nil })
        ln._sep:Hide()
        dlg._lines[n]._sep:Show()
        if it.waits then dlg._lines[n]._clickAs = ln end
        return n, y
    end
    -- One reason for every setting of a section (two or more, none waiting):
    -- it stands once at the section's head.
    function Take.SecWhy(list)
        local i = 1
        while i <= #list do
            local e, j = list[i], i
            local why = not e.note and plain(e.it.reason) or ""
            local same = why ~= ""
            while list[j] and list[j].sec == e.sec do
                local it = list[j].it
                same = same and plain(it.reason) == why and not (it.waits or it.cdmBar or it.withBar)
                j = j + 1
            end
            if same and j - i > 1 then
                e.note = why
                for k = i, j - 1 do list[k].secWhy = true end
            end
            i = j
        end
    end

    -- The settings window as the player sees it: its click area (the main
    -- frame also holds the backdrop's shadow margin, 1500 x 1154 against
    -- 1300 x 946 seen).
    function Take.DlgWindow()
        return EllesmereUI._clickArea or EllesmereUI._mainFrame
    end

    -- The columns follow this open's widest name and widest values: the
    -- dialog is as wide as they need, at least 690, at most the settings
    -- window less 80; short of room the names give first (down to 40 %),
    -- then the values. GUTTER stays clear on the right for the scrollbar.
    -- entries: { it, kind, short } as OpenDialog lists them.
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
            local nw = Wd(m, e.short or kind and it.basePart or it.part) + (e.short and Take.IND or 0) + (it.icon and 22 or 0) + ((it.grp or it.gone) and 32 or 0)
            nameMax = math.max(nameMax, nw)
            aMax = math.max(aMax, Wd(m, it.a) + (it.aR and SW + 4 or 0))
            local bt, bsw = it.b .. (it.bTailText or ""), it.bR
            if kind == "rm" then
                bt = it.baseA ~= nil and (tostring(it.baseA) .. " " .. EllesmereUI.L("(base)")) or EllesmereUI.L("Base value")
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
        aMax, bMax = math.min(math.ceil(aMax) + 1, 260), math.min(math.ceil(bMax) + 1, 260)
        nameMax = math.ceil(nameMax) + 1
        local G = Take.GUTTER
        -- box and gap, 16 before A's value, the arrow (28 from A's end to B), the gutter
        local fixed = 30 + 16 + 28 + G
        local win = Take.DlgWindow()
        local ww = win and win.GetWidth and win:GetWidth()
        local maxList = ((type(ww) == "number" and ww > 0) and ww - 80 or 900) - 2 * PAD
        local minList = math.min(690 - 2 * PAD, maxList)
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

    -- The dialog's height follows its list (listH): head Take.TOP, the list, 16 to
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
    -- Centred, the dialog's edges can lie between two pixels (an odd size):
    -- every 1px line in it was then drawn 2px on one side. Moved onto them.
    function Take.DlgSnap()
        local f, win = dlg, Take.DlgWindow()
        local es, perfect = f:GetEffectiveScale(), EllesmereUI.PP and EllesmereUI.PP.perfect
        if not (win and win.IsShown and win:IsShown() and type(perfect) == "number" and es and es > 0) then return end
        local l, t, px = f:GetLeft(), f:GetTop(), perfect / es
        if not (l and t) then return end
        f:ClearAllPoints()
        f:SetPoint("CENTER", win, "CENTER", math.floor(l / px + 0.5) * px - l, math.floor(t / px + 0.5) * px - t)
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
        if f._msgStd then f._msg:SetText(Take.FootText(nOv, nRm, f._nBars, 88, 2)) end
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
        local need = Take.TOP + listH + 16 + footH
        local h = math.max(260, need <= maxH and need + 2 or maxH)
        PP.Size(f, DLG_W, h)
        Take.DlgSnap()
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
        PP.Point(f._sf, "TOPLEFT", f, "TOPLEFT", PAD, -Take.TOP)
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
        local t1 = EllesmereUI.MakeFont(f, Take.FONT.title, "", 1, 1, 1)
        PP.Point(t1, "TOPLEFT", f, "TOPLEFT", PAD, -17)
        t1:SetText(EllesmereUI.L("Import from"))
        f._pillB = Take.Pill(f, true, 22, Take.FONT.pill)
        f._pillB:SetPoint("LEFT", t1, "RIGHT", 8, 0)
        local t2 = EllesmereUI.MakeFont(f, Take.FONT.title, "", 1, 1, 1)
        t2:SetPoint("LEFT", f._pillB, "RIGHT", 8, 0)
        t2:SetText(EllesmereUI.L("into"))
        f._pillA = Take.Pill(f, false, 22, Take.FONT.pill)
        f._pillA:SetPoint("LEFT", t2, "RIGHT", 8, 0)
        local sub = EllesmereUI.MakeFont(f, Take.FONT.sub, nil, 0.54, 0.54, 0.57, 1)
        PP.Point(sub, "TOPLEFT", f, "TOPLEFT", PAD, -42)
        sub:SetJustifyH("LEFT")
        sub:SetWordWrap(false)
        sub:SetWidth(LIST_W)
        f._sub = sub
        local hr = f:CreateTexture(nil, "ARTWORK")
        hr:SetColorTexture(1, 1, 1, 0.1)
        PP.Point(hr, "TOPLEFT", f, "TOPLEFT", 0, -62)
        PP.Size(hr, DLG_W, 1)
        -- column heads over the list: the setting, A's value, B's value
        local cols = CreateFrame("Frame", nil, f)
        PP.Point(cols, "TOPLEFT", f, "TOPLEFT", PAD, -66)
        PP.Size(cols, LIST_W, 24)
        local cs = EllesmereUI.MakeFont(cols, Take.FONT.head, nil, 0.7, 0.7, 0.72, 1)
        cs:SetPoint("LEFT", cols, "LEFT", 30, 0)
        cs:SetText(string.upper(EllesmereUI.L("Settings")))
        f._cols, f._hr, f._hr2 = cols, hr, nil
        -- the head box ticks every importable line or none; a removal is
        -- only ever ticked on its own line
        local allBtn = CreateFrame("Button", nil, cols)
        PP.Size(allBtn, 26, 24)
        PP.Point(allBtn, "LEFT", cols, "LEFT", 0, 0)
        local allBox, _, _, allApply = EllesmereUI.BuildCheckboxControl(allBtn, allBtn:GetFrameLevel() + 1)
        PP.Point(allBox, "TOPLEFT", allBtn, "TOPLEFT", 4, -3)
        -- some ticked: a short dash in the empty box
        local dash = Take.BoxDash(allBox)
        allBtn:SetScript("OnClick", function()
            -- every importable line ticked: clear all; else tick them (a
            -- removal stays a choice of its own line)
            local all = true
            -- a setting that only imports alone gives way
            if f._aloneOn then f._ticked, f._aloneOn, f._aside = {}, nil, nil end
            for _, ln in ipairs(f._lines) do
                if ln._alone and ln:IsShown() then ln._apply(false, false) end
                if ln:IsShown() and ln._key and not (ln._rm or ln._withBar or ln._glowOff or ln._alone) and not f._ticked[ln._key] then all = false end
            end
            for _, ln in ipairs(f._lines) do
                if ln:IsShown() and ln._key and not ln._alone and (all or not (ln._rm or ln._withBar or ln._glowOff)) then
                    f._ticked[ln._key] = (not all) or nil
                    ln._apply(not all, false)
                end
            end
            UpdateCount()
        end)
        f._allBtn, f._allApply, f._allDash = allBtn, allApply, dash
        f._colA = Take.Pill(cols, false, 18, Take.FONT.head)
        f._colA:SetPoint("RIGHT", cols, "LEFT", COL_A, 0)
        f._colB = Take.Pill(cols, true, 18, Take.FONT.head)
        f._colB:SetPoint("LEFT", cols, "LEFT", COL_B - 8, 0)
        local hr2 = f:CreateTexture(nil, "ARTWORK")
        hr2:SetColorTexture(1, 1, 1, 0.14)
        PP.Point(hr2, "TOPLEFT", f, "TOPLEFT", PAD, -90)
        PP.Size(hr2, LIST_W, 1)
        f._hr2 = hr2
        local sf = CreateFrame("ScrollFrame", nil, f)
        PP.Point(sf, "TOPLEFT", f, "TOPLEFT", PAD, -Take.TOP)
        local child = CreateFrame("Frame", nil, sf)
        PP.Size(child, LIST_W, 1)
        sf:SetScrollChild(child)
        -- the house scrollbar (thumb, smooth wheel)
        f._thumb = EllesmereUI.AttachSmoothScrollbar(sf, { step = ROW_H * 3, child = child })
        f._sf, f._list, f._lines = sf, child, {}
        -- Take.DlgCols measures with these: a line's name/value font and its tag's
        f._meas = EllesmereUI.MakeFont(f, Take.FONT.row, nil, 1, 1, 1, 0)
        f._measTag = EllesmereUI.MakeFont(f, Take.FONT.head, nil, 1, 1, 1, 0)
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
        local msg = EllesmereUI.MakeFont(f, Take.FONT.foot, nil, dim.r, dim.g, dim.b, dim.a)
        msg:SetWidth(Take.DLG_TEXT_W)
        msg:SetJustifyH("LEFT")
        f._msg = msg
        local note = EllesmereUI.MakeFont(f, Take.FONT.foot, nil, WARN[1], WARN[2], WARN[3], 1)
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
        cancel._lbl:SetText(EllesmereUI.L("Cancel"))
        cancel:SetScript("OnClick", function() Close() end)
        EllesmereUI:RegisterOnHide(function() Close() end)
        return f
    end

    -- only: { [bar key] = true } (a bar menu's CompareImportEntry; false: its
    -- line too, not ticked): only those
    -- bars ticked (else a CDM bar is not: it takes spells off A's bars); { list = true }: only the CDM bar's spell list;
    -- { glow = key }: only that button's glows. The dialog then shows only
    -- those, with the other specs of such a bar.
    function Take.Only(only, it)
        return (it.tbbKey and only[it.tbbKey] ~= nil) or (it.withBar and only[it.withBar]) or (it.list and only.list)
            or (it.glowKey and it.glowKey == only.glow) or false
    end
    function Take.OpenDialog(only)
        if Blocked(true) or IsExcludedPage() then return end
        local slots = MarkAsks(Take.PageSnap())
        dlg = dlg or BuildDialog()
        dlg._ticked, dlg._nImport, dlg._ovKeys, dlg._rmKeys = {}, 0, {}, {}
        dlg._aloneOn, dlg._aside = nil, nil
        -- Keys first, in slot order (Confirm finds them again in that order);
        -- then the lines: base settings, A's override, removals from it.
        dlg._items, dlg._nBars, dlg._tiles, dlg._grpKeys = {}, 0, {}, {}
        local seen, undoable, barLine = {}, false, {}
        local lists = { base = {}, ov = {}, rm = {} }
        for _, s in ipairs(slots) do
            local sec = SectionOf(s.frame) or s.title
            for _, it in ipairs(s.items) do
                local key = Key(s, it, seen)   -- for every item: Confirm counts them alike
                if not only or Take.Only(only, it) then
                    local e = { sec = sec, it = it, key = key, note = s.note, tip = s.tip, foot = s.tipFoot }
                    dlg._items[e.key] = it
                    if it.tbbKey then dlg._tiles[it.tbbKey] = e.key end
                    if it.grp then
                        local keys = dlg._grpKeys[it.grp] or {}
                        dlg._grpKeys[it.grp], keys[#keys + 1] = keys, e.key
                    end
                    if it.cdmBar then barLine[it.tbbKey] = e.key; dlg._nBars = dlg._nBars + 1 end
                    -- a removal: B holds nothing for it (it.rm); importable ones carry no raw
                    local kind = it.ovr and ((it.rm or (not it.reason and it.raw == nil)) and "rm" or "ov") or "base"
                    local list = lists[kind]
                    list[#list + 1] = e
                    if kind == "ov" then dlg._ovKeys[e.key] = true end
                    if kind == "rm" then dlg._rmKeys[e.key] = true end
                    if not it.reason then
                        -- removing one of A's overrides is never ticked for the user
                        local pick = not it.offByDefault
                        if only then pick = it.tbbKey and only[it.tbbKey] or it.list and only.list or it.glowKey and it.glowKey == only.glow end
                        if kind ~= "rm" and pick then dlg._ticked[e.key] = true end
                        dlg._nImport = dlg._nImport + 1
                        if not it.noUndo then undoable = true end
                    end
                end
            end
        end
        local all = {}
        for _, kind in ipairs({ "base", "ov", "rm" }) do
            -- a section's lines in a row: a prefix they share is named once
            local run = {}
            for i, e in ipairs(lists[kind]) do
                if not e.it.withBar then run[#run + 1] = e end
                local nx = lists[kind][i + 1]
                if not nx or nx.sec ~= e.sec then
                    Take.Prefix(run, function(x) return plain(kind ~= "base" and x.it.basePart or x.it.part) end)
                    run = {}
                end
                if not e.it.withBar then all[#all + 1] = e end
                e.kind = kind ~= "base" and kind or nil
            end
        end
        -- the heads with a note of their own (blocks, a section's first note line)
        local heads = {}
        local G0 = S.ovName or "?"
        if #lists.ov > 0 then heads[#heads + 1] = { EllesmereUI.Lf("Override '%1$s'", G0), EllesmereUI.L("Written to the override group") } end
        if #lists.rm > 0 then heads[#heads + 1] = { EllesmereUI.Lf("Remove from override '%1$s'", G0), EllesmereUI.Lf("Not in '%1$s'", S.bName or "?") } end
        for _, kind in ipairs({ "base", "ov", "rm" }) do
            Take.SecWhy(lists[kind])
            for _, e in ipairs(lists[kind]) do
                if e.note then heads[#heads + 1] = { e.sec or "", (e.note:match("^([^\n]*)")) } end
                if e.head then heads[#heads + 1] = { e.head } end
            end
        end
        -- the group lines' widest texts, for the columns only
        local cols = {}
        for i, e in ipairs(all) do cols[i] = e end
        for g, keys in pairs(dlg._grpKeys) do
            for _, x in ipairs(g.gone) do cols[#cols + 1] = { it = x } end
            cols[#cols + 1] = { it = { part = EllesmereUI.Lf("%1$s (group)", g.name), a = EllesmereUI.Lf("%1$d bars", g.have), b = g.mode == "new" and EllesmereUI.L("New group") or EllesmereUI.Lf("%1$s (+%2$d)", EllesmereUI.Lf("%1$d bars", g.have + #keys), #keys) } }
        end
        Take.DlgCols(cols, heads)
        -- the spec names of new bars share a column
        dlg._specW = 0
        local mt = Line(1)._subN
        for _, it in pairs(dlg._items) do
            local sp = it.row and it.row.spec
            for _, x in ipairs(it.rows or {}) do sp = sp or x.spec end
            if sp then
                mt:SetText(esc(sp))
                dlg._specW = math.max(dlg._specW, math.ceil(mt:GetStringWidth() or 0))
            end
        end
        local n, y = 0, 0
        local prevAt, prevKey   -- the setting's line before: its top, its tile key
        local function Run(list, kind)
            local last, grp
            for i, e in ipairs(list) do
                if e.sec ~= last then
                    last = e.sec
                    n = n + 1
                    Dress(Line(n), y, HEAD_H, e.sec, nil, nil, kind and "sub", e.note, e.tip, e.foot)
                    y = y + HEAD_H
                end
                if e.head then
                    n = n + 1
                    Dress(Line(n), y, HEAD_H, e.head, nil, nil, "pre")
                    y = y + HEAD_H
                end
                local it = e.it
                if it.grp and it.grp ~= grp then n, y = Take.GroupLine(n, y, it.grp) end
                grp = it.grp
                if it.withBar then
                    n, y = Take.SubLines(n, y, it.row, barLine[it.withBar], it, e.key)
                    if it.last then n, y = Take.SubLines(n, y, it.last, barLine[it.withBar]) end
                else
                    n = n + 1
                    local linked, own = Take.Linked(it) and prevAt ~= nil, prevKey == it.under
                    -- the chain needs a note's height between the two boxes
                    if linked and own then y = math.max(y, prevAt + ROW_H + Take.NOTE_H) end
                    Dress(Line(n), y, ROW_H, nil, it, e.key, kind, nil, nil, nil, e.short)
                    local ln = dlg._lines[n]
                    ln._linkFrom, ln._linkIcon = linked and prevAt + (ROW_H + Take.BOX) / 2 or nil, own
                    prevAt, prevKey = y, it.tbbKey
                    if kind == "rm" and not it.reason then dlg._lines[n]._apply(false, false) end
                    y = y + ROW_H
                    if it.reason and not e.secWhy then n, y = Take.WhyLine(n, y, it) end
                    if it.rows and #it.rows > 0 then
                        dlg._lines[n]._sep:Hide()
                        for _, x in ipairs(it.rows) do
                            if x.anchor then x.line = ln end
                            n, y = Take.SubLines(n, y, x, e.key)
                        end
                    end
                end
                -- a new bar's block ends with the rule and some air
                local nx = list[i + 1]
                if nx and Take.Linked(nx.it) then
                    dlg._lines[n]._sep:Hide()
                elseif (it.cdmBar or it.withBar or (it.rows and #it.rows > 0)) and not (nx and nx.it.withBar) then
                    dlg._lines[n]._sep:Show()
                    y = y + 4
                elseif it.grp and not (nx and nx.it.grp == it.grp) then
                    y = y + 4
                end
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
                    Dress(Line(n), y + 2, HEAD_H, EllesmereUI.Lf("Override '%1$s'", G), nil, nil, "ov",
                        EllesmereUI.L("Written to the override group"))
                else
                    Dress(Line(n), y + 2, HEAD_H, EllesmereUI.Lf("Remove from override '%1$s'", G), nil, nil, "rm",
                        EllesmereUI.Lf("Not in '%1$s'", S.bName or "?"), EllesmereUI.Lf("'%1$s' has no override for these settings.", S.bName or "?"),
                        EllesmereUI.Lf("Tick a setting to remove its override from '%1$s'; the base value applies again. Nothing is removed unless ticked.",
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
            local waits = false
            for _, it in pairs(dlg._items) do waits = waits or it.waits ~= nil end
            dlg._msgBase = waits and EllesmereUI.L("Import these settings one at a time.") or EllesmereUI.L("Nothing on this page can be imported.")
        elseif not undoable then
            -- only one noUndo row is left to import (MarkAsks)
            dlg._msgBase = EllesmereUI.L("The ticked settings cannot be undone.")
        else
            dlg._msgStd = true
        end
        dlg._msg:SetText(not dlg._msgStd and dlg._msgBase or "")   -- UpdateCount writes the rest
        local module = EllesmereUI:GetActiveModule()
        local synced = EllesmereUI.IsProfileSynced
        if module and synced and synced(module, S.aName) then
            dlg._note:SetText(EllesmereUI.Lf("'%1$s' is synced for this module: the synced profiles get these values at the next logout or profile switch.", S.aName))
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
            dlg._msg:SetText(EllesmereUI.L("Not in combat. Nothing was changed."))
            return
        end
        if Blocked(true) then dlg._close(); return end
        local slots = MarkAsks(Take.PageSnap())
        local before = TakeableKeys(slots)
        local items, seen = {}, {}
        -- alone: what a setting that only imports alone, or one undo never
        -- records, sends the way of its row's card, which asks first
        local alone, own = nil, {}
        for _, s in ipairs(slots) do
            for i, it in ipairs(s.items) do
                local key = Key(s, it, seen)
                if dlg._ticked[key] and (it.waits or (it.noUndo and not it.reason)) then
                    alone = alone or it.alone or s
                    if alone == (it.alone or s) then own.frame = s.frame; own[i] = true end
                elseif not it.reason and dlg._ticked[key] then
                    items[#items + 1] = it
                end
            end
        end
        dlg._close()
        if alone and #items == 0 then
            return Take.Badge(own.frame, function(_, i) return own[i] end)
        end
        if #items == 0 then return end
        local page = EllesmereUI:GetActivePage()
        local n, rebuild, wrote = Apply(items, items[1].frame, page and L(page) or nil,
            EllesmereUI.Lf("Import from '%1$s'", ShortName(S.bName)))
        -- the CDM bars that came, each with its spells per spec
        local added, withRows, byKey = {}, false, {}
        for _, it in ipairs(items) do
            if it.cdmBar and Spells.CdmBarAt(it.tbbKey) then
                local b = { key = it.tbbKey, name = it.part, never = it.never, tips = {} }
                added[#added + 1], byKey[b.key] = b, b
            end
            local b = byKey[it.tbbKey or it.withBar or false]
            if b and it.count > 0 then
                b.tips[#b.tips + 1] = Take.TipLine(Take.TIP_DIM, it.specName .. ":") .. " "
                    .. (it.count == 1 and EllesmereUI.L("1 spell") or EllesmereUI.Lf("%1$d spells", it.count))
            end
            if not (it.cdmBar or it.withBar) then withRows = true end
        end
        for _, b in ipairs(added) do
            if b.never then b.tips[#b.tips + 1] = Take.TipLine(Take.TIP_WARN, EllesmereUI.L("Hidden: bar visibility is \"Never\"")) end
            b.tip = Take.TipLine(Take.TIP_NAME, b.name) .. (#b.tips > 0 and ("\n" .. table.concat(b.tips, "\n")) or "")
        end
        if wrote then
            After(before, n, items, rebuild, n == 0 and #items == 1 and items[1].asks, #added > 0 and added or nil, withRows)
        end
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
-- A page's settings while the peeked entry is only in A: "Not in '<B>'" on
-- parent at y in their place, true; nil else.
function EllesmereUI.ComparePeekNote(parent, y)
    if not EllesmereUI.ComparePeekGone() then return nil end
    local fs = EllesmereUI.MakeFont(parent, 14, nil, 1, 1, 1, 0.75)
    fs:SetPoint("TOP", parent, "TOP", 0, y)
    fs:SetText(EllesmereUI.Lf("Not in '%1$s'", (tostring(S.bName or "?"):gsub("|", "||"))))
    return true
end
function EllesmereUI.CompareKeepOpen(key, isOpen, open)
    if EllesmereUI._prebuilding or key == nil then return end
    PeekKeep.open[key] = { isOpen = isOpen, open = open }
end
do
    -- f is shown; hidden branches (the cached pages) are not searched.
    local function Scrolls(f, out)
        if f.GetObjectType and f:GetObjectType() == "ScrollFrame" then out[#out + 1] = f end
        for _, kid in ipairs({ f:GetChildren() }) do
            if kid:IsShown() then Scrolls(kid, out) end
        end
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

-- What a CDM page built or redrawn under B reads as B's spells: its own copy
-- of the current spec's, since the icon preview writes the live bar's icons
-- into the list it draws. Nil on other modules.
function Spells.Scratch()
    if not S.spellB or EllesmereUI:GetActiveModule() ~= CDM_FOLDER then return nil end
    local ns = EllesmereUI._ModuleNS and EllesmereUI._ModuleNS[CDM_FOLDER]
    local key = ns and ns.GetActiveSpecKey and ns.GetActiveSpecKey()
    local t = {}
    for k, v in pairs(S.spellB) do t[k] = k == key and EllesmereUI.Lite.DeepCopy(v) or v end
    return t
end
-- A typed value not yet entered is written on focus loss: now, into A, not
-- while the page is built under B.
function Take.DropFocus()
    local f = GetCurrentKeyBoardFocus and GetCurrentKeyBoardFocus()
    if f then f:ClearFocus() end
end

-- An entry B lacks (inB false): the widgets stay on A, the peek only strikes
-- its name, since B has nothing to show for it.
StartPeek = function()
    if not S.active or S.peeking or Take.Pv or IsExcludedPage() then return end
    Take.DropFocus()
    S.peeking = true
    Ov.PeekSwap(true)
    Spells.ClearMarks()   -- the preview may repaint B's icons in the same slots
    UpdateShows()
    S.peekBuild = true
    Spells.GlowPeek()
    local keep = PeekKeep.Snap()
    local ok, inB = UnderBKey(EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage(), function()
        -- The build reports its own errors (RunPagePass); the re-read runs anyway.
        S.peekBuilding = true
        pcall(EllesmereUI.RefreshPage, EllesmereUI, true)
        S.peekBuilding = nil
        RefreshWidgetsQuietly()
        PeekKeep.PutOpen(keep)   -- an editor reopened reads B too
    end, Spells.Scratch)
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
                UnderBKey(EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage(), repaint, Spells.Scratch)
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
    local built = S.peekBuild
    if built then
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
    -- marked above already, except the Cooldown Manager's icons: drawn again since
    if not built or EllesmereUI:GetActiveModule() == CDM_FOLDER then RequestWalk() end
end

-------------------------------------------------------------------------------
--  Preview of an entry only in B ("Only in" rows of Data Bars and CDM Bars):
--  the page is built under B for B's entry and stands until Back, Import, a
--  page switch, a rebuild by something else (undo) or the end of Compare
--  (Take.Pv). Its widgets write A once the build is
--  done, so a guard over the content takes every click (the wheel still
--  scrolls); the banner at its top imports or goes back. Marks stay off.
-------------------------------------------------------------------------------
Take.PV_TINT = 0.02
-- fn under B with the previewed entry selected; A's selection comes back.
function Take.InPreview(fn)
    local pv, PV = Take.Pv, EllesmereUI.PageVariants
    local v = pv and PV and PV(pv.module, pv.page)
    if not v and not (pv and pv.empty) then return false end   -- empty: A lists nothing, no selection to put back
    S.spellDraw = Spells.Scratch()
    local ok = UnderB(function()
        local vb = PV(pv.module, pv.page)
        if not vb then return end
        vb.setter(pv.key)
        if EllesmereUI.RunCompareRebinds then EllesmereUI.RunCompareRebinds() end
        fn()
    end)
    if v and v.restore then pcall(v.restore) elseif v then pcall(v.setter, v.currentKey) end
    return ok
end
-- The CDM icon preview is redrawn by the running game (every reanchor):
-- while the page preview stands, each redraw reads B. The rebuild that ends
-- the preview sets Update anew.
function Take.HoldIcons(pf)
    local own = pf and pf.Update
    if not own then return end
    pf.Update = function(...)
        if not Take.Pv or S.swapped then return own(...) end
        local a = { n = select("#", ...), ... }
        Take.InPreview(function() own(unpack(a, 1, a.n)) end)
    end
end
-- The page's selector (and what stands beside it, btn._cmpBeside) while a
-- preview stands: unseen under the banner, its place kept, so the header
-- keeps its height. on again after a header rebuild: hidden again.
function Take.HideSelectors(on)
    local was = Take.pvHidden or {}
    if on then
        local pv = Take.Pv
        local function Hide(f, a)
            if was[f] == nil then was[f] = f:GetAlpha() end
            f:SetAlpha(a or 0)
        end
        -- a page of tiles leaves room for the banner: its selector says where
        -- the entry belongs
        local tiles = Take.TilePage()
        for btn, info in pairs(tiles and {} or menuButtons) do
            if info.folder == pv.module and info.page == pv.page then
                Hide(btn)
                for _, f in ipairs(btn._cmpBeside or {}) do Hide(f) end
            end
        end
        if previewHint then previewHint:Hide() end
        Take.pvHidden = was
        if banner and banner._peek then Hide(banner._peek, 0.35) end
        if banner and banner._take then Hide(banner._take, 0.35) end
    else
        for f, a in pairs(was) do f:SetAlpha(a) end
        Take.pvHidden = nil
    end
end
-- The wheel turns the innermost list under the cursor (f or inside it): some
-- pages scroll in frames of their own. True when one took it.
function Take.WheelTo(f, delta)
    for _, k in ipairs({ f:GetChildren() }) do
        if k:IsVisible() and k:IsMouseOver() and Take.WheelTo(k, delta) then return true end
    end
    local fn = f:GetObjectType() == "ScrollFrame" and f:GetScript("OnMouseWheel")
    if fn then fn(f, delta) end
    return fn and true or false
end
-- True while the page is built for a preview. A page of tiles is built under A
-- (its list stays) and hands its left part to ComparePreviewPart: built under
-- B with the entry selected, fn(true). Everywhere else fn just runs. A
-- rebuild by something else (undo) is A's alone.
function EllesmereUI.ComparePreviewing() return Take.Pv ~= nil and not Take.Pv.ready end
-- The group B keeps the previewed entry in, while the left part is built.
function EllesmereUI.ComparePreviewGroup() return EllesmereUI.ComparePreviewing() and Take.Pv.group or nil end
function EllesmereUI.ComparePreviewPart(fn)
    local pv = Take.Pv
    if not (pv and pv.tiles) or pv.ready or S.swapped then return fn() end
    local list = EllesmereUI._widgetRefreshList
    local n0 = #list
    Take.InPreview(function() fn(true) end)
    pv.own = {}
    for i = n0 + 1, #list do pv.own[#pv.own + 1] = list[i] end
end
-- Reads what shows B once more under B: the page, or a tile page's left part.
-- The Editing Spec beside it keeps A's view.
function Take.RereadPv()
    local pv = Take.Pv
    if not pv.tiles then Take.InPreview(RefreshWidgetsQuietly); return end
    Take.InPreview(function()
        for _, fn in ipairs(pv.own or {}) do pcall(fn) end
        local repaint = PreviewRepaint(pv.module)
        if repaint then pcall(repaint) end
    end)
    for btn, info in pairs(menuButtons) do
        if btn._cmpSel == info and info.folder == pv.module and info.page == pv.page and btn._refreshLabel then
            pcall(btn._refreshLabel)
        end
    end
end
-- A click on the cover over a tile page: the arrow at a list's edge, another
-- ghost (its preview), or one of A's tiles (the preview ends, it is selected).
function Take.PvClick()
    local pv = Take.Pv
    if not (pv and pv.tiles) then return end
    local hit, key, ghost
    for _, sf in ipairs(Take.Lists()) do
        local m = sf._euiCmpMore
        if m and m._btn:IsShown() and m._btn:IsMouseOver() then m.Go(); return end
    end
    hit, key, ghost = Take.TileUnder()
    if not hit or (ghost and key == pv.key) then return end
    local click = hit:GetScript("OnClick")
    if not click then return end
    Take.KeepLists(function()
        Take.PvDown()
        S.peekBuild = nil
        click(hit, "LeftButton")
        -- no preview came: the page is A's again
        if ghost and not Take.Pv and S.active then EllesmereUI:RefreshPage(true) end
    end)
end
function Take.TileUnder()
    local hit, key, ghost
    Take.EachTile(function(tile, k, e)
        local child = tile:GetParent()
        local sf = child and child:GetParent()
        if tile:IsMouseOver() and sf and sf:IsMouseOver() then hit, key, ghost = tile, k, e end
    end)
    return hit, key, ghost
end
-- The preview is over: guard and banner go, the selector is seen again.
function Take.PvDown()
    Take.Pv = nil
    if Take._pvGuard then Take._pvGuard:Hide() end
    Take.HideSelectors(false)
end
function Take.PreviewGuard()
    local g = Take._pvGuard
    if g then return g end
    local sf = EllesmereUI._scrollFrame
    local area = sf and sf:GetParent()
    if not area then return nil end
    g = CreateFrame("Frame", nil, area)
    g:SetFrameLevel(math.min(9000, area:GetFrameLevel() + 500))
    g:EnableMouse(true)
    g:EnableMouseWheel(true)
    g:SetScript("OnMouseWheel", function(_, delta)
        Take.WheelTo(EllesmereUI._scrollFrame, delta)
    end)
    g:SetScript("OnMouseUp", function(_, button) if button == "LeftButton" then Take.PvClick() end end)
    -- the tile under the cursor, as its own hover
    g._hov = g:CreateTexture(nil, "ARTWORK")
    g._hov:SetColorTexture(1, 1, 1, 0.05)
    g._hov:Hide()
    g:SetScript("OnUpdate", function()
        local pv = Take.Pv
        if not (pv and pv.tiles) then return end
        local tile, key, ghost
        if g:IsMouseOver() then tile, key, ghost = Take.TileUnder() end
        if ghost and key == pv.key then tile = nil end
        if tile == g._over then return end
        g._over = tile
        g._hov:SetShown(tile ~= nil)
        if tile then
            g._hov:ClearAllPoints()
            g._hov:SetAllPoints(tile)
        end
    end)
    local shade = g:CreateTexture(nil, "BACKGROUND")
    shade:SetPoint("TOPLEFT", g, "TOPLEFT", 0, 0)
    g._shade = shade
    shade:SetColorTexture(0, 0, 0, 0.15)
    -- page and preview strip lightly tinted in the compare colour
    g._tint = g:CreateTexture(nil, "BACKGROUND", nil, 1)
    g._tint:SetAllPoints(shade)
    g._tint:SetColorTexture(CMP_R, CMP_G, CMP_B, Take.PV_TINT)
    local bar = CreateFrame("Frame", nil, g)
    bar:SetPoint("TOPLEFT", g, "TOPLEFT", 0, 0)
    bar:SetPoint("TOPRIGHT", g, "TOPRIGHT", 0, 0)
    PP.Height(bar, 34)
    bar:SetFrameLevel(g:GetFrameLevel() + 2)
    bar:EnableMouse(true)
    local bg = bar:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.05, 0.94)
    local line = bar:CreateTexture(nil, "ARTWORK")
    line:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
    line:SetPoint("BOTTOMLEFT", bar, "BOTTOMLEFT", 0, 0)
    line:SetPoint("BOTTOMRIGHT", bar, "BOTTOMRIGHT", 0, 0)
    PP.Height(line, 1)
    g._txt = EllesmereUI.MakeFont(bar, 12, nil, CMP_R, CMP_G, CMP_B, 1)
    g._txt:SetPoint("LEFT", bar, "LEFT", 14, 0)
    g._back = CreateFrame("Button", nil, bar)
    PP.Size(g._back, 64, 22)
    PP.Point(g._back, "RIGHT", bar, "RIGHT", -10, 0)
    g._back:SetFrameLevel(bar:GetFrameLevel() + 2)
    EllesmereUI.MakeStyledButton(g._back, EllesmereUI.L("Back"), 11, EllesmereUI.WB_COLOURS, function() Take.EndPreview() end)
    g._imp = CreateFrame("Button", nil, bar)
    PP.Size(g._imp, 64, 22)
    PP.Point(g._imp, "RIGHT", g._back, "LEFT", -8, 0)
    g._imp:SetFrameLevel(bar:GetFrameLevel() + 2)
    EllesmereUI.MakeStyledButton(g._imp, EllesmereUI.L("Import"), 11, Take.BTN_COLOURS, function()
        local fn = Take.Pv and Take.Pv.onImport
        Take.EndPreview()
        if fn then fn() end
    end)
    g:Hide()
    Take._pvGuard = g
    return g
end

-- key: the entry in B's selector; label: its name; onImport (optional): the
-- import the banner offers; group: where B keeps it, when that is not the view
-- shown. False when no preview starts.
function EllesmereUI.ComparePreviewEntry(key, label, onImport, group)
    if not (S.active and S.passDone) or S.peeking or Take.Pv or IsExcludedPage() then return false end
    Take.DropFocus()
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    local PV = EllesmereUI.PageVariants
    local v = PV and module and page and PV(module, page)
    local empty = not v and module and page and EllesmereUI._compareCards and EllesmereUI._compareCards[module]
        and EllesmereUI._compareCards[module][page] or false
    local g = (v or empty) and Take.PreviewGuard()
    if not g then return false end
    Take.Pv = { key = key, module = module, page = page, onImport = onImport, group = group, empty = empty, tiles = Take.TilePage() ~= nil }
    for region in pairs(marked) do HideMark(region) end
    Spells.ClearMarks()
    S.peekBuild = true   -- the RefreshPage hook neither walks nor marks
    local ok
    if Take.Pv.tiles then
        -- the page under A, its left part under B (ComparePreviewPart)
        Take.KeepLists(function() pcall(EllesmereUI.RefreshPage, EllesmereUI, true) end)
        ok = Take.Pv.own ~= nil
        if ok then Take.RereadPv() end
    else
        ok = Take.InPreview(function()
            pcall(EllesmereUI.RefreshPage, EllesmereUI, true)
            RefreshWidgetsQuietly()
        end)
    end
    if not ok then Take.EndPreview(); return false end
    if module == CDM_FOLDER then Take.HoldIcons(EllesmereUI._cdmHeaderPreview) end
    Take.Pv.ready = true
    Take.HideSelectors(true)
    local sf, hdr = EllesmereUI._scrollFrame, EllesmereUI._contentHeader
    g:ClearAllPoints()
    g:SetPoint("TOPLEFT", (hdr and hdr:IsShown()) and hdr or sf, "TOPLEFT", 0, 0)
    g:SetPoint("BOTTOMRIGHT", sf, "BOTTOMRIGHT", 0, 0)
    -- a list of A's keeps its own look
    local lists = Take.Pv.tiles and Take.Lists() or {}
    local x, right = lists[1] and lists[1]:GetLeft(), g:GetRight()
    g._shade:SetPoint("BOTTOMRIGHT", g, "BOTTOMRIGHT", x and right and math.min(0, x - right) or 0, 0)
    g._over = nil
    g._hov:Hide()
    g._txt:SetText(group and EllesmereUI.Lf("Preview of '%1$s' (%2$s) from '%3$s' (read only)", tostring(label or key), group, ShortName(S.bName))
        or EllesmereUI.Lf("Preview of '%1$s' from '%2$s' (read only)", tostring(label or key), ShortName(S.bName)))
    g._imp:SetShown(onImport ~= nil)
    g:Show()
    if Take.TilePage() then
        -- a preview picture drawn a frame later is drawn under A (StartPeek)
        local repaint = PreviewRepaint(module)
        local function Again(more)
            local pv = Take.Pv
            if not (pv and pv.key == key and pv.page == page) then return end
            Take.ScrollToTile(key)
            Take.MoreMarks()   -- no walk while the preview stands
            if repaint then Take.InPreview(repaint) end
            if more then C_Timer.After(0, function() Again(false) end) end
        end
        C_Timer.After(0, function() Again(true) end)
    end
    -- the window's compare frame stays in sight over the banner's end
    if winFrame then winFrame:SetFrameLevel(g:GetFrameLevel() + 20) end
    return true
end

-- quiet: the page is built anew by the caller (a page switch, End).
function Take.EndPreview(quiet)
    local pv = Take.Pv
    if not pv then return end
    Take.PvDown()
    if quiet then
        -- a switched-away page is not kept as B built it
        pcall(EllesmereUI.InvalidateModulePageCache, EllesmereUI, pv.module)
        return
    end
    S.peekBuild = nil
    if S.active then
        S.filterPending = true
        Take.KeepLists(function() pcall(EllesmereUI.RefreshPage, EllesmereUI, true) end)
    end
end

-- The room a page without a header leaves at its top for the banner.
function EllesmereUI.ComparePreviewTop()
    local hdr = EllesmereUI._contentHeader
    return EllesmereUI.ComparePreviewing() and not (hdr and hdr:IsShown()) and 34 or 0
end

-------------------------------------------------------------------------------
--  Entries only in B on the pages that list theirs as tiles (Buff Manager,
--  Debuff Manager, Player Aura Bars): a pale tile at the list's end. A page
--  registers EllesmereUI._compareTiles[folder][page] = { entries(profile) ->
--  { key, bucket, src, name, group (inherited: its name), kind }, face(src),
--  why(e), room(bucket), rows(e) (dialog notes; { anchor = name, key }), with(e),
--  has(e), add(e), settle(e), after, keep, title, new }.
-------------------------------------------------------------------------------
Take.tilesDrawn = {}
function Take.TilePage()
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    local t = module and EllesmereUI._compareTiles and EllesmereUI._compareTiles[module]
    t = t and page and t[page] or nil
    return t, module, t and (module .. FS .. page)
end
-- B's entries A lacks in the view on screen (its bucket, then the groups it
-- inherits); nil while the page shows B or Compare is off.
function Take.TileList()
    local t, module, id = Take.TilePage()
    if not (t and S.active and S.passDone) or S.swapped or (S.peeking and not S.peekGone) then return nil, t, id end
    local live, copy, have, out = LiveProfileOf(module), S.copies[module], {}, {}
    if not (live and copy) then return nil, t, id end
    for _, e in ipairs(t.entries(live)) do have[e.key] = true end
    for _, e in ipairs(t.entries(copy)) do
        if not have[e.key] then
            e.why = t.why and t.why(e) or nil
            out[#out + 1] = e
        end
    end
    return out, t, id
end
function Take.TileSig(list)
    local sig = {}
    for i, e in ipairs(list or {}) do sig[i] = tostring(e.key) .. FS .. tostring(e.name) .. FS .. tostring(e.why) end
    return table.concat(sig, PS)
end
-- B's entries on a page whose own list is empty (EllesmereUI._compareCards
-- [folder][page], DataBars): the page's empty state asks for them and draws a
-- card each; { key, text } as in the menus, none while B is shown.
function EllesmereUI.CompareCards()
    local list, id = Take.CardList()
    if id then Take.tilesDrawn[id] = Take.CardSig(list) end
    return list or {}
end
function Take.CardList()
    local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
    local reg = module and page and EllesmereUI._compareCards and EllesmereUI._compareCards[module]
    if not (reg and reg[page]) then return nil end
    local id, r = module .. FS .. page, S.rows[module] and S.rows[module][page]
    if not (S.active and S.passDone) or S.swapped or S.peeking or Take.Pv then return nil, id end
    return r and r.emptyA and r.onlyB or nil, id
end
function Take.CardSig(list)
    local sig = {}
    for i, e in ipairs(list or {}) do sig[i] = tostring(e.key) .. FS .. tostring(e.text) end
    return table.concat(sig, PS)
end
-- The page is built again when the tiles it drew are not today's (the pass
-- ended, an undo, an entry added or removed by hand); once per state.
function Take.SyncTiles()
    if not S.active or not S.passDone or S.peeking or Take.Pv then return end
    local list, t, id = Take.TileList()
    local sig = list and Take.TileSig(list)
    if not t then
        list, id = Take.CardList()
        sig = Take.CardSig(list)
        -- a page with entries of its own draws no cards
        if id and not list then Take.tilesDrawn[id] = nil end
    end
    if not (id and list) then return end
    if sig == (Take.tilesDrawn[id] or "") then Take.tilesTried = nil; return end
    if Take.tilesTried == id .. sig then return end
    Take.tilesTried = id .. sig
    C_Timer.After(0, function()
        local now = tostring(EllesmereUI:GetActiveModule()) .. FS .. tostring(EllesmereUI:GetActivePage())
        if S.active and now == id and not S.peeking and not Take.Pv then EllesmereUI:RefreshPage(true) end
    end)
end
-- Compare ends: true when the page on screen shows such tiles; a page kept in
-- the cache with some is built anew at its next visit. keep: a restart.
function Take.FlushTiles(keep)
    if keep then return false end
    local id = tostring(EllesmereUI:GetActiveModule()) .. FS .. tostring(EllesmereUI:GetActivePage())
    local shown = false
    for k, sig in pairs(Take.tilesDrawn) do
        if sig ~= "" then
            if k == id then shown = true
            else pcall(EllesmereUI.InvalidateModulePageCache, EllesmereUI, k:match("^(.-)" .. FS)) end
        end
    end
    wipe(Take.tilesDrawn)
    Take.tilesTried = nil
    return shown
end

-- The entries with each one right after the one it is anchored to (e.under).
function Take.UnderTargets(list, t)
    local byKey, out, done = {}, {}, {}
    for _, e in ipairs(list) do byKey[e.key] = e end
    for _, e in ipairs(list) do
        local to = t.with and t.with(e)[1]
        e.under = to and byKey[to] and to or nil
    end
    local function Put(e)
        if done[e] then return end
        done[e], out[#out + 1] = true, e
        for _, x in ipairs(list) do if x.under == e.key then Put(x) end end
    end
    for _, e in ipairs(list) do if not e.under then Put(e) end end
    -- anchored in a circle: as they come
    for _, e in ipairs(list) do if not done[e] then e.under = nil; Put(e) end end
    return out
end
-- The dialog's lines of those entries, nil on every other page.
function Take.TileSlots()
    local list, t = Take.TileList()
    if not t then return nil end
    if not list or #list == 0 then return {} end
    list = Take.UnderTargets(list, t)
    -- one group for all: said once, else on each line
    local group = list[1].group
    for _, e in ipairs(list) do if e.group ~= group then group = nil end end
    local slot = { title = L(t.title), frame = _G.EllesmereUIFrame, items = {},
        note = group and EllesmereUI.Lf("Added to %1$s", group) or EllesmereUI.L("Added at the end of the list") }
    local room, wait = {}, {}
    for _, e in ipairs(list) do
        local r = t.room and t.room(e.bucket)
        if r and not e.why then
            room[e.bucket] = room[e.bucket] or r
            wait[e.bucket] = (wait[e.bucket] or 0) + 1
            if wait[e.bucket] > r then slot.note = EllesmereUI.Lf("Room for %1$d more", r) end
        end
        local rows = not e.why and t.rows and t.rows(e) or nil
        if e.group and not group and not e.why then
            rows = rows or {}
            rows[#rows + 1] = { text = EllesmereUI.Lf("Import adds it to %1$s", e.group) }
        end
        slot.items[#slot.items + 1] = { part = e.name, a = EllesmereUI.L("None"), b = L(t.new), tbbKey = e.key, reason = e.why,
            item = true, spell = true, frame = slot.frame, kind = "toggle", val = { n = 1, true },
            -- a group changes every spec that inherits it; past the maximum nothing more fits
            offByDefault = (e.group or (r and (wait[e.bucket] or 0) > r)) and true or nil,
            rows = rows, under = e.under,
            get = function() return t.has(e) end, after = t.after, keep = t.keep,
            settle = t.settle and function() t.settle(e) end or nil,
            -- runs only with true (undo's record passes false)
            set = function(v)
                if v ~= true or t.has(e) then return end
                t.add(e)
                if not t.has(e) then return end
                local module, page = EllesmereUI:GetActiveModule(), EllesmereUI:GetActivePage()
                local pv = EllesmereUI.PageVariants and EllesmereUI.PageVariants(module, page)
                if pv then pv.setter(e.key) end
                C_Timer.After(0, function() Take.ScrollToTile(e.key) end)
            end }
    end
    return { slot }
end

-- A tile's own import: the dialog with its line ticked and, not ticked, the
-- entries it hangs on (t.with: an anchor's target A lacks).
function Take.ImportTile(e)
    local t = Take.TilePage()
    local only = {}
    for _, k in ipairs(t and t.with and t.with(e) or {}) do only[k] = false end
    only[e.key] = true
    Take.OpenDialog(only)
end

-- What makes a built tile a ghost: corners, tint and Import (or the lock) on
-- hover, the tooltip; a click previews the entry. It rides on the pooled tile.
function Take.DressGhost(tile, e, w, h)
    local g = tile._euiCmpGhost
    if not g then
        g = CreateFrame("Frame", nil, tile)
        g._dash = {}
        g._hl = g:CreateTexture(nil, "BACKGROUND")
        g._hl:SetAllPoints(tile)
        g._hl:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.08)
        g._imp = CreateFrame("Button", nil, g)
        PP.Size(g._imp, 56, 16)
        PP.Point(g._imp, "RIGHT", tile, "RIGHT", -10, 0)
        EllesmereUI.MakeStyledButton(g._imp, EllesmereUI.L("Import"), 11, Take.BTN_COLOURS, function()
            EllesmereUI.HideWidgetTooltip()
            if g._e then Take.ImportTile(g._e) end
        end)
        g._imp:HookScript("OnLeave", function() if g._leave then g._leave() end end)
        g._lock = g:CreateTexture(nil, "OVERLAY")
        g._lock:SetTexture(EllesmereUI.MEDIA_PATH .. "icons\\eui-lock-locked.png")
        PP.Size(g._lock, 9, 12)
        PP.Point(g._lock, "RIGHT", tile, "RIGHT", -20, 0)
        g._lock:SetVertexColor(Take.LOCK[1], Take.LOCK[2], Take.LOCK[3], 1)
        tile._euiCmpGhost = g
        local Pool = EllesmereUI._Pool
        if Pool and Pool.Gen and Pool.Gen(tile) then
            Pool.Attach(tile, g, "_euiCmpGhost", function(x) x._e = nil; x:Hide() end)
        end
    end
    g._e = e
    g:ClearAllPoints()
    g:SetPoint("TOPLEFT", tile, "TOPLEFT", 4, -4)
    g:SetSize(w - 8, h - 8)
    g:SetFrameLevel(tile:GetFrameLevel() + 3)
    g._imp:SetFrameLevel(g:GetFrameLevel() + 2)
    Spells.GhostFrame(g, w - 8, h - 8)
    local function Why() return e.why or (InCombatLockdown() and EllesmereUI.L("Not in combat")) or nil end
    local function Hover(on)
        g._hl:SetShown(on)
        g._imp:SetShown(on and not Why())
        g._lock:SetShown(on and Why() ~= nil)
        if not on then EllesmereUI.HideWidgetTooltip(); return end
        local t = { Take.TipLine(Take.TIP_NAME, e.name), Take.OnlyTag(true, true) }
        for _, s in ipairs(e.info or {}) do t[#t + 1] = Take.TipLine(Take.TIP_DIM, s) end
        if e.group then t[#t + 1] = Take.TipLine(Take.TIP_DIM, EllesmereUI.Lf("Import adds it to %1$s", e.group)) end
        if Why() then t[#t + 1] = Take.TipLine(Take.TIP_WARN, Why()) end
        t[#t + 1] = "\n" .. Take.TipLine(Take.TIP_DIM, EllesmereUI.L("Click to preview"))
        EllesmereUI.ShowWidgetTooltip(tile, table.concat(t, "\n"), { justify = "LEFT" })
    end
    local function Leave() if not tile:IsMouseOver() then Hover(false) end end
    tile:SetScript("OnEnter", function() Hover(true) end)
    tile:SetScript("OnLeave", Leave)
    g._leave = Leave
    g._hl:Hide()
    g._imp:Hide()
    g._lock:Hide()
    g:Show()
end

-- Draws the ghost tiles from y on in parent; returns the new y. opts: width,
-- fontPath, kind (only entries of it), height.
function EllesmereUI.CompareGhostTiles(parent, y, opts)
    local list, t, id = Take.TileList()
    if id and not S.swapped then Take.tilesDrawn[id] = Take.TileSig(list) end
    local mine = {}
    for _, e in ipairs(list or {}) do
        if not opts.kind or e.kind == opts.kind then mine[#mine + 1] = e end
    end
    if #mine == 0 then return y end
    -- icon and tooltip lines read B's own filters
    UnderB(function()
        for _, e in ipairs(mine) do
            local ok, icon, info = pcall(t.face, e.src, e)
            if ok then e.icon, e.info = icon, info end
        end
    end)
    for _, e in ipairs(mine) do
        local open = Take.Pv and not Take.Pv.ready and Take.Pv.key == e.key or false
        local h, tile = EllesmereUI.BuildManagerTile(parent, y, {
            width = opts.width, fontPath = opts.fontPath, height = opts.height, icon = e.icon,
            title = (e.name:gsub("|", "||")), textRight = -72, ghost = { CMP_R, CMP_G, CMP_B },
            inherited = e.group ~= nil, selected = open,
            subtitle = e.group or EllesmereUI.Lf("Only in '%1$s'", ShortName(S.bName)),
            onSelect = function()
                EllesmereUI.HideWidgetTooltip()
                EllesmereUI.ComparePreviewEntry(e.key, e.name, not e.why and function()
                    Take.ImportTile(e)
                end or nil, e.group)
            end,
        })
        Take.DressGhost(tile, e, opts.width, h)
        Take.OnlyLine(tile, e.group ~= nil, -72)
        Take.ghosts[tile] = true
        y = y - h
    end
    return y
end

-------------------------------------------------------------------------------
--  Unlock Mode while two profiles are compared: a map of the layout with a
--  list of what differs (moved, another size, only in one profile), instead of
--  labels on the live screen. Read only: B's place of every element is worked
--  out from stored data, never by moving a frame.
-------------------------------------------------------------------------------
-- A function of its own for its locals (Ghosts: declared with the forwards of the strip)
function Ghosts.Init()
    local bT              -- { a, b = the two models, live = Unlock Mode shows them }
    local ticker, rebuildQueued = nil, false
    local DASH, GAP = 6, 4
    local PIN_TYPES = { mouse = true, partyframe = true, playerframe = true }

    local function Flat(p)
        if type(p) ~= "table" or not p.point then return nil end
        return { point = p.point, relPoint = p.relPoint or p.point,
                 x = tonumber(p.x) or 0, y = tonumber(p.y) or 0 }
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

    -- An Unlock Mode key as B stores it -> as B's copies number it now
    -- (AlignCopy). nil: a bar B no longer has, its number may be another's.
    local function Renumbered(key)
        for _, copy in pairs(S.copies) do
            local r = S.renum[copy]
            for _, pre in ipairs(r and r.prefixes or {}) do
                local id = type(key) == "string" and key:sub(1, #pre) == pre and tonumber(key:sub(#pre + 1))
                if id then return r.map[id] and pre .. r.map[id] end
            end
        end
        return key
    end

    -- A keyed table of B's (links, a layer's elements) under those keys: a
    -- new table, B's own is never written.
    local function Rekey(t, isLinks)
        if type(t) ~= "table" then return t end
        local out = {}
        for key, v in pairs(t) do
            local k = Renumbered(key)
            if k and isLinks and type(v) == "table" and v.target then
                -- the whole link: points, second edge and growth pin too
                local target, copy = Renumbered(v.target), {}
                for f, x in pairs(v) do copy[f] = x end
                copy.target = target
                v = target and copy
            elseif k and isLinks and type(v) == "string" then
                v = Renumbered(v)   -- a width or height match: child -> target
            end
            if k and v then out[k] = v end
        end
        return out
    end

    local function RekeyLayer(layer)
        if type(layer) ~= "table" then return layer end
        local out = {}
        for k, v in pairs(layer) do out[k] = v end
        out.elems, out.anchors = Rekey(layer.elems), Rekey(layer.anchors, true)
        for _, f in ipairs({ "widthMatch", "heightMatch", "widthMatchExtra", "heightMatchExtra" }) do
            out[f] = Rekey(layer[f], true)
        end
        return out
    end

    -- The layout a switch to B would apply: its layer, the base layout, the
    -- links and the size matches, all under the numbers of B's copies.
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
        layer, base = RekeyLayer(layer), RekeyLayer(base)
        local from = layer and layer.anchors and layer
        if not from and type(bRoot.unlockLayout) == "table" then from = RekeyLayer(bRoot.unlockLayout) end
        if not from then return layer, base end
        return layer, base, from.anchors, { w = from.widthMatch or {}, h = from.heightMatch or {},
            wx = from.widthMatchExtra or {}, hx = from.heightMatchExtra or {} }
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

    ---------------------------------------------------------------------------
    --  The model: where every element sits in one profile, solved from stored
    --  data alone (sizes, places, link chains), the same way for A and for B.
    --  Only the two models are compared, so what neither knows cancels out.
    ---------------------------------------------------------------------------
    local TOL = 5            -- an edge or centre within this has not moved
    local POINTS = { TOPLEFT = { 0, 1 }, TOP = { 0.5, 1 }, TOPRIGHT = { 1, 1 },
        LEFT = { 0, 0.5 }, CENTER = { 0.5, 0.5 }, RIGHT = { 1, 0.5 },
        BOTTOMLEFT = { 0, 0 }, BOTTOM = { 0.5, 0 }, BOTTOMRIGHT = { 1, 0 } }
    -- getSize reads the live frame: under B it still tells A's size.
    local LIVE_SIZE = { EMT_MythicTimer = true, EQT_Tracker = true, RF_HealerMana = true, RF_PlayerGroup = true,
        ECHAT_BNToast = true, ECHAT_MainChat = true, EDM_CombatTimer = true, classPower = true,
        EUI_BattleRes = true, EUI_FPS = true, EUI_SecondaryStats = true }

    local function Num(v)
        return not (issecretvalue and issecretvalue(v)) and type(v) == "number" and v == v
    end

    -- An element's frame rect on screen, UIParent units, inside its insets;
    -- nil while it has none or it cannot be read. Second value: its scale.
    local function RealRect(key, elem)
        local ok, f = pcall(elem.getFrame or tostring, key)
        if not (ok and type(f) == "table" and f.GetLeft) then return nil end
        local ok2, l, b, w, h, s = pcall(function()
            return f:GetLeft(), f:GetBottom(), f:GetWidth(), f:GetHeight(), f:GetEffectiveScale()
        end)
        if not (ok2 and Num(s) and s > 0) then return nil end
        local r = s / UIParent:GetEffectiveScale()
        if not (Num(l) and Num(b) and Num(w) and Num(h)) or w < 2 or h < 2 then return nil, r end
        if elem.getInsets then
            local ok3, il, ir, it, ib = pcall(elem.getInsets, key)
            if ok3 and Num(il) then
                il, ir, it, ib = il, ir or 0, it or 0, ib or 0
                l, b, w, h = l + il, b + ib, w - il - ir, h - it - ib
            end
        end
        return { l = l * r, b = b * r, w = w * r, h = h * r }, r
    end

    -- B's tracking bar links: per spec, beside the bars (tbbUnlockLinks); the
    -- layout's own entries for them are leftovers of another spec.
    local function TbbLinks(t)
        local ns = EllesmereUI._ModuleNS and EllesmereUI._ModuleNS["EllesmereUICooldownManager"]
        local sk = ns and ns.GetActiveSpecKey and ns.GetActiveSpecKey()
        local own = sk and S.spellB and S.spellB[sk] and S.spellB[sk].tbbUnlockLinks
        if type(own) ~= "table" then return end
        for field, src in pairs({ anchors = "anchors", w = "wm", h = "hm", wx = "wmx", hx = "hmx" }) do
            local out = {}
            for k, v in pairs(t[field]) do
                if not tostring(k):find("^TBB_%d+$") then out[k] = v end
            end
            for slot, v in pairs(own[src] or {}) do out["TBB_" .. slot] = v end
            t[field] = out
        end
    end

    -- The width or height (axis "w" / "h") of an element in model t: its own,
    -- or its match target's with both borders' reach and the extra pixels.
    local function SizeOf(t, key, axis, busy)
        local own = t.size[key]
        if own == nil then
            local elem = t.elems[key]
            own = false
            if elem and elem.getSize then
                local ok, w, h = pcall(elem.getSize, key)
                local r = t.scale[key] or t.ratio[key] or 1
                if ok and Num(w) and Num(h) and w > 0 and h > 0 then
                    own = { w = w * r, h = h * r, est = LIVE_SIZE[key] }
                end
            end
            t.size[key] = own
        end
        local target, other = t[axis][key], axis == "w" and "h" or "w"
        -- Square icons: a match on one side sizes the other with it.
        if not target and own and own[other] > 0 and t[other][key] and t.elems[key] and t.elems[key].linkedDimensions then
            local v, est = SizeOf(t, key, other, busy)
            return own[axis] * v / own[other], est
        end
        if not target or (busy and busy[key]) then return own and own[axis], own and own.est end
        busy = busy or {}
        busy[key] = true
        local v, est = SizeOf(t, target, axis, busy)
        busy[key] = nil
        if not v then return own and own[axis], own and own.est end
        local function Pad(k)
            local e = t.elems[k]
            if not (e and e.getMatchPad) then return 0 end
            local ok, pw, ph = pcall(e.getMatchPad, k)
            local p = axis == "w" and pw or ph
            return ok and Num(p) and p > 0 and p or 0
        end
        local px = EllesmereUI.PP and EllesmereUI.PP.mult or 1
        return math.max(1, v + Pad(target) - Pad(key) + (tonumber(t[axis .. "x"][key]) or 0) * px), est
    end

    -- The growth direction a pin was stored for (GetBarGrowDirActual).
    local function GrowOf(t, key)
        if key:sub(1, 4) == "CDM_" then
            local bar = CdmBar(t.cdm, key:sub(5))
            return bar and bar.growDirection
        end
        local s = EllesmereUI._abBarKeys and EllesmereUI._abBarKeys[key] and t.ab and t.ab.bars and t.ab.bars[key]
        return s and (s.growDirection or "up"):upper()
    end

    -- An element's rect in model t: { l, b, w, h, est }, UIParent units from
    -- its bottom left. nil, why: "default" (no stored place), "unknown" (its
    -- link leads nowhere or round in a circle). The steps and their order are
    -- UM.ApplyAnchorPosition's (EUI_UnlockMode_Positions.lua), PA.Center's and
    -- _TryFallbackAnchor's: a change there belongs here too.
    -- The rect is what shows; an element with insets is placed by its frame's
    -- box round it, and only the linked side of such a target is what shows.
    local function Solve(t, key, busy)
        if t.rect[key] ~= nil then return t.rect[key] or nil, t.why[key] end
        local uw, uh = UIParent:GetWidth(), UIParent:GetHeight()
        if key == "SCREEN_LEFT" then return { l = -1, b = 0, w = 1, h = uh }
        elseif key == "SCREEN_RIGHT" then return { l = uw, b = 0, w = 1, h = uh }
        elseif key == "SCREEN_TOP" then return { l = 0, b = uh, w = uw, h = 1 }
        elseif key == "SCREEN_BOTTOM" then return { l = 0, b = -1, w = uw, h = 1 } end
        local none = { 0, 0, 0, 0 }
        busy = busy or {}
        if busy[key] then return nil, "unknown" end
        local elem = t.elems[key]
        local function Done(rect, why)
            t.rect[key], t.why[key] = rect or false, why
            return rect, why
        end
        if not elem and not t.listed[key] then return nil, "unknown" end
        local w, e1 = SizeOf(t, key, "w")
        local h, e2 = SizeOf(t, key, "h")
        local est = e1 or e2 or nil
        if not (w and h) then w, h, est = 100, 30, true end
        local il, ir, it, ib = unpack(t.ins[key] or none)
        w, h = w + il + ir, h + it + ib
        local function Shown(l, b)
            return Done({ l = l + il, b = b + ib, w = w - il - ir, h = h - it - ib, est = est })
        end
        local link = not (elem and elem.ownsPosition) and t.anchors[key]
        -- The fallback link takes over from a target this spec does not have. A
        -- target without a frame in this profile leaves the element at its own place.
        local fb = link and link.fallback
        fb = fb and fb.target and link.target and not t.shown[link.target] and EllesmereUI.EligibleFallbackTarget
            and EllesmereUI.EligibleFallbackTarget(link.target) and fb or nil
        if not (link and link.target) or not fb and t.off[link.target] then
            local p = t.pos[key]
            if not p then return Done(nil, "default") end
            local a, r = POINTS[p.point] or POINTS.CENTER, POINTS[p.relPoint] or POINTS.CENTER
            return Shown(r[1] * uw + p.x - a[1] * w, r[2] * uh + p.y - a[2] * h)
        end
        local target, side, ox, oy = link.target, link.side, tonumber(link.offsetX) or 0, tonumber(link.offsetY) or 0
        if fb then target, side, ox, oy = fb.target, fb.side, tonumber(fb.offsetX) or 0, tonumber(fb.offsetY) or 0 end
        busy[key] = true
        local tr = Solve(t, target, busy)
        busy[key] = nil
        -- Inside a circle: every member is told by its own walk.
        if not tr then return nil, "unknown" end
        est = est or tr.est
        local ti = t.ins[target] or none
        local tL, tR, tT, tB = tr.l - ti[1], tr.l + tr.w + ti[2], tr.b + tr.h + ti[3], tr.b - ti[4]
        local tCX, tCY = (tL + tR) / 2, (tT + tB) / 2
        if side == "LEFT" then tL = tr.l elseif side == "RIGHT" then tR = tr.l + tr.w
        elseif side == "TOP" then tT = tr.b + tr.h elseif side == "BOTTOM" then tB = tr.b end
        local cx, cy = tCX + ox, tCY + oy
        if link.mode == "POINT" and not fb then
            local sp, tp = POINTS[link.sourcePoint], POINTS[link.targetPoint]
            if not (sp and tp) then return Done(nil, "unknown") end
            -- What hangs below a frame counts here (the boss cast bars); below
            -- a target with insets it does not: its edge is the art's.
            local down, low = t.extra[key] or 0, not t.ins[target] and t.extra[target] or 0
            cx = tr.l + tr.w * tp[1] + ox - (-w / 2 + il + (w - il - ir) * sp[1])
            cy = tr.b - low + (tr.h + low) * tp[2] + oy - (-h / 2 + ib - down + (h - it - ib + down) * sp[2])
        elseif side == "LEFT" then cx = tL + ox - w / 2
        elseif side == "RIGHT" then cx = tR + ox + w / 2
        elseif side == "TOP" then cy = tT + oy + h / 2
        elseif side == "BOTTOM" then cy = tB + oy - h / 2 end
        if fb then
            -- A bar that grows from an edge keeps that edge, not its centre.
            local grow, free = GrowOf(t, key), side ~= "LEFT" and side ~= "RIGHT"
            if free and (grow == "RIGHT" or grow == "LEFT") then cx = cx + (grow == "RIGHT" and w or -w) / 2
            elseif side ~= "TOP" and side ~= "BOTTOM" and (grow == "UP" or grow == "DOWN") then cy = cy + (grow == "UP" and h or -h) / 2 end
            return Shown(cx - w / 2, cy - h / 2)
        end
        -- The growth-edge pin: that edge keeps its distance to the target's.
        local gd = link.refFor
        if gd and gd ~= "CENTER" and link.mode ~= "POINT" and link.offsetX and link.offsetY and GrowOf(t, key) == gd then
            if gd == "LEFT" or gd == "RIGHT" then
                local ref = link.refX == "LEFT" and tL or link.refX == "RIGHT" and tR or tCX
                cx = ref + (link.edgeOffX or 0) + (gd == "RIGHT" and w / 2 or -w / 2)
            else
                local ref = link.refY == "TOP" and tT or link.refY == "BOTTOM" and tB or tCY
                cy = ref + (link.edgeOffY or 0) + (gd == "UP" and h / 2 or -h / 2)
            end
        end
        -- The second anchor: a screen edge that holds one axis.
        local edge = link.edge
        local er = type(edge) == "table" and edge.key and tostring(edge.key):find("^SCREEN_") and Solve(t, edge.key)
        if er then
            local off = edge.offset or 0
            if edge.key == "SCREEN_LEFT" or edge.key == "SCREEN_RIGHT" then
                cx = edge.side == "RIGHT" and er.l + er.w + off + w / 2 or er.l + off - w / 2
            else
                cy = edge.side == "TOP" and er.b + er.h + off + h / 2 or er.b + off - h / 2
            end
        end
        return Shown(cx - w / 2, cy - h / 2)
    end

    -- An estimated size counts only as the difference between A and B: A has
    -- its frame's real size, B that plus what the two estimates differ by.
    local function Calibrate(t, key, size)
        local ref = t.ref or t
        local real = ref.real[key]
        if not t.ref then t.guess[key] = size end
        local guess = ref.guess[key]
        if not (real and guess) then return size end
        return { w = math.max(1, real.w + size.w - guess.w), h = math.max(1, real.h + size.h - guess.h), est = size.est }
    end

    -- Fills model t from the profile in use now: for B this runs in UnderB.
    local function Read(t, layer, base)
        local stored, place, own, off = {}, {}, {}, t.off
        -- place: a bar that sits at a screen edge or fills an axis, wherever its position says
        local function At(key, elem)
            local p = PosFor(key, not own[key] and elem or nil, t.cdm, t.ab, layer, base)
            if place[key] then return place[key](p or nil) end
            return p or stored[key] or false
        end
        for _, fn in pairs(EllesmereUI._compareUnlockElements or {}) do
            local ok, list = pcall(fn)
            for _, e in ipairs(ok and type(list) == "table" and list or {}) do
                if type(e) == "table" and type(e.key) == "string" then
                    off[e.key], own[e.key], place[e.key], t.scale[e.key] = e.off, e.own, e.place, e.scale
                    if not e.off and Num(e.w) and Num(e.h) and e.w > 0 and e.h > 0 then
                        t.listed[e.key], t.label[e.key], t.ins[e.key] = true, e.label, e.ins
                        local size = { w = e.w, h = e.h, est = e.est }
                        t.size[e.key] = e.est and Calibrate(t, e.key, size) or size
                    end
                    if e.point and (e.own or not t.elems[e.key]) then
                        stored[e.key] = { point = e.point, relPoint = e.relPoint or e.point, x = e.x or 0, y = e.y or 0 }
                    end
                end
            end
        end
        -- Main chat stores its size; its module has no line for Compare.
        local chat = _G._ECHAT_DB and _G._ECHAT_DB.profile and _G._ECHAT_DB.profile.chat
        local cs = chat and chat.chatSize
        if cs and Num(cs.w) and Num(cs.h) then t.size.ECHAT_MainChat = { w = cs.w, h = cs.h } end
        for key, elem in pairs(t.elems) do
            if type(key) == "string" then
                local hidden, pinned = false, false
                if key:sub(1, 4) == "CDM_" then
                    -- The element reads A's bar cache: the bar list instead.
                    local bar = CdmBar(t.cdm, key:sub(5))
                    hidden = not bar or bar.enabled == false or bar.isGhostBar
                    local at = bar and bar.anchorTo
                    pinned = type(at) == "string" and (PIN_TYPES[at] or at:sub(1, 4) == "erb_")
                else
                    if elem.isHidden then
                        local ok, v = pcall(elem.isHidden, key)
                        hidden = ok and v
                    end
                    if elem.isAnchored then
                        local ok, v = pcall(elem.isAnchored, key)
                        pinned = ok and v
                    end
                end
                t.shown[key] = not (hidden or off[key]) or nil
                -- The frame's box round what shows, and what hangs below it.
                local k = t.scale[key] or t.ratio[key] or 1
                if elem.getInsets and not t.ins[key] then
                    local ok, l, r, top, b = pcall(elem.getInsets, key)
                    if ok and Num(l) then t.ins[key] = { l * k, (r or 0) * k, (top or 0) * k, (b or 0) * k } end
                end
                if elem.getBottomExtra then
                    local ok, down = pcall(elem.getBottomExtra, key)
                    if ok and Num(down) then t.extra[key] = down * k end
                end
                t.pinned[key] = pinned and true or nil
                t.pos[key] = At(key, elem)
            end
        end
        for key in pairs(t.listed) do
            if not t.elems[key] then
                t.shown[key] = true
                t.pos[key] = At(key)
            end
        end
        for key in pairs(t.shown) do
            local rect, why = nil, "pinned"
            if not t.pinned[key] then rect, why = Solve(t, key) end
            if not rect then t.rect[key], t.why[key] = false, why end
        end
    end

    local function NewModel(cdm, ab)
        return { cdm = cdm, ab = ab, elems = EllesmereUI._unlockRegisteredElements or {}, ratio = {}, real = {}, guess = {},
            off = {}, scale = {}, ins = {}, extra = {}, size = {}, pos = {}, shown = {}, pinned = {}, listed = {}, label = {}, rect = {}, why = {} }
    end

    local function ModelA()
        local db = EllesmereUIDB or {}
        local t = NewModel(LiveProfileOf("EllesmereUICooldownManager"), LiveProfileOf("EllesmereUIActionBars"))
        t.anchors, t.w, t.h = db.unlockAnchors or {}, db.unlockWidthMatch or {}, db.unlockHeightMatch or {}
        t.wx, t.hx = db.unlockWidthMatchExtra or {}, db.unlockHeightMatchExtra or {}
        for key, elem in pairs(t.elems) do
            local hid = false
            if elem.isHidden then
                local ok, v = pcall(elem.isHidden, key)
                hid = ok and v
            end
            if type(key) == "string" and not hid then t.real[key], t.ratio[key] = RealRect(key, elem) end
        end
        Read(t)
        return t
    end

    -- ratio: the frames' scales, read from A's, where a module does not tell B's.
    local function ModelB(a)
        if not (S.active and S.bRoot) then return nil end
        local layer, base, links, match = Ghosts.BLayout()
        local t = NewModel(S.copies["EllesmereUICooldownManager"], S.copies["EllesmereUIActionBars"])
        t.ratio, t.ref = a.ratio, a
        -- No snapshot: a switch would stamp A's links and matches onto B.
        t.anchors = type(links) == "table" and links or a.anchors
        t.w, t.h, t.wx, t.hx = a.w, a.h, a.wx, a.hx
        if match then t.w, t.h, t.wx, t.hx = match.w, match.h, match.wx, match.hx end
        if type(links) == "table" then TbbLinks(t) end
        return UnderB(Read, t, layer, base) and t or nil
    end

    local function SameLink(a, b)
        a, b = a and a.target and a, b and b.target and b
        if not a or not b then return not a and not b end
        local ea, eb = a.edge or {}, b.edge or {}
        return a.target == b.target and a.mode == b.mode and a.side == b.side
            and a.sourcePoint == b.sourcePoint and a.targetPoint == b.targetPoint
            and ea.key == eb.key and ea.side == eb.side
            and SamePixels(tonumber(a.offsetX) or 0, tonumber(b.offsetX) or 0)
            and SamePixels(tonumber(a.offsetY) or 0, tonumber(b.offsetY) or 0) and true or false
    end

    local function Label(key)
        local e = bT and (bT.a.label[key] or bT.b.label[key])
        if e then return EllesmereUI.L(e) end
        local ok, s = pcall(EllesmereUI.GetBarLabel or tostring, key)
        return ok and s and EllesmereUI.L(s) or tostring(key)
    end

    -- Neither an edge nor the centre stays within TOL on this axis.
    local function AxisMoved(a, aw, b, bw)
        local d = math.min(math.abs(b - a), math.abs(b + bw - a - aw), math.abs(b + bw / 2 - a - aw / 2))
        return d > TOL + 0.01
    end

    local function SizeDiffers(a, b)
        local tol = (a.est or b.est) and TOL or 1.5
        return math.abs(a.w - b.w) > tol or math.abs(a.h - b.h) > tol
    end

    -- Every element of A or B with what is different about it. kind: "moved",
    -- "size", "a" / "b" (only there), "anchor" (same place, other link; not
    -- counted), nil (the same). ra / rb: the rects to draw. now: A's real
    -- rects as they stand (a drag in Unlock Mode moves A, never B).
    local function Classify(now)
        local a, b, items = bT.a, bT.b, {}
        local seen = {}
        local function One(key)
            if seen[key] then return end
            seen[key] = true
            local inA, inB = a.shown[key], b.shown[key]
            if not (inA or inB) or (a.pinned[key] and b.pinned[key]) then return end
            local it = { key = key, label = Label(key), la = a.anchors[key], lb = b.anchors[key] }
            local ma, mb, real = a.rect[key] or nil, b.rect[key] or nil, a.real[key]
            it.est = mb and mb.est or nil
            it.ra = inA and (real or ma) or nil
            if ma and mb and real then
                it.rb = { l = real.l + mb.l - ma.l, b = real.b + mb.b - ma.b,
                    w = math.max(1, real.w + mb.w - ma.w), h = math.max(1, real.h + mb.h - ma.h) }
            else
                it.rb = mb
            end
            local cur = now and now[key]
            if cur and real and inA then
                it.ra = cur
                if ma then
                    ma = { l = ma.l + cur.l - real.l, b = ma.b + cur.b - real.b, est = ma.est,
                        w = ma.w + cur.w - real.w, h = ma.h + cur.h - real.h }
                end
                if now.links then it.la = now.links[key] end
            end
            if not inB then it.kind, it.rb = "a", nil
            elseif not inA then it.kind = "b"; it.why = not mb and b.why[key] or nil
            else
                local wa, wb = not ma and a.why[key] or nil, not mb and b.why[key] or nil
                local other = not SameLink(it.la, it.lb)
                local pa, pb = ma or it.ra, mb
                if wa ~= wb and (wb or not pa) then
                    it.kind, it.why = "moved", wb
                    if wb then it.rb = nil end
                elseif pa and pb then
                    -- What Unlock Mode cannot resize sizes itself (the FPS Counter by its
                    -- text): only a size match can be the user's edit there.
                    local e = a.elems[key]
                    local own = e and e.noResize and not (a.w[key] or a.h[key]) and a.rect[key]
                    if SizeDiffers(own or pa, pb) then it.sized = true end
                    if AxisMoved(pa.l, pa.w, pb.l, pb.w) or AxisMoved(pa.b, pa.h, pb.b, pb.h) then
                        it.kind = "moved"
                        local dx, dy = pb.l + pb.w / 2 - pa.l - pa.w / 2, pb.b + pb.h / 2 - pa.b - pa.h / 2
                        it.dist = math.floor(math.sqrt(dx * dx + dy * dy) + 0.5)
                    elseif it.sized then it.kind = "size"
                    elseif other then it.kind = "anchor" end
                else
                    -- No place in either: the sizes and the link are left.
                    local sa, sb = a.size[key], b.size[key]
                    if sa and sb and SizeDiffers(sa, sb) then it.kind = "size"
                    elseif other then it.kind = "moved"; it.why = wb; it.rb = nil end
                end
            end
            items[#items + 1], items[key] = it, it
        end
        for key in pairs(a.shown) do One(key) end
        for key in pairs(b.shown) do One(key) end
        -- Two of the same name (a Focus Cast Bar of Unit Frames and of Mythic+)
        -- say whose they are.
        local named = {}
        for _, it in ipairs(items) do named[it.label] = (named[it.label] or 0) + 1 end
        for _, it in ipairs(items) do
            local e = named[it.label] > 1 and a.elems[it.key]
            if e and e.group then it.label = it.label .. " (" .. L(e.group) .. ")" end
        end
        table.sort(items, function(x, y)
            if x.label ~= y.label then return x.label < y.label end
            return x.key < y.key
        end)
        return items
    end

    -- Moved elements that hang on each other in B share it.head: the one that
    -- moved furthest, among equals the one the others hang on.
    local function Chain(items)
        local root = {}
        for _, it in ipairs(items) do
            if it.kind == "moved" and it.rb then
                local top, depth, seen = it, 0, {}
                while not seen[top.key] do
                    seen[top.key] = true
                    local up = top.lb and top.lb.target and items[top.lb.target]
                    if not (up and up.kind == "moved" and up.rb) then break end
                    top, depth = up, depth + 1
                end
                it.depth, it.top = depth, top.key
                local h = root[top.key]
                if not h or (it.dist or 0) > (h.dist or 0) + 1
                    or (math.abs((it.dist or 0) - (h.dist or 0)) <= 1 and depth < h.depth) then
                    root[top.key] = it
                end
            end
        end
        for _, it in ipairs(items) do
            local h = it.top and root[it.top]
            if h then
                it.head = h
                h.group = h.group or {}
                h.group[#h.group + 1] = it
            end
        end
        return items
    end

    -- Both models. old: models read before, whose elements keep what they had:
    -- the sidebar's (Ghosts.last), so the map opens with the number it says
    -- (Unlock Mode itself changes some live sizes), or this session's, so a
    -- late element joins without moving the rest. Once Edit Layout was open
    -- (edited) A's frames as they stood before it stay the reference too.
    local function Build(old)
        bT = nil
        if not (S.active and S.bRoot) then return end
        -- B's copies were numbered anew or rebuilt since (a restart too): B is
        -- read anew, and only what an edit is measured against stays.
        local sameB = old and old.gen == S.copyGen
        if old and not sameB and not old.edited then old = nil end
        local a = ModelA()
        a.anchors = old and old.a.anchors or EllesmereUI.Lite.DeepCopy(a.anchors)
        local b = ModelB(a)
        if not b then return end
        for side, t in pairs(old and { a = a, b = sameB and b or nil } or {}) do
            local from = old[side]
            for key in pairs(from.pos) do
                for _, f in ipairs({ "rect", "why", "size", "shown", "pinned", "listed", "label" }) do t[f][key] = from[f][key] end
                if side == "a" and old.edited then t.real[key] = from.real[key] end
            end
        end
        bT = { a = a, b = b, gen = S.copyGen, edited = old and old.edited, live = old and old.live }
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

    ---------------------------------------------------------------------------
    --  The map: every element's box where it stands on the screen, over a calm
    --  ground, with a small window that lists the differences. A child of the
    --  Unlock Mode frame, so combat and closing hide it too. The movers are put
    --  away as Shift+Right Click does (_tempHidden, honoured by every sync and
    --  lifted by the next open), so nothing under the map can be clicked.
    ---------------------------------------------------------------------------
    local Map = { boxes = {}, rows = {}, lines = {}, leads = {}, rings = {}, z = 1, k = 1, alpha = 1 }
    local bar, screenFrame
    -- mode: a / both / b; open: the unfolded section; size: "Size only" is
    -- unfolded (nil: only while nothing moved); sel: an element's key; edit:
    -- the map is away for the normal Unlock Mode, only: with just that mover;
    -- fold: the window is collapsed
    local view = { mode = "both", edit = false, only = false, fold = false }
    Map.view = view
    local SECTIONS = { "place", "a", "b", "anchor" }
    local SEC_OF = { moved = "place", size = "place", a = "a", b = "b", anchor = "anchor" }
    local LIST_W, ROW_H, HEAD_H, FOOT_H, GLIDE = 264, 20, 30, 36, 0.4

    -- The top bar's filter rule, on the name as shown or untranslated.
    function Map.Keeps(it)
        local Keeps = EllesmereUI._unlockFilter.Keeps
        if Keeps(view.words, it.label) then return true end
        local ok, plain = pcall(EllesmereUI.GetBarLabel or tostring, it.key)
        return Keeps(view.words, bT.a.label[it.key] or bT.b.label[it.key] or ok and plain or "")
    end

    -- The items, their sections and the order < > steps through. A chain stays
    -- while one of its members passes the filter.
    -- A's frames settle after the open (shifts taken back, late icons), so
    -- until the first edit they are read anew; from then on what they moved
    -- by counts as the user's.
    function Map.Collect()
        local now = bT.edited and { links = EllesmereUIDB and EllesmereUIDB.unlockAnchors or {} } or nil
        local into = now or bT.a.real
        for key in pairs(bT.a.real) do into[key] = RealRect(key, bT.a.elems[key] or {}) or into[key] end
        local items = Chain(Classify(now))
        local sec, all = {}, 0
        for k in pairs(SEC_OF) do sec[k] = { n = 0 } end
        for _, it in ipairs(items) do
            local keep = Map.Keeps(it)
            for _, g in ipairs(it.head and it.head.group or {}) do keep = keep or Map.Keeps(g) end
            it.off = not keep
            local s = it.kind and sec[it.kind]
            if s then
                if it.kind ~= "anchor" then all = all + 1 end
                if keep then
                    s.n = s.n + 1
                    if not it.head or it.head == it then s[#s + 1] = it end
                end
            end
        end
        sec.place = { n = sec.moved.n + sec.size.n }
        Map.items, Map.sec, Map.all = items, sec, all
        if not view.picked and (not view.open or sec[view.open].n == 0) then
            view.open = nil
            for _, k in ipairs(SECTIONS) do
                if sec[k].n > 0 then view.open = k; break end
            end
        end
        -- In Edit Layout the selection stays, also once it sits at B's place.
        local sel = view.sel and items[view.sel]
        if not sel or not view.edit and (sel.off or not sel.kind or SEC_OF[sel.kind] ~= view.open) then view.sel, sel = nil, nil end
        Map.sized = view.size
        if Map.sized == nil then Map.sized = sec.moved.n == 0 end
        if sel and sel.kind == "size" then Map.sized = true end
        local rows = {}
        for _, s in ipairs(view.open == "place" and { sec.moved, Map.sized and sec.size or nil } or { view.open and sec[view.open] }) do
            for _, it in ipairs(s) do rows[#rows + 1] = it end
        end
        -- Counted are the rows; < > also steps through a chain's members.
        Map.order, Map.count = {}, #rows
        for i, it in ipairs(rows) do
            it.num = i
            Map.order[#Map.order + 1] = it
            if it.group then
                table.sort(it.group, function(x, y)
                    if x.depth ~= y.depth then return x.depth < y.depth end
                    return x.label < y.label
                end)
                for _, g in ipairs(it.group) do
                    if g ~= it then g.num = i; Map.order[#Map.order + 1] = g end
                end
            end
        end
    end

    local function Offset(r)
        local uw, uh = UIParent:GetWidth(), UIParent:GetHeight()
        return string.format("%d, %d", math.floor(r.l + r.w / 2 - uw / 2 + 0.5), math.floor(r.b + r.h / 2 - uh / 2 + 0.5))
    end
    local function SizeText(r, est)
        local s = string.format("%d x %d", math.floor(r.w + 0.5), math.floor(r.h + 0.5))
        return est and EllesmereUI.Lf("about %1$s", s) or s
    end
    local function LinkText(link) return link and link.target and Label(link.target) or EllesmereUI.L("none") end

    -- What an entry's tooltip says about it.
    local WHY = { default = "default position", pinned = "attached to another frame", unknown = "place unknown" }
    function Map.Note(it)
        if it.why == "unknown" and it.lb and it.lb.target then
            return EllesmereUI.Lf("anchored to %1$s, place unknown", Label(it.lb.target))
        elseif it.why then return L(WHY[it.why]) end
        if it.kind == "size" then return EllesmereUI.L("Same place, another size") end
        local t
        if it.lb and it.lb.target and it.kind ~= "a" then t = EllesmereUI.Lf("anchored to %1$s", Label(it.lb.target))
        elseif it.la and it.la.target then
            t = it.kind == "a" and EllesmereUI.Lf("anchored to %1$s", Label(it.la.target)) or EllesmereUI.Lf("was anchored to %1$s", Label(it.la.target))
        else t = EllesmereUI.L("not anchored") end
        if it.kind == "moved" and it.sized then t = EllesmereUI.Lf("%1$s, another size", t) end
        return t
    end
    function Map.Tip(it)
        if it.kind == "a" or it.kind == "b" then return EllesmereUI.Lf("Only in '%1$s'", it.kind == "a" and S.aName or S.bName) end
        return Map.Note(it)
    end

    -- A box: fill, four edges and, for an estimated size, dashes in their place.
    local function MakeBox(parent, button)
        local g = CreateFrame(button and "Button" or "Frame", nil, parent)
        g:EnableMouse(button and true or false)
        g._button = button
        g._fill = g:CreateTexture(nil, "BACKGROUND")
        g._fill:SetAllPoints()
        g._edge, g._dash = {}, {}
        for i, p in ipairs({ { "TOPLEFT", "TOPRIGHT" }, { "BOTTOMLEFT", "BOTTOMRIGHT" }, { "TOPLEFT", "BOTTOMLEFT" }, { "TOPRIGHT", "BOTTOMRIGHT" } }) do
            local t = g:CreateTexture(nil, "BORDER")
            t:SetPoint(p[1]); t:SetPoint(p[2])
            if i < 3 then t:SetHeight(1) else t:SetWidth(1) end
            g._edge[i] = t
        end
        if button then
            g:SetScript("OnClick", function(self) Map.Click(self._key) end)
            g:SetScript("OnEnter", function(self)
                Map.Hover(self._key)
                local it = Map.items[self._key]
                if it then EllesmereUI.ShowWidgetTooltip(self, it.label, { footer = it.kind and Map.Tip(it) or EllesmereUI.L("The same in both profiles") }) end
            end)
            g:SetScript("OnLeave", function() Map.Hover(nil); EllesmereUI.HideWidgetTooltip() end)
        end
        return g
    end

    -- r, g, b, fill alpha, edge alpha, text alpha
    local STYLE = {
        ghost = { 1, 1, 1, 0, 0.14, 0.38 },             -- not in question
        a     = { 1, 1, 1, 0.10, 0.80, 1 },             -- A's place
        aold  = { 1, 1, 1, 0, 0.50, 1 },                -- A's place, B's is beside it
        ahot  = { 1, 1, 1, 0.18, 1, 1 },
        b     = { CMP_R, CMP_G, CMP_B, 0.30, 0.90, 1 }, -- B's place
        bdim  = { CMP_R, CMP_G, CMP_B, 0.12, 0.50, 0.85 },
        thin  = { CMP_R, CMP_G, CMP_B, 0, 0.42, 0 },    -- only its size differs
        bsame = { CMP_R, CMP_G, CMP_B, 0, 0.20, 0.38 }, -- B's picture, not in question
        hot   = { CMP_R, CMP_G, CMP_B, 0.55, 1, 1 },    -- selected
        plate = { 0.04, 0.05, 0.06, 0.92, 1, 1 },
    }
    local function Paint(g, style, dashed, er, eg, eb)
        local c = STYLE[style]
        g._style, g._dashed, g._hov = style, dashed, false
        g._fill:SetColorTexture(c[1], c[2], c[3], c[4])
        for _, t in ipairs(g._edge) do t:SetColorTexture(er or c[1], eg or c[2], eb or c[3], c[5]); t:SetShown(not dashed) end
    end

    -- Seats a box: r in UIParent units, kept inside the screen.
    local function Seat(g, r)
        local k, uw, uh = Map.k, UIParent:GetWidth(), UIParent:GetHeight()
        local l, b = math.max(0, math.min(uw - 4, r.l)), math.max(0, math.min(uh - 4, r.b))
        local w = math.max(3, (math.min(uw, r.l + r.w) - l) * k)
        local h = math.max(3, (math.min(uh, r.b + r.h) - b) * k)
        g:ClearAllPoints()
        g:SetPoint("BOTTOMLEFT", Map.stage, "BOTTOMLEFT", l * k, b * k)
        g:SetSize(w, h)
        g._l, g._b, g._w2, g._h2 = l * k, b * k, w, h
        -- a flat box stays easy to hit
        if g._button then g:SetHitRectInsets(math.min(0, (w - 12) / 2), math.min(0, (w - 12) / 2), math.min(0, (h - 12) / 2), math.min(0, (h - 12) / 2)) end
    end

    local function DashBox(g)
        if g._dashed then
            Dashes(g, g._w2, g._h2, false)
            for _, t in ipairs(g._dash) do t:SetAlpha(STYLE[g._style][5]) end
        else g._dw = nil; for _, t in ipairs(g._dash) do t:Hide() end end
    end

    -- What one element shows in the view: its box (rect, style) and, in Both,
    -- A's old place.
    function Map.Look(it)
        if it.off then return nil end
        local sel = view.sel and Map.items[view.sel]
        local mine = sel ~= nil and (it == sel or (it.head ~= nil and it.head == sel.head))
        local on = it.kind ~= nil and SEC_OF[it.kind] == view.open and (it.kind ~= "size" or Map.sized)
        if sel then on = mine end
        if view.mode == "a" then
            if it.kind == "b" then return nil end
            return it.ra, it == sel and "ahot" or on and "a" or "ghost"
        elseif view.mode == "b" then
            if it.kind == "a" or (it.why and it.kind == "moved") then return nil end
            local r = it.rb or it.ra
            if sel then return r, it == sel and "hot" or mine and "bdim" or "bsame" end
            return r, (it.kind == "moved" or it.kind == "b") and "b" or it.kind == "size" and "bdim" or "bsame"
        end
        if not on then
            if not sel and it.kind == "size" and it.rb and view.open == "place" then return it.rb, "thin" end
            return it.kind ~= "b" and it.ra or nil, "ghost"
        end
        if it.kind == "a" or not it.rb then return it.ra, it == sel and "ahot" or "a" end
        if it == sel then return it.rb, "hot", it.ra end
        return it.rb, (sel or it.kind == "size") and "bdim" or "b", it.ra
    end

    local function Overlaps(list, x, y, w, h)
        for _, o in ipairs(list) do
            if x < o[1] + o[3] and o[1] < x + w and y < o[2] + o[4] and o[2] < y + h then return true end
        end
        return false
    end

    -- A name over the arrows: plain, or on a dark plate with a coloured edge.
    function Map.Plate(owner, field, parent)
        local t = owner[field]
        if not t then
            t = MakeBox(parent or Map.labels, false)
            t._fs = EllesmereUI.MakeFont(t, 12, nil, 1, 1, 1, 1)
            t._fs:SetPoint("CENTER")
            t._fs:SetWordWrap(false)
            owner[field] = t
        end
        return t
    end
    function Map.PutPlate(t, text, w, h, plate, white, alpha)
        t._fs:SetText(text)
        t._fs:SetTextColor(1, 1, 1, alpha or 1)
        t:SetSize(w, h)
        if plate then Paint(t, "plate", false, white and 0.85 or CMP_R, white and 0.87 or CMP_G, white and 0.9 or CMP_B)
        else
            t._fill:SetColorTexture(0, 0, 0, 0)
            for _, e in ipairs(t._edge) do e:Hide() end
        end
        t:Show()
    end
    function Map.NoText()
        for _, g in pairs(Map.boxes) do
            if g._tag then g._tag:Hide() end
            if g._side then g._side:Hide() end
            if g._old and g._old._side then g._old._side:Hide() end
        end
        for _, ln in ipairs(Map.leads) do ln:Hide() end
    end

    -- The names, the selection's first: inside the box where it fits, else on
    -- a plate above it, or for a thin wide bar at its end with a short line. A
    -- name that would lie on another moves on, one that finds no room is left
    -- out (the list has them all). Elements not in question: the core ones, to
    -- find one's way by, and large ones.
    Map.CORE = { CDM_cooldowns = true, CDM_utility = true, CDM_buffs = true, player = true, target = true,
        RF_RaidFrames = true, RF_PartyFrames = true }
    function Map.Text()
        Map.NoText()
        local used, order, nl = {}, {}, 0
        local SW, SH = Map.stage:GetWidth() or 0, Map.stage:GetHeight() or 0
        for _, it in ipairs(Map.items) do
            local g = Map.boxes[it.key]
            if g and g:IsShown() then
                local s = g._style
                g._rank = (s == "hot" or s == "ahot") and 0 or (s == "a" or s == "b" or s == "bdim") and 1 or Map.CORE[it.key] and 2 or 3
                if g._rank < 3 or (s ~= "thin" and g._w2 >= 100 and g._h2 >= 100 and g._w2 * g._h2 >= 36000) then order[#order + 1] = g end
            end
        end
        table.sort(order, function(x, y)
            if x._rank ~= y._rank then return x._rank < y._rank end
            local p, q = x._w2 * x._h2, y._w2 * y._h2
            if p ~= q then return p > q end
            return x._key < y._key
        end)
        local function Try(t, x, y, w, h, dy)
            for i = 0, 8 do
                local yy = y + (i % 2 == 0 and -1 or 1) * math.ceil(i / 2) * (dy or 0)
                local xx = math.max(0, math.min(SW - w, x))
                yy = math.max(0, math.min(SH - h, yy))
                if not Overlaps(used, xx, yy, w, h) then
                    used[#used + 1] = { xx, yy, w, h }
                    t:ClearAllPoints()
                    t:SetPoint("BOTTOMLEFT", Map.stage, "BOTTOMLEFT", xx, yy)
                    return xx, yy
                end
                if not dy then return nil end
            end
        end
        for _, g in ipairs(order) do
            local it = Map.items[g._key]
            local t = Map.Plate(g, "_tag")
            local function Width(s) t._fs:SetText(s); return math.min(360, (t._fs:GetStringWidth() or 0) + 12) end
            local w, h = Width(it.label), 17
            local fits = g._w2 >= w and g._h2 >= 15
            local ofA = g._style == "ahot" or g._style == "a"
            if g._rank == 0 then
                -- The selection says whose place it is; A's old one below.
                local side = Map.Plate(g, "_side")
                local name = ofA and S.aName or S.bName
                if fits then
                    Map.PutPlate(t, it.label, w, h)
                    Try(t, g._l + g._w2 / 2 - w / 2, g._b + g._h2 / 2 - h / 2, w, h)
                    used[#used + 1] = { g._l, g._b, g._w2, g._h2 }
                end
                local say = fits and EllesmereUI.Lf("in '%1$s'", name) or EllesmereUI.Lf("%1$s in '%2$s'", it.label, name)
                local sw = Width(say)
                t._fs:SetText(it.label)
                Map.PutPlate(side, say, sw, h, true, ofA)
                if not Try(side, g._l + g._w2 / 2 - sw / 2, g._b + g._h2 + 6, sw, h, h + 2) then side:Hide() end
                local o = g._old
                if o and o:IsShown() then
                    local s2 = Map.Plate(o, "_side")
                    say = EllesmereUI.Lf("in '%1$s'", S.aName)
                    sw = Width(say)
                    t._fs:SetText(it.label)
                    Map.PutPlate(s2, say, sw, h, true, true)
                    if not Try(s2, o._l + o._w2 / 2 - sw / 2, o._b - h - 6, sw, h, h + 2) then s2:Hide() end
                end
            elseif g._rank == 2 then
                -- quiet, but on a ground of its own over the outlines
                Map.PutPlate(t, it.label, w, h, false, false, 0.6)
                if not fits then t._fill:SetColorTexture(0.075, 0.09, 0.11, 0.85) end
                if not Try(t, g._l + g._w2 / 2 - w / 2, fits and g._b + g._h2 / 2 - h / 2 or g._b + g._h2 + 3, w, h, h + 2) then t:Hide() end
            elseif fits then
                -- a tall one at its top, clear of the arrow
                local high = g._rank == 1 and g._h2 >= 44
                Map.PutPlate(t, it.label, w, h, false, false, STYLE[g._style][6])
                if not Try(t, g._l + g._w2 / 2 - w / 2, high and g._b + g._h2 - h - 4 or g._b + g._h2 / 2 - h / 2, w, h) then t:Hide() end
            else
                Map.PutPlate(t, it.label, w, h, true, ofA)
                local x, y
                if g._w2 > 2 * w then
                    x, y = Try(t, g._l + g._w2 + 14, g._b + g._h2 / 2 - h / 2, w, h, h + 2)
                    if x and x > g._l + g._w2 then
                        nl = nl + 1
                        local ln = Map.leads[nl]
                        if not ln then
                            ln = Map.arrows:CreateLine(nil, "ARTWORK")
                            ln:SetThickness(1.5)
                            Map.leads[nl] = ln
                        end
                        ln:SetColorTexture(ofA and 1 or CMP_R, ofA and 1 or CMP_G, ofA and 1 or CMP_B, 0.8)
                        ln:SetStartPoint("BOTTOMLEFT", Map.stage, g._l + g._w2, g._b + g._h2 / 2)
                        ln:SetEndPoint("BOTTOMLEFT", Map.stage, x, y + h / 2)
                        ln:Show()
                    end
                else
                    x = Try(t, g._l + g._w2 / 2 - w / 2, g._b + g._h2 + 3, w, h, h + 2)
                end
                if not x then t:Hide() end
            end
        end
    end

    -- An arrow from A's box to B's, edge to edge: a line and two short ones as
    -- its head. Boxes that overlap need none, unless selected (sel). a and b:
    -- { _l, _b, _w2, _h2 } from the bottom left of space.
    function Map.Arrow(set, layer, space, a, b, sel)
        if not set[1] then
            for i = 1, 3 do
                local ln = layer:CreateLine(nil, "ARTWORK")
                -- the anchor lines' look: a soft edge, off the pixel grid
                ln:SetThickness(3.5)
                ln:SetSnapToPixelGrid(false)
                ln:SetTexelSnappingBias(0)
                ln:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\textures\\soft-line")
                set[i] = ln
            end
        end
        local x1, y1 = a._l + a._w2 / 2, a._b + a._h2 / 2
        local x2, y2 = b._l + b._w2 / 2, b._b + b._h2 / 2
        -- Almost straight is drawn straight: a pixel of slant shows as a step.
        if math.abs(x2 - x1) < 4 then x1 = x2 end
        if math.abs(y2 - y1) < 4 then y1 = y2 end
        local dx, dy = x2 - x1, y2 - y1
        local function Out(g)
            return math.min(dx ~= 0 and (g._w2 / 2 + 2) / math.abs(dx) or 1, dy ~= 0 and (g._h2 / 2 + 2) / math.abs(dy) or 1)
        end
        local ca, cb = Out(a), Out(b)
        if ca + cb < 1 then
            x1, y1, x2, y2 = x1 + dx * ca, y1 + dy * ca, x2 - dx * cb, y2 - dy * cb
        elseif not sel then dx, dy = 0, 0 end
        if dx ~= 0 or dy ~= 0 then dx, dy = x2 - x1, y2 - y1 end
        local len = math.sqrt(dx * dx + dy * dy)
        if len < 6 then for _, ln in ipairs(set) do ln:Hide() end return end
        local ux, uy, hd = dx / len, dy / len, math.min(9, len / 2)
        local function Put(ln, xa, ya, xb, yb)
            ln:SetVertexColor(CMP_R, CMP_G, CMP_B, sel and 1 or 0.5)
            ln:SetStartPoint("BOTTOMLEFT", space, xa, ya)
            ln:SetEndPoint("BOTTOMLEFT", space, xb, yb)
            ln:Show()
        end
        Put(set[1], x1, y1, x2, y2)
        Put(set[2], x2 - ux * hd - uy * hd * 0.6, y2 - uy * hd + ux * hd * 0.6, x2, y2)
        Put(set[3], x2 - ux * hd + uy * hd * 0.6, y2 - uy * hd - ux * hd * 0.6, x2, y2)
    end

    -- Arrows, dashes and names: drawn once the boxes stand.
    function Map.Settle()
        local n = 0
        for _, it in ipairs(Map.items) do
            local g = Map.boxes[it.key]
            if g and g:IsShown() then
                DashBox(g)
                if g._old and g._old:IsShown() and it.kind == "moved" then
                    n = n + 1
                    Map.lines[n] = Map.lines[n] or {}
                    Map.Arrow(Map.lines[n], Map.arrows, Map.stage, g._old, g, it.key == view.sel)
                end
            end
        end
        for i = n + 1, #Map.lines do for _, ln in ipairs(Map.lines[i]) do ln:Hide() end end
        Map.Text()
    end

    -- Draws the view. glide: the boxes travel from where they stand.
    function Map.Draw(glide)
        local areas = {}
        local function Away(g) g:Hide(); g._cur = nil; if g._old then g._old:Hide() end end
        for key, g in pairs(Map.boxes) do if not Map.items[key] then Away(g) end end
        local moving = false
        for _, it in ipairs(Map.items) do
            local g = Map.boxes[it.key]
            local r, style, old = Map.Look(it)
            if not r then
                if g then Away(g) end
            else
                if not g then
                    g = MakeBox(Map.stage, true)
                    g._key = it.key
                    Map.boxes[it.key] = g
                end
                local ofB = STYLE[style][1] ~= 1
                if style == "hot" and view.mode == "b" then Paint(g, style, it.est, 0.85, 1, 0.95)
                else Paint(g, style, ofB and it.est and it.kind ~= nil) end
                g._from = glide and g:IsShown() and g._cur or nil
                g._to = r
                moving = moving or g._from ~= nil
                if not g._from then g._cur = r; Seat(g, r) end
                g:Show()
                areas[#areas + 1] = g
                if old then
                    if not g._old then g._old = MakeBox(Map.stage, false) end
                    Paint(g._old, style == "hot" and "ahot" or "aold")
                    Seat(g._old, old)
                    g._old:Show()
                elseif g._old then g._old:Hide() end
            end
        end
        -- smaller boxes above larger ones, B's place above A's
        table.sort(areas, function(x, y) return x._to.w * x._to.h > y._to.w * y._to.h end)
        local lvl = Map.stage:GetFrameLevel()
        for i, g in ipairs(areas) do
            g:SetFrameLevel(lvl + 1 + math.min(i, 100))
            if g._old then g._old:SetFrameLevel(lvl + 1) end
        end
        if not moving then Map.frame:SetScript("OnUpdate", nil); Map.Settle(); return end
        for _, set in ipairs(Map.lines) do for _, ln in ipairs(set) do ln:Hide() end end
        Map.NoText()
        for _, g in ipairs(areas) do
            g._dw = nil
            for _, t in ipairs(g._dash) do t:Hide() end
            for _, t in ipairs(g._edge) do t:Show() end
        end
        local at = 0
        Map.frame:SetScript("OnUpdate", function(self, dt)
            at = math.min(GLIDE, at + dt)
            local p = at / GLIDE
            p = p * p * (3 - 2 * p)
            for _, g in ipairs(areas) do
                local a, b = g._from, g._to
                if a then
                    g._cur = at >= GLIDE and b or { l = a.l + (b.l - a.l) * p, b = a.b + (b.b - a.b) * p,
                        w = a.w + (b.w - a.w) * p, h = a.h + (b.h - a.h) * p }
                    Seat(g, g._cur)
                end
            end
            if at >= GLIDE then
                self:SetScript("OnUpdate", nil)
                for _, g in ipairs(areas) do
                    g._from = nil
                    for _, t in ipairs(g._edge) do t:SetShown(not g._dashed) end
                end
                Map.Settle()
            end
        end)
    end

    function Map.Hover(key)
        for _, g in pairs(Map.boxes) do
            local on = key ~= nil and g._key == key
            if g._style and g._hov ~= on then
                g._hov = on
                local c = STYLE[g._style]
                g._fill:SetColorTexture(c[1], c[2], c[3], on and math.min(1, c[4] + 0.25) or c[4])
            end
        end
        for _, row in ipairs(Map.rows) do row._hov:SetShown(row:IsShown() and key ~= nil and row._key == key) end
    end

    function Map.Select(it, toggle)
        if toggle and view.sel == it.key then view.sel = nil else view.sel = it.key end
        view.open, view.picked = SEC_OF[it.kind], true
        if view.sel and it.kind == "size" then view.size = true end
        Map.Refresh()
        if view.sel then Map.Reveal(); Map.ringAt = 0 end
    end

    -- A click selects, a second one at the same spot opens Edit Layout with the
    -- element of the first: the list may have moved under the mouse since.
    function Map.Click(key)
        local now, x, y = GetTime(), GetCursorPosition()
        local c = Map.clicked
        Map.clicked = nil
        local double = c and now - c.at < 0.35 and math.abs(x - c.x) < 6 and math.abs(y - c.y) < 6
        local it = Map.items[double and c.key or key]
        if not (it and it.kind) then return end
        if double then
            Map.Select(it)
            Map.Edit(true)
        else
            Map.clicked = { key = key, at = now, x = x, y = y }
            Map.Select(it, true)
        end
    end

    function Map.Step(d)
        local order = Map.order or {}
        if #order == 0 then return end
        local at = d > 0 and 0 or 1
        for i, it in ipairs(order) do if it.key == view.sel then at = i end end
        view.sel = order[(at - 1 + d) % #order + 1].key
        Map.Deselect()
        Map.Refresh()
        Map.ringAt = 0
        if not view.edit then Map.Reveal() end
    end

    -- A faint ring closes in on a newly selected element, once: on the map its
    -- box, in Edit Layout its target (or its mover).
    function Map.DrawRing(dt)
        if not Map.ringAt then return end
        Map.ringAt = Map.ringAt + dt / 0.4
        local field = Map.up and "map" or "edit"
        local g
        if Map.up then g = view.sel and Map.boxes[view.sel]
        else g = Map.goal and Map.goal:IsShown() and Map.goal or Map.mover end
        local live = g and g:IsShown() and Map.ringAt < 1
        if not live then Map.ringAt = nil end
        for _, r in pairs(Map.rings) do r:Hide() end
        if not live then return end
        local r = Map.rings[field]
        if not r then
            r = MakeBox(Map.up and Map.arrows or _G.EllesmereUnlockMode, false)
            r._umCatcher = true
            Paint(r, "b")
            r._fill:SetColorTexture(0, 0, 0, 0)
            Map.rings[field] = r
        end
        if not Map.up then r:SetFrameLevel(g:GetFrameLevel() + 1) end
        local p = 1 - Map.ringAt
        local pad = 3 + 14 * p * p
        r:ClearAllPoints()
        r:SetPoint("TOPLEFT", g, "TOPLEFT", -pad, pad)
        r:SetPoint("BOTTOMRIGHT", g, "BOTTOMRIGHT", pad, -pad)
        r:SetAlpha(0.6 * math.min(1, Map.ringAt * 4, p * 3))
        r:Show()
    end

    -- One line of the list; what it shows is set by List.
    local function MakeRow()
        local row = CreateFrame("Button", nil, Map.child)
        row._bg = row:CreateTexture(nil, "BACKGROUND")
        row._bg:SetAllPoints()
        row._hov = row:CreateTexture(nil, "BORDER")
        row._hov:SetAllPoints()
        row._hov:SetColorTexture(1, 1, 1, 0.05)
        row._mark = row:CreateTexture(nil, "ARTWORK")
        row._mark:SetPoint("TOPLEFT"); row._mark:SetPoint("BOTTOMLEFT")
        row._mark:SetWidth(2)
        row._mark:SetColorTexture(CMP_R, CMP_G, CMP_B, 1)
        row._name = EllesmereUI.MakeFont(row, 12, nil, 1, 1, 1, 1)
        row._note = EllesmereUI.MakeFont(row, 11, nil, 1, 1, 1, 1)
        row._val = EllesmereUI.MakeFont(row, 12, nil, CMP_R, CMP_G, CMP_B, 1)
        for _, k in ipairs({ "_name", "_note", "_val" }) do row[k]:SetWordWrap(false); row[k]:SetJustifyH("LEFT") end
        row:SetScript("OnEnter", function(self)
            if self._key then Map.Hover(self._key) else self._hov:Show() end
        end)
        row:SetScript("OnLeave", function(self) Map.Hover(nil); self._hov:Hide() end)
        row:SetScript("OnClick", function(self)
            if self._sec == "size" then
                view.size, view.picked = not Map.sized, true
                local sel = view.sel and Map.items[view.sel]
                if sel and sel.kind == "size" then view.sel = nil end
                Map.fadeAt = 0
                Map.Refresh()
            elseif self._sec then
                view.open, view.sel, view.picked = view.open ~= self._sec and self._sec or nil, nil, true
                Map.fadeAt = 0
                Map.Refresh()
            elseif self._key then Map.Click(self._key) end
        end)
        return row
    end

    function Map.SecTitle(k)
        if k == "a" then return EllesmereUI.Lf("Only in '%1$s'", ShortName(S.aName)) end
        if k == "b" then return EllesmereUI.Lf("Only in '%1$s'", ShortName(S.bName)) end
        return k == "place" and EllesmereUI.L("Position & Size") or EllesmereUI.L("Same place, other anchor")
    end

    function Map.List()
        local n, y = 0, 0
        local W = LIST_W - 4
        -- grey: 0.55 for what stands back
        local function Row(h, x, name, val, color, grey)
            n = n + 1
            local row = Map.rows[n] or MakeRow()
            Map.rows[n] = row
            row._sec, row._key = nil, nil
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", Map.child, "TOPLEFT", 0, -y)
            row:SetSize(W, h)
            row._bg:SetColorTexture(1, 1, 1, 0)
            row._mark:Hide(); row._hov:Hide()
            row._name:SetText(name); row._note:SetText(""); row._val:SetText(val or "")
            row._name:ClearAllPoints(); row._note:ClearAllPoints(); row._val:ClearAllPoints()
            row._name:SetWidth(0); row._val:SetWidth(0)
            row._val:SetPoint("RIGHT", row, "RIGHT", -10, 0)
            row._name:SetPoint("LEFT", row, "LEFT", x, 0)
            row._name:SetPoint("RIGHT", row._val, "LEFT", -6, 0)
            row._name:SetTextColor(1, 1, 1, grey and 0.55 or 1)
            if color then row._val:SetTextColor(CMP_R, CMP_G, CMP_B, 1) else row._val:SetTextColor(1, 1, 1, grey and 0.55 or 1) end
            row:EnableMouse(true)
            row:Show()
            y = y + h
            return row
        end
        -- Position, size and anchor of the selected entry, A's beside B's.
        local function Detail(it)
            local function Cells(name, a, b)
                local row = Row(18, 18, name, b, true, true)
                row:EnableMouse(false)
                row._bg:SetColorTexture(1, 1, 1, 0.04)
                row._note:SetText(a)
                row._name:ClearAllPoints(); row._val:ClearAllPoints()
                row._name:SetPoint("LEFT", row, "LEFT", 18, 0); row._name:SetWidth(54)
                row._note:SetPoint("LEFT", row, "LEFT", 74, 0); row._note:SetWidth(92)
                row._val:SetPoint("LEFT", row, "LEFT", 170, 0); row._val:SetWidth(W - 178)
            end
            local none = "-"
            Cells(EllesmereUI.L("Position"), it.kind ~= "b" and it.ra and Offset(it.ra) or none, it.kind ~= "a" and it.rb and Offset(it.rb) or none)
            Cells(EllesmereUI.L("Size"), it.kind ~= "b" and it.ra and SizeText(it.ra) or none, it.kind ~= "a" and it.rb and SizeText(it.rb, it.est) or none)
            Cells(EllesmereUI.L("Anchor"), it.kind ~= "b" and LinkText(it.la) or none, it.kind ~= "a" and LinkText(it.lb) or none)
            if it.why then
                local row = Row(18, 18, Map.Note(it), nil, false, true)
                row:EnableMouse(false)
                row._bg:SetColorTexture(1, 1, 1, 0.04)
            end
        end
        local sel = view.sel and Map.items[view.sel]
        Map.selY = nil
        local function Entry(it, x, text, grey)
            local row = Row(ROW_H, x, text, nil, false, grey)
            row._key = it.key
            if sel == it then
                row._bg:SetColorTexture(CMP_R, CMP_G, CMP_B, 0.14)
                Map.selY = y - ROW_H
                Detail(it)
            end
            return row
        end
        local function Entries(list)
            for _, it in ipairs(list) do
                local more = it.group and #it.group > 1 and #it.group - 1
                local inGroup = sel and (sel == it or (it.group and sel.head == it))
                local row = Entry(it, 18, it.label .. (more and " " .. CMP_HEX .. "+" .. more .. "|r" or ""))
                if inGroup then row._mark:Show() end
                for _, g in ipairs(inGroup and it.group or {}) do
                    if g ~= it then Entry(g, 30, g.label)._mark:Show() end
                end
            end
        end
        local shown = 0
        for _, k in ipairs(SECTIONS) do
            local s, open = Map.sec[k], view.open == k
            shown = shown + s.n
            if s.n > 0 then
                local head = Row(23, 10, Map.SecTitle(k), s.n .. (open and "  -" or "  +"), k == "place" or k == "b", k == "anchor")
                head._sec = k
                head._bg:SetColorTexture(1, 1, 1, open and 0.08 or 0.03)
                if open and k == "place" then
                    Entries(Map.sec.moved)
                    if Map.sec.size.n > 0 then
                        Row(ROW_H, 18, EllesmereUI.L("Size only"), Map.sec.size.n .. (Map.sized and "  -" or "  +"), false, true)._sec = "size"
                        if Map.sized then Entries(Map.sec.size) end
                    end
                elseif open then Entries(s) end
            end
        end
        if shown == 0 then
            local row = Row(44, 10, view.words and EllesmereUI.L("No element matches the filter.") or EllesmereUI.L("Both profiles place everything the same way."))
            row._name:SetWordWrap(true)
            row:EnableMouse(false)
            Map.said = row
        elseif Map.said then Map.said._name:SetWordWrap(false); Map.said = nil end
        for i = n + 1, #Map.rows do Map.rows[i]:Hide() end
        Map.child:SetHeight(math.max(1, y))
        -- The window is as high as its list, up to the room it may take.
        local H = UIParent:GetHeight() * Map.k
        local top = HEAD_H + 62
        local listH = math.max(44, math.min(y, math.min(480, math.max(300, H * 0.5)) - top - FOOT_H))
        Map.panelH = view.fold and HEAD_H + FOOT_H or top + listH + FOOT_H
        Map.panel:SetSize(LIST_W, Map.panelH)
        for _, f in ipairs({ Map.switch, Map.search, Map.scroll }) do f:SetShown(not view.fold) end
        Map.foldBtn._fs:SetText(view.fold and "+" or "-")
        if Map.thumb then Map.thumb() end
        Map.title:SetText(Map.all == 1 and EllesmereUI.L("1 difference") or EllesmereUI.Lf("%1$d differences", Map.all))
    end

    -- Scrolls the list so the selected entry is in sight.
    function Map.Reveal()
        local top, h = Map.selY, Map.scroll:GetHeight() or 0
        if not top or view.fold then return end
        local at = Map.scroll:GetVerticalScroll() or 0
        local span = ROW_H + 72
        if top < at then Map.scrollTo(top) elseif top + span > at + h then Map.scrollTo(math.max(0, math.min(top, top + span - h))) end
    end

    -- The map's own unit is 1/1080 of the screen's height whatever the UI
    -- scale, but never less than a pixel, so its text stays readable.
    function Map.Layout()
        local uh = UIParent:GetHeight()
        local _, ph = GetPhysicalScreenSize()
        Map.z = uh / 1080 * math.max(1, 1080 / (Num(ph) and ph > 0 and ph or 1080))
        Map.k = 1 / Map.z
        Map.frame:SetScale(Map.z)
        Map.stage:SetSize(UIParent:GetWidth() * Map.k, uh * Map.k)
    end

    -- The window's place: where it was dragged to (EllesmereUIDB.compareMapPos,
    -- from the top left in 1/1080 of the screen's height), else the top right.
    function Map.Place()
        if Map.drag then return end
        local W, H = UIParent:GetWidth() * Map.k, UIParent:GetHeight() * Map.k
        local at = EllesmereUIDB and EllesmereUIDB.compareMapPos
        local x, y
        if type(at) == "table" and Num(at.x) and Num(at.y) then x, y = at.x * H / 1080, at.y * H / 1080
        else x, y = W - LIST_W - 24, 24 end
        x, y = math.max(0, math.min(W - LIST_W, x)), math.max(0, math.min(H - Map.panelH, y))
        Map.at = { x, y }
        Map.panel:ClearAllPoints()
        Map.panel:SetPoint("TOPLEFT", Map.frame, "TOPLEFT", x, -y)
    end
    function Map.Drop()
        if not Map.drag then return end
        Map.drag = false
        Map.panel:StopMovingOrSizing()
        local l, t = Map.panel:GetLeft(), Map.panel:GetTop()
        if Num(l) and Num(t) and EllesmereUIDB then
            local H = UIParent:GetHeight() * Map.k
            EllesmereUIDB.compareMapPos = { x = l * 1080 / H, y = (H - t) * 1080 / H }
        end
        if Map.up then Map.Place() end
    end

    -- A button of the window or the bar in the house look.
    local function Button(parent, text, tip, click)
        local b = CreateFrame("Button", nil, parent)
        b:SetFrameLevel(parent:GetFrameLevel() + 2)
        local _, _, lbl = EllesmereUI.MakeStyledButton(b, text, 12, EllesmereUI.WB_COLOURS, click)
        lbl:SetWordWrap(false)
        b._lbl = lbl
        if tip then
            b:HookScript("OnEnter", function(self) EllesmereUI.ShowWidgetTooltip(self, tip, { justify = "LEFT" }) end)
            b:HookScript("OnLeave", function() EllesmereUI.HideWidgetTooltip() end)
        end
        return b
    end
    -- The window's view switch: cells side by side in one rounded frame. Not
    -- BuildSegmentedControl: two of them carry their box's look as a sample,
    -- the names change with the profiles, and it fills the window's width.
    local function Switch(parent, defs, click)
        local sw = CreateFrame("Frame", nil, parent)
        sw:SetFrameLevel(parent:GetFrameLevel() + 1)
        local bg = sw:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(1, 1, 1, 0.04)
        EllesmereUI.MakeRoundedBorder(sw, 1, 1, 1, 0.18, bg)
        sw._segs = {}
        for i, d in ipairs(defs) do
            local seg = CreateFrame("Button", nil, sw)
            seg:SetFrameLevel(sw:GetFrameLevel() + 1)
            seg._mode = d.mode
            seg._bg = seg:CreateTexture(nil, "ARTWORK")
            seg._bg:SetAllPoints()
            seg._fs = EllesmereUI.MakeFont(seg, 12, nil, 1, 1, 1, 0.75)
            seg._fs:SetWordWrap(false)
            seg._fs:SetPoint("CENTER", seg, "CENTER", d.sample and 7 or 0, 0)
            if d.sample then
                local g = MakeBox(seg, false)
                g:SetSize(11, 8)
                g:SetPoint("RIGHT", seg._fs, "LEFT", -5, 0)
                Paint(g, d.sample)
            end
            seg:SetScript("OnClick", function() click(d.mode) end)
            seg:SetScript("OnEnter", function(self) EllesmereUI.ShowWidgetTooltip(self, d.tip, { justify = "LEFT" }) end)
            seg:SetScript("OnLeave", function() EllesmereUI.HideWidgetTooltip() end)
            sw._segs[i] = seg
        end
        return sw
    end
    -- texts by mode; the cells share width w by their text.
    local function FitSwitch(sw, texts, samples, h, w)
        local sum, own = 0, {}
        for i, seg in ipairs(sw._segs) do
            seg._fs:SetText(texts[seg._mode])
            own[i] = math.floor((seg._fs:GetStringWidth() or 40) + (samples[seg._mode] and 32 or 18))
            sum = sum + own[i]
        end
        local x = 0
        for i, seg in ipairs(sw._segs) do
            local cw = i == #sw._segs and w - x or math.floor(own[i] * w / sum)
            seg:ClearAllPoints()
            seg:SetPoint("LEFT", sw, "LEFT", x, 0)
            seg:SetSize(cw, h)
            x = x + cw
        end
        sw:SetSize(w, h)
    end
    local function PaintSwitch(sw, mode)
        for _, seg in ipairs(sw._segs) do
            local on = seg._mode == mode
            seg._bg:SetColorTexture(CMP_R, CMP_G, CMP_B, on and 0.22 or 0)
            if on then seg._fs:SetTextColor(CMP_R, CMP_G, CMP_B, 1) else seg._fs:SetTextColor(1, 1, 1, 0.75) end
        end
    end

    -- Only the window's own box filters the map; the top bar's empties itself
    -- with the bar.
    function Map.ReadFilter()
        local text = tostring(Map.box:GetText() or "")
        local words = EllesmereUI._unlockFilter.Parse(text)
        Map.hint:SetShown(text == "")
        Map.clear:SetShown(text ~= "")
        local key = words and table.concat(words, " ") or ""
        if key == (Map.wordKey or "") then return end
        Map.wordKey, view.words, view.picked, view.size = key, words, nil, nil
        if bT and S.active then Map.Refresh() end
    end

    -- What the boxes mean and how the window is used, shown beside its "i".
    function Map.Info(on)
        local c = Map.info
        if not on then if c then c:Hide() end return end
        if not c then
            c = CreateFrame("Frame", nil, Map.panel)
            c:SetFrameLevel(Map.panel:GetFrameLevel() + 20)
            c:SetClampedToScreen(true)
            c:EnableMouse(false)
            EllesmereUI.MakeRoundedCard(c, 0.2, 0.98, nil, 0.05, 0.06, 0.07)
            c._fs = {}
            local y = 12
            for i, d in ipairs({ { "aold" }, { "b" }, { "b", true }, { "thin" }, { "ghost" }, {}, {}, {}, {}, {}, {} }) do
                if i == 6 then y = y + 6 end
                if d[1] then
                    local g = MakeBox(c, false)
                    g:SetSize(18, 11)
                    g:SetPoint("TOPLEFT", c, "TOPLEFT", 12, -y - 2)
                    Paint(g, d[1], d[2])
                    if d[2] then Dashes(g, 18, 11, false) end
                end
                local fs = EllesmereUI.MakeFont(c, 12, nil, 1, 1, 1, 0.9)
                fs:SetWordWrap(false)
                fs:SetPoint("TOPLEFT", c, "TOPLEFT", d[1] and 40 or 12, -y)
                c._fs[i] = fs
                y = y + 19
            end
            c._h = y + 8
            Map.info = c
        end
        local w = 0
        for i, t in ipairs({ EllesmereUI.Lf("Place in '%1$s'", S.aName), EllesmereUI.Lf("Place in '%1$s'", S.bName), EllesmereUI.L("Size estimated"), EllesmereUI.L("Same place, another size"),
            EllesmereUI.L("No difference in this list"), EllesmereUI.L("Positions are only shown, not imported: move the element in Edit Layout."), EllesmereUI.L("Double Click an element: move it in Edit Layout."), EllesmereUI.L("Drag the title: move this window."), EllesmereUI.L("Double Click the title: put it back."),
            EllesmereUI.L("Hold Shift: hide this window."), EllesmereUI.L("Escape: leave Unlock Mode.") }) do
            c._fs[i]:SetText(t)
            w = math.max(w, (c._fs[i]:GetStringWidth() or 0) + (i < 6 and 52 or 24))
        end
        c:SetSize(w, c._h)
        c:ClearAllPoints()
        if Map.at and Map.at[1] + LIST_W + w + 8 > UIParent:GetWidth() * Map.k then c:SetPoint("TOPRIGHT", Map.panel, "TOPLEFT", -6, 0)
        else c:SetPoint("TOPLEFT", Map.panel, "TOPRIGHT", 6, 0) end
        c:Show()
    end

    local function MakePanel(f)
        local p = CreateFrame("Frame", nil, f)
        Map.panel = p
        p:SetFrameLevel(f:GetFrameLevel() + 132)
        p:SetMovable(true)
        p:SetClampedToScreen(true)
        p:EnableMouse(true)
        EllesmereUI.MakeRoundedCard(p, 0.22, 0.97, nil, 0.085, 0.10, 0.12)
        p:SetScript("OnHide", function() Map.Drop(); Map.Info(false) end)
        -- The head: drag to move, double click to put back.
        local head = CreateFrame("Button", nil, p)
        head:SetFrameLevel(p:GetFrameLevel() + 1)
        head:SetPoint("TOPLEFT"); head:SetPoint("TOPRIGHT")
        head:SetHeight(HEAD_H)
        head:RegisterForDrag("LeftButton")
        head:SetScript("OnDragStart", function() Map.drag = true; Map.Info(false); p:StartMoving() end)
        head:SetScript("OnDragStop", Map.Drop)
        head:SetScript("OnDoubleClick", function()
            if EllesmereUIDB then EllesmereUIDB.compareMapPos = nil end
            Map.Place()
        end)
        Map.head = head
        local grip = head:CreateTexture(nil, "ARTWORK")
        grip:SetSize(16, 16)
        grip:SetPoint("LEFT", head, "LEFT", 8, 0)
        grip:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\icons\\eui-directions.png")
        grip:SetAlpha(0.6)
        head:SetScript("OnEnter", function() grip:SetAlpha(1) end)
        head:SetScript("OnLeave", function() grip:SetAlpha(0.6) end)
        Map.title = EllesmereUI.MakeFont(head, 14, nil, 1, 1, 1, 1)
        Map.title:SetPoint("LEFT", head, "LEFT", 30, 0)
        Map.title:SetPoint("RIGHT", head, "RIGHT", -56, 0)
        Map.title:SetJustifyH("LEFT")
        Map.title:SetWordWrap(false)
        local function Small(text, x)
            local b = CreateFrame("Button", nil, p)
            b:SetFrameLevel(head:GetFrameLevel() + 1)
            b:SetSize(22, 22)
            b:SetPoint("RIGHT", head, "RIGHT", x, 0)
            b._fs = EllesmereUI.MakeFont(b, 14, nil, 1, 1, 1, 0.7)
            b._fs:SetPoint("CENTER")
            b._fs:SetText(text)
            b:SetScript("OnEnter", function(self) self._fs:SetTextColor(1, 1, 1, 1) end)
            b:SetScript("OnLeave", function(self) self._fs:SetTextColor(1, 1, 1, 0.7) end)
            return b
        end
        local i = Small("", -30)
        local ico = i:CreateTexture(nil, "ARTWORK")
        ico:SetSize(15, 15)
        ico:SetPoint("CENTER")
        ico:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\icons\\eui-info.png")
        ico:SetAlpha(0.7)
        i:HookScript("OnEnter", function() ico:SetAlpha(1); Map.Info(true) end)
        i:HookScript("OnLeave", function() ico:SetAlpha(0.7); Map.Info(false) end)
        Map.foldBtn = Small("-", -6)
        Map.foldBtn:SetScript("OnClick", function() view.fold = not view.fold; Map.Refresh() end)
        Map.switch = Switch(p, {
            { mode = "a", sample = "aold", tip = EllesmereUI.L("Shows only the active profile.") },
            { mode = "both", tip = EllesmereUI.L("Shows what differs: the active profile's place in white, the other's in green.") },
            { mode = "b", sample = "b", tip = EllesmereUI.L("Shows only the other profile.") },
        }, function(mode)
            view.mode = mode
            Map.Refresh(true)
        end)
        Map.switch:SetPoint("TOPLEFT", p, "TOPLEFT", 8, -HEAD_H - 3)
        -- The filter, as the top bar's (which is away with it).
        local s = CreateFrame("Frame", nil, p)
        s:SetFrameLevel(p:GetFrameLevel() + 1)
        s:SetSize(LIST_W - 16, 24)
        s:SetPoint("TOPLEFT", p, "TOPLEFT", 8, -HEAD_H - 33)
        local sbg = s:CreateTexture(nil, "BACKGROUND")
        sbg:SetAllPoints()
        sbg:SetColorTexture(0.02, 0.025, 0.03, 0.9)
        local edge = EllesmereUI.MakeRoundedBorder(s, 1, 1, 1, 0.18, sbg)
        local icon = s:CreateTexture(nil, "ARTWORK")
        icon:SetSize(13, 13)
        icon:SetPoint("LEFT", s, "LEFT", 8, 0)
        icon:SetTexture("Interface\\AddOns\\EllesmereUI\\media\\icons\\filter.png")
        icon:SetAlpha(0.7)
        Map.hint = EllesmereUI.MakeFont(s, 12, nil, 1, 1, 1, 0.45)
        Map.hint:SetPoint("LEFT", s, "LEFT", 28, 0)
        Map.hint:SetText(EllesmereUI.L("Filter elements..."))
        local box = CreateFrame("EditBox", nil, s)
        box:SetPoint("TOPLEFT", s, "TOPLEFT", 26, 0)
        box:SetPoint("BOTTOMRIGHT", s, "BOTTOMRIGHT", -22, 0)
        box:SetAutoFocus(false)
        box:SetMaxLetters(40)
        local font = Map.hint:GetFont()
        if font then box:SetFont(font, 12, "") end
        box:SetTextInsets(2, 2, 0, 0)
        box:SetTextColor(1, 1, 1, 0.95)
        box:SetScript("OnTextChanged", Map.ReadFilter)
        box:SetScript("OnEscapePressed", function(self) self:SetText(""); self:ClearFocus() end)
        box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
        -- A click anywhere else gives the keyboard back.
        box:SetScript("OnEditFocusGained", function(self) self:RegisterEvent("GLOBAL_MOUSE_DOWN"); edge:SetColor(1, 1, 1, 0.4) end)
        box:SetScript("OnEditFocusLost", function(self) self:UnregisterEvent("GLOBAL_MOUSE_DOWN"); edge:SetColor(1, 1, 1, 0.18) end)
        box:SetScript("OnHide", function(self) self:ClearFocus() end)
        box:SetScript("OnEvent", function(self) if not s:IsMouseOver() then self:ClearFocus() end end)
        Map.search, Map.box = s, box
        Map.clear = CreateFrame("Button", nil, s)
        Map.clear:SetFrameLevel(box:GetFrameLevel() + 2)
        Map.clear:SetSize(18, 18)
        Map.clear:SetPoint("RIGHT", s, "RIGHT", -3, 0)
        local x = EllesmereUI.MakeFont(Map.clear, 12, nil, 1, 1, 1, 0.6)
        x:SetPoint("CENTER")
        x:SetText("x")
        Map.clear:SetScript("OnEnter", function() x:SetTextColor(1, 1, 1, 1) end)
        Map.clear:SetScript("OnLeave", function() x:SetTextColor(1, 1, 1, 0.6) end)
        Map.clear:SetScript("OnClick", function() box:SetText(""); box:ClearFocus() end)
        Map.clear:Hide()
        Map.scroll = CreateFrame("ScrollFrame", nil, p)
        Map.scroll:SetPoint("TOPLEFT", p, "TOPLEFT", 2, -HEAD_H - 62)
        Map.scroll:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -2, FOOT_H)
        Map.child = CreateFrame("Frame", nil, Map.scroll)
        Map.child:SetSize(LIST_W - 4, 1)
        Map.scroll:SetScrollChild(Map.child)
        Map.thumb, Map.scrollTo = EllesmereUI.AttachSmoothScrollbar(Map.scroll, { step = ROW_H * 3, child = Map.child })
        -- The foot: < where the selection stands >, Edit Layout, Exit.
        Map.prev = Button(p, "<", EllesmereUI.L("Previous difference"), function() Map.Step(-1) end)
        Map.next = Button(p, ">", EllesmereUI.L("Next difference"), function() Map.Step(1) end)
        Map.where = EllesmereUI.MakeFont(p, 12, nil, 1, 1, 1, 0.9)
        Map.where:SetWordWrap(false)
        Map.editBtn = Button(p, EllesmereUI.L("Edit Layout"), EllesmereUI.L("Move elements in the normal Unlock Mode. The selected element shows its place in the other profile."),
            function() Map.Edit(true) end)
        Map.exit = Button(p, EllesmereUI.L("Exit"), nil, function() EllesmereUI:ToggleUnlockMode() end)
        local ew = math.min(76, math.max(48, (Map.exit._lbl:GetStringWidth() or 0) + 18))
        local lw = math.min(LIST_W - 124 - ew, math.max(78, (Map.editBtn._lbl:GetStringWidth() or 0) + 18))
        Map.exit._lbl:SetWidth(ew - 6); Map.editBtn._lbl:SetWidth(lw - 6)
        Map.exit:SetSize(ew, 24); Map.editBtn:SetSize(lw, 24)
        Map.prev:SetSize(24, 24); Map.next:SetSize(24, 24)
        Map.prev:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", 8, 6)
        Map.exit:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -8, 6)
        Map.editBtn:SetPoint("RIGHT", Map.exit, "LEFT", -6, 0)
        Map.next:SetPoint("RIGHT", Map.editBtn, "LEFT", -6, 0)
        Map.where:SetPoint("LEFT", Map.prev, "RIGHT", 2, 0)
        Map.where:SetPoint("RIGHT", Map.next, "LEFT", -2, 0)
        Map.where:SetJustifyH("CENTER")
    end

    function Map.Make(uf)
        if Map.frame then return end
        local f = CreateFrame("Frame", nil, uf)
        f:SetAllPoints(UIParent)
        f:SetFrameLevel(uf:GetFrameLevel() + 60)
        f:EnableMouse(true)
        f:EnableMouseWheel(true)
        f:SetScript("OnMouseWheel", function() end)
        f._umCatcher = true   -- not an element for the top bar's hover mode
        Map.bg = f:CreateTexture(nil, "BACKGROUND")
        Map.bg:SetAllPoints()
        Map.bg:SetColorTexture(0.075, 0.09, 0.11, 0.98)
        Map.frame = f
        Map.stage = CreateFrame("Frame", nil, f)
        Map.stage:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 0, 0)
        Map.stage:SetFrameLevel(f:GetFrameLevel() + 1)
        Map.arrows = CreateFrame("Frame", nil, Map.stage)
        Map.arrows:SetAllPoints()
        Map.arrows:SetFrameLevel(Map.stage:GetFrameLevel() + 110)
        Map.arrows:EnableMouse(false)
        Map.labels = CreateFrame("Frame", nil, Map.stage)
        Map.labels:SetAllPoints()
        Map.labels:SetFrameLevel(Map.stage:GetFrameLevel() + 120)
        Map.labels:EnableMouse(false)
        MakePanel(f)
        f:Hide()
        -- Edit Layout: the world dimmed under one mover, and the map's ground
        -- fading out over everything. Neither takes the mouse.
        Map.dim = CreateFrame("Frame", nil, uf)
        Map.dim:SetAllPoints(UIParent)
        Map.dim:SetFrameLevel(uf:GetFrameLevel() + 3)
        local t = Map.dim:CreateTexture(nil, "BACKGROUND")
        t:SetAllPoints()
        t:SetColorTexture(0, 0, 0, 0.5)
        Map.veil = CreateFrame("Frame", nil, uf)
        Map.veil:SetAllPoints(UIParent)
        Map.veil:SetFrameLevel(uf:GetFrameLevel() + 890)
        t = Map.veil:CreateTexture(nil, "BACKGROUND")
        t:SetAllPoints()
        t:SetColorTexture(0.075, 0.09, 0.11, 0.98)
        for _, v in ipairs({ Map.dim, Map.veil }) do v:EnableMouse(false); v._umCatcher = true; v:Hide() end
        Map.clock = CreateFrame("Frame", nil, uf)
        Map.clock:SetScript("OnUpdate", Map.Tick)
        Map.clock:Hide()
    end

    -- A resting mover's alpha: 1, or 0.55 (MOVER_ALPHA) while the top bar says
    -- Dark Overlays are off; its switch has no getter outside Unlock Mode.
    function Map.Rest(uf)
        local hud = Map.hud
        local fs = hud and hud._darkOverlayBtn and hud._darkOverlayBtn._label
        return fs and fs:GetText() == EllesmereUI.L("Dark Overlays\nDisabled") and 0.55 or 1
    end

    -- The movers and the game's own Unlock Mode overlays, put away or back;
    -- with Only This on the selected one stays. True once at least one has
    -- faded in. One put away while it fades in comes back at its resting alpha
    -- (Map.Rest). One the top bar's filter hides is marked too: the filter
    -- forgets it as the bar goes, and its Sync decides whether it shows.
    function Map.Movers(uf, away)
        local rest, only = false, view.edit and view.only
        local on = Map.up or only
        local kids = { uf:GetChildren() }
        for i = 1, #kids do
            local m = kids[i]
            if m._barKey or m._applyAccent then
                if away and not (only and m._barKey and m._barKey == view.sel) then
                    if m:IsShown() then
                        rest = rest or (m:GetAlpha() or 1) >= 0.5
                        if on then
                            m._cmpAway, m._tempHidden, m._hoverPending = true, true, false
                            if m._hideOverlayText then m._hideOverlayText() end
                            if m._cogBtn then m._cogBtn:Hide() end
                            m:Hide()
                        end
                    elseif on and not m._tempHidden and (m._barKey or m._filterHidden) then
                        m._cmpAway, m._tempHidden = true, true
                    end
                elseif m._cmpAway then
                    m._cmpAway, m._tempHidden = nil, nil
                    if Ghosts.UnlockOpen() then
                        if (m:GetAlpha() or 1) < 0.5 then m:SetAlpha(m._barKey and Map.Rest(uf) or 1) end
                        if m._barKey and m.Sync then m:Sync() else m:Show() end
                    end
                end
            end
        end
        if away and on then
            if Map.up and EllesmereUI._DeselectSelectedMover then EllesmereUI._DeselectSelectedMover() end
            if EllesmereUI._HideFallbackGhosts then EllesmereUI._HideFallbackGhosts() end
            if EllesmereUI._HideOverrideGhosts then EllesmereUI._HideOverrideGhosts() end
        elseif not away and Ghosts.UnlockOpen() then
            for _, set in ipairs({ "Fallback", "Override" }) do
                if EllesmereUI["_Refresh" .. set .. "Ghosts"] then EllesmereUI["_Refresh" .. set .. "Ghosts"]() end
                if EllesmereUI["_Set" .. set .. "GhostsAlpha"] then EllesmereUI["_Set" .. set .. "GhostsAlpha"](1) end
            end
        end
        return rest
    end

    -- In the normal Unlock Mode: B's place of the selected element with an
    -- arrow from its mover. Nothing of it takes the mouse.
    function Map.Target(uf)
        local it = view.edit and view.sel and Map.items and Map.items[view.sel]
        local g = Map.goal
        if Map.dim then Map.dim:SetShown(view.edit and view.only and it ~= nil) end
        -- its name hangs on the Unlock Mode frame, not on g
        if g then g:Hide(); if g._name then g._name:Hide() end end
        if Map.now then Map.now:Hide() end
        Map.mover = nil
        if not it then return end
        if not g then
            g = MakeBox(uf, false)
            g._umCatcher = true
            g._set = {}
            Map.goal = g
        end
        local kids, top = { uf:GetChildren() }, uf:GetFrameLevel() + 60
        for i = 1, #kids do
            if kids[i]._barKey then top = math.max(top, kids[i]._raisedLevel or 0) end
            if kids[i]._barKey == it.key and kids[i]:IsShown() then Map.mover = kids[i] end
        end
        local function Say(owner, field, text, white)
            local t = Map.Plate(owner, field, uf)
            t._umCatcher = true
            t:SetClampedToScreen(true)
            t:SetScale(Map.z)
            t:SetFrameLevel(top + 112)
            t._fs:SetText(text)
            Map.PutPlate(t, text, (t._fs:GetStringWidth() or 0) + 14, 19, true, white)
            t:ClearAllPoints()
            return t
        end
        if Map.mover then Say(Map, "now", EllesmereUI.Lf("now, in '%1$s'", S.aName), true):SetPoint("TOP", Map.mover, "BOTTOM", 0, -6) end
        if not it.rb or it.kind == "a" then return end
        g:ClearAllPoints()
        g:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", it.rb.l, it.rb.b)
        g:SetSize(it.rb.w, it.rb.h)
        g._l, g._b, g._w2, g._h2 = it.rb.l, it.rb.b, it.rb.w, it.rb.h
        Paint(g, "hot", it.est)
        DashBox(g)
        g:SetFrameLevel(top + 110)   -- over a hovered mover, under menus and popups
        g:Show()
        Say(g, "_name", EllesmereUI.Lf("%1$s in '%2$s'", it.label, S.bName or "?")):SetPoint("BOTTOM", g, "TOP", 0, 6)
        Map.followed = nil
        Map.Follow()
    end

    -- The arrow follows the mover while it is dragged.
    function Map.Follow()
        local g, m = Map.goal, Map.mover
        if not (g and g:IsShown()) then return end
        local l, b, w, h
        if m and m:IsShown() then l, b, w, h = m:GetLeft(), m:GetBottom(), m:GetWidth(), m:GetHeight() end
        if not (Num(l) and Num(b) and Num(w) and Num(h)) then
            for _, ln in ipairs(g._set) do ln:Hide() end
            return
        end
        local r = m:GetEffectiveScale() / UIParent:GetEffectiveScale()
        local sig = l * r + b * r * 10007
        if Map.followed == sig then return end
        Map.followed = sig
        Map.Arrow(g._set, g, UIParent, { _l = l * r, _b = b * r, _w2 = w * r, _h2 = h * r }, g, true)
    end

    -- on: the map goes, the normal Unlock Mode shows: only the selected
    -- element's mover, or all of them (only = false, or nothing selected).
    function Map.Edit(on, only)
        local uf = _G.EllesmereUnlockMode
        if on and not bT.edited then Map.Collect(); bT.edited = true end
        if only == nil then only = view.sel ~= nil end
        view.edit, view.only = on, on and only
        if not uf then return end
        Map.up = not on
        Map.frame:SetShown(not on)
        EllesmereUI.HideWidgetTooltip()
        if on then
            Map.Movers(uf, false)
            Map.HideTopBar(false)
            Map.veilAt = 0
            Map.veil:SetAlpha(1)
            Map.veil:Show()
            -- the first-open tip points at the top bar
            if Map.tip and not (EllesmereUIDB and EllesmereUIDB.unlockTipSeen) then EllesmereUI.ShowTipCallout(Map.tip) end
        else
            Map.veil:Hide()
            Map.Movers(uf, true)   -- before the bar goes: it marks what the bar's filter hid
            Map.HideTopBar(true)
            Map.Movers(uf, true)   -- and what the emptied filter brought back
            if Map.tip then Map.tip:Hide() end
            Map.backAt = 0
            Map.frame:SetAlpha(0)
        end
        Map.Refresh()
    end

    -- A mover that goes away must not stay the one the arrow keys move.
    function Map.Deselect()
        if view.edit and view.only and EllesmereUI._DeselectSelectedMover then EllesmereUI._DeselectSelectedMover() end
    end

    -- The switch in Edit Layout: one mover or all.
    function Map.Only(only)
        local uf = _G.EllesmereUnlockMode
        if only and not view.sel and Map.order and Map.order[1] then view.sel = Map.order[1].key end
        view.only = only and view.sel ~= nil
        Map.Deselect()
        if uf and not view.only then Map.Movers(uf, false) end
        Map.Refresh()
    end

    function Map.Refresh(glide)
        local uf = _G.EllesmereUnlockMode
        if not (bT and S.active and uf and Map.frame) then return end
        Map.Collect()
        Map.Layout()
        if Map.up then
            Map.Draw(glide)
            Map.List()
            Map.Place()
        elseif view.edit and view.only then
            if view.sel then Map.Movers(uf, true) else view.only = false; Map.Movers(uf, false) end
        end
        Map.Target(uf)
        Map.PaintBar()
    end

    -- True while the window lies on the selected element.
    function Map.Covers()
        local it = view.sel and Map.items and Map.items[view.sel]
        if not (it and Map.at) then return false end
        local k, H = Map.k, UIParent:GetHeight() * Map.k
        local r = view.mode ~= "a" and it.rb or it.ra
        if not r then return false end
        return Overlaps({ { r.l * k, H - (r.b + r.h) * k, r.w * k, r.h * k } }, Map.at[1], Map.at[2], LIST_W, Map.panelH or 0)
    end

    -- One clock for the fades, Shift and the opening. A child of the Unlock
    -- Mode frame and never hidden with the window, so a Shift released in
    -- between (or outside the game) is seen.
    local OPEN = 1.3
    function Map.Tick(_, dt)
        local uf = _G.EllesmereUnlockMode
        local hud = Map.hud
        local typing = hud and hud._filterBox and hud._filterBox:HasFocus() or Map.box:HasFocus()
        local shift = IsShiftKeyDown() and not typing and not Map.drag
        if not Map.up then
            if Map.veilAt then
                Map.veilAt = Map.veilAt + dt / 0.2
                if Map.veilAt >= 1 then Map.veilAt = nil; Map.veil:Hide() else Map.veil:SetAlpha(1 - Map.veilAt) end
            end
            if bar and view.edit then bar:SetShown(not shift) end
            Map.Follow()
            Map.DrawRing(dt)
            return
        end
        if Map.age and Map.age < 3 then
            -- The opening builds and fades the movers over two seconds: each is
            -- put away in its first frame.
            Map.Movers(uf, true)
            local t = Map.age + dt
            Map.age = t
            local function Ramp(from, to) return math.max(0, math.min(1, (t - from) / (to - from))) end
            local bg, all, arrows = 1, 1, 1
            if t < OPEN then bg, all, arrows = Ramp(0.35, 0.85), Ramp(0.85, 1.15), Ramp(1.15, OPEN) end
            Map.bg:SetAlpha(bg)
            Map.openA = all
            Map.arrows:SetAlpha(arrows)
            screenFrame:SetAlpha(0.35 * bg)
            -- A's frames have settled: drawn once more where they are
            if t >= 3 and not Map.frame:GetScript("OnUpdate") then Map.Refresh() end
        end
        if Map.backAt then
            Map.backAt = Map.backAt + dt / 0.2
            Map.frame:SetAlpha(math.min(1, Map.backAt))
            if Map.backAt >= 1 then Map.backAt = nil end
        end
        local open = Map.openA or 1
        if Map.fadeAt then
            Map.fadeAt = Map.fadeAt + dt / 0.15
            if Map.fadeAt >= 1 then Map.fadeAt = nil end
        end
        Map.stage:SetAlpha(open * (Map.fadeAt and 0.4 + 0.6 * Map.fadeAt or 1))
        -- Shift hides the window; over the selection it is see-through while
        -- the mouse is elsewhere.
        local goal = 1
        if shift then goal = 0
        elseif not Map.drag and not typing and Map.Covers() and not Map.panel:IsMouseOver() then goal = 0.35 end
        local step = dt / 0.15
        Map.alpha = Map.alpha < goal and math.min(goal, Map.alpha + step) or math.max(goal, Map.alpha - step)
        Map.panel:SetAlpha(Map.alpha * open)
        Map.panel:SetShown(Map.alpha > 0)
        Map.DrawRing(dt)
    end

    -- Where the selection stands, and the bar of Edit Layout.
    function Map.PaintBar()
        local it = view.sel and Map.items and Map.items[view.sel]
        local n = Map.count or 0
        local at = it and it.num and EllesmereUI.Lf("%1$d of %2$d", it.num, n) or n > 0 and tostring(n) or "-"
        Map.where:SetText(at)
        PaintSwitch(Map.switch, view.mode)
        if not bar then return end
        -- the place as wide as the last one's, so the buttons stay where they are
        bar._at:SetText(EllesmereUI.Lf("%1$d of %2$d", n, n))
        local aw = math.ceil(bar._at:GetUnboundedStringWidth() or 0) + 2
        bar._at:SetWidth(aw)
        bar._at:SetText(at)
        bar._name:SetText(it and it.label or "")
        local w = it and math.min(math.ceil(bar._name:GetUnboundedStringWidth() or 0) + 2, 220) or 0
        bar._name:SetWidth(math.max(1, w))
        bar:SetWidth(bar._w + aw + (it and w + 10 or 0))
        bar._paint()
        bar:SetShown(view.edit)
    end

    -- The top bar's frame: the Unlock Mode child that owns the public anchor
    -- (read only, no Unlock Mode file changed).
    local function TopBar(uf, anchor)
        if not anchor then return nil end
        local kids = { uf:GetChildren() }
        for i = 1, #kids do
            if kids[i]._hoverZone == anchor then return kids[i] end
        end
    end

    -- The top bar is away while the map shows. Hidden, not see-through: it
    -- sets its own alpha, and its buttons would still take clicks.
    function Map.HideTopBar(away)
        local hud = Map.hud
        if not hud then return end
        if away then hud:Hide()
        elseif Ghosts.UnlockOpen() and not hud:IsShown() then
            hud:Show()
            if hud._refitOutlines then hud._refitOutlines() end
        end
    end

    -- Edit Layout's bar under the top bar: Back to Map, < where >, the
    -- switch between one mover and all, and the selection's name. In the top
    -- bar's strata above every mover, but not its child: Hover Top Bar would
    -- take it away.
    local BAR_Z = 0.85   -- smaller than the map's window
    local function EnsureBar(uf)
        if bar then return end
        bar = CreateFrame("Frame", nil, uf)
        bar:SetFrameStrata("TOOLTIP")
        bar:SetFrameLevel(880)
        bar:EnableMouse(true)
        bar._umCatcher = true
        EllesmereUI.MakeRoundedCard(bar, 0.2, 0.97, nil, 0.085, 0.10, 0.12)
        bar._back = Button(bar, EllesmereUI.L("Back to Map"), nil, function() Map.Edit(false) end)
        local bw = (bar._back._lbl:GetStringWidth() or 70) + 24
        bar._back:SetSize(bw, 26)
        bar._back:SetPoint("LEFT", bar, "LEFT", 7, 0)
        bar._prev = Button(bar, "<", EllesmereUI.L("Previous difference"), function() Map.Step(-1) end)
        bar._prev:SetSize(26, 26)
        bar._prev:SetPoint("LEFT", bar._back, "RIGHT", 10, 0)
        bar._at = EllesmereUI.MakeFont(bar, 12, nil, 1, 1, 1, 0.95)
        bar._at:SetWordWrap(false)
        bar._at:SetJustifyH("CENTER")
        bar._at:SetPoint("LEFT", bar._prev, "RIGHT", 6, 0)
        bar._next = Button(bar, ">", EllesmereUI.L("Next difference"), function() Map.Step(1) end)
        bar._next:SetSize(26, 26)
        bar._next:SetPoint("LEFT", bar._at, "RIGHT", 6, 0)
        local sw, _, paint, cells = EllesmereUI.BuildSegmentedControl({
            parent = bar, square = true, height = 26, width = 170, undo = false,
            keys = { "only", "all" }, labels = { only = EllesmereUI.L("Only This"), all = EllesmereUI.L("All Elements") },
            getChecked = function(mode) return (mode == "only") == view.only end,
            onToggle = function(mode) Map.Only(mode == "only") end,
        })
        bar._sw, bar._paint = sw, paint
        for mode, tip in pairs({ only = EllesmereUI.L("Shows only the selected element."),
            all = EllesmereUI.L("Shows every element: for snapping, anchoring and matching sizes.") }) do
            cells[mode]:HookScript("OnEnter", function(self) EllesmereUI.ShowWidgetTooltip(self, tip, { justify = "LEFT" }) end)
        end
        bar._sw:SetPoint("LEFT", bar._next, "RIGHT", 10, 0)
        -- the selection's name last, as wide as its text (PaintBar)
        bar._name = EllesmereUI.MakeFont(bar, 12, nil, 1, 1, 1, 0.95)
        bar._name:SetWordWrap(false)
        bar._name:SetPoint("LEFT", bar._sw, "RIGHT", 10, 0)
        bar._w = 7 + bw + 10 + 26 + 6 + 6 + 26 + 10 + (bar._sw:GetWidth() or 0) + 7
        bar:SetHeight(36)
        bar:Hide()
    end

    -- Everything around the map: the bars, the thin frame round the screen,
    -- and the hooks (installed on the first use, idle while no map shows).
    function Map.Dress(uf)
        local top = EllesmereUI.GetUnlockModeTopBarAnchor and EllesmereUI:GetUnlockModeTopBarAnchor()
        Map.hud = TopBar(uf, top)
        Map.Make(uf)
        Map.Layout()
        EnsureBar(uf)
        bar:SetScale(Map.z * BAR_Z)
        bar:ClearAllPoints()
        -- Under the top bar's visible edge, right of the logo that hangs
        -- below its middle.
        if top then bar:SetPoint("TOPLEFT", top, "BOTTOM", 56 / BAR_Z, -4)
        else bar:SetPoint("TOP", UIParent, "TOP", 0, -72) end
        FitSwitch(Map.switch, { a = ShortName(S.aName), both = EllesmereUI.L("Both"), b = ShortName(S.bName) }, { a = true, b = true }, 25, LIST_W - 16)
        local hud = Map.hud
        if hud and not hud._cmpHooked then
            hud._cmpHooked = true
            -- The opening and the return from combat show it anew.
            hud:HookScript("OnShow", function(self) if Map.up then self:Hide() end end)
            local filter = hud._filterBox
            if filter then
                -- After the box's own handler: it brought movers and ghosts back.
                filter:HookScript("OnTextChanged", function()
                    local u = _G.EllesmereUnlockMode
                    if u and bT and S.active and (Map.up or view.edit and view.only) then Map.Movers(u, true) end
                end)
            end
        end
        if not Map.tipHook and EllesmereUI.ShowTipCallout then
            Map.tipHook = true
            hooksecurefunc(EllesmereUI, "ShowTipCallout", function(tip)
                if not (bT and Ghosts.UnlockOpen()) then return end
                Map.tip = tip
                if Map.up then tip:Hide() end
            end)
        end
        if not screenFrame then
            screenFrame = CreateFrame("Frame", nil, uf)
            screenFrame:SetAllPoints(UIParent)
            screenFrame:EnableMouse(false)
            screenFrame:SetFrameStrata("FULLSCREEN_DIALOG")
            screenFrame:SetFrameLevel(uf:GetFrameLevel() + 810)
            screenFrame._umCatcher = true
            EllesmereUI.PP.CreateBorder(screenFrame, CMP_R, CMP_G, CMP_B, 0.9, 2)
            screenFrame:SetAlpha(0.35)
        end
        screenFrame:Show()
        Map.clock:Show()
    end

    -- What B's side depends on besides B itself: the session, the copies, the
    -- elements and what A hides.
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

    local KIND_NOTE = { moved = "moved", size = "another size" }

    -- The Unlock Mode row's count and card rows, by the map's own rules: one
    -- per element that is moved, sized differently or only in one profile.
    -- The session's own models are put back.
    function Ghosts.Count()
        local elems = EllesmereUI._unlockRegisteredElements
        if not (S.active and elems) then return nil end
        local keep = bT
        if not (keep and keep.live) then
            -- Unlock Mode closed: B's side is kept until its signature changes;
            -- a profile without a snapshot has A's links, so it is read again.
            local sig = type(S.bRoot.unlockLayout) == "table" and Ghosts.Sig(elems) or nil
            if sig and Ghosts.countSig == sig and Ghosts.countB then
                local a = ModelA()
                a.anchors = EllesmereUI.Lite.DeepCopy(a.anchors)
                bT = { a = a, b = Ghosts.countB, gen = S.copyGen }
            else
                Build()
                Ghosts.countB, Ghosts.countSig = sig and bT and bT.b or nil, sig
            end
            if not Ghosts.UnlockOpen() then Ghosts.last = bT end
        end
        local rows = {}
        for _, it in ipairs(bT and Classify() or {}) do
            local k = it.kind
            if k and k ~= "anchor" then
                rows[#rows + 1] = { text = it.label, only = k == "a" and S.aName or k == "b" and S.bName or nil,
                    note = KIND_NOTE[k] and L(it.why and WHY[it.why] or KIND_NOTE[k]) or nil }
            end
        end
        bT = keep
        return rows
    end

    -- Brings the map up, fading in over the opening, and keeps what appears
    -- later (the movers of the opening, a late one, the ghosts after combat)
    -- away.
    function Ghosts.Sync()
        if not (bT and S.active and Ghosts.UnlockOpen()) then return end
        local uf = _G.EllesmereUnlockMode
        if not (uf and uf:IsShown()) then return end
        Map.Dress(uf)
        if view.edit then
            -- opened at one element: from the moment its mover can be dragged
            if not bT.edited and Map.Movers(uf, true) then
                Map.Collect()
                bT.edited = true
                Map.Refresh()
            elseif view.only then Map.Movers(uf, true) end
        else
            if not Map.up then
                Map.up, Map.age, Map.openA, Map.alpha = true, 0, 0, 1
                Map.bg:SetAlpha(0); Map.stage:SetAlpha(0); Map.arrows:SetAlpha(0); Map.panel:SetAlpha(0)
                Map.frame:SetAlpha(1)
                screenFrame:SetAlpha(0)
                Map.frame:Show()
                Map.panel:Show()
                Map.HideTopBar(true)
                Map.Refresh()
            end
            Map.Movers(uf, true)
        end
        Map.PaintBar()
    end

    function Ghosts.UnlockOpen()
        return EllesmereUI.IsUnlockModeActive and EllesmereUI:IsUnlockModeActive() and true or false
    end

    function Ghosts.Hide()
        bT, Ghosts.countB, Ghosts.countSig, Ghosts.last = nil, nil, nil, nil
        view.mode, view.open, view.sel, view.edit, view.picked, view.words = "both", nil, nil, false, nil, nil
        view.only, view.size, view.fold = false, nil, false
        if bar then bar:Hide() end
        if screenFrame then screenFrame:Hide(); screenFrame:SetAlpha(0.35) end
        if ticker then ticker:Cancel(); ticker = nil end
        Map.up = false
        if Map.frame then
            Map.frame:SetScript("OnUpdate", nil)
            Map.frame:Hide()
            Map.clock:Hide(); Map.dim:Hide(); Map.veil:Hide()
            Map.wordKey = ""
            Map.box:SetText("")
            Map.age, Map.backAt, Map.fadeAt, Map.veilAt, Map.ringAt = nil, nil, nil, nil, nil
            -- closed while it still faded in: the next one at an element never runs that ramp
            Map.openA = nil
            Map.bg:SetAlpha(1); Map.arrows:SetAlpha(1)
            for _, g in pairs(Map.boxes) do g._cur = nil end
        end
        if Map.goal then Map.goal:Hide(); if Map.goal._name then Map.goal._name:Hide() end end
        if Map.now then Map.now:Hide() end
        Map.mover, Map.tip = nil, nil
        if _G.EllesmereUnlockMode then Map.Movers(_G.EllesmereUnlockMode, false) end
        Map.HideTopBar(false)
    end

    -- Both sides read again and the view with them: on open, after a restart,
    -- after an element registers late (a bar created in Unlock Mode). Movers
    -- appear during the open animation and late CDM bars up to ten seconds
    -- later (the unlock retry ticker): a short ticker of our own waits.
    function Ghosts.Refresh()
        if not (S.active and Ghosts.UnlockOpen()) then return end
        Build(bT and bT.live and bT or Ghosts.last)
        if bT then bT.live = true end
        -- Opened at one element (Move in Unlock Mode): that is what shows.
        if EllesmereUI._unlockAutoSelectKey then view.edit, view.sel = true, EllesmereUI._unlockAutoSelectKey end
        if Map.up or view.edit then Map.Refresh() end
        -- Told before the Unlock Mode frame shows, and combat hides and shows
        -- it without telling: the map follows the frame.
        local uf = _G.EllesmereUnlockMode
        if uf and not Map.follows then
            Map.follows = true
            uf:HookScript("OnShow", function() C_Timer.After(0, Ghosts.Sync) end)
        end
        Ghosts.Sync()
        if ticker then return end
        local n, tk = 0, nil
        tk = C_Timer.NewTicker(0.25, function()
            n = n + 1
            Ghosts.Sync()
            if n >= 48 or not bT then
                tk:Cancel()
                if ticker == tk then ticker = nil end
            end
        end)
        ticker = tk
    end

    function Ghosts.QueueRefresh()
        if rebuildQueued or not (bT and bT.live) then return end
        rebuildQueued = true
        C_Timer.After(0, function()
            rebuildQueued = false
            -- a restart still building B reads both sides itself (Ghosts.Refresh)
            if S.active and bT and bT.live then
                Build(bT)
                if bT then bT.live = true end
                Map.Refresh()
                Ghosts.Sync()
            end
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
Ghosts.Init()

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
        local pv = Take.Pv
        if pv then
            -- a click on the open tab or module switches nothing: this page
            -- still shows B and is built again
            Take.EndPreview(not (pv.module == EllesmereUI:GetActiveModule() and pv.page == EllesmereUI:GetActivePage()))
            S.peekBuild = nil
        end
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
            -- A refresh from elsewhere while a preview stands: a rebuild
            -- (undo) shows A again and ends it, a re-read is done under B.
            if Take.Pv and Take.Pv.ready then
                if force then
                    Take.PvDown()
                    S.peekBuild = nil
                elseif not S.swapped then
                    Take.RereadPv()
                    Take.HideSelectors(true)
                end
            end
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
            local _, module, page = ...
            local args = { n = select("#", ...), ... }
            if EllesmereUI.CompareAskLeave(module, page, function() nav(unpack(args, 1, args.n)) end) then return end
            if S.active and S.onlyDiff then
                S.onlyDiff = false
                UpdateOnlyButton()
                if EllesmereUI.SetInlineRowFilter then EllesmereUI.SetInlineRowFilter(nil) end
            end
            return nav(...)
        end
    end
    -- Click to Edit Anything closes the panel, which would end the comparison:
    -- the key binding and /euiedit say so instead (its row is locked).
    local edit = EllesmereUI.ToggleClickToEdit
    if edit then
        EllesmereUI.ToggleClickToEdit = function(...)
            local why = EllesmereUI.CompareEditLock()
            if why then EllesmereUI.PrintError(why); return end
            return edit(...)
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
        -- a hidden interface (Alt+Z, a cinematic) leaves the panel shown
        local mf = EllesmereUI._mainFrame
        if mf and mf:IsShown() then return end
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

-- A module (page nil) or one of its pages is locked while the mode runs
-- (EUI_NS.CompareBlocks, EllesmereUI_Panel.lua).
function EllesmereUI.CompareLocked(module, page)
    if not S.active then return false end
    local ex = Excluded(module)
    if type(ex) == "table" then return (page and ex[page]) == true end
    return ex == true
end

-- Why Click to Edit Anything cannot be entered now, or nil: the mode closes
-- the panel. One already on can still be left.
function EllesmereUI.CompareEditLock()
    if not S.active or EllesmereUI._clickToEditActive then return nil end
    return EllesmereUI.L("Click to Edit Anything can't be used while two profiles are compared. Close the comparison first.")
end

-- A jump (search result, "Open Settings") to a locked page: asks to close the
-- comparison, then go() runs. False when the page is not locked.
function EllesmereUI.CompareAskLeave(module, page, go)
    -- undo and redo jump to the row on the page they already stand on
    if EllesmereUI._undoJump then return false end
    if module and EllesmereUI._ResolveMovedPage then module, page = EllesmereUI._ResolveMovedPage(module, page) end
    if not (EllesmereUI.CompareLocked(module) or EllesmereUI.CompareLocked(module, page)) then return false end
    EllesmereUI:ShowConfirmPopup({
        title = EllesmereUI.L("Compare & Import"),
        message = EllesmereUI.L("This page can't be compared. Close the comparison to open it."),
        confirmText = EllesmereUI.L("Close & Open"),
        cancelText = EllesmereUI.L("Cancel"),
        onConfirm = function() End(); go() end,
    })
    return true
end

-------------------------------------------------------------------------------
--  Start / End
-------------------------------------------------------------------------------
-- keep: a restart (Start right after) keeps the shown counts, the row
-- filter and the expanded sections until the new pass has finished.
End = function(keep)
    Take.EndPreview(true)
    local wasPeeking = S.peeking
    local peekBuilt = S.peekBuild
    Ov.PeekSwap(false)
    S.peeking, S.onlyInA, S.peekBuild, S.peekGone = false, false, nil, nil
    Take.Close()
    Spells.ClearMarks()
    if EllesmereUI.SetStrike then ClearStrikes() end
    S.active = false
    if EllesmereUI._specOvBtnPageState then EllesmereUI._specOvBtnPageState() end
    if not keep and EllesmereUI._SO_QueueManagerSession then EllesmereUI._SO_QueueManagerSession() end
    S.token = S.token + 1
    if S.cancelPass then S.cancelPass(); S.cancelPass = nil end
    S.passDone, S.filterPending = false, false
    wipe(S.rows); wipe(S.passDirty); wipe(passQueue)
    S.listSig = nil
    wipe(S.copies); wipe(S.raw); wipe(S.rawN); wipe(S.dirty)
    S.aRoot, S.bRoot, S.bGid, S.root, S.spellB, S.smoothB, S.glows = nil, nil, nil, nil, nil, nil, nil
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
        if EllesmereUI.RefreshCompareLocks then EllesmereUI.RefreshCompareLocks() end
        if EllesmereUI.SetInlineRowFilter then EllesmereUI.SetInlineRowFilter(nil) end
        if EllesmereUI.SetCompareExpand then EllesmereUI.SetCompareExpand(false) end
    end
    -- A peek showing B's build, or tiles only in B: the page is built again.
    if Take.FlushTiles(keep) or peekBuilt then EllesmereUI:RefreshPage(true)
    elseif wasPeeking and CanFastRefresh() then EllesmereUI:RefreshPage() end
    -- Bar Glows gives up the row of the glows on no bar
    if (Spells.glowRowN or 0) > 0 and not peekBuilt and EllesmereUI:GetActiveModule() == CDM_FOLDER
        and EllesmereUI:GetActivePage() == Spells.GLOW_PAGE then
        local ns = EllesmereUI._ModuleNS and EllesmereUI._ModuleNS[CDM_FOLDER]
        if ns and ns.BarGlowHeaderRedraw then pcall(ns.BarGlowHeaderRedraw) end
    end
    Spells.glowRowN = 0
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
    S.copyGen = (S.copyGen or 0) + 1
    local token = S.token
    S.aName, S.bName = aName, bName
    S.aRoot, S.bRoot = profiles[aName], profiles[bName]
    S.bGidOpen = true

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
            -- B's conditional is known now (CompareLayer)
            AlignCopy(folder, S.copies[folder])
            AlignCopy(folder, S.peekCopies[folder])
            ComputeRaw(folder)
        end
    end
    local function Step(fn)
        return function() if token == S.token then Take.OrEnd(fn) end end
    end
    EllesmereUI.RunBudgeted(build, 8, Step(function()
        S.bGid = ResolveBGid()
        S.bGidOpen = nil
        S.view = EllesmereUI.SpecOverrides_ViewActive
            and EllesmereUI.SpecOverrides_ViewActive() or false
        S.ovOn = Ov.OnNow()
        S.ovShow = S.view or S.ovOn
        BuildRootCopies()
        BuildSpellCopy()
        EllesmereUI.RunBudgeted(finish, 8, Step(function()
            if not StillValid() then End(); return end
            ComputeRootRaw()
            Ov.Refresh()
            S.active = true
            if EllesmereUI.RefreshCompareLocks then EllesmereUI.RefreshCompareLocks() end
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
        end))
    end))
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
    title:SetText(EllesmereUI.L("Compare & Import"))
    local dim = EllesmereUI.TEXT_DIM or { r = 1, g = 1, b = 1, a = 0.7 }
    local msg = EllesmereUI.MakeFont(f, 12, nil, dim.r, dim.g, dim.b, dim.a)
    msg:SetPoint("TOP", title, "BOTTOM", 0, -10)
    msg:SetWidth(330)
    msg:SetJustifyH("CENTER")
    f._msg = msg

    local EG = EllesmereUI.ELLESMERE_GREEN or { r = 1, g = 1, b = 1 }
    local start = EllesmereUI.MakePopupButton(f, "BOTTOMLEFT", f, "BOTTOM", 8, 13,
        EG.r, EG.g, EG.b, 0.9, EG.r, EG.g, EG.b, 1, EG.r, EG.g, EG.b, 0.9, EG.r, EG.g, EG.b, 1)
    start._lbl:SetText(EllesmereUI.L("Start"))
    start:SetScript("OnClick", function()
        if not pickerChoice then return end
        local b = pickerChoice
        Close()
        Start(b)
    end)
    f._start = start
    local cancel = EllesmereUI.MakePopupButton(f, "BOTTOMRIGHT", f, "BOTTOM", -8, 13,
        1, 1, 1, 0.7, 1, 1, 1, 0.9, 1, 1, 1, 0.5, 1, 1, 1, 0.6)
    cancel._lbl:SetText(EllesmereUI.L("Cancel"))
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
            title = EllesmereUI.L("Compare & Import"),
            message = EllesmereUI.L("Create a second profile first."),
            confirmText = EllesmereUI.L("OK"),
            hideCancel = true,
            onConfirm = function() end,
        })
        return
    end
    if SessionActive() then return end
    picker = picker or BuildPicker()
    pickerChoice = nil
    picker._msg:SetText(EllesmereUI.Lf("Compare '%1$s' with:", aName))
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
    if picker._ddLbl then picker._ddLbl:SetText(EllesmereUI.L("Choose a profile")) end
    SetStartEnabled(false)
    picker._dimmer:Show()
end

-- Read by the Settings Overrides button (EUI_SpecOverrides_Popups.lua).
function EllesmereUI.ProfileCompareActive() return S.active end

EllesmereUI.NewInternals(ns, "_profileCompare", {
    OpenPicker = OpenPicker,
    IsActive = function() return S.active end,
    End = function() if S.active then End() end end,
})
