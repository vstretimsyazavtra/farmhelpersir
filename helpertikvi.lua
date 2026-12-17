local sampev = require 'lib.samp.events'
local imgui = require 'imgui'
local vkeys = require 'vkeys'
local encoding = require 'encoding'
encoding.default = 'CP1251'
local u8 = encoding.UTF8

local SCRIPT_VERSION = "1.5"
local VERSION_URL = "https://raw.githubusercontent.com/vstretimsyazavtra/farmhelpersir/main/version.json"

local CFG_DIR = getWorkingDirectory() .. "\\myconfigs"
local PATHS = {
    ignore = CFG_DIR .. "\\farmhelper_ignore.txt",
    timers = CFG_DIR .. "\\farmhelper_timers.txt",
    log = CFG_DIR .. "\\farmhelper_respawn_log.txt",
    ui = CFG_DIR .. "\\farmhelper_ui.ini",
    extra = CFG_DIR .. "\\extra_resources.txt",
    legacy = CFG_DIR .. "\\farmhelper_coords.txt"
}

local CONST = {
    default_id = 15557,
    pickup_cd = 600,
    empty_cd = 180,
    max_respawn = 2100,
    nearby_rad = 12.0,
    dedup_rad = 4.5,
    clean_limit = 20
}

local font = renderCreateFont("Arial", 9, 5)
local cyr_font = nil
local cyr_font_loaded = false

local S = {
    wh = true,
    id_render = false,
    mode = "OFF", -- "OFF", "SCAN", "FARM", "STREAM"
    resources = {},
    res_order = {},
    active_res_id = CONST.default_id,
    tab = "MAIN",
    ignored = {},
    scan_grid = {},
    targets = {},
    tracked = {},
    unloaded = {},
    samples = {},
    est_respawn = 0,
    last_farm_ts = 0,
    cur_pt = nil,
    active_tp = nil,
    sync_pos = nil,
    farm_idx = 1,
    scan_idx = 1,
    step_t = 0,
    wait_need = 0.55,
    obj_t = 0,
    dirty = false,
    lap_start = 0,
    lap_col = 0,
    jumped = false,
    tot_col = 0,
    tot_sec = 0,
    tick_last = 0,
    save_t = 0,
    ses_col = 0,
    ses_sec = 0,
    edit_id = nil,
    reload_pending = false,
    check_clock = 0,
    upd_running = false
}

local CACHE = {
    pts = { res_id = -1, ts = -1, query = "", only_ready = false, count = -1, rows = {} },
    ready = { res_id = -1, ts = -1, count = -1, val = 0 },
    ids = { t = 0, objs = {}, pickups = {} }
}

local B = {
    win = imgui.ImBool(false),
    only_ready = imgui.ImBool(false),
    chat_notify = imgui.ImBool(false),
    auto_cd = imgui.ImBool(true),
    res_seen = imgui.ImBool(false),
    res_clean = imgui.ImBool(true),
    delay = imgui.ImFloat(0.60),
    pcd = imgui.ImInt(10),
    ecd = imgui.ImInt(3),
    search = imgui.ImBuffer(64),
    new_id = imgui.ImBuffer(16),
    new_name = imgui.ImBuffer(32),
    new_pcd = imgui.ImBuffer(8),
    new_ecd = imgui.ImBuffer(8),
    edit_name = imgui.ImBuffer(32),
    edit_id = imgui.ImBuffer(16)
}

local UI = {
    hotkey_combo = { vkeys.VK_F2 },
    waiting_key = false,
    captured_keys = {},
    hotkey_just_toggled = 0,
    accent = imgui.ImFloat3(0.31, 0.67, 1.00),
    panel_bg = imgui.ImFloat3(0.08, 0.09, 0.11),
    item_bg = imgui.ImFloat3(0.13, 0.14, 0.18),
    text_col = imgui.ImFloat3(0.94, 0.95, 0.98)
}

local MATCH_PICKUP = "подобрали"
local MATCH_WOOD_PICKUP = "Вы подобрали дрова"

local function invalidateUICache()
    CACHE.pts.ts = -1
    CACHE.ready.ts = -1
end

function imgui.BeforeDrawFrame()
    if cyr_font_loaded then return end
    cyr_font_loaded = true
    imgui.SwitchContext()
    local io = imgui.GetIO()
    local windir = os.getenv("WINDIR") or "C:\\Windows"
    for _, p in ipairs({
        windir .. "\\Fonts\\segoeui.ttf",
        windir .. "\\Fonts\\tahoma.ttf",
        windir .. "\\Fonts\\arial.ttf"
    }) do
        if doesFileExist(p) then
            local ok, f = pcall(function()
                return io.Fonts:AddFontFromFileTTF(p, 15.0, nil, io.Fonts:GetGlyphRangesCyrillic())
            end)
            if ok and f ~= nil then
                cyr_font = f
                break
            end
        end
    end
end

local function clamp01(x)
    if x < 0.0 then return 0.0 end
    if x > 1.0 then return 1.0 end
    return x
end

local function rgba(r, g, b, a)
    return imgui.ImVec4(clamp01(r), clamp01(g), clamp01(b), clamp01(a or 1.0))
end

local function u32(r, g, b, a)
    return imgui.ColorConvertFloat4ToU32(rgba(r, g, b, a))
end

local function setImFloat3(target, r, g, b)
    target.v[1] = r; target.v[2] = g; target.v[3] = b
end

local function toU8(s)
    if not s or s == "" then return "" end
    return u8(tostring(s))
end

local function fromU8(s)
    if not s or s == "" then return "" end
    return u8:decode(tostring(s))
end

local function ensureConfigDir()
    if not doesDirectoryExist(CFG_DIR) then
        createDirectory(CFG_DIR)
        if not doesDirectoryExist(CFG_DIR) then
            os.execute(string.format('mkdir "%s"', CFG_DIR))
        end
    end
end

function makeKey(x, y, z)
    return string.format("%.0f_%.0f_%.0f", tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0)
end

local function getResourceFilePath(model_id)
    return string.format("%s\\%d-coords.txt", CFG_DIR, tonumber(model_id) or 0)
end

local function getActiveRes()
    return S.resources[S.active_res_id] or S.resources[CONST.default_id] or S.resources[S.res_order[1]]
end

local function syncResourceUIControls(res)
    local r = res or getActiveRes()
    if not r then return end
    B.pcd.v = math.max(1, math.min(60, math.floor((r.pickup_cd or CONST.pickup_cd) / 60 + 0.5)))
    B.ecd.v = math.max(0, math.min(30, math.floor((r.empty_cd or CONST.empty_cd) / 60 + 0.5)))
    B.res_seen.v = (r.auto_seen == true)
    B.res_clean.v = (r.cleaner_enabled ~= false)
end

function isIgnored(x, y, z)
    if not x or not y or not z then return false end
    local key = makeKey(x, y, z)
    if S.ignored[key] then return true end
    for k, _ in pairs(S.ignored) do
        local kx, ky, kz = k:match("([%-%.%d]+)_([%-%.%d]+)_([%-%.%d]+)")
        local nkx, nky, nkz = tonumber(kx), tonumber(ky), tonumber(kz)
        if nkx and nky and nkz then
            if math.abs(nkx - x) < CONST.dedup_rad and math.abs(nky - y) < CONST.dedup_rad and math.abs(nkz - z) < CONST.dedup_rad then
                return true
            end
        end
    end
    return false
end

function rewriteResourceCoordsFile(res)
    if not res or not res.file then return end
    ensureConfigDir()
    local f = io.open(res.file, "w")
    if not f then return end
    for i = 1, #res.coords do
        local pt = res.coords[i]
        f:write(string.format("%.2f, %.2f, %.2f\n", pt.x, pt.y, pt.z))
    end
    f:flush(); f:close()
end

local function removePointFromResourceAt(res, x, y, z)
    if not res then return false end
    local changed = false
    for i = #res.coords, 1, -1 do
        local pt = res.coords[i]
        if math.abs(pt.x - x) < CONST.dedup_rad and math.abs(pt.y - y) < CONST.dedup_rad and math.abs(pt.z - z) < CONST.dedup_rad then
            res.seen_map[pt.key] = nil; res.pickup_times[pt.key] = nil; res.check_times[pt.key] = nil
            res.empty_streaks[pt.key] = nil; res.tp_fails[pt.key] = nil
            table.remove(res.coords, i); changed = true
        end
    end
    if changed then rewriteResourceCoordsFile(res); S.dirty = true; invalidateUICache() end
    return changed
end

local function addCoordToResource(res, x, y, z)
    if not res or not x or not y or not z or isIgnored(x, y, z) then return false end
    local key = makeKey(x, y, z)
    if res.seen_map[key] then return false end
    for i = 1, #res.coords do
        local pt = res.coords[i]
        if math.abs(pt.x - x) < CONST.dedup_rad and math.abs(pt.y - y) < CONST.dedup_rad and math.abs(pt.z - z) < CONST.dedup_rad then
            res.seen_map[key] = true; return false
        end
    end
    res.seen_map[key] = true
    table.insert(res.coords, { x = x, y = y, z = z, key = key })
    ensureConfigDir()
    local file = io.open(res.file, "a")
    if file then file:write(string.format("%.2f, %.2f, %.2f\n", x, y, z)); file:flush(); file:close() end
    invalidateUICache()
    return true
end

local function recordFailedTpForResource(model_id, x, y, z)
    if not x or not y or not z then return end
    local res = S.resources[model_id] or getActiveRes()
    if not res or res.cleaner_enabled == false then return end
    local matched_key = nil
    for _, pt in ipairs(res.coords) do
        if math.abs(pt.x - x) < CONST.dedup_rad and math.abs(pt.y - y) < CONST.dedup_rad and math.abs(pt.z - z) < CONST.dedup_rad then
            matched_key = pt.key; break
        end
    end
    local k = matched_key or makeKey(x, y, z)
    local cnt = (res.tp_fails[k] or 0) + 1
    res.tp_fails[k] = cnt
    if cnt >= CONST.clean_limit then removePointFromResourceAt(res, x, y, z) end
end

local function clearTpFailsForResource(model_id, x, y, z)
    if not x or not y or not z then return end
    local res = S.resources[model_id] or getActiveRes()
    if not res then return end
    res.tp_fails[makeKey(x, y, z)] = nil
    for _, pt in ipairs(res.coords) do
        if math.abs(pt.x - x) < CONST.dedup_rad and math.abs(pt.y - y) < CONST.dedup_rad and math.abs(pt.z - z) < CONST.dedup_rad then
            res.tp_fails[pt.key] = nil
        end
    end
end

local function loadIgnoreFile()
    local f = io.open(PATHS.ignore, "r")
    if not f then return end
    for line in f:lines() do
        local x, y, z = line:match("([%-%.%d]+),%s*([%-%.%d]+),%s*([%-%.%d]+)")
        local nx, ny, nz = tonumber(x), tonumber(y), tonumber(z)
        if nx and ny and nz then S.ignored[makeKey(nx, ny, nz)] = true end
    end
    f:close()
end

local function loadResourceCoords(res, source_path)
    res.coords = {}; res.seen_map = {}
    local path = source_path or res.file
    if not path then return end
    local f = io.open(path, "r")
    if not f then return end
    for line in f:lines() do
        local x, y, z = line:match("([%-%.%d]+),%s*([%-%.%d]+),%s*([%-%.%d]+)")
        local nx, ny, nz = tonumber(x), tonumber(y), tonumber(z)
        if nx and ny and nz then
            local key = makeKey(nx, ny, nz)
            if not res.seen_map[key] and not isIgnored(nx, ny, nz) then
                local dup = false
                for i = 1, #res.coords do
                    local pt = res.coords[i]
                    if math.abs(pt.x - nx) < CONST.dedup_rad and math.abs(pt.y - ny) < CONST.dedup_rad and math.abs(pt.z - nz) < CONST.dedup_rad then
                        dup = true; break
                    end
                end
                if not dup then res.seen_map[key] = true; table.insert(res.coords, { x = nx, y = ny, z = nz, key = key }) end
            end
        end
    end
    f:close()
end

local function saveExtraResourcesIndex()
    ensureConfigDir()
    local f = io.open(PATHS.extra, "w")
    if not f then return end
    for _, mid in ipairs(S.res_order) do
        local r = S.resources[mid]
        if r then
            f:write(string.format("%d|%s|%d|%d|%d|%d\n", r.id, r.name, r.pickup_cd or CONST.pickup_cd,
                r.empty_cd or CONST.empty_cd, r.auto_seen and 1 or 0, (r.cleaner_enabled ~= false) and 1 or 0))
        end
    end
    f:flush(); f:close()
end

local function ensureResource(model_id, name, pcd, ecd, auto_seen, cleaner_en)
    local mid = tonumber(model_id)
    if not mid or mid <= 0 then return nil end
    mid = math.floor(mid)
    local clean_name = (name and name:match("^%s*(.-)%s*$") ~= "") and name:match("^%s*(.-)%s*$")
        or (mid == CONST.default_id and "Снежки" or ("Ресурс " .. mid))
    local file_path = getResourceFilePath(mid)

    if not S.resources[mid] then
        S.resources[mid] = {
            id = mid, name = clean_name, file = file_path, coords = {}, seen_map = {},
            pickup_cd = tonumber(pcd) or CONST.pickup_cd, empty_cd = tonumber(ecd) or CONST.empty_cd,
            auto_seen = (auto_seen == true), cleaner_enabled = (cleaner_en ~= false),
            pickup_times = {}, check_times = {}, empty_streaks = {}, tp_fails = {}
        }
        table.insert(S.res_order, mid)
        loadResourceCoords(S.resources[mid], nil)
        if mid == CONST.default_id and #S.resources[mid].coords == 0 and doesFileExist(PATHS.legacy) then
            loadResourceCoords(S.resources[mid], PATHS.legacy); rewriteResourceCoordsFile(S.resources[mid])
        end
        ensureConfigDir()
        if not doesFileExist(file_path) then local wf = io.open(file_path, "w"); if wf then wf:close() end end
        saveExtraResourcesIndex()
    else
        S.resources[mid].name = clean_name; S.resources[mid].file = file_path
        if pcd then S.resources[mid].pickup_cd = tonumber(pcd) end
        if ecd then S.resources[mid].empty_cd = tonumber(ecd) end
        if auto_seen ~= nil then S.resources[mid].auto_seen = (auto_seen == true) end
        if cleaner_en ~= nil then S.resources[mid].cleaner_enabled = (cleaner_en ~= false) end
        saveExtraResourcesIndex()
    end
    invalidateUICache()
    return S.resources[mid]
end

local function renameAndRetargetResource(old_mid, new_name, new_mid)
    local r = S.resources[old_mid]
    if not r then return false end
    local target_mid = math.floor(tonumber(new_mid) or old_mid)
    if target_mid <= 0 then return false end
    local clean_name = (new_name and new_name:match("^%s*(.-)%s*$") ~= "") and new_name:match("^%s*(.-)%s*$") or r.name
    local old_file = r.file
    local new_file = getResourceFilePath(target_mid)

    if target_mid ~= old_mid and S.resources[target_mid] then
        local dst = S.resources[target_mid]
        for _, pt in ipairs(r.coords) do addCoordToResource(dst, pt.x, pt.y, pt.z) end
        for k, v in pairs(r.pickup_times) do dst.pickup_times[k] = v end
        for k, v in pairs(r.check_times) do dst.check_times[k] = v end
        for k, v in pairs(r.empty_streaks) do dst.empty_streaks[k] = v end
        for idx, id_in_order in ipairs(S.res_order) do
            if id_in_order == old_mid then table.remove(S.res_order, idx); break end
        end
        S.resources[old_mid] = nil
        if old_file and old_file ~= dst.file and doesFileExist(old_file) then pcall(os.remove, old_file) end
        if S.active_res_id == old_mid then S.active_res_id = target_mid end
        S.tab = "RES_" .. tostring(target_mid)
    elseif target_mid ~= old_mid then
        r.id = target_mid; r.name = clean_name; r.file = new_file
        S.resources[target_mid] = r; S.resources[old_mid] = nil
        for idx, id_in_order in ipairs(S.res_order) do
            if id_in_order == old_mid then S.res_order[idx] = target_mid; break end
        end
        rewriteResourceCoordsFile(r)
        if old_file and old_file ~= new_file and doesFileExist(old_file) then pcall(os.remove, old_file) end
        if S.active_res_id == old_mid then S.active_res_id = target_mid end
        S.tab = "RES_" .. tostring(target_mid)
    else
        r.name = clean_name
    end
    saveExtraResourcesIndex(); saveUIConfig(); invalidateUICache()
    return true
end

local function deleteResourceTab(mid)
    for i, id_in_order in ipairs(S.res_order) do
        if id_in_order == mid then table.remove(S.res_order, i); break end
    end
    S.resources[mid] = nil
    if #S.res_order == 0 then ensureResource(CONST.default_id, "Снежки", CONST.pickup_cd, CONST.empty_cd, false, true) end
    if S.active_res_id == mid then S.active_res_id = S.res_order[1] or CONST.default_id end
    if S.tab == "RES_" .. tostring(mid) then S.tab = "MAIN" end
    syncResourceUIControls(); saveExtraResourcesIndex(); saveUIConfig(); invalidateUICache()
end

local function scanExistingResourceFiles()
    ensureConfigDir()
    local p = io.popen(string.format('dir /b "%s\\*-coords.txt" 2>nul', CFG_DIR))
    if not p then return end
    for fname in p:lines() do
        local clean_fname = fname:match("^%s*(.-)%s*$")
        local mid_s = clean_fname:match("^(%d+)%-coords%.txt$")
        local mid = tonumber(mid_s)
        if mid and mid > 0 and not S.resources[mid] then
            local r = ensureResource(mid, nil, CONST.pickup_cd, CONST.empty_cd, false, true)
            if r then loadResourceCoords(r, r.file) end
        end
    end
    p:close()
end

local function loadResourcesIndex()
    ensureConfigDir(); S.resources = {}; S.res_order = {}
    ensureResource(CONST.default_id, "Снежки", CONST.pickup_cd, CONST.empty_cd, false, true)
    local f = io.open(PATHS.extra, "r")
    if f then
        for line in f:lines() do
            local clean_line = line:gsub("\r", "")
            local mid_s, rname, pcd_s, ecd_s, seen_s, cln_s = clean_line:match("^%s*(%d+)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)%s*$")
            local mid = tonumber(mid_s)
            if mid and mid > 0 then
                local r = ensureResource(mid, rname, tonumber(pcd_s), tonumber(ecd_s), (seen_s == "1"), (cln_s ~= "0"))
                if r and doesFileExist(r.file) then loadResourceCoords(r, r.file) end
            end
        end
        f:close()
    end
    scanExistingResourceFiles(); saveExtraResourcesIndex()
    if not S.resources[S.active_res_id] then S.active_res_id = S.res_order[1] or CONST.default_id end
    syncResourceUIControls(); invalidateUICache()
end

local function deletePointFromResource(res, idx)
    if not res or not res.coords[idx] then return end
    local pt = res.coords[idx]
    res.seen_map[pt.key] = nil; res.pickup_times[pt.key] = nil; res.check_times[pt.key] = nil
    res.empty_streaks[pt.key] = nil; res.tp_fails[pt.key] = nil
    table.remove(res.coords, idx); rewriteResourceCoordsFile(res); S.dirty = true; invalidateUICache()
end

local function findKeyInTable(tbl, x, y, z)
    local key = makeKey(x, y, z)
    if tbl[key] ~= nil then return key end
    for k, _ in pairs(tbl) do
        local kx, ky, kz = k:match("([%-%.%d]+)_([%-%.%d]+)_([%-%.%d]+)")
        local nkx, nky, nkz = tonumber(kx), tonumber(ky), tonumber(kz)
        if nkx and nky and nkz and math.abs(nkx - x) < CONST.dedup_rad and math.abs(nky - y) < CONST.dedup_rad and math.abs(nkz - z) < CONST.dedup_rad then
            return k
        end
    end
    return nil
end

function markPointChecked(res, x, y, z, now_ts)
    if not res then return end
    local key = makeKey(x, y, z)
    local matched_key = findKeyInTable(res.check_times, x, y, z) or key
    if matched_key ~= key then res.check_times[matched_key] = nil; res.empty_streaks[matched_key] = nil end
    res.check_times[key] = now_ts
    res.empty_streaks[key] = (res.empty_streaks[key] or 0) + 1
    S.dirty = true; invalidateUICache()
end

function recalcAutoCooldown()
    if #S.samples == 0 then S.est_respawn = 0; return end
    local sorted = {}
    for i = 1, #S.samples do sorted[i] = S.samples[i] end
    table.sort(sorted)
    S.est_respawn = sorted[math.max(1, math.floor(#sorted * 0.25 + 0.5))]
    if B.auto_cd.v and #sorted >= 3 then
        local new_p = math.max(180, math.min(1800, S.est_respawn - 15))
        local new_e = math.max(90, math.min(300, math.floor(new_p * 0.25)))
        if math.abs(new_p - CONST.pickup_cd) >= 15 then
            CONST.pickup_cd = new_p; CONST.empty_cd = new_e
            local act = getActiveRes()
            if act then act.pickup_cd = new_p; act.empty_cd = new_e end
            syncResourceUIControls(act); S.dirty = true; invalidateUICache()
        end
    end
end

function addRespawnSample(diff)
    if diff < 60 or diff > CONST.max_respawn then return end
    table.insert(S.samples, diff)
    while #S.samples > 30 do table.remove(S.samples, 1) end
    recalcAutoCooldown()
end

function trackRespawnTimer(res, x, y, z)
    if not res then return end
    clearTpFailsForResource(res.id, x, y, z)
    local key = makeKey(x, y, z)
    local now = os.time()
    local matched_key = findKeyInTable(res.pickup_times, x, y, z) or key
    local prev = res.pickup_times[matched_key]

    if prev and S.mode ~= "OFF" and prev >= S.last_farm_ts then
        local diff = now - prev
        if diff >= 60 and diff <= CONST.max_respawn then
            addRespawnSample(diff)
            local str_time = string.format("%d мин %d сек (%d с)", math.floor(diff / 60), diff % 60, diff)
            if B.chat_notify.v then sampAddChatMessage(string.format("{50AAFF}[Farm Helper] {FFFFFF}Респавн [%s]: {FFFF00}%s", res.name, str_time), -1) end
            ensureConfigDir()
            local log = io.open(PATHS.log, "a")
            if log then log:write(string.format("[%s] [%s] %.2f, %.2f, %.2f -> %s\n", os.date("%H:%M:%S"), res.name, x, y, z, str_time)); log:close() end
        end
    end

    if matched_key ~= key then res.pickup_times[matched_key] = nil; res.check_times[matched_key] = nil; res.empty_streaks[matched_key] = nil end
    res.pickup_times[key] = now; res.check_times[key] = now; res.empty_streaks[key] = 0; S.dirty = true; invalidateUICache()
end

function isPointReady(res, x, y, z, now_ts, known_key)
    if not res then return false, 0 end
    local key = known_key or makeKey(x, y, z)
    if S.ignored[key] then return false, 0 end
    local p_cd, e_cd = res.pickup_cd or CONST.pickup_cd, res.empty_cd or CONST.empty_cd
    local last_p = res.pickup_times[key] or 0
    local last_c = res.check_times[key] or 0
    local streak = res.empty_streaks[key] or 0
    local rem_p = (last_p > 0 and p_cd > 0 and (now_ts - last_p) < p_cd) and (p_cd - (now_ts - last_p)) or 0
    local eff_e = e_cd * ((streak >= 4) and 2 or 1)
    local rem_c = (last_c > 0 and eff_e > 0 and (now_ts - last_c) < eff_e) and (eff_e - (now_ts - last_c)) or 0
    local rem = math.max(rem_p, rem_c)
    return rem == 0, rem
end

function hasAnyReadyPoint(res, now_ts)
    if not res then return false, 0 end
    local min_r = math.huge
    for i = 1, #res.coords do
        local pt = res.coords[i]
        local ok, rem = isPointReady(res, pt.x, pt.y, pt.z, now_ts, pt.key)
        if ok then return true, 0 elseif rem < min_r then min_r = rem end
    end
    return false, (min_r == math.huge and 0 or min_r)
end

local function parseRGB(str, fallback)
    if not str then return fallback end
    local r, g, b = str:match("^%s*([%-%.%d]+)%s*,%s*([%-%.%d]+)%s*,%s*([%-%.%d]+)%s*$")
    r, g, b = tonumber(r), tonumber(g), tonumber(b)
    return (r and g and b) and { r, g, b } or fallback
end

function saveUIConfig()
    ensureConfigDir()
    local f = io.open(PATHS.ui, "w")
    if not f then return end
    f:write(string.format("accent=%.4f,%.4f,%.4f\n", UI.accent.v[1], UI.accent.v[2], UI.accent.v[3]))
    f:write(string.format("panel_bg=%.4f,%.4f,%.4f\n", UI.panel_bg.v[1], UI.panel_bg.v[2], UI.panel_bg.v[3]))
    f:write(string.format("item_bg=%.4f,%.4f,%.4f\n", UI.item_bg.v[1], UI.item_bg.v[2], UI.item_bg.v[3]))
    f:write(string.format("text_col=%.4f,%.4f,%.4f\n", UI.text_col.v[1], UI.text_col.v[2], UI.text_col.v[3]))
    local combo = {}
    for _, vk in ipairs(UI.hotkey_combo) do table.insert(combo, tostring(vk)) end
    f:write("hotkey_combo=" .. table.concat(combo, ",") .. "\n")
    f:write(string.format("active_res_id=%d\n", S.active_res_id))
    f:close()
end

function loadUIConfig()
    ensureConfigDir()
    local f = io.open(PATHS.ui, "r")
    if not f then saveUIConfig(); return end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k == "accent" then local c = parseRGB(v, { 0.31, 0.67, 1.00 }); setImFloat3(UI.accent, c[1], c[2], c[3])
        elseif k == "panel_bg" then local c = parseRGB(v, { 0.08, 0.09, 0.11 }); setImFloat3(UI.panel_bg, c[1], c[2], c[3])
        elseif k == "item_bg" then local c = parseRGB(v, { 0.13, 0.14, 0.18 }); setImFloat3(UI.item_bg, c[1], c[2], c[3])
        elseif k == "text_col" then local c = parseRGB(v, { 0.94, 0.95, 0.98 }); setImFloat3(UI.text_col, c[1], c[2], c[3])
        elseif k == "hotkey_combo" then
            local parsed = {}
            for tok in tostring(v):gmatch("[^,]+") do
                local n = tonumber(tok)
                if n and n >= 1 and n <= 254 then table.insert(parsed, math.floor(n)) end
            end
            if #parsed > 0 then UI.hotkey_combo = parsed end
        elseif k == "active_res_id" then
            local n = tonumber(v); if n and n > 0 then S.active_res_id = math.floor(n) end
        end
    end
    f:close()
end

local function withCacheBust(url)
    local sep = tostring(url):find("?", 1, true) and "&" or "?"
    return tostring(url) .. sep .. "t=" .. tostring(os.time()) .. tostring(math.random(10, 99))
end

local function isHtmlResponse(str)
    if not str or str == "" then return true end
    local head = str:sub(1, 160):lower():gsub("^%s+", "")
    return head:find("^<!doctype%s+html") ~= nil or head:find("^<html") ~= nil
end

local function downloadViaCurl(bust_url, out_path)
    local rc = os.execute(string.format('curl.exe -fsSL --connect-timeout 6 --max-time 15 "%s" -o "%s"',
        tostring(bust_url):gsub('"', ''), tostring(out_path):gsub('"', '')))
    return rc == 0 or rc == true
end

local function downloadViaPowerShell(bust_url, out_path)
    local rc = os.execute(string.format(
        'powershell -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; $ProgressPreference = \'SilentlyContinue\'; Invoke-WebRequest -Uri \'%s\' -OutFile \'%s\' -TimeoutSec 15 -UseBasicParsing"',
        tostring(bust_url):gsub('"', ''), tostring(out_path):gsub('"', '')))
    return rc == 0 or rc == true
end

local function readFileAndRemove(path)
    local f = io.open(path, "rb")
    local data = f and f:read("*a") or ""
    if f then f:close() end
    pcall(os.remove, path)
    return data
end

local function checkGithubUpdate(silent)
    local now_c = os.clock()
    if not silent and (now_c - S.check_clock) < 3.0 then return end
    S.check_clock = now_c
    if S.upd_running then
        if not silent then sampAddChatMessage("{FFFF00}[Farm Helper] {FFFFFF}Проверка обновления уже идёт...", -1) end
        return
    end

    S.upd_running = true; ensureConfigDir()
    local tmp_json = CFG_DIR .. "\\_upd_ver.json"
    local tmp_lua = CFG_DIR .. "\\_upd_code.lua"
    pcall(os.remove, tmp_json); pcall(os.remove, tmp_lua)
    if not silent then sampAddChatMessage("{50AAFF}[Farm Helper] {FFFFFF}Проверяю обновления с GitHub...", -1) end

    lua_thread.create(function()
        wait(20)
        local ver_url = withCacheBust(VERSION_URL)
        local ok_ver = downloadViaCurl(ver_url, tmp_json) or downloadViaPowerShell(ver_url, tmp_json)
        wait(40)
        local raw = readFileAndRemove(tmp_json)

        if (not ok_ver and raw == "") or isHtmlResponse(raw) then
            S.upd_running = false
            if not silent then sampAddChatMessage("{FF4545}[Farm Helper] {FFFFFF}GitHub вернул HTML/пусто при чтении version.json.", -1) end
            return
        end

        local ok_json, data = pcall(decodeJson, raw)
        if not ok_json or type(data) ~= "table" or not data.version or not data.url then
            S.upd_running = false
            if not silent then sampAddChatMessage("{FF4545}[Farm Helper] {FFFFFF}Битый JSON в version.json.", -1) end
            return
        end

        if tostring(data.version) ~= tostring(SCRIPT_VERSION) then
            sampAddChatMessage(string.format("{50AAFF}[Farm Helper] {FFFFFF}Найдена v%s (у тебя v%s) -> качаю...", tostring(data.version), tostring(SCRIPT_VERSION)), -1)
            wait(20)
            local lua_url = withCacheBust(tostring(data.url))
            local ok_lua = downloadViaCurl(lua_url, tmp_lua) or downloadViaPowerShell(lua_url, tmp_lua)
            wait(50)
            local code = readFileAndRemove(tmp_lua)
            S.upd_running = false

            if isHtmlResponse(code) then
                if not silent then
                    sampAddChatMessage(string.format("{FF4545}[Farm Helper] {FFFFFF}Пришёл HTML (ok=%s, len=%d): %s", tostring(ok_lua), #code, code:sub(1, 64):gsub("[%c]", " ")), -1)
                end
                return
            end

            if #code > 500 and code:find("function main", 1, true) then
                local df = io.open(thisScript().path, "wb")
                if df then
                    df:write(code); df:flush(); df:close()
                    sampAddChatMessage("{00D26A}[Farm Helper] {FFFFFF}Обновлено! Перезагружаю скрипт...", -1)
                    S.reload_pending = true
                elseif not silent then
                    sampAddChatMessage("{FF4545}[Farm Helper] {FFFFFF}Нет доступа на запись в файл скрипта.", -1)
                end
            elseif not silent then
                sampAddChatMessage(string.format("{FF4545}[Farm Helper] {FFFFFF}Скачанный .lua повреждён или обрезан (len=%d).", #code), -1)
            end
        else
            S.upd_running = false
            if not silent then sampAddChatMessage(string.format("{00D26A}[Farm Helper] {FFFFFF}Уже стоит актуальная версия v%s.", tostring(SCRIPT_VERSION)), -1) end
        end
    end)
end

local function applyMordorStyle()
    imgui.SwitchContext()
    local style, colors, col = imgui.GetStyle(), imgui.GetStyle().Colors, imgui.Col
    local ar, ag, ab = UI.accent.v[1], UI.accent.v[2], UI.accent.v[3]
    local pr, pg, pb = UI.panel_bg.v[1], UI.panel_bg.v[2], UI.panel_bg.v[3]
    local ir, ig, ib = UI.item_bg.v[1], UI.item_bg.v[2], UI.item_bg.v[3]
    local tr, tg, tb = UI.text_col.v[1], UI.text_col.v[2], UI.text_col.v[3]

    style.WindowPadding = imgui.ImVec2(14, 14)
    style.FramePadding = imgui.ImVec2(8, 5)
    style.ItemSpacing = imgui.ImVec2(8, 6)
    style.WindowRounding = 8.0
    style.ChildWindowRounding = 6.0
    style.FrameRounding = 4.0
    style.GrabRounding = 4.0
    style.ScrollbarSize = 8.0
    style.ScrollbarRounding = 6.0
    style.WindowTitleAlign = imgui.ImVec2(0.0, 0.5)

    colors[col.Text] = rgba(tr, tg, tb, 1.0)
    colors[col.TextDisabled] = rgba(tr * 0.55, tg * 0.57, tb * 0.62, 1.0)
    colors[col.WindowBg] = rgba(pr, pg, pb, 0.96)
    colors[col.ChildWindowBg] = rgba(clamp01(pr + 0.03), clamp01(pg + 0.03), clamp01(pb + 0.04), 0.92)
    colors[col.PopupBg] = rgba(clamp01(pr + 0.03), clamp01(pg + 0.03), clamp01(pb + 0.04), 0.98)
    colors[col.Border] = rgba(ar, ag, ab, 0.22)
    colors[col.FrameBg] = rgba(ir, ig, ib, 0.95)
    colors[col.FrameBgHovered] = rgba(clamp01(ir + ar * 0.14), clamp01(ig + ag * 0.14), clamp01(ib + ab * 0.18), 1.0)
    colors[col.FrameBgActive] = rgba(ar * 0.45, ag * 0.45, ab * 0.60, 1.0)
    colors[col.TitleBg] = rgba(pr, pg, pb, 1.0)
    colors[col.TitleBgActive] = rgba(pr, pg, pb, 1.0)
    colors[col.Button] = rgba(ir, ig, ib, 0.95)
    colors[col.ButtonHovered] = rgba(ar * 0.50, ag * 0.50, ab * 0.65, 0.95)
    colors[col.ButtonActive] = rgba(ar * 0.78, ag * 0.78, ab * 0.95, 1.0)
    colors[col.CheckMark] = rgba(ar, ag, ab, 1.0)
    colors[col.SliderGrab] = rgba(ar * 0.80, ag * 0.80, ab * 0.95, 0.95)
    colors[col.SliderGrabActive] = rgba(ar, ag, ab, 1.0)
    colors[col.Header] = rgba(ar * 0.30, ag * 0.30, ab * 0.45, 0.80)
    colors[col.HeaderHovered] = rgba(ar * 0.48, ag * 0.48, ab * 0.68, 0.90)
    colors[col.HeaderActive] = rgba(ar * 0.68, ag * 0.68, ab * 0.88, 1.0)
    colors[col.ScrollbarBg] = rgba(pr, pg, pb, 0.35)
    colors[col.ScrollbarGrab] = rgba(ar, ag, ab, 0.38)
    colors[col.ScrollbarGrabHovered] = rgba(ar, ag, ab, 0.65)
    colors[col.ScrollbarGrabActive] = rgba(ar, ag, ab, 0.90)
end

local function drawInputPlaceholder(buf, hint_cp1251)
    if buf.v == "" and not imgui.IsItemActive() and hint_cp1251 and hint_cp1251 ~= "" then
        local rmin, rmax, pad = imgui.GetItemRectMin(), imgui.GetItemRectMax(), imgui.GetStyle().FramePadding
        local pos, dl = imgui.ImVec2(rmin.x + pad.x, rmin.y + pad.y), imgui.GetWindowDrawList()
        dl:PushClipRect(pos, imgui.ImVec2(math.max(pos.x, rmax.x - pad.x), rmax.y), true)
        dl:AddText(pos, u32(UI.text_col.v[1] * 0.55, UI.text_col.v[2] * 0.58, UI.text_col.v[3] * 0.65, 0.90), toU8(hint_cp1251))
        dl:PopClipRect()
    end
end

local function drawNavButton(label_cp1251, id_suffix, w, h, selected)
    local pos, dl = imgui.GetCursorScreenPos(), imgui.GetWindowDrawList()
    if selected then
        dl:AddRectFilled(imgui.ImVec2(pos.x, pos.y + 4), imgui.ImVec2(pos.x + 3, pos.y + h - 4), u32(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), 2.0, 15)
        imgui.PushStyleColor(imgui.Col.Button, rgba(UI.accent.v[1] * 0.28, UI.accent.v[2] * 0.28, UI.accent.v[3] * 0.38, 0.95))
        imgui.PushStyleColor(imgui.Col.ButtonHovered, rgba(UI.accent.v[1] * 0.42, UI.accent.v[2] * 0.42, UI.accent.v[3] * 0.55, 1.0))
    else
        imgui.PushStyleColor(imgui.Col.Button, rgba(UI.item_bg.v[1], UI.item_bg.v[2], UI.item_bg.v[3], 0.55))
        imgui.PushStyleColor(imgui.Col.ButtonHovered, rgba(UI.accent.v[1] * 0.22, UI.accent.v[2] * 0.22, UI.accent.v[3] * 0.30, 0.85))
    end
    local clicked = imgui.Button(toU8(label_cp1251) .. "##" .. id_suffix, imgui.ImVec2(w, h))
    imgui.PopStyleColor(2)
    return clicked
end

function formatDuration(sec)
    sec = math.max(0, math.floor(sec))
    return string.format("%02dч %02dм %02dс", math.floor(sec / 3600), math.floor((sec % 3600) / 60), sec % 60)
end

local function registerCollectedObject(model_id, x, y, z, now_clock)
    local res = S.resources[model_id] or getActiveRes()
    if res then addCoordToResource(res, x, y, z); trackRespawnTimer(res, x, y, z) end
    S.tot_col = S.tot_col + 1
    if S.mode ~= "OFF" then S.lap_col = S.lap_col + 1; S.ses_col = S.ses_col + 1 end
    S.active_tp = nil; S.sync_pos = nil; S.cur_pt = nil; S.wait_need = 0; S.step_t = now_clock; S.dirty = true
end

local function collectNearbyObjectsOfModel(model_id, cx, cy, cz)
    local res = S.resources[model_id]
    if not res then return end
    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) and getObjectModel(obj) == model_id then
            local ok, ox, oy, oz = getObjectCoordinates(obj)
            if ok and not isIgnored(ox, oy, oz) then
                local d = getDistanceBetweenCoords3d(cx, cy, cz, ox, oy, oz)
                if d > 0.01 and d <= CONST.nearby_rad then addCoordToResource(res, ox, oy, oz); trackRespawnTimer(res, ox, oy, oz) end
            end
        end
    end
end

local function handleChatResourcePickup(clean_text, now_clock)
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local matched_res = nil
    for _, mid in ipairs(S.res_order) do
        local r = S.resources[mid]
        if r and r.name ~= "" and clean_text:lower():find(r.name:lower(), 1, true) then matched_res = r; break end
    end
    local best_obj, best_d = nil, 14.0
    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) then
            local mid = getObjectModel(obj)
            if (matched_res and mid == matched_res.id) or (not matched_res and S.resources[mid]) then
                local ok, ox, oy, oz = getObjectCoordinates(obj)
                if ok then
                    local d = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                    if d < best_d then best_d = d; best_obj = { model = mid, x = ox, y = oy, z = oz } end
                end
            end
        end
    end
    if best_obj then
        registerCollectedObject(best_obj.model, best_obj.x, best_obj.y, best_obj.z, now_clock)
        collectNearbyObjectsOfModel(best_obj.model, best_obj.x, best_obj.y, best_obj.z)
    elseif matched_res and S.cur_pt and (now_clock - S.cur_pt.time) <= 4.0 then
        registerCollectedObject(matched_res.id, S.cur_pt.x, S.cur_pt.y, S.cur_pt.z, now_clock)
    else
        local act = matched_res or getActiveRes()
        if act then registerCollectedObject(act.id, px, py, pz, now_clock) end
    end
end

function refreshStreamObjects()
    S.targets = {}
    local act = getActiveRes()
    local target_mid = act and act.id or CONST.default_id
    if (S.mode == "OFF") and not S.wh and not S.id_render and not (act and act.auto_seen) then return end

    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local now_clock = os.clock()
    local seen_now = {}
    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) then
            local mid = getObjectModel(obj)
            local ok, ox, oy, oz = getObjectCoordinates(obj)
            if ok and mid > 0 then
                local dist = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                if dist >= 1.35 and not isIgnored(ox, oy, oz) then
                    local key = string.format("%d_%.0f_%.0f_%.0f", mid, ox, oy, oz)
                    seen_now[key] = true
                    S.tracked[key] = { model = mid, x = ox, y = oy, z = oz, last_seen = now_clock }
                    local r_obj = S.resources[mid]
                    if r_obj and r_obj.auto_seen then addCoordToResource(r_obj, ox, oy, oz) end
                    if mid == target_mid then
                        table.insert(S.targets, { x = ox, y = oy, z = oz, key = makeKey(ox, oy, oz), model = mid })
                    end
                end
            end
        end
    end
    for key, tr in pairs(S.tracked) do
        if not seen_now[key] and (now_clock - tr.last_seen) >= 2.0 then S.tracked[key] = nil end
    end
end

function getActiveOtherScriptsCount()
    local self_scr = thisScript()
    local cnt = 0
    for _, s in ipairs(script.list()) do
        if s ~= self_scr and s.path then cnt = cnt + 1 end
    end
    return cnt
end

local function getReadyCountCached(res, now_ts)
    if not res then return 0 end
    local rc = CACHE.ready
    if rc.res_id == res.id and rc.ts == now_ts and rc.count == #res.coords then
        return rc.val
    end
    local cnt = 0
    for i = 1, #res.coords do
        local pt = res.coords[i]
        if isPointReady(res, pt.x, pt.y, pt.z, now_ts, pt.key) then
            cnt = cnt + 1
        end
    end
    rc.res_id = res.id; rc.ts = now_ts; rc.count = #res.coords; rc.val = cnt
    return cnt
end

local function drawPointsTableForResource(res, now_ts, list_height)
    if not res then return end
    local query = fromU8(B.search.v):lower()
    local pc = CACHE.pts

    if pc.res_id ~= res.id or pc.ts ~= now_ts or pc.query ~= query
        or pc.only_ready ~= B.only_ready.v or pc.count ~= #res.coords then
        local rows = {}
        for i = 1, #res.coords do
            local pt = res.coords[i]
            if not S.ignored[pt.key] then
                local ready, rem = isPointReady(res, pt.x, pt.y, pt.z, now_ts, pt.key)
                if not B.only_ready.v or ready then
                    local cstr = string.format("%.1f, %.1f, %.1f", pt.x, pt.y, pt.z)
                    if query == "" or cstr:lower():find(query, 1, true) then
                        table.insert(rows, { idx = i, pt = pt, cstr = cstr, ready = ready, rem = rem })
                    end
                end
            end
        end
        pc.res_id = res.id; pc.ts = now_ts; pc.query = query
        pc.only_ready = B.only_ready.v; pc.count = #res.coords; pc.rows = rows
    end

    local rows = pc.rows

    imgui.BeginChild("##PtsList_" .. res.id, imgui.ImVec2(0, list_height or 0), true)
    imgui.Columns(5, "ResCols_" .. res.id, true)
    imgui.SetColumnWidth(0, 42); imgui.SetColumnWidth(1, 175); imgui.SetColumnWidth(2, 150); imgui.SetColumnWidth(3, 235); imgui.SetColumnWidth(4, 110)

    local hc = rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0)
    imgui.TextColored(hc, "#"); imgui.NextColumn()
    imgui.TextColored(hc, toU8("Координаты")); imgui.NextColumn()
    imgui.TextColored(hc, toU8("Ласт подбор")); imgui.NextColumn()
    imgui.TextColored(hc, toU8("Статус / КД")); imgui.NextColumn()
    imgui.TextColored(hc, toU8("Действие")); imgui.NextColumn()
    imgui.Separator()

    local clipper = imgui.ImGuiListClipper(#rows)
    while clipper:Step() do
        for r_i = clipper.DisplayStart + 1, clipper.DisplayEnd do
            local item = rows[r_i]
            local pt = item.pt
            local last_p = res.pickup_times[pt.key] or 0
            local last_c = res.check_times[pt.key] or 0
            local streak = res.empty_streaks[pt.key] or 0

            imgui.Text(tostring(item.idx)); imgui.NextColumn()
            imgui.Text(item.cstr); imgui.NextColumn()
            if last_p > 0 then imgui.Text(toU8(string.format("%s (%dм)", os.date("%H:%M:%S", last_p), math.floor((now_ts - last_p) / 60))))
            else imgui.TextDisabled(toU8("Нет данных")) end
            imgui.NextColumn()

            if item.ready then
                imgui.TextColored(rgba(0.0, 0.82, 0.42, 1.0), toU8(streak > 0 and string.format("ГОТОВО (пусто x%d)", streak) or "ГОТОВО"))
            else
                local m, s = math.floor(item.rem / 60), item.rem % 60
                imgui.TextColored(last_c > last_p and rgba(1.0, 0.78, 0.20, 1.0) or rgba(0.72, 0.75, 0.82, 1.0), string.format("%02d:%02d", m, s))
            end
            imgui.NextColumn()

            if imgui.SmallButton("TP##tp_" .. res.id .. "_" .. item.idx) then
                markPointChecked(res, pt.x, pt.y, pt.z, now_ts)
                moveCharacter(pt.x, pt.y, pt.z + 1.0)
                if not isCharInAnyCar(PLAYER_PED) then freezeCharPosition(PLAYER_PED, false); setCharCollision(PLAYER_PED, true) end
                S.sync_pos = nil
            end
            imgui.SameLine()
            if imgui.SmallButton("X##del_" .. res.id .. "_" .. item.idx) then
                deletePointFromResource(res, item.idx)
                break
            end
            imgui.NextColumn()
        end
    end
    imgui.Columns(1); imgui.EndChild()
end

local function drawLeftNav()
    imgui.BeginChild("##LeftNav", imgui.ImVec2(204, 606), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "FARM HELPER")
    imgui.TextDisabled(string.format("v%s  |  %s", SCRIPT_VERSION, tostring(S.mode)))
    imgui.Separator()

    for _, item in ipairs({
        { id = "MAIN", label = "Главная" },
        { id = "RES_MANAGE", label = "Менеджер ресов" },
        { id = "UI_COLORS", label = "Темы и бинды" }
    }) do
        if drawNavButton(item.label, "nav_" .. item.id, 182, 32, S.tab == item.id) then S.tab = item.id end
    end

    imgui.Spacing(); imgui.TextDisabled(toU8("РЕСУРСЫ")); imgui.Separator()
    for _, mid in ipairs(S.res_order) do
        local r = S.resources[mid]
        if r then
            local tid = "RES_" .. tostring(mid)
            local btn_txt = string.format("%s%s [%d]", (mid == S.active_res_id) and "* " or "", r.name, #r.coords)
            if drawNavButton(btn_txt, "navres_" .. mid, 182, 28, S.tab == tid) then
                S.tab = tid; S.active_res_id = mid; S.edit_id = nil; syncResourceUIControls(r); saveUIConfig()
            end
        end
    end

    imgui.SetCursorPosY(538); imgui.Separator()
    local act = getActiveRes()
    imgui.TextDisabled(toU8("Актив: " .. (act and act.name or "-")))
    imgui.TextDisabled(toU8("Профилей: " .. tostring(#S.res_order)))
    imgui.EndChild()
end

local function drawMainTab(act, now_ts)
    local ready_count = getReadyCountCached(act, now_ts)

    imgui.BeginChild("StatsCard", imgui.ImVec2(0, 72), true)
    local per_hour = S.tot_sec > 0 and (S.tot_col / (S.tot_sec / 3600.0)) or 0.0
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), toU8("СТАТИСТИКА ЗА ВСЁ ВРЕМЯ")); imgui.SameLine()
    imgui.Text(toU8(string.format("| %d шт. | %s | %.1f шт./ч", S.tot_col, formatDuration(S.tot_sec), per_hour)))

    imgui.TextColored(rgba(0.0, 0.82, 0.42, 1.0), toU8("ТЕКУЩАЯ СЕССИЯ")); imgui.SameLine()
    local sess_hour = S.ses_sec > 10 and (S.ses_col / (S.ses_sec / 3600.0)) or 0.0
    imgui.Text(toU8(string.format("| %d шт. | %s | %.1f шт./ч", S.ses_col, formatDuration(S.ses_sec), sess_hour)))
    imgui.SameLine(592)
    if imgui.SmallButton(toU8("Сброс статы")) then S.tot_col = 0; S.tot_sec = 0; S.ses_col = 0; S.ses_sec = 0; saveTimersToFile() end
    imgui.EndChild()

    imgui.BeginChild("ControlCard", imgui.ImVec2(0, 186), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), toU8("УПРАВЛЕНИЕ И РЕСУРС"))
    for _, mid in ipairs(S.res_order) do
        local r = S.resources[mid]
        if r then
            imgui.SameLine()
            local sel = (mid == S.active_res_id)
            if sel then imgui.PushStyleColor(imgui.Col.Button, rgba(UI.accent.v[1] * 0.65, UI.accent.v[2] * 0.65, UI.accent.v[3] * 0.85, 0.95)) end
            if imgui.SmallButton(toU8(r.name) .. "##pickmain_" .. mid) then S.active_res_id = mid; S.farm_idx = 1; syncResourceUIControls(r); saveUIConfig() end
            if sel then imgui.PopStyleColor(1) end
        end
    end

    local resp_info = S.est_respawn > 0
        and string.format("~%dм %02dс (%d зам.)", math.floor(S.est_respawn / 60), S.est_respawn % 60, #S.samples)
        or string.format("калибровка (%d/3)", #S.samples)

    imgui.TextDisabled(toU8(string.format("[%s  ID:%d]  Точек: %d  |  Готово: %d  |  КД: %dм/%dм  |  Респавн: %s",
        act and act.name or "-", act and act.id or 0, act and #act.coords or 0, ready_count,
        math.floor((act and act.pickup_cd or CONST.pickup_cd) / 60),
        math.floor((act and act.empty_cd or CONST.empty_cd) / 60), resp_info)))

    if imgui.Button(toU8(S.wh and "WH: ВКЛ" or "WH: ВЫКЛ"), imgui.ImVec2(76, 26)) then S.wh = not S.wh; saveTimersToFile() end; imgui.SameLine()
    if imgui.Button(toU8(S.id_render and "ID: ВКЛ" or "ID: ВЫКЛ"), imgui.ImVec2(74, 26)) then S.id_render = not S.id_render end; imgui.SameLine()
    if imgui.Button(toU8(S.mode == "STREAM" and "Стоп STREAM" or "Старт STREAM"), imgui.ImVec2(106, 26)) then setMode(S.mode == "STREAM" and "OFF" or "STREAM") end; imgui.SameLine()
    if imgui.Button(toU8(S.mode == "FARM" and "Стоп FARM" or "Старт FARM"), imgui.ImVec2(96, 26)) then
        if S.mode == "FARM" then setMode("OFF") elseif act and #act.coords > 0 then setMode("FARM") end
    end; imgui.SameLine()
    if imgui.Button(toU8(S.mode == "SCAN" and "Стоп SCAN" or "Старт SCAN"), imgui.ImVec2(96, 26)) then setMode(S.mode == "SCAN" and "OFF" or "SCAN") end; imgui.SameLine()
    if #S.unloaded > 0 then
        if imgui.Button(toU8(string.format("Вернуть (%d)", #S.unloaded)), imgui.ImVec2(96, 26)) then reloadOtherScripts() end
    elseif imgui.Button(toU8(string.format("Выгрузить (%d)", getActiveOtherScriptsCount())), imgui.ImVec2(104, 26)) then
        unloadOtherScripts()
    end

    if imgui.Checkbox(toU8("Только готовые"), B.only_ready) then saveTimersToFile() end; imgui.SameLine()
    if imgui.Checkbox(toU8("Запись при виде") .. "##res_seen", B.res_seen) and act then act.auto_seen = B.res_seen.v; saveExtraResourcesIndex() end; imgui.SameLine()
    if imgui.Checkbox(toU8("Чистилка (20 ТП)") .. "##res_cln", B.res_clean) and act then act.cleaner_enabled = B.res_clean.v; saveExtraResourcesIndex() end; imgui.SameLine()
    if imgui.Checkbox(toU8("Авто-КД"), B.auto_cd) then if B.auto_cd.v then recalcAutoCooldown() end; saveTimersToFile() end; imgui.SameLine()
    if imgui.Checkbox(toU8("Чат"), B.chat_notify) then saveTimersToFile() end

    imgui.PushItemWidth(135)
    if imgui.SliderInt(toU8("КД сбора (м)") .. "##sl_pcd", B.pcd, 1, 60) and act then
        B.auto_cd.v = false; act.pickup_cd = B.pcd.v * 60; CONST.pickup_cd = act.pickup_cd; saveExtraResourcesIndex(); S.dirty = true; invalidateUICache()
    end
    imgui.PopItemWidth(); imgui.SameLine()
    imgui.PushItemWidth(135)
    if imgui.SliderInt(toU8("КД пусто (м)") .. "##sl_ecd", B.ecd, 0, 30) and act then
        B.auto_cd.v = false; act.empty_cd = B.ecd.v * 60; CONST.empty_cd = act.empty_cd; saveExtraResourcesIndex(); S.dirty = true; invalidateUICache()
    end
    imgui.PopItemWidth(); imgui.SameLine()
    imgui.PushItemWidth(115)
    if imgui.SliderFloat(toU8("Прогруз (с)") .. "##sl_dly", B.delay, 0.35, 1.20, "%.2f") then S.dirty = true end
    imgui.PopItemWidth()

    imgui.PushItemWidth(185)
    imgui.InputText("##search_pts", B.search); drawInputPlaceholder(B.search, "Поиск по X / Y...")
    imgui.PopItemWidth(); imgui.SameLine()
    if imgui.Button(toU8("Сброс калибровки"), imgui.ImVec2(148, 24)) then
        S.samples = {}; S.est_respawn = 0; B.auto_cd.v = true; CONST.pickup_cd = 600; CONST.empty_cd = 180
        syncResourceUIControls(act); saveTimersToFile(); invalidateUICache()
    end
    imgui.SameLine()
    if imgui.Button(toU8("Сброс КД реса"), imgui.ImVec2(142, 24)) and act then
        act.pickup_times = {}; act.check_times = {}; act.empty_streaks = {}; act.tp_fails = {}; S.farm_idx = 1; saveTimersToFile(); invalidateUICache()
    end
    imgui.EndChild()

    drawPointsTableForResource(act, now_ts, 0)
end

local function drawManageTab()
    imgui.BeginChild("ResCreateCard", imgui.ImVec2(0, 142), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), toU8("НОВЫЙ РЕСУРС И ЗАХВАТ ОБЪЕКТА"))
    imgui.Separator()

    imgui.PushItemWidth(115); imgui.InputText("##resid", B.new_id); drawInputPlaceholder(B.new_id, "ID модели"); imgui.PopItemWidth(); imgui.SameLine()
    imgui.PushItemWidth(185); imgui.InputText("##resname", B.new_name); drawInputPlaceholder(B.new_name, "Название ресурса"); imgui.PopItemWidth(); imgui.SameLine()
    imgui.PushItemWidth(92); imgui.InputText("##pcd", B.new_pcd); drawInputPlaceholder(B.new_pcd, "КД сб (м)"); imgui.PopItemWidth(); imgui.SameLine()
    imgui.PushItemWidth(92); imgui.InputText("##ecd", B.new_ecd); drawInputPlaceholder(B.new_ecd, "КД пуст (м)"); imgui.PopItemWidth()

    if imgui.Button(toU8("Создать вкладку ресурса"), imgui.ImVec2(205, 28)) then
        local mid = tonumber(B.new_id.v)
        if mid and mid > 0 then
            local pcd = tonumber(B.new_pcd.v) and (tonumber(B.new_pcd.v) * 60) or CONST.pickup_cd
            local ecd = tonumber(B.new_ecd.v) and (tonumber(B.new_ecd.v) * 60) or CONST.empty_cd
            local created = ensureResource(mid, fromU8(B.new_name.v), pcd, ecd, false, true)
            S.active_res_id = math.floor(mid); S.tab = "RES_" .. tostring(S.active_res_id)
            syncResourceUIControls(created)
            B.new_id.v = ""; B.new_name.v = ""; B.new_pcd.v = ""; B.new_ecd.v = ""; saveUIConfig()
        end
    end
    imgui.SameLine()
    if imgui.Button(toU8("Захватить ближайший объект"), imgui.ImVec2(235, 28)) then
        local px, py, pz = getCharCoordinates(PLAYER_PED)
        local all_objs = getAllObjects()
        local best_obj, best_d = nil, 8.0
        for i = 1, #all_objs do
            local o = all_objs[i]
            if doesObjectExist(o) then
                local ok, ox, oy, oz = getObjectCoordinates(o)
                if ok then
                    local d = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                    if d >= 1.35 and d < best_d and not isIgnored(ox, oy, oz) then
                        best_d = d; best_obj = { id = getObjectModel(o), x = ox, y = oy, z = oz }
                    end
                end
            end
        end
        if best_obj then
            local typed = fromU8(B.new_name.v)
            local lbl = (typed ~= "" and typed) or ("Ресурс_" .. best_obj.id)
            local r = ensureResource(best_obj.id, lbl, CONST.pickup_cd, CONST.empty_cd, false, true)
            if r then
                addCoordToResource(r, best_obj.x, best_obj.y, best_obj.z)
                S.active_res_id = best_obj.id; S.tab = "RES_" .. tostring(best_obj.id)
                syncResourceUIControls(r); saveUIConfig()
            end
        end
    end
    imgui.SameLine()
    if imgui.Button(toU8(S.id_render and "Рендер ID: ВКЛ" or "Рендер ID: ВЫКЛ"), imgui.ImVec2(145, 28)) then S.id_render = not S.id_render end
    imgui.EndChild()

    imgui.BeginChild("ResListCard", imgui.ImVec2(0, 0), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), toU8(string.format("ЗАРЕГИСТРИРОВАННЫЕ РЕСУРСЫ (%d)", #S.res_order)))
    imgui.Separator()

    for idx, mid in ipairs(S.res_order) do
        local r = S.resources[mid]
        if r then
            imgui.Text(toU8(string.format("#%d  |  %s  (ID: %d)  |  Точек: %d", idx, r.name, r.id, #r.coords)))
            imgui.SameLine()
            if imgui.SmallButton(toU8("Вкладка") .. "##openres" .. mid) then
                S.tab = "RES_" .. tostring(mid); S.active_res_id = mid; S.edit_id = nil; syncResourceUIControls(r); saveUIConfig()
            end
            imgui.SameLine()
            if imgui.SmallButton(toU8("На главную") .. "##mainres" .. mid) then
                S.active_res_id = mid; S.tab = "MAIN"; syncResourceUIControls(r); saveUIConfig()
            end
            imgui.SameLine()
            if imgui.SmallButton(toU8("Удалить") .. "##delres" .. mid) then deleteResourceTab(mid); break end
        end
    end
    imgui.EndChild()
end

local function drawThemeTab()
    imgui.BeginChild("BindUpdateCard", imgui.ImVec2(0, 118), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), toU8(string.format("FARM HELPER v%s  |  БИНДЫ И ОБНОВЛЕНИЯ", SCRIPT_VERSION)))
    imgui.Separator()

    imgui.Text(toU8("Хоткей меню: " .. FN_getComboLabel(UI.hotkey_combo)))
    imgui.SameLine()
    if imgui.Button(toU8(UI.waiting_key and "Нажми клавиши..." or "Задать хоткей"), imgui.ImVec2(180, 26)) then
        UI.waiting_key = not UI.waiting_key; UI.captured_keys = {}
    end
    imgui.SameLine()
    if imgui.Button(toU8("Проверить обнову"), imgui.ImVec2(150, 26)) then checkGithubUpdate(false) end
    imgui.TextDisabled(toU8("Открытие/закрытие по хоткею или клавише ESC."))
    imgui.EndChild()

    imgui.BeginChild("ThemeCard", imgui.ImVec2(0, 0), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), toU8("ЦВЕТА И ПРЕСЕТЫ"))
    imgui.Separator()

    imgui.PushItemWidth(250)
    local ch = false
    if imgui.ColorEdit3(toU8("Акцент"), UI.accent) then ch = true end
    if imgui.ColorEdit3(toU8("Фон меню"), UI.panel_bg) then ch = true end
    if imgui.ColorEdit3(toU8("Фон элементов"), UI.item_bg) then ch = true end
    if imgui.ColorEdit3(toU8("Текст"), UI.text_col) then ch = true end
    imgui.PopItemWidth()
    if ch then saveUIConfig() end

    imgui.Spacing()
    for _, p in ipairs({
        { name = "Mordor Blue",     a = {0.31, 0.67, 1.00}, p = {0.08, 0.09, 0.11}, i = {0.13, 0.14, 0.18}, t = {0.94, 0.95, 0.98}, same = false },
        { name = "Velocity Violet", a = {0.58, 0.44, 0.96}, p = {0.06, 0.06, 0.09}, i = {0.11, 0.10, 0.17}, t = {0.95, 0.95, 0.99}, same = true },
        { name = "Emerald Dark",    a = {0.00, 0.82, 0.42}, p = {0.06, 0.09, 0.08}, i = {0.10, 0.15, 0.13}, t = {0.94, 0.98, 0.95}, same = true },
        { name = "Crimson Glow",    a = {0.95, 0.27, 0.27}, p = {0.09, 0.06, 0.06}, i = {0.16, 0.10, 0.11}, t = {0.98, 0.94, 0.95}, same = true }
    }) do
        if p.same then imgui.SameLine() end
        if imgui.Button(p.name, imgui.ImVec2(155, 28)) then
            setImFloat3(UI.accent, p.a[1], p.a[2], p.a[3]); setImFloat3(UI.panel_bg, p.p[1], p.p[2], p.p[3])
            setImFloat3(UI.item_bg, p.i[1], p.i[2], p.i[3]); setImFloat3(UI.text_col, p.t[1], p.t[2], p.t[3]); saveUIConfig()
        end
    end
    imgui.EndChild()
end

local function drawResourceTab(mid, now_ts)
    local r = mid and S.resources[mid]
    if not r then return end
    local ready_c = getReadyCountCached(r, now_ts)

    imgui.BeginChild("ResHeaderCard", imgui.ImVec2(0, 132), true)
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0),
        toU8(string.format("%s  |  ID: %d  |  Точек: %d  |  Готово: %d", r.name, r.id, #r.coords, ready_c)))
    imgui.TextDisabled(toU8("Файл: " .. tostring(r.file)))

    if S.edit_id ~= mid then
        if imgui.SmallButton(toU8("Ред. имя / ID") .. "##startedit_" .. mid) then
            S.edit_id = mid; B.edit_name.v = toU8(r.name); B.edit_id.v = tostring(r.id)
        end
    else
        imgui.PushItemWidth(160); imgui.InputText("##editname_" .. mid, B.edit_name); drawInputPlaceholder(B.edit_name, "Название ресурса"); imgui.PopItemWidth(); imgui.SameLine()
        imgui.PushItemWidth(90); imgui.InputText("##editid_" .. mid, B.edit_id); drawInputPlaceholder(B.edit_id, "ID модели"); imgui.PopItemWidth(); imgui.SameLine()
        if imgui.SmallButton(toU8("Сохранить") .. "##saveedit_" .. mid) then
            if renameAndRetargetResource(mid, fromU8(B.edit_name.v), tonumber(B.edit_id.v)) then S.edit_id = nil end
        end
        imgui.SameLine()
        if imgui.SmallButton(toU8("Отмена") .. "##canceledit_" .. mid) then S.edit_id = nil end
    end
    imgui.SameLine()
    if imgui.SmallButton(toU8("Удалить вкладку") .. "##deltab_" .. mid) then deleteResourceTab(mid); S.edit_id = nil end

    if imgui.Checkbox(toU8("Запись при виде") .. "##tabseen_" .. mid, B.res_seen) then r.auto_seen = B.res_seen.v; saveExtraResourcesIndex() end
    imgui.SameLine()
    if imgui.Checkbox(toU8("Чистилка (20 ТП)") .. "##tabcln_" .. mid, B.res_clean) then r.cleaner_enabled = B.res_clean.v; saveExtraResourcesIndex() end

    if imgui.Button(toU8(S.mode == "FARM" and S.active_res_id == mid and "Стоп FARM" or "Старт FARM") .. "##rmode_" .. mid, imgui.ImVec2(175, 26)) then
        if S.mode == "FARM" and S.active_res_id == mid then setMode("OFF")
        else S.active_res_id = mid; syncResourceUIControls(r); saveUIConfig(); if #r.coords > 0 then setMode("FARM") end end
    end
    imgui.SameLine()
    if imgui.Button(toU8("Записать объект") .. "##capobj_" .. mid, imgui.ImVec2(185, 26)) then
        local px, py, pz = getCharCoordinates(PLAYER_PED)
        local all_objs = getAllObjects()
        local best_o, best_d = nil, 12.0
        for i = 1, #all_objs do
            local o = all_objs[i]
            if doesObjectExist(o) and getObjectModel(o) == r.id then
                local ok, ox, oy, oz = getObjectCoordinates(o)
                if ok then
                    local d = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                    if d >= 1.35 and d < best_d and not isIgnored(ox, oy, oz) then best_d = d; best_o = { x = ox, y = oy, z = oz } end
                end
            end
        end
        if best_o then addCoordToResource(r, best_o.x, best_o.y, best_o.z) end
    end
    imgui.EndChild()

    drawPointsTableForResource(r, now_ts, 0)
end

function imgui.OnDrawFrame()
    if not B.win.v then return end
    local ok, err = pcall(function()
        applyMordorStyle()

        local sw, sh = getScreenResolution()
        imgui.SetNextWindowPos(imgui.ImVec2(sw * 0.5, sh * 0.5), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
        imgui.SetNextWindowSize(imgui.ImVec2(972, 634), imgui.Cond.FirstUseEver)

        local win_flags = imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoTitleBar
        if imgui.Begin("Farm Helper", nil, win_flags) then
            local pushed = false
            if cyr_font ~= nil then
                imgui.PushFont(cyr_font)
                pushed = true
            end

            drawLeftNav()
            imgui.SameLine()

            imgui.BeginChild("##RightPanel", imgui.ImVec2(732, 606), true)
            local now_ts, act = os.time(), getActiveRes()

            if S.tab == "MAIN" then drawMainTab(act, now_ts)
            elseif S.tab == "RES_MANAGE" then drawManageTab()
            elseif S.tab == "UI_COLORS" then drawThemeTab()
            elseif S.tab:match("^RES_(%d+)$") then drawResourceTab(tonumber(S.tab:match("^RES_(%d+)$")), now_ts) end

            imgui.EndChild()

            if pushed then
                imgui.PopFont()
            end

            imgui.End()
        end
    end)

    if not ok then
        print("[Farm Helper draw error] " .. tostring(err))
    end

    if not B.win.v and S.dirty then S.dirty = false; saveTimersToFile() end
end

function FN_getComboLabel(combo)
    if not combo or #combo == 0 then return "None" end
    local parts = {}
    for _, vk in ipairs(combo) do
        local name = vkeys.id_to_name(vk)
        table.insert(parts, (name and name ~= "") and name or tostring(vk))
    end
    return table.concat(parts, " + ")
end

local function isComboPressed(combo)
    if not combo or #combo == 0 then return false end
    local any_just = false
    for _, vk in ipairs(combo) do
        if not isKeyDown(vk) then return false end
        if isKeyJustPressed(vk) then any_just = true end
    end
    return any_just
end

function onWindowMessage(msg, wparam, lparam)
    if (msg == 256 or msg == 257) and tonumber(wparam) == vkeys.VK_ESCAPE and B.win.v and not isPauseMenuActive() then
        consumeWindowMessage(true, false)
        if msg == 257 then
            B.win.v = false; UI.waiting_key = false
            if S.dirty then S.dirty = false; saveTimersToFile() end
        end
    end
end

local function drawAllItemIDsRender(px, py, pz, now_c)
    if not S.id_render then return end
    local ic = CACHE.ids

    if (now_c - ic.t) >= 0.15 then
        ic.t = now_c
        ic.objs = {}
        ic.pickups = {}

        local all_objs = getAllObjects()
        for i = 1, #all_objs do
            local obj = all_objs[i]
            if doesObjectExist(obj) then
                local ok, ox, oy, oz = getObjectCoordinates(obj)
                if ok then
                    local dist = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                    if dist >= 1.35 and dist < 85.0 then
                        local mid = getObjectModel(obj)
                        local r = S.resources[mid]
                        local tag = r and (" [" .. tostring(r.name) .. "]") or ""
                        table.insert(ic.objs, {
                            x = ox, y = oy, z = oz,
                            text = string.format("ID: %d%s | %.1fm", mid, tag, dist)
                        })
                    end
                end
            end
        end

        for pid = 0, 4095 do
            local handle = sampGetPickupHandleBySampId(pid)
            if handle and handle ~= 0 and doesPickupExist(handle) then
                local px_o, py_o, pz_o = getPickupCoordinates(handle)
                local dist = getDistanceBetweenCoords3d(px, py, pz, px_o, py_o, pz_o)
                if dist >= 1.35 and dist < 85.0 then
                    table.insert(ic.pickups, {
                        x = px_o, y = py_o, z = pz_o,
                        text = string.format("Pickup ID: %d | %.1fm", pid, dist)
                    })
                end
            end
        end
    end

    for i = 1, #ic.objs do
        local o = ic.objs[i]
        if isPointOnScreen(o.x, o.y, o.z, 0.0) then
            local sx, sy = convert3DCoordsToScreen(o.x, o.y, o.z)
            renderFontDrawText(font, o.text, sx, sy - 14, 0xFF00FFAA)
        end
    end

    for i = 1, #ic.pickups do
        local p = ic.pickups[i]
        if isPointOnScreen(p.x, p.y, p.z, 0.0) then
            local sx, sy = convert3DCoordsToScreen(p.x, p.y, p.z)
            renderFontDrawText(font, p.text, sx, sy + 2, 0xFFFFCC00)
        end
    end
end

function sortFarmRoute(res)
    if not res or #res.coords < 2 then return end
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local unvisited, sorted = {}, {}
    for i = 1, #res.coords do unvisited[i] = res.coords[i] end
    local cx, cy, cz = px, py, pz
    while #unvisited > 0 do
        local best_i, best_d = 1, math.huge
        for i = 1, #unvisited do
            local d = getDistanceBetweenCoords3d(cx, cy, cz, unvisited[i].x, unvisited[i].y, unvisited[i].z)
            if d < best_d then best_d = d; best_i = i end
        end
        local chosen = table.remove(unvisited, best_i)
        table.insert(sorted, chosen); cx, cy, cz = chosen.x, chosen.y, chosen.z
    end
    res.coords = sorted
end

local function isDeepOcean(x, y)
    if x < -2650 and y > 1550 then return true end
    if y < -2450 and x < -1300 then return true end
    if y < -2750 and x > 2200 then return true end
    if y > 2750 and x > 900 then return true end
    return false
end

function buildScanGrid()
    S.scan_grid = {}
    local step, dir = 280, 1
    for y = -2950, 2950, step do
        if dir == 1 then
            for x = -2950, 2950, step do if not isDeepOcean(x, y) then table.insert(S.scan_grid, { x = x, y = y }) end end
        else
            for x = 2950, -2950, -step do if not isDeepOcean(x, y) then table.insert(S.scan_grid, { x = x, y = y }) end end
        end
        dir = -dir
    end
end

local function releaseVehicleLock()
    if isCharInAnyCar(PLAYER_PED) then
        local car = storeCarCharIsInNoSave(PLAYER_PED)
        if car and car ~= 0 and doesVehicleExist(car) then
            freezeCarPosition(car, false)
            setCarCollision(car, true)
        end
    end
end

function setMode(new_mode)
    S.mode = new_mode; S.active_tp = nil; S.sync_pos = nil; S.cur_pt = nil
    S.step_t = 0; S.wait_need = 0; S.jumped = false; S.tick_last = 0

    if new_mode == "OFF" then
        freezeCharPosition(PLAYER_PED, false); setCharCollision(PLAYER_PED, true)
        releaseVehicleLock(); saveTimersToFile()
    elseif new_mode == "SCAN" then
        S.scan_idx = 1
    elseif new_mode == "STREAM" then
        S.last_farm_ts = os.time(); S.lap_start = S.last_farm_ts
        S.lap_col = 0; S.ses_col = 0; S.ses_sec = 0; S.tick_last = S.last_farm_ts; S.save_t = S.last_farm_ts; S.obj_t = 0
    elseif new_mode == "FARM" then
        sortFarmRoute(getActiveRes())
        S.farm_idx = 1; S.last_farm_ts = os.time(); S.lap_start = S.last_farm_ts
        S.lap_col = 0; S.ses_col = 0; S.ses_sec = 0; S.tick_last = S.last_farm_ts; S.save_t = S.last_farm_ts
    end
end

function moveCharacter(x, y, z)
    if isCharInAnyCar(PLAYER_PED) then
        local car = storeCarCharIsInNoSave(PLAYER_PED)
        if car and car ~= 0 and doesVehicleExist(car) then
            setCarCollision(car, false)
            freezeCarPosition(car, true)
            setCarCoordinates(car, x, y, z)
            setCarVelocity(car, 0.0, 0.0, 0.0)
            S.sync_pos = { x = x, y = y, z = z, in_car = true }
            return
        end
    end
    setCharCollision(PLAYER_PED, false); freezeCharPosition(PLAYER_PED, true)
    setCharCoordinates(PLAYER_PED, x, y, z); S.sync_pos = { x = x, y = y, z = z, in_car = false }
end

function teleportToTarget(tx, ty, tz, key, model_id)
    S.active_tp = { x = tx, y = ty, z = tz, key = key, model = model_id, time = os.clock() }
    S.cur_pt = nil
    if isCharInAnyCar(PLAYER_PED) then
        local car = storeCarCharIsInNoSave(PLAYER_PED)
        if car and car ~= 0 and doesVehicleExist(car) then
            setCarCollision(car, true)
            freezeCarPosition(car, false)
            setCarCoordinates(car, tx, ty, tz + 0.6)
            setCarVelocity(car, 0.0, 0.0, 0.0)
            S.sync_pos = { x = tx, y = ty, z = tz + 0.6, in_car = true }
            return
        end
    end
    setCharCollision(PLAYER_PED, true); freezeCharPosition(PLAYER_PED, false)
    setCharCoordinates(PLAYER_PED, tx, ty, tz + 0.8); setCharVelocity(PLAYER_PED, 0.0, 0.0, -0.5)
    S.sync_pos = { x = tx, y = ty, z = tz + 0.5, in_car = false }
end

function sampev.onSendPlayerSync(data)
    if S.sync_pos and not S.sync_pos.in_car then
        data.position.x = S.sync_pos.x; data.position.y = S.sync_pos.y; data.position.z = S.sync_pos.z
    end
end

function sampev.onSendVehicleSync(data)
    if S.sync_pos and S.sync_pos.in_car then
        data.position.x = S.sync_pos.x; data.position.y = S.sync_pos.y; data.position.z = S.sync_pos.z
        data.moveSpeed.x = 0.0; data.moveSpeed.y = 0.0; data.moveSpeed.z = 0.0
    end
end

function loadTimersFromFile()
    local file = io.open(PATHS.timers, "r")
    if not file then return end
    for line in file:lines() do
        local chat_f = line:match("^CHAT_TIMER=([01])")
        local auto_f = line:match("^AUTO_CD=([01])")
        local wh_f = line:match("^WH_ENABLED=([01])")
        local ready_f = line:match("^ONLY_READY=([01])")
        local d_val = line:match("^FARM_DELAY=([%d%.]+)")
        local p_val = line:match("^PICKUP_CD=(%d+)")
        local e_val = line:match("^EMPTY_CD=(%d+)")
        local tc_val = line:match("^TOTAL_COLLECTED=(%d+)")
        local ts_val = line:match("^TOTAL_FARM_SEC=(%d+)")
        local samp_s = line:match("^RESP_SAMPLES=(.+)")

        if chat_f then B.chat_notify.v = (chat_f == "1")
        elseif auto_f then B.auto_cd.v = (auto_f == "1")
        elseif wh_f then S.wh = (wh_f == "1")
        elseif ready_f then B.only_ready.v = (ready_f == "1")
        elseif d_val then local d = tonumber(d_val); if d and d >= 0.35 and d <= 1.20 then B.delay.v = d end
        elseif p_val then local p = tonumber(p_val); if p and p >= 0 then CONST.pickup_cd = p end
        elseif e_val then local e = tonumber(e_val); if e and e >= 0 then CONST.empty_cd = e end
        elseif tc_val then S.tot_col = tonumber(tc_val) or 0
        elseif ts_val then S.tot_sec = tonumber(ts_val) or 0
        elseif samp_s then
            S.samples = {}
            for num in samp_s:gmatch("(%d+)") do
                local v = tonumber(num)
                if v and v >= 60 and v <= CONST.max_respawn then table.insert(S.samples, v) end
            end
        else
            local mid_s, key, p_ts, c_ts, st = line:match("^T|(%d+)|([^=]+)=(%d+),?(%d*),?(%d*)")
            local r = mid_s and S.resources[tonumber(mid_s)]
            if r and key and p_ts then
                local pt, ct, streak = tonumber(p_ts) or 0, tonumber(c_ts) or (tonumber(p_ts) or 0), tonumber(st) or 0
                if pt > 0 then r.pickup_times[key] = pt end
                if ct > 0 then r.check_times[key] = ct end
                if streak > 0 then r.empty_streaks[key] = streak end
            end
        end
    end
    file:close(); syncResourceUIControls(getActiveRes()); invalidateUICache()
end

function saveTimersToFile()
    ensureConfigDir()
    local file = io.open(PATHS.timers, "w")
    if not file then return end
    file:write(string.format("CHAT_TIMER=%d\n", B.chat_notify.v and 1 or 0))
    file:write(string.format("AUTO_CD=%d\n", B.auto_cd.v and 1 or 0))
    file:write(string.format("WH_ENABLED=%d\n", S.wh and 1 or 0))
    file:write(string.format("ONLY_READY=%d\n", B.only_ready.v and 1 or 0))
    file:write(string.format("FARM_DELAY=%.2f\n", B.delay.v))
    file:write(string.format("PICKUP_CD=%d\n", CONST.pickup_cd))
    file:write(string.format("EMPTY_CD=%d\n", CONST.empty_cd))
    file:write(string.format("TOTAL_COLLECTED=%d\n", S.tot_col))
    file:write(string.format("TOTAL_FARM_SEC=%d\n", S.tot_sec))
    if #S.samples > 0 then file:write("RESP_SAMPLES=" .. table.concat(S.samples, ",") .. "\n") end

    for _, mid in ipairs(S.res_order) do
        local r = S.resources[mid]
        if r then
            local keys = {}
            for k in pairs(r.pickup_times) do keys[k] = true end
            for k in pairs(r.check_times) do keys[k] = true end
            for key in pairs(keys) do
                file:write(string.format("T|%d|%s=%d,%d,%d\n", mid, key, r.pickup_times[key] or 0, r.check_times[key] or 0, r.empty_streaks[key] or 0))
            end
        end
    end
    file:flush(); file:close()
end

function sampev.onServerMessage(color, text)
    local clean = text:gsub("{%x+}", "")
    if clean:find(MATCH_WOOD_PICKUP, 1, true)
        or (clean:find("%|") and clean:find("!") and (clean:find(MATCH_PICKUP, 1, true) or clean:find("Halloween"))) then
        handleChatResourcePickup(clean, os.clock())
    end
end

function unloadOtherScripts()
    if #S.unloaded > 0 then return end
    S.unloaded = {}
    local self_scr = thisScript()
    for _, s in ipairs(script.list()) do
        if s ~= self_scr and s.path then table.insert(S.unloaded, s.path); s:unload() end
    end
end

function reloadOtherScripts()
    if #S.unloaded == 0 then return end
    for _, path in ipairs(S.unloaded) do
        if doesFileExist(path) then script.load(path) end
    end
    S.unloaded = {}
end

function onScriptTerminate(scr)
    if scr == thisScript() and #S.unloaded > 0 then reloadOtherScripts() end
end

local function tickLoop(now_c, now_u)
    if S.mode ~= "OFF" then
        if S.tick_last == 0 then S.tick_last = now_u
        elseif now_u > S.tick_last then
            local d = now_u - S.tick_last
            S.tick_last = now_u; S.tot_sec = S.tot_sec + d; S.ses_sec = S.ses_sec + d
            if (now_u - S.save_t) >= 15 then S.save_t = now_u; S.dirty = false; saveTimersToFile() end
        end
    else
        S.tick_last = 0
        if S.dirty and (now_u - S.save_t) >= 15 then S.save_t = now_u; S.dirty = false; saveTimersToFile() end
    end

    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local act = getActiveRes()
    local active_list = act and act.coords or {}

    local tp_timeout = isCharInAnyCar(PLAYER_PED) and 0.65 or 1.2
    if S.active_tp and (now_c - S.active_tp.time) >= tp_timeout then
        if S.mode ~= "STREAM" then
            recordFailedTpForResource(S.active_tp.model, S.active_tp.x, S.active_tp.y, S.active_tp.z)
        end
        S.active_tp = nil; S.sync_pos = nil; S.step_t = now_c
    end

    if (now_c - S.obj_t) >= 0.12 then S.obj_t = now_c; refreshStreamObjects() end
    drawAllItemIDsRender(px, py, pz, now_c)

    local best_t = nil
    local targets_n = #S.targets
    if targets_n > 0 then
        local need_wh = S.wh
        local sx1, sy1
        if need_wh then
            sx1, sy1 = convert3DCoordsToScreen(px, py, pz)
        end
        local res_name = tostring(act and act.name or "RES")
        local seen_map = act and act.seen_map or nil
        local check_mode = (S.mode == "SCAN" or S.mode == "FARM" or S.mode == "STREAM")

        for i = 1, targets_n do
            local p = S.targets[i]
            local dist = getDistanceBetweenCoords3d(px, py, pz, p.x, p.y, p.z)

            if check_mode and not S.ignored[p.key] then
                if not best_t or dist < best_t.dist then
                    best_t = { x = p.x, y = p.y, z = p.z, dist = dist, key = p.key, model = p.model }
                end
            end

            if need_wh and isPointOnScreen(p.x, p.y, p.z, 0.0) then
                local sx2, sy2 = convert3DCoordsToScreen(p.x, p.y, p.z)
                local is_saved = seen_map and seen_map[p.key] or false
                renderDrawLine(sx1, sy1, sx2, sy2, 1.5, is_saved and 0x8800FF00 or 0xFF50AAFF)
                renderFontDrawText(font, string.format("%s [%s] | %.1f m\nX: %.1f | Y: %.1f | Z: %.1f",
                    res_name, is_saved and "SAVED" or "NEW", dist, p.x, p.y, p.z), sx2, sy2, 0xFFFFFFFF)
            end
        end
    end

    if S.mode ~= "OFF" and not S.active_tp then
        if best_t then
            if S.mode == "FARM" then S.jumped = true end
            if act and act.auto_seen then addCoordToResource(act, best_t.x, best_t.y, best_t.z) end
            teleportToTarget(best_t.x, best_t.y, best_t.z, best_t.key, best_t.model)
        elseif S.mode == "STREAM" and (now_c - S.step_t) >= 0.25 then
            S.step_t = now_c; S.obj_t = 0; refreshStreamObjects()
        elseif S.mode == "SCAN" and (now_c - S.step_t) >= 0.95 then
            S.step_t = now_c
            if S.scan_idx <= #S.scan_grid then
                local pt = S.scan_grid[S.scan_idx]; S.scan_idx = S.scan_idx + 1
                local gz = getGroundZFor3dCoord(pt.x, pt.y, 600.0)
                moveCharacter(pt.x, pt.y, (gz and gz > 0.5 and gz < 550.0) and (gz + 15.0) or 22.0); S.obj_t = 0
            else
                setMode("OFF")
            end
        elseif S.mode == "FARM" and act and (now_c - S.step_t) >= S.wait_need then
            refreshStreamObjects()
            local late_t = nil
            for i = 1, #S.targets do
                if not S.ignored[S.targets[i].key] then late_t = S.targets[i]; break end
            end
            if late_t then
                S.jumped = true; teleportToTarget(late_t.x, late_t.y, late_t.z, late_t.key, late_t.model)
            else
                if S.cur_pt then markPointChecked(act, S.cur_pt.x, S.cur_pt.y, S.cur_pt.z, now_u); S.cur_pt = nil end
                local found = false
                while S.farm_idx <= #active_list do
                    local pt = active_list[S.farm_idx]; S.farm_idx = S.farm_idx + 1
                    if not S.ignored[pt.key] and isPointReady(act, pt.x, pt.y, pt.z, now_u, pt.key) then
                        local jd = getDistanceBetweenCoords3d(px, py, pz, pt.x, pt.y, pt.z)
                        S.wait_need = (jd < 240.0) and 0.18 or B.delay.v
                        S.step_t = now_c; S.jumped = true
                        S.cur_pt = { x = pt.x, y = pt.y, z = pt.z, time = now_c }
                        moveCharacter(pt.x, pt.y, pt.z + 1.0); S.obj_t = 0; found = true; break
                    end
                end
                if not found and S.farm_idx > #active_list then
                    S.farm_idx = 1; S.lap_start = now_u; S.lap_col = 0; sortFarmRoute(act)
                    if not hasAnyReadyPoint(act, now_u) then S.wait_need = 2.0; S.step_t = now_c end
                end
            end
        end
    end
end

function main()
    while not isSampAvailable() do wait(100) end
    ensureConfigDir()
    os.execute(string.format('del /q "%s\\gh_ver_*.json" "%s\\gh_upd_*.lua" "%s\\_upd_ver.json" "%s\\_upd_code.lua" 2>nul', CFG_DIR, CFG_DIR, CFG_DIR, CFG_DIR))
    loadUIConfig(); loadIgnoreFile(); loadResourcesIndex(); loadTimersFromFile()
    recalcAutoCooldown(); buildScanGrid(); checkGithubUpdate(true)

    sampRegisterChatCommand("pmenu", function()
        B.win.v = not B.win.v; UI.waiting_key = false
        if not B.win.v and S.dirty then S.dirty = false; saveTimersToFile() end
    end)
    sampRegisterChatCommand("pwh", function() S.wh = not S.wh; saveTimersToFile() end)
    sampRegisterChatCommand("pcd", function(arg)
        local m1, m2 = arg:match("^(%d+)%s*(%d*)$")
        local p_m, e_m = tonumber(m1), tonumber(m2)
        if p_m and p_m >= 0 then
            B.auto_cd.v = false
            local act = getActiveRes()
            if act then
                act.pickup_cd = math.floor(p_m * 60)
                if e_m and e_m >= 0 then act.empty_cd = math.floor(e_m * 60) end
                syncResourceUIControls(act)
            end
            saveExtraResourcesIndex(); saveTimersToFile(); invalidateUICache()
        end
    end)
    sampRegisterChatCommand("ascan", function() setMode(S.mode == "SCAN" and "OFF" or "SCAN") end)
    sampRegisterChatCommand("astream", function() setMode(S.mode == "STREAM" and "OFF" or "STREAM") end)
    sampRegisterChatCommand("afarm", function()
        if S.mode == "FARM" then setMode("OFF")
        else local act = getActiveRes(); if act and #act.coords > 0 then setMode("FARM") end end
    end)

    while true do
        wait(0)
        if S.reload_pending then S.reload_pending = false; wait(200); thisScript():reload(); return end
        local now_c, now_u = os.clock(), os.time()

        if UI.waiting_key then
            local any_d = false
            for vk = 1, 254 do
                if vk ~= vkeys.VK_ESCAPE and isKeyDown(vk) then
                    any_d = true
                    local seen = false
                    for _, c in ipairs(UI.captured_keys) do if c == vk then seen = true; break end end
                    if not seen and #UI.captured_keys < 3 then table.insert(UI.captured_keys, vk) end
                end
            end
            if #UI.captured_keys > 0 and not any_d then
                UI.hotkey_combo = UI.captured_keys; UI.captured_keys = {}; UI.waiting_key = false
                UI.hotkey_just_toggled = now_c + 0.25; saveUIConfig()
                sampAddChatMessage(string.format("{00D26A}[Farm Helper] {FFFFFF}Хоткей сохранён: {FFFF00}%s", FN_getComboLabel(UI.hotkey_combo)), -1)
            end
        elseif now_c >= UI.hotkey_just_toggled and not sampIsChatInputActive() and not sampIsDialogActive() and not isSampfuncsConsoleActive() and not sampIsScoreboardOpen() then
            if isComboPressed(UI.hotkey_combo) then B.win.v = not B.win.v; UI.hotkey_just_toggled = now_c + 0.25 end
        end

        imgui.Process = B.win.v
        tickLoop(now_c, now_u)
    end
end
