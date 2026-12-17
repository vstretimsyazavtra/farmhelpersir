local sampev = require 'lib.samp.events'
local imgui = require 'imgui'
local vkeys = require 'vkeys'
local encoding = require 'encoding'
encoding.default = 'CP1251'
local u8 = encoding.UTF8

local SCRIPT_VERSION = "1.3"
local VERSION_URL = "https://raw.githubusercontent.com/vstretimsyazavtra/farmhelpersir/main/version.json"

local cyr_font = nil
local cyr_font_loaded = false

function imgui.BeforeDrawFrame()
    if not cyr_font_loaded then
        cyr_font_loaded = true
        local io = imgui.GetIO()
        local windir = os.getenv("WINDIR") or "C:\\Windows"
        local candidates = {
            windir .. "\\Fonts\\tahoma.ttf",
            windir .. "\\Fonts\\arial.ttf",
            windir .. "\\Fonts\\segoeui.ttf"
        }
        for _, path in ipairs(candidates) do
            if doesFileExist(path) then
                cyr_font = io.Fonts:AddFontFromFileTTF(path, 15.0, nil, io.Fonts:GetGlyphRangesCyrillic())
                break
            end
        end
    end
end

local function beginCyrFont()
    if cyr_font ~= nil then
        imgui.PushFont(cyr_font)
        return true
    end
    return false
end

local function endCyrFont(pushed)
    if pushed then
        imgui.PopFont()
    end
end

local CONFIG_DIR = getWorkingDirectory() .. "\\myconfigs"
local IGNORE_PATH = CONFIG_DIR .. "\\farmhelper_ignore.txt"
local TIMERS_PATH = CONFIG_DIR .. "\\farmhelper_timers.txt"
local RESPAWN_LOG_PATH = CONFIG_DIR .. "\\farmhelper_respawn_log.txt"
local UI_CFG_PATH = CONFIG_DIR .. "\\farmhelper_ui.ini"
local EXTRA_RES_INDEX_PATH = CONFIG_DIR .. "\\extra_resources.txt"
local LEGACY_COORDS_FILE = CONFIG_DIR .. "\\farmhelper_coords.txt"

local DEFAULT_SNOWBALL_ID = 15557
local PICKUP_COOLDOWN = 600
local EMPTY_RECHECK_COOLDOWN = 180
local MAX_VALID_RESPAWN_SEC = 2100
local NEARBY_PICKUP_RADIUS = 12.0
local DEDUP_RADIUS = 4.5
local CLEANER_TP_LIMIT = 20

local font = renderCreateFont("Arial", 9, 5)
local wh_enabled = true
local id_render_enabled = false
local mode = "OFF" -- "OFF", "SCAN", "FARM"

local resources = {}
local res_order = {}
local active_res_id = DEFAULT_SNOWBALL_ID
local current_tab = "MAIN"

local ignored_coords = {}
local scan_grid = {}
local cached_targets = {}
local tracked_world_objs = {}
local unloaded_scripts = {}
local respawn_samples = {}
local estimated_respawn_sec = 0
local last_farm_start_ts = 0

local current_farm_pt = nil
local active_tp = nil
local force_sync_pos = nil

local farm_index = 1
local scan_index = 1
local step_timer = 0
local current_wait_needed = 0.55
local scan_objects_timer = 0
local dirty_timers = false

local lap_start_time = 0
local lap_collected = 0
local did_jump_this_lap = false

local total_collected_all_time = 0
local total_farm_seconds = 0
local farm_tick_last = 0
local stats_save_timer = 0
local session_collected = 0
local session_farm_seconds = 0

local win_state = imgui.ImBool(false)
local only_ready_filter = imgui.ImBool(false)
local respawn_chat_notify = imgui.ImBool(false)
local auto_cd_enabled = imgui.ImBool(true)
local res_auto_seen_bool = imgui.ImBool(false)
local res_cleaner_bool = imgui.ImBool(true)
local farm_delay = imgui.ImFloat(0.60)
local pickup_cd_slider = imgui.ImInt(10)
local empty_cd_slider = imgui.ImInt(3)
local search_buf = imgui.ImBuffer(64)

local res_id_buf = imgui.ImBuffer(16)
local res_name_buf = imgui.ImBuffer(32)
local res_pcd_buf = imgui.ImBuffer(8)
local res_ecd_buf = imgui.ImBuffer(8)

local edit_res_id = nil
local edit_name_buf = imgui.ImBuffer(32)
local edit_id_buf = imgui.ImBuffer(16)

local vh_anim_clock = 0.0

local UI = {
    hotkey_combo = { vkeys.VK_F2 },
    waiting_key = false,
    captured_keys = {},
    hotkey_just_toggled = 0,
    accent = imgui.ImFloat3(0.58, 0.44, 0.96),
    panel_bg = imgui.ImFloat3(0.06, 0.06, 0.09),
    item_bg = imgui.ImFloat3(0.11, 0.10, 0.17),
    text_col = imgui.ImFloat3(0.95, 0.95, 0.99)
}

local function setImFloat3(target, r, g, b)
    target.v[1] = r
    target.v[2] = g
    target.v[3] = b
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

local MATCH_PICKUP_CP1251 = u8:decode("подобрали")
local MATCH_WOOD_PICKUP_CP1251 = u8:decode("Вы подобрали дрова")

local function toRenderText(utf8_str)
    if not utf8_str or utf8_str == "" then return "" end
    local ok, decoded = pcall(function() return u8:decode(utf8_str) end)
    if ok and decoded and decoded ~= "" then
        return decoded
    end
    return tostring(utf8_str)
end

local function chatMsg(text)
    sampAddChatMessage(toRenderText(text), -1)
end

local function ensureConfigDir()
    if not doesDirectoryExist(CONFIG_DIR) then
        createDirectory(CONFIG_DIR)
        if not doesDirectoryExist(CONFIG_DIR) then
            os.execute(string.format('mkdir "%s"', CONFIG_DIR))
        end
    end
end

local pending_update_reload = false
local last_update_check_clock = 0
local update_thread_running = false

local function withCacheBust(url)
    local sep = tostring(url):find("?", 1, true) and "&" or "?"
    return tostring(url) .. sep .. "t=" .. tostring(os.time()) .. tostring(math.random(10, 99))
end

local function isHtmlResponse(str)
    if not str or str == "" then return true end
    local head = str:sub(1, 512):lower()
    if head:find("<!doctype", 1, true) or head:find("<html", 1, true) then
        return true
    end
    return false
end

local function downloadViaCurl(bust_url, out_path)
    local cmd = string.format(
        'curl.exe -fsSL --connect-timeout 6 --max-time 15 "%s" -o "%s"',
        tostring(bust_url):gsub('"', ''),
        tostring(out_path):gsub('"', '')
    )
    local rc = os.execute(cmd)
    return rc == 0 or rc == true
end

local function downloadViaPowerShell(bust_url, out_path)
    local cmd = string.format(
        'powershell -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; $ProgressPreference = \'SilentlyContinue\'; Invoke-WebRequest -Uri \'%s\' -OutFile \'%s\' -TimeoutSec 15 -UseBasicParsing"',
        tostring(bust_url):gsub('"', ''),
        tostring(out_path):gsub('"', '')
    )
    local rc = os.execute(cmd)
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
    if not silent and (now_c - last_update_check_clock) < 3.0 then
        return
    end
    last_update_check_clock = now_c

    if update_thread_running then
        if not silent then
            chatMsg("{FFFF00}[Farm Helper] {FFFFFF}Проверка обновления уже идёт...")
        end
        return
    end

    update_thread_running = true
    ensureConfigDir()
    local stamp = tostring(math.floor(now_c * 1000)) .. "_" .. tostring(math.random(100, 999))
    local tmp_json = CONFIG_DIR .. "\\gh_ver_" .. stamp .. ".json"
    local tmp_lua = CONFIG_DIR .. "\\gh_upd_" .. stamp .. ".lua"

    if not silent then
        chatMsg("{00BFFF}[Farm Helper] {FFFFFF}Проверяю обновления с GitHub...")
    end

    lua_thread.create(function()
        wait(20)
        local ver_url = withCacheBust(VERSION_URL)
        local ok_ver = downloadViaCurl(ver_url, tmp_json) or downloadViaPowerShell(ver_url, tmp_json)
        wait(40)
        local raw = readFileAndRemove(tmp_json)

        if (not ok_ver and raw == "") or isHtmlResponse(raw) then
            update_thread_running = false
            if not silent then
                chatMsg("{FF5555}[Farm Helper] {FFFFFF}GitHub вернул HTML/пусто при чтении version.json.")
            end
            return
        end

        local ok_json, data = pcall(decodeJson, raw)
        if not ok_json or type(data) ~= "table" or not data.version or not data.url then
            update_thread_running = false
            if not silent then
                chatMsg("{FF5555}[Farm Helper] {FFFFFF}Битый JSON в version.json.")
            end
            return
        end

        if tostring(data.version) ~= tostring(SCRIPT_VERSION) then
            chatMsg(string.format("{00FFFF}[Farm Helper] {FFFFFF}Найдена v%s (у тебя v%s) -> качаю...", tostring(data.version), tostring(SCRIPT_VERSION)))
            wait(20)
            local lua_url = withCacheBust(tostring(data.url))
            local ok_lua = downloadViaCurl(lua_url, tmp_lua) or downloadViaPowerShell(lua_url, tmp_lua)
            wait(50)
            local code = readFileAndRemove(tmp_lua)

            update_thread_running = false

            if isHtmlResponse(code) then
                if not silent then
                    chatMsg(string.format("{FF5555}[Farm Helper] {FFFFFF}По ссылке .lua пришёл HTML (ok=%s, len=%d).", tostring(ok_lua), #code))
                end
                return
            end

            if #code > 500 and code:find("function main", 1, true) then
                local target_path = thisScript().path
                local df = io.open(target_path, "wb")
                if df then
                    df:write(code)
                    df:flush()
                    df:close()
                    chatMsg("{00FF00}[Farm Helper] {FFFFFF}Обновлено! Перезагружаю скрипт...")
                    pending_update_reload = true
                elseif not silent then
                    chatMsg("{FF5555}[Farm Helper] {FFFFFF}Нет доступа на запись в файл скрипта.")
                end
            elseif not silent then
                chatMsg(string.format("{FF5555}[Farm Helper] {FFFFFF}Скачанный .lua повреждён или обрезан (len=%d).", #code))
            end
        else
            update_thread_running = false
            if not silent then
                chatMsg(string.format("{00FF00}[Farm Helper] {FFFFFF}Уже стоит актуальная версия v%s.", tostring(SCRIPT_VERSION)))
            end
        end
    end)
end

function makeKey(x, y, z)
    return string.format("%.0f_%.0f_%.0f", x, y, z)
end

local function sanitizeFileTag(name)
    local clean = tostring(name or "res"):gsub("[^%w%-%_]", "_")
    if clean == "" then clean = "res" end
    return clean:sub(1, 24)
end

local function getResourceFilePath(model_id, name)
    return string.format("%s\\res_%d_%s_coords.txt", CONFIG_DIR, tonumber(model_id) or 0, sanitizeFileTag(name))
end

local function getActiveRes()
    return resources[active_res_id] or resources[DEFAULT_SNOWBALL_ID] or resources[res_order[1]]
end

local function syncResourceUIControls(res)
    local r = res or getActiveRes()
    if not r then return end
    pickup_cd_slider.v = math.max(1, math.min(60, math.floor((r.pickup_cd or PICKUP_COOLDOWN) / 60 + 0.5)))
    empty_cd_slider.v = math.max(0, math.min(30, math.floor((r.empty_cd or EMPTY_RECHECK_COOLDOWN) / 60 + 0.5)))
    res_auto_seen_bool.v = (r.auto_seen == true)
    res_cleaner_bool.v = (r.cleaner_enabled ~= false)
end

function isIgnored(x, y, z)
    if not x or not y or not z then return false end
    local key = makeKey(x, y, z)
    if ignored_coords[key] then return true end
    for k, _ in pairs(ignored_coords) do
        local kx, ky, kz = k:match("([%-%.%d]+)_([%-%.%d]+)_([%-%.%d]+)")
        if kx and ky and kz then
            if math.abs(tonumber(kx) - x) < DEDUP_RADIUS and math.abs(tonumber(ky) - y) < DEDUP_RADIUS and math.abs(tonumber(kz) - z) < DEDUP_RADIUS then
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
    f:flush()
    f:close()
end

local function removePointFromResourceAt(res, x, y, z)
    if not res then return false end
    local changed = false
    for i = #res.coords, 1, -1 do
        local pt = res.coords[i]
        if math.abs(pt.x - x) < DEDUP_RADIUS and math.abs(pt.y - y) < DEDUP_RADIUS and math.abs(pt.z - z) < DEDUP_RADIUS then
            res.seen_map[pt.key] = nil
            res.pickup_times[pt.key] = nil
            res.check_times[pt.key] = nil
            res.empty_streaks[pt.key] = nil
            res.tp_fails[pt.key] = nil
            table.remove(res.coords, i)
            changed = true
        end
    end
    if changed then
        rewriteResourceCoordsFile(res)
        dirty_timers = true
    end
    return changed
end

local function addCoordToResource(res, x, y, z)
    if not res or not x or not y or not z or isIgnored(x, y, z) then return false end
    local key = makeKey(x, y, z)
    if res.seen_map[key] then return false end
    for i = 1, #res.coords do
        local pt = res.coords[i]
        if math.abs(pt.x - x) < DEDUP_RADIUS and math.abs(pt.y - y) < DEDUP_RADIUS and math.abs(pt.z - z) < DEDUP_RADIUS then
            res.seen_map[key] = true
            return false
        end
    end
    res.seen_map[key] = true
    table.insert(res.coords, { x = x, y = y, z = z, key = key })
    ensureConfigDir()
    local file = io.open(res.file, "a")
    if file then
        file:write(string.format("%.2f, %.2f, %.2f\n", x, y, z))
        file:flush()
        file:close()
    end
    return true
end

local function recordFailedTpForResource(model_id, x, y, z)
    if not x or not y or not z then return end
    local res = resources[model_id] or getActiveRes()
    if not res then return end
    if res.cleaner_enabled == false then return end

    local matched_key = nil
    for _, pt in ipairs(res.coords) do
        if math.abs(pt.x - x) < DEDUP_RADIUS and math.abs(pt.y - y) < DEDUP_RADIUS and math.abs(pt.z - z) < DEDUP_RADIUS then
            matched_key = pt.key
            break
        end
    end
    local k = matched_key or makeKey(x, y, z)
    local cnt = (res.tp_fails[k] or 0) + 1
    res.tp_fails[k] = cnt
    if cnt >= CLEANER_TP_LIMIT then
        removePointFromResourceAt(res, x, y, z)
    end
end

local function clearTpFailsForResource(model_id, x, y, z)
    if not x or not y or not z then return end
    local res = resources[model_id] or getActiveRes()
    if not res then return end
    res.tp_fails[makeKey(x, y, z)] = nil
    for _, pt in ipairs(res.coords) do
        if math.abs(pt.x - x) < DEDUP_RADIUS and math.abs(pt.y - y) < DEDUP_RADIUS and math.abs(pt.z - z) < DEDUP_RADIUS then
            res.tp_fails[pt.key] = nil
        end
    end
end

local function loadIgnoreFile()
    local f = io.open(IGNORE_PATH, "r")
    if not f then return end
    for line in f:lines() do
        local x, y, z = line:match("([%-%.%d]+),%s*([%-%.%d]+),%s*([%-%.%d]+)")
        if x and y and z then
            ignored_coords[makeKey(tonumber(x), tonumber(y), tonumber(z))] = true
        end
    end
    f:close()
end

local function loadResourceCoords(res, source_path)
    res.coords = {}
    res.seen_map = {}
    local path = source_path or res.file
    if not path then return end
    local f = io.open(path, "r")
    if not f then return end
    for line in f:lines() do
        local x, y, z = line:match("([%-%.%d]+),%s*([%-%.%d]+),%s*([%-%.%d]+)")
        if x and y and z then
            local nx, ny, nz = tonumber(x), tonumber(y), tonumber(z)
            local key = makeKey(nx, ny, nz)
            if not res.seen_map[key] and not isIgnored(nx, ny, nz) then
                local dup = false
                for i = 1, #res.coords do
                    local pt = res.coords[i]
                    if math.abs(pt.x - nx) < DEDUP_RADIUS and math.abs(pt.y - ny) < DEDUP_RADIUS and math.abs(pt.z - nz) < DEDUP_RADIUS then
                        dup = true
                        break
                    end
                end
                if not dup then
                    res.seen_map[key] = true
                    table.insert(res.coords, { x = nx, y = ny, z = nz, key = key })
                end
            end
        end
    end
    f:close()
end

local function saveExtraResourcesIndex()
    ensureConfigDir()
    local f = io.open(EXTRA_RES_INDEX_PATH, "w")
    if not f then return end
    for _, mid in ipairs(res_order) do
        local r = resources[mid]
        if r then
            f:write(string.format("%d|%s|%d|%d|%d|%d\n",
                r.id,
                r.name,
                r.pickup_cd or PICKUP_COOLDOWN,
                r.empty_cd or EMPTY_RECHECK_COOLDOWN,
                r.auto_seen and 1 or 0,
                (r.cleaner_enabled ~= false) and 1 or 0))
        end
    end
    f:flush()
    f:close()
end

local function ensureResource(model_id, name, pcd, ecd, auto_seen, cleaner_en, silent)
    local mid = tonumber(model_id)
    if not mid or mid <= 0 then return nil end
    mid = math.floor(mid)
    local clean_name = (name and name:match("^%s*(.-)%s*$") ~= "") and name:match("^%s*(.-)%s*$")
        or (mid == DEFAULT_SNOWBALL_ID and "Снежки" or ("Ресурс " .. mid))
    local file_path = getResourceFilePath(mid, clean_name)

    if not resources[mid] then
        resources[mid] = {
            id = mid,
            name = clean_name,
            file = file_path,
            coords = {},
            seen_map = {},
            pickup_cd = tonumber(pcd) or PICKUP_COOLDOWN,
            empty_cd = tonumber(ecd) or EMPTY_RECHECK_COOLDOWN,
            auto_seen = (auto_seen == true),
            cleaner_enabled = (cleaner_en ~= false),
            pickup_times = {},
            check_times = {},
            empty_streaks = {},
            tp_fails = {}
        }
        table.insert(res_order, mid)
        loadResourceCoords(resources[mid], nil)
        if mid == DEFAULT_SNOWBALL_ID and #resources[mid].coords == 0 and doesFileExist(LEGACY_COORDS_FILE) then
            loadResourceCoords(resources[mid], LEGACY_COORDS_FILE)
            rewriteResourceCoordsFile(resources[mid])
        end
        ensureConfigDir()
        if not doesFileExist(file_path) then
            local wf = io.open(file_path, "w")
            if wf then wf:close() end
        end
        saveExtraResourcesIndex()
    else
        resources[mid].name = clean_name
        resources[mid].file = file_path
        if pcd then resources[mid].pickup_cd = tonumber(pcd) end
        if ecd then resources[mid].empty_cd = tonumber(ecd) end
        if auto_seen ~= nil then resources[mid].auto_seen = (auto_seen == true) end
        if cleaner_en ~= nil then resources[mid].cleaner_enabled = (cleaner_en ~= false) end
        saveExtraResourcesIndex()
    end

    return resources[mid]
end

local function renameAndRetargetResource(old_mid, new_name, new_mid)
    local r = resources[old_mid]
    if not r then return false end
    local target_mid = math.floor(tonumber(new_mid) or old_mid)
    if target_mid <= 0 then return false end
    local clean_name = (new_name and new_name:match("^%s*(.-)%s*$") ~= "") and new_name:match("^%s*(.-)%s*$") or r.name
    local new_file = getResourceFilePath(target_mid, clean_name)

    if target_mid ~= old_mid and resources[target_mid] then
        local dst = resources[target_mid]
        for _, pt in ipairs(r.coords) do
            addCoordToResource(dst, pt.x, pt.y, pt.z)
        end
        for k, v in pairs(r.pickup_times) do dst.pickup_times[k] = v end
        for k, v in pairs(r.check_times) do dst.check_times[k] = v end
        for k, v in pairs(r.empty_streaks) do dst.empty_streaks[k] = v end
        for idx, id_in_order in ipairs(res_order) do
            if id_in_order == old_mid then
                table.remove(res_order, idx)
                break
            end
        end
        resources[old_mid] = nil
        if active_res_id == old_mid then active_res_id = target_mid end
        current_tab = "RES_" .. tostring(target_mid)
    elseif target_mid ~= old_mid then
        r.id = target_mid
        r.name = clean_name
        r.file = new_file
        resources[target_mid] = r
        resources[old_mid] = nil
        for idx, id_in_order in ipairs(res_order) do
            if id_in_order == old_mid then
                res_order[idx] = target_mid
                break
            end
        end
        rewriteResourceCoordsFile(r)
        if active_res_id == old_mid then active_res_id = target_mid end
        current_tab = "RES_" .. tostring(target_mid)
    else
        r.name = clean_name
        r.file = new_file
        rewriteResourceCoordsFile(r)
    end

    saveExtraResourcesIndex()
    saveUIConfig()
    return true
end

local function deleteResourceTab(mid)
    local idx_found = nil
    for i, id_in_order in ipairs(res_order) do
        if id_in_order == mid then
            idx_found = i
            break
        end
    end
    if not idx_found then return end
    table.remove(res_order, idx_found)
    resources[mid] = nil
    if #res_order == 0 then
        ensureResource(DEFAULT_SNOWBALL_ID, "Снежки", PICKUP_COOLDOWN, EMPTY_RECHECK_COOLDOWN, false, true, true)
    end
    if active_res_id == mid then
        active_res_id = res_order[1] or DEFAULT_SNOWBALL_ID
    end
    if current_tab == "RES_" .. tostring(mid) then
        current_tab = "MAIN"
    end
    syncResourceUIControls()
    saveExtraResourcesIndex()
    saveUIConfig()
end

local function scanExistingResourceFiles()
    ensureConfigDir()
    local cmd = string.format('dir /b "%s\\res_*_coords.txt" 2>nul', CONFIG_DIR)
    local p = io.popen(cmd)
    if not p then return end
    for fname in p:lines() do
        local clean_fname = fname:match("^%s*(.-)%s*$")
        local mid_s, tag_part = clean_fname:match("^res_(%d+)_(.+)_coords%.txt$")
        local mid = tonumber(mid_s)
        if mid and mid > 0 and not resources[mid] then
            local human_name = tag_part and tag_part:gsub("_+", " "):match("^%s*(.-)%s*$") or ("Ресурс " .. mid)
            if human_name == "" then human_name = "Ресурс " .. mid end
            local r = ensureResource(mid, human_name, PICKUP_COOLDOWN, EMPTY_RECHECK_COOLDOWN, false, true, true)
            if r then
                r.file = CONFIG_DIR .. "\\" .. clean_fname
                loadResourceCoords(r, r.file)
            end
        end
    end
    p:close()
end

local function loadResourcesIndex()
    ensureConfigDir()
    resources = {}
    res_order = {}
    ensureResource(DEFAULT_SNOWBALL_ID, "Снежки", PICKUP_COOLDOWN, EMPTY_RECHECK_COOLDOWN, false, true, true)

    local f = io.open(EXTRA_RES_INDEX_PATH, "r")
    if f then
        for line in f:lines() do
            local clean_line = line:gsub("\r", "")
            local mid_s, rname, pcd_s, ecd_s, seen_s, cln_s = clean_line:match("^%s*(%d+)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)%s*$")
            local mid = tonumber(mid_s)
            if mid and mid > 0 then
                local r = ensureResource(
                    mid,
                    rname,
                    tonumber(pcd_s),
                    tonumber(ecd_s),
                    (seen_s == "1"),
                    (cln_s ~= "0"),
                    true
                )
                if r and doesFileExist(r.file) then
                    loadResourceCoords(r, r.file)
                end
            end
        end
        f:close()
    end

    scanExistingResourceFiles()
    saveExtraResourcesIndex()

    if not resources[active_res_id] then
        active_res_id = res_order[1] or DEFAULT_SNOWBALL_ID
    end
    syncResourceUIControls()
end

local function deletePointFromResource(res, idx)
    if not res or not res.coords[idx] then return end
    local pt = res.coords[idx]
    res.seen_map[pt.key] = nil
    res.pickup_times[pt.key] = nil
    res.check_times[pt.key] = nil
    res.empty_streaks[pt.key] = nil
    res.tp_fails[pt.key] = nil
    table.remove(res.coords, idx)
    rewriteResourceCoordsFile(res)
    dirty_timers = true
end

local function findKeyInTable(tbl, x, y, z)
    local key = makeKey(x, y, z)
    if tbl[key] ~= nil then return key end
    for k, _ in pairs(tbl) do
        local kx, ky, kz = k:match("([%-%.%d]+)_([%-%.%d]+)_([%-%.%d]+)")
        if kx and ky and kz and math.abs(tonumber(kx) - x) < DEDUP_RADIUS and math.abs(tonumber(ky) - y) < DEDUP_RADIUS and math.abs(tonumber(kz) - z) < DEDUP_RADIUS then
            return k
        end
    end
    return nil
end

local function findValueInTable(tbl, x, y, z)
    local k = findKeyInTable(tbl, x, y, z)
    return k and tbl[k] or nil
end

local function findTimeInTable(tbl, x, y, z)
    return findValueInTable(tbl, x, y, z) or 0
end

function markPointChecked(res, x, y, z, now_ts)
    if not res then return end
    local key = makeKey(x, y, z)
    local matched_key = findKeyInTable(res.check_times, x, y, z) or key
    if matched_key ~= key then
        res.check_times[matched_key] = nil
        res.empty_streaks[matched_key] = nil
    end
    res.check_times[key] = now_ts
    res.empty_streaks[key] = (res.empty_streaks[key] or 0) + 1
    dirty_timers = true
end

function trackRespawnTimer(res, x, y, z)
    if not res then return end
    clearTpFailsForResource(res.id, x, y, z)
    local key = makeKey(x, y, z)
    local now = os.time()
    local matched_key = findKeyInTable(res.pickup_times, x, y, z) or key
    local prev = res.pickup_times[matched_key]

    if prev and mode == "FARM" and prev >= last_farm_start_ts then
        local diff = now - prev
        if diff >= 60 and diff <= MAX_VALID_RESPAWN_SEC then
            addRespawnSample(diff)
            local mins = math.floor(diff / 60)
            local secs = diff % 60
            local str_time = string.format("%d мин %d сек (%d с)", mins, secs, diff)
            if respawn_chat_notify.v then
                chatMsg(string.format("{00FFFF}[Farm Helper] {FFFFFF}Респавн [%s]: {FFFF00}%s", res.name, str_time))
            end
            ensureConfigDir()
            local log = io.open(RESPAWN_LOG_PATH, "a")
            if log then
                log:write(string.format("[%s] [%s] %.2f, %.2f, %.2f -> %s\n", os.date("%H:%M:%S"), res.name, x, y, z, str_time))
                log:close()
            end
        end
    end

    if matched_key ~= key then
        res.pickup_times[matched_key] = nil
        res.check_times[matched_key] = nil
        res.empty_streaks[matched_key] = nil
    end
    res.pickup_times[key] = now
    res.check_times[key] = now
    res.empty_streaks[key] = 0
    dirty_timers = true
end

function isPointReady(res, x, y, z, now_ts)
    if not res or isIgnored(x, y, z) then return false, 0 end
    local p_cd = res.pickup_cd or PICKUP_COOLDOWN
    local e_cd = res.empty_cd or EMPTY_RECHECK_COOLDOWN
    local last_pickup = findTimeInTable(res.pickup_times, x, y, z)
    local last_check = findTimeInTable(res.check_times, x, y, z)
    local streak = findValueInTable(res.empty_streaks, x, y, z) or 0

    local rem_pickup = 0
    if last_pickup > 0 and p_cd > 0 then
        local elapsed_p = now_ts - last_pickup
        if elapsed_p < p_cd then
            rem_pickup = p_cd - elapsed_p
        end
    end

    local rem_check = 0
    if last_check > 0 and e_cd > 0 then
        local mult = (streak >= 4) and 2 or 1
        local effective_cd = e_cd * mult
        local elapsed_c = now_ts - last_check
        if elapsed_c < effective_cd then
            rem_check = effective_cd - elapsed_c
        end
    end

    local max_rem = math.max(rem_pickup, rem_check)
    if max_rem > 0 then
        return false, max_rem
    end
    return true, 0
end

function hasAnyReadyPoint(res, now_ts)
    if not res then return false, 0 end
    local min_remaining = math.huge
    for i = 1, #res.coords do
        local pt = res.coords[i]
        local ready, rem = isPointReady(res, pt.x, pt.y, pt.z, now_ts)
        if ready then
            return true, 0
        elseif rem < min_remaining then
            min_remaining = rem
        end
    end
    return false, (min_remaining == math.huge and 0 or min_remaining)
end

local function parseRGB(str, fallback)
    if not str then return fallback end
    local r, g, b = str:match("^%s*([%-%.%d]+)%s*,%s*([%-%.%d]+)%s*,%s*([%-%.%d]+)%s*$")
    r, g, b = tonumber(r), tonumber(g), tonumber(b)
    if r and g and b then
        return { r, g, b }
    end
    return fallback
end

function saveUIConfig()
    ensureConfigDir()
    local f = io.open(UI_CFG_PATH, "w")
    if not f then return end
    f:write(string.format("accent=%.4f,%.4f,%.4f\n", UI.accent.v[1], UI.accent.v[2], UI.accent.v[3]))
    f:write(string.format("panel_bg=%.4f,%.4f,%.4f\n", UI.panel_bg.v[1], UI.panel_bg.v[2], UI.panel_bg.v[3]))
    f:write(string.format("item_bg=%.4f,%.4f,%.4f\n", UI.item_bg.v[1], UI.item_bg.v[2], UI.item_bg.v[3]))
    f:write(string.format("text_col=%.4f,%.4f,%.4f\n", UI.text_col.v[1], UI.text_col.v[2], UI.text_col.v[3]))
    local combo_str = {}
    for _, vk in ipairs(UI.hotkey_combo) do
        table.insert(combo_str, tostring(vk))
    end
    f:write("hotkey_combo=" .. table.concat(combo_str, ",") .. "\n")
    f:write(string.format("active_res_id=%d\n", active_res_id))
    f:close()
end

function loadUIConfig()
    ensureConfigDir()
    local f = io.open(UI_CFG_PATH, "r")
    if not f then
        saveUIConfig()
        return
    end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k == "accent" then
            local c = parseRGB(v, { 0.58, 0.44, 0.96 })
            setImFloat3(UI.accent, c[1], c[2], c[3])
        elseif k == "panel_bg" then
            local c = parseRGB(v, { 0.06, 0.06, 0.09 })
            setImFloat3(UI.panel_bg, c[1], c[2], c[3])
        elseif k == "item_bg" then
            local c = parseRGB(v, { 0.11, 0.10, 0.17 })
            setImFloat3(UI.item_bg, c[1], c[2], c[3])
        elseif k == "text_col" then
            local c = parseRGB(v, { 0.95, 0.95, 0.99 })
            setImFloat3(UI.text_col, c[1], c[2], c[3])
        elseif k == "hotkey_combo" then
            local parsed = {}
            for tok in tostring(v):gmatch("[^,]+") do
                local n = tonumber(tok)
                if n and n >= 1 and n <= 254 then
                    table.insert(parsed, math.floor(n))
                end
            end
            if #parsed > 0 then
                UI.hotkey_combo = parsed
            end
        elseif k == "active_res_id" then
            local n = tonumber(v)
            if n and n > 0 then active_res_id = math.floor(n) end
        end
    end
    f:close()
end

local function applyVelocityStyle()
    imgui.SwitchContext()
    local style = imgui.GetStyle()
    local colors = style.Colors
    local col = imgui.Col

    local pulse = (math.sin(vh_anim_clock * 2.0) + 1.0) * 0.5
    local ar = clamp01(UI.accent.v[1] + pulse * 0.07)
    local ag = clamp01(UI.accent.v[2] + pulse * 0.05)
    local ab = clamp01(UI.accent.v[3] + pulse * 0.06)

    local pr, pg, pb = UI.panel_bg.v[1], UI.panel_bg.v[2], UI.panel_bg.v[3]
    local ir, ig, ib = UI.item_bg.v[1], UI.item_bg.v[2], UI.item_bg.v[3]
    local tr, tg, tb = UI.text_col.v[1], UI.text_col.v[2], UI.text_col.v[3]

    style.WindowPadding = imgui.ImVec2(12, 12)
    style.FramePadding = imgui.ImVec2(8, 5)
    style.ItemSpacing = imgui.ImVec2(8, 6)
    style.WindowRounding = 10.0
    style.ChildWindowRounding = 8.0
    style.FrameRounding = 5.0
    style.GrabRounding = 5.0
    style.ScrollbarSize = 10.0
    style.ScrollbarRounding = 8.0
    style.WindowTitleAlign = imgui.ImVec2(0.0, 0.5)

    colors[col.Text] = rgba(tr, tg, tb, 1.0)
    colors[col.TextDisabled] = rgba(tr * 0.55, tg * 0.55, tb * 0.65, 0.90)
    colors[col.WindowBg] = rgba(pr, pg, pb, 0.88)
    colors[col.ChildWindowBg] = rgba(clamp01(pr + 0.03), clamp01(pg + 0.025), clamp01(pb + 0.045), 0.72)
    colors[col.PopupBg] = rgba(clamp01(pr + 0.03), clamp01(pg + 0.025), clamp01(pb + 0.045), 0.95)
    colors[col.Border] = rgba(ar, ag, ab, 0.34 + pulse * 0.16)
    colors[col.FrameBg] = rgba(ir, ig, ib, 0.78)
    colors[col.FrameBgHovered] = rgba(clamp01(ir + ar * 0.16), clamp01(ig + ag * 0.14), clamp01(ib + ab * 0.22), 0.92)
    colors[col.FrameBgActive] = rgba(ar * 0.55, ag * 0.45, ab * 0.80, 0.95)
    colors[col.TitleBg] = rgba(clamp01(pr + 0.02), clamp01(pg + 0.015), clamp01(pb + 0.04), 0.92)
    colors[col.TitleBgActive] = rgba(clamp01(pr + ar * 0.24), clamp01(pg + ag * 0.18), clamp01(pb + ab * 0.36), 0.95)
    colors[col.Button] = rgba(clamp01(ir + ar * 0.10), clamp01(ig + ag * 0.08), clamp01(ib + ab * 0.16), 0.78)
    colors[col.ButtonHovered] = rgba(clamp01(ar * 0.45), clamp01(ag * 0.36), clamp01(ab * 0.72), 0.92)
    colors[col.ButtonActive] = rgba(ar * 0.75, ag * 0.62, ab * 0.98, 0.98)
    colors[col.CheckMark] = rgba(ar, ag, ab, 1.0)
    colors[col.SliderGrab] = rgba(ar * 0.72, ag * 0.60, ab * 0.95, 0.92)
    colors[col.SliderGrabActive] = rgba(ar, ag, ab, 1.0)
    colors[col.Header] = rgba(ar * 0.35, ag * 0.28, ab * 0.58, 0.68)
    colors[col.HeaderHovered] = rgba(ar * 0.55, ag * 0.44, ab * 0.78, 0.85)
    colors[col.HeaderActive] = rgba(ar * 0.75, ag * 0.62, ab * 0.96, 0.95)
    colors[col.ScrollbarBg] = rgba(clamp01(pr + 0.02), clamp01(pg + 0.02), clamp01(pb + 0.03), 0.25)
    colors[col.ScrollbarGrab] = rgba(ar, ag, ab, 0.38)
    colors[col.ScrollbarGrabHovered] = rgba(ar, ag, ab, 0.62)
    colors[col.ScrollbarGrabActive] = rgba(ar, ag, ab, 0.88)
end

local function drawInputPlaceholder(buf, hint)
    if buf.v == "" and not imgui.IsItemActive() and hint and hint ~= "" then
        local rmin = imgui.GetItemRectMin()
        local rmax = imgui.GetItemRectMax()
        local pad = imgui.GetStyle().FramePadding
        local pos = imgui.ImVec2(rmin.x + pad.x, rmin.y + pad.y)
        local dl = imgui.GetWindowDrawList()
        dl:PushClipRect(pos, imgui.ImVec2(math.max(pos.x, rmax.x - pad.x), rmax.y), true)
        dl:AddText(pos, u32(UI.text_col.v[1] * 0.5, UI.text_col.v[2] * 0.5, UI.text_col.v[3] * 0.6, 0.75), toRenderText(hint))
        dl:PopClipRect()
    end
end

local function drawNavPillButton(label, id_suffix, w, h, selected)
    local pos = imgui.GetCursorScreenPos()
    local dl = imgui.GetWindowDrawList()
    if selected then
        dl:AddRectFilled(
            imgui.ImVec2(pos.x, pos.y),
            imgui.ImVec2(pos.x + w, pos.y + h),
            u32(UI.accent.v[1] * 0.36, UI.accent.v[2] * 0.28, UI.accent.v[3] * 0.62, 0.55),
            6.0, 15
        )
        dl:AddRectFilled(
            imgui.ImVec2(pos.x, pos.y + 5),
            imgui.ImVec2(pos.x + 3, pos.y + h - 5),
            u32(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0),
            2.0, 15
        )
        imgui.PushStyleColor(imgui.Col.Button, rgba(UI.accent.v[1] * 0.38, UI.accent.v[2] * 0.30, UI.accent.v[3] * 0.65, 0.65))
        imgui.PushStyleColor(imgui.Col.ButtonHovered, rgba(UI.accent.v[1] * 0.52, UI.accent.v[2] * 0.42, UI.accent.v[3] * 0.82, 0.85))
    else
        imgui.PushStyleColor(imgui.Col.Button, rgba(0.11, 0.10, 0.16, 0.45))
        imgui.PushStyleColor(imgui.Col.ButtonHovered, rgba(UI.accent.v[1] * 0.25, UI.accent.v[2] * 0.20, UI.accent.v[3] * 0.42, 0.65))
    end
    local clicked = imgui.Button(label .. "##" .. id_suffix, imgui.ImVec2(w, h))
    imgui.PopStyleColor(2)
    return clicked
end

function formatDuration(sec)
    sec = math.max(0, math.floor(sec))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    return string.format("%02dч %02dм %02dс", h, m, s)
end

function recalcAutoCooldown(silent)
    if #respawn_samples == 0 then
        estimated_respawn_sec = 0
        return
    end
    local sorted = {}
    for i = 1, #respawn_samples do sorted[i] = respawn_samples[i] end
    table.sort(sorted)
    local idx = math.max(1, math.floor(#sorted * 0.25 + 0.5))
    estimated_respawn_sec = sorted[idx]

    if auto_cd_enabled.v and #sorted >= 3 then
        local new_pickup_cd = math.max(180, math.min(1800, estimated_respawn_sec - 15))
        local new_empty_cd = math.max(90, math.min(300, math.floor(new_pickup_cd * 0.25)))
        if math.abs(new_pickup_cd - PICKUP_COOLDOWN) >= 15 then
            PICKUP_COOLDOWN = new_pickup_cd
            EMPTY_RECHECK_COOLDOWN = new_empty_cd
            local act = getActiveRes()
            if act then
                act.pickup_cd = new_pickup_cd
                act.empty_cd = new_empty_cd
            end
            syncResourceUIControls(act)
            dirty_timers = true
        end
    end
end

function addRespawnSample(diff)
    if diff < 60 or diff > MAX_VALID_RESPAWN_SEC then return end
    table.insert(respawn_samples, diff)
    while #respawn_samples > 30 do table.remove(respawn_samples, 1) end
    recalcAutoCooldown(false)
end

local function registerCollectedObject(model_id, x, y, z, now_clock)
    local res = resources[model_id] or getActiveRes()
    if res then
        addCoordToResource(res, x, y, z)
        trackRespawnTimer(res, x, y, z)
    end
    total_collected_all_time = total_collected_all_time + 1
    if mode == "FARM" then
        lap_collected = lap_collected + 1
        session_collected = session_collected + 1
    end
    active_tp = nil
    force_sync_pos = nil
    current_farm_pt = nil
    current_wait_needed = 0
    step_timer = now_clock
    dirty_timers = true
end

local function collectNearbyObjectsOfModel(model_id, cx, cy, cz, now_clock)
    local res = resources[model_id]
    if not res then return end
    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) and getObjectModel(obj) == model_id then
            local ok, ox, oy, oz = getObjectCoordinates(obj)
            if ok and not isIgnored(ox, oy, oz) then
                local d = getDistanceBetweenCoords3d(cx, cy, cz, ox, oy, oz)
                if d > 0.01 and d <= NEARBY_PICKUP_RADIUS then
                    addCoordToResource(res, ox, oy, oz)
                    trackRespawnTimer(res, ox, oy, oz)
                end
            end
        end
    end
end

local function handleChatResourcePickup(clean_text, now_clock)
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local matched_res = nil
    for _, mid in ipairs(res_order) do
        local r = resources[mid]
        if r and r.name ~= "" and clean_text:lower():find(r.name:lower(), 1, true) then
            matched_res = r
            break
        end
    end

    local best_obj, best_d = nil, 14.0
    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) then
            local mid = getObjectModel(obj)
            if (matched_res and mid == matched_res.id) or (not matched_res and resources[mid]) then
                local ok, ox, oy, oz = getObjectCoordinates(obj)
                if ok then
                    local d = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                    if d < best_d then
                        best_d = d
                        best_obj = { model = mid, x = ox, y = oy, z = oz }
                    end
                end
            end
        end
    end

    if best_obj then
        registerCollectedObject(best_obj.model, best_obj.x, best_obj.y, best_obj.z, now_clock)
        collectNearbyObjectsOfModel(best_obj.model, best_obj.x, best_obj.y, best_obj.z, now_clock)
    elseif matched_res and current_farm_pt and (now_clock - current_farm_pt.time) <= 4.0 then
        registerCollectedObject(matched_res.id, current_farm_pt.x, current_farm_pt.y, current_farm_pt.z, now_clock)
    else
        local act = matched_res or getActiveRes()
        if act then
            registerCollectedObject(act.id, px, py, pz, now_clock)
        end
    end
end

function refreshStreamObjects()
    cached_targets = {}
    local act = getActiveRes()
    local target_mid = act and act.id or DEFAULT_SNOWBALL_ID
    local need_objs = (mode ~= "OFF") or wh_enabled or id_render_enabled or (act and act.auto_seen == true)
    if not need_objs then return end

    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local now_clock = os.clock()
    local current_seen_keys = {}

    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) then
            local mid = getObjectModel(obj)
            local ok, ox, oy, oz = getObjectCoordinates(obj)
            if ok and mid > 0 then
                local dist_to_me = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                if dist_to_me >= 1.35 and not isIgnored(ox, oy, oz) then
                    local key = string.format("%d_%.0f_%.0f_%.0f", mid, ox, oy, oz)
                    current_seen_keys[key] = true
                    tracked_world_objs[key] = { model = mid, x = ox, y = oy, z = oz, last_seen = now_clock }

                    local r_obj = resources[mid]
                    if r_obj and r_obj.auto_seen then
                        addCoordToResource(r_obj, ox, oy, oz)
                    end

                    if mid == target_mid then
                        table.insert(cached_targets, {
                            x = ox, y = oy, z = oz,
                            key = makeKey(ox, oy, oz),
                            model = mid
                        })
                    end
                end
            end
        end
    end

    for key, tr in pairs(tracked_world_objs) do
        if not current_seen_keys[key] and (now_clock - tr.last_seen) >= 2.0 then
            tracked_world_objs[key] = nil
        end
    end
end

function getActiveOtherScriptsCount()
    local self_scr = thisScript()
    local list = script.list()
    local cnt = 0
    for i = 1, #list do
        local s = list[i]
        if s ~= self_scr and s.path then cnt = cnt + 1 end
    end
    return cnt
end

local function drawPointsTableForResource(res, now_ts, list_height)
    if not res then return end
    local query = search_buf.v:lower()
    local display_rows = {}
    for i = 1, #res.coords do
        local pt = res.coords[i]
        if not isIgnored(pt.x, pt.y, pt.z) then
            local ready, rem = isPointReady(res, pt.x, pt.y, pt.z, now_ts)
            if not only_ready_filter.v or ready then
                local coord_str = string.format("%.1f, %.1f, %.1f", pt.x, pt.y, pt.z)
                if query == "" or coord_str:lower():find(query, 1, true) then
                    table.insert(display_rows, { idx = i, pt = pt, coord_str = coord_str, ready = ready, rem = rem })
                end
            end
        end
    end

    imgui.BeginChild("##PtsList_" .. res.id, imgui.ImVec2(0, list_height or 0), true)
    imgui.Columns(5, "ResCols_" .. res.id, true)
    imgui.SetColumnWidth(0, 42)
    imgui.SetColumnWidth(1, 175)
    imgui.SetColumnWidth(2, 150)
    imgui.SetColumnWidth(3, 235)
    imgui.SetColumnWidth(4, 110)

    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "№"); imgui.NextColumn()
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "Координаты"); imgui.NextColumn()
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "Ласт подбор"); imgui.NextColumn()
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "Статус / КД"); imgui.NextColumn()
    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "Действие"); imgui.NextColumn()
    imgui.Separator()

    local clipper = imgui.ImGuiListClipper(#display_rows)
    while clipper:Step() do
        for row_i = clipper.DisplayStart + 1, clipper.DisplayEnd do
            local item = display_rows[row_i]
            local pt = item.pt
            local last_p = findTimeInTable(res.pickup_times, pt.x, pt.y, pt.z)
            local last_c = findTimeInTable(res.check_times, pt.x, pt.y, pt.z)
            local streak = findValueInTable(res.empty_streaks, pt.x, pt.y, pt.z) or 0

            imgui.Text(tostring(item.idx)); imgui.NextColumn()
            imgui.Text(item.coord_str); imgui.NextColumn()
            if last_p > 0 then
                imgui.Text(string.format("%s (%dм)", os.date("%H:%M:%S", last_p), math.floor((now_ts - last_p) / 60)))
            else
                imgui.TextDisabled("Нет данных")
            end
            imgui.NextColumn()

            if item.ready then
                imgui.TextColored(rgba(0.28, 0.94, 0.48, 1.0), streak > 0 and string.format("ГОТОВО (пусто x%d)", streak) or "ГОТОВО")
            else
                local m = math.floor(item.rem / 60)
                local s = item.rem % 60
                imgui.TextColored(last_c > last_p and rgba(1.0, 0.76, 0.25, 1.0) or rgba(0.75, 0.76, 0.85, 1.0),
                    string.format("%02d:%02d", m, s))
            end
            imgui.NextColumn()

            if imgui.SmallButton("ТП##tp_" .. res.id .. "_" .. item.idx) then
                markPointChecked(res, pt.x, pt.y, pt.z, now_ts)
                moveCharacter(pt.x, pt.y, pt.z + 1.0)
                freezeCharPosition(PLAYER_PED, false)
                setCharCollision(PLAYER_PED, true)
                force_sync_pos = nil
            end
            imgui.SameLine()
            if imgui.SmallButton("X##del_" .. res.id .. "_" .. item.idx) then
                deletePointFromResource(res, item.idx)
                break
            end
            imgui.NextColumn()
        end
    end
    imgui.Columns(1)
    imgui.EndChild()
end

local function drawLeftNav()
    local nav_pos = imgui.GetCursorScreenPos()
    local dl = imgui.GetWindowDrawList()
    imgui.BeginChild("##LeftNav", imgui.ImVec2(202, 588), true)

    imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "FARM HELPER")
    imgui.TextDisabled(string.format("v%s  |  %s", SCRIPT_VERSION, tostring(mode)))
    imgui.Separator()

    local base_tabs = {
        { id = "MAIN", label = "Главная" },
        { id = "RES_MANAGE", label = "Менеджер ресов" },
        { id = "UI_COLORS", label = "Темы и бинды" }
    }

    for _, item in ipairs(base_tabs) do
        if drawNavPillButton(item.label, "nav_" .. item.id, 182, 34, current_tab == item.id) then
            current_tab = item.id
        end
    end

    imgui.Spacing()
    imgui.TextDisabled("РЕСУРСЫ")
    imgui.Separator()

    for _, mid in ipairs(res_order) do
        local r = resources[mid]
        if r then
            local tid = "RES_" .. tostring(mid)
            local marker = (mid == active_res_id) and "* " or ""
            local btn_txt = string.format("%s%s [%d]", marker, r.name, #r.coords)
            if drawNavPillButton(btn_txt, "navres_" .. mid, 182, 30, current_tab == tid) then
                current_tab = tid
                active_res_id = mid
                edit_res_id = nil
                syncResourceUIControls(r)
                saveUIConfig()
            end
        end
    end

    imgui.SetCursorPosY(522)
    imgui.Separator()
    local act = getActiveRes()
    imgui.TextDisabled("Актив: " .. (act and act.name or "-"))
    imgui.TextDisabled("Профилей: " .. tostring(#res_order))

    imgui.EndChild()
end

function imgui.OnDrawFrame()
    if not win_state.v then return end
    vh_anim_clock = vh_anim_clock + 0.016
    applyVelocityStyle()

    local sw, sh = getScreenResolution()
    imgui.SetNextWindowPos(imgui.ImVec2(sw * 0.5, sh * 0.5), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
    imgui.SetNextWindowSize(imgui.ImVec2(972, 654), imgui.Cond.FirstUseEver)

    if imgui.Begin("Farm Helper", nil, imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse) then
        local pushed = beginCyrFont()
        drawLeftNav()
        imgui.SameLine()

        imgui.BeginChild("##RightPanel", imgui.ImVec2(734, 588), true)
        local now_ts = os.time()
        local act = getActiveRes()

        if current_tab == "MAIN" then
            local ready_count = 0
            if act then
                for i = 1, #act.coords do
                    local r, _ = isPointReady(act, act.coords[i].x, act.coords[i].y, act.coords[i].z, now_ts)
                    if r then ready_count = ready_count + 1 end
                end
            end

            imgui.BeginChild("StatsCard", imgui.ImVec2(0, 74), true)
            local per_hour = total_farm_seconds > 0 and (total_collected_all_time / (total_farm_seconds / 3600.0)) or 0.0
            imgui.TextColored(rgba(0.68, 0.54, 1.0, 1.0), "СТАТИСТИКА ЗА ВСЁ ВРЕМЯ")
            imgui.SameLine()
            imgui.Text(string.format("| %d шт. | %s | %.1f шт./ч",
                total_collected_all_time, formatDuration(total_farm_seconds), per_hour))

            imgui.TextColored(rgba(0.32, 0.94, 0.62, 1.0), "ТЕКУЩАЯ СЕССИЯ")
            imgui.SameLine()
            local sess_hour = session_farm_seconds > 10 and (session_collected / (session_farm_seconds / 3600.0)) or 0.0
            imgui.Text(string.format("| %d шт. | %s | %.1f шт./ч",
                session_collected, formatDuration(session_farm_seconds), sess_hour))
            imgui.SameLine(595)
            if imgui.SmallButton("Сброс статы") then
                total_collected_all_time = 0
                total_farm_seconds = 0
                session_collected = 0
                session_farm_seconds = 0
                saveTimersToFile()
            end
            imgui.EndChild()

            imgui.BeginChild("ControlCard", imgui.ImVec2(0, 186), true)
            imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "УПРАВЛЕНИЕ И РЕСУРС")
            for _, mid in ipairs(res_order) do
                local r = resources[mid]
                if r then
                    imgui.SameLine()
                    local sel = (mid == active_res_id)
                    if sel then imgui.PushStyleColor(imgui.Col.Button, rgba(UI.accent.v[1] * 0.65, UI.accent.v[2] * 0.52, UI.accent.v[3] * 0.92, 0.92)) end
                    if imgui.SmallButton(r.name .. "##pickmain_" .. mid) then
                        active_res_id = mid
                        farm_index = 1
                        syncResourceUIControls(r)
                        saveUIConfig()
                    end
                    if sel then imgui.PopStyleColor(1) end
                end
            end

            local resp_info = estimated_respawn_sec > 0
                and string.format("~%dм %02dс (%d зам.)", math.floor(estimated_respawn_sec / 60), estimated_respawn_sec % 60, #respawn_samples)
                or string.format("калибровка (%d/3)", #respawn_samples)

            imgui.TextDisabled(string.format("[%s  ID:%d]  Точек: %d  |  Готово: %d  |  КД: %dм/%dм  |  Респавн: %s",
                act and act.name or "-", act and act.id or 0, act and #act.coords or 0, ready_count,
                math.floor((act and act.pickup_cd or PICKUP_COOLDOWN) / 60),
                math.floor((act and act.empty_cd or EMPTY_RECHECK_COOLDOWN) / 60),
                resp_info))

            if imgui.Button(wh_enabled and "WH: ВКЛ" or "WH: ВЫКЛ", imgui.ImVec2(84, 26)) then
                wh_enabled = not wh_enabled
                saveTimersToFile()
            end
            imgui.SameLine()
            if imgui.Button(id_render_enabled and "ID: ВКЛ" or "ID: ВЫКЛ", imgui.ImVec2(84, 26)) then
                id_render_enabled = not id_render_enabled
            end
            imgui.SameLine()
            if imgui.Button(mode == "SCAN" and "Стоп SCAN" or "Старт SCAN", imgui.ImVec2(102, 26)) then
                setMode(mode == "SCAN" and "OFF" or "SCAN")
            end
            imgui.SameLine()
            if imgui.Button(mode == "FARM" and "Стоп FARM" or "Старт FARM", imgui.ImVec2(102, 26)) then
                if mode == "FARM" then
                    setMode("OFF")
                elseif act and #act.coords > 0 then
                    setMode("FARM")
                end
            end
            imgui.SameLine()

            local scripts_off = (#unloaded_scripts > 0)
            if scripts_off then
                if imgui.Button(string.format("Вернуть (%d)", #unloaded_scripts), imgui.ImVec2(118, 26)) then
                    reloadOtherScripts()
                end
            else
                local active_cnt = getActiveOtherScriptsCount()
                if imgui.Button(string.format("Выгрузить (%d)", active_cnt), imgui.ImVec2(126, 26)) then
                    unloadOtherScripts()
                end
            end

            if imgui.Checkbox("Только готовые", only_ready_filter) then saveTimersToFile() end
            imgui.SameLine()
            if imgui.Checkbox("Запись при виде##res_seen", res_auto_seen_bool) and act then
                act.auto_seen = res_auto_seen_bool.v
                saveExtraResourcesIndex()
            end
            imgui.SameLine()
            if imgui.Checkbox("Чистилка (20 ТП)##res_cln", res_cleaner_bool) and act then
                act.cleaner_enabled = res_cleaner_bool.v
                saveExtraResourcesIndex()
            end
            imgui.SameLine()
            if imgui.Checkbox("Авто-КД", auto_cd_enabled) then
                if auto_cd_enabled.v then recalcAutoCooldown(false) end
                saveTimersToFile()
            end
            imgui.SameLine()
            if imgui.Checkbox("Чат", respawn_chat_notify) then saveTimersToFile() end

            imgui.PushItemWidth(135)
            if imgui.SliderInt("КД сбора (м)##sl_pcd", pickup_cd_slider, 1, 60) and act then
                auto_cd_enabled.v = false
                act.pickup_cd = pickup_cd_slider.v * 60
                PICKUP_COOLDOWN = act.pickup_cd
                saveExtraResourcesIndex()
                dirty_timers = true
            end
            imgui.PopItemWidth()
            imgui.SameLine()
            imgui.PushItemWidth(135)
            if imgui.SliderInt("КД пусто (м)##sl_ecd", empty_cd_slider, 0, 30) and act then
                auto_cd_enabled.v = false
                act.empty_cd = empty_cd_slider.v * 60
                EMPTY_RECHECK_COOLDOWN = act.empty_cd
                saveExtraResourcesIndex()
                dirty_timers = true
            end
            imgui.PopItemWidth()
            imgui.SameLine()
            imgui.PushItemWidth(115)
            if imgui.SliderFloat("Прогруз (с)##sl_dly", farm_delay, 0.35, 1.20, "%.2f") then
                dirty_timers = true
            end
            imgui.PopItemWidth()

            imgui.PushItemWidth(185)
            imgui.InputText("##search_pts", search_buf)
            drawInputPlaceholder(search_buf, "Поиск по X / Y...")
            imgui.PopItemWidth()
            imgui.SameLine()
            if imgui.Button("Сброс калибровки", imgui.ImVec2(148, 24)) then
                respawn_samples = {}
                estimated_respawn_sec = 0
                auto_cd_enabled.v = true
                PICKUP_COOLDOWN = 600
                EMPTY_RECHECK_COOLDOWN = 180
                syncResourceUIControls(act)
                saveTimersToFile()
            end
            imgui.SameLine()
            if imgui.Button("Сброс КД реса", imgui.ImVec2(142, 24)) and act then
                act.pickup_times = {}
                act.check_times = {}
                act.empty_streaks = {}
                act.tp_fails = {}
                farm_index = 1
                saveTimersToFile()
            end
            imgui.EndChild()

            drawPointsTableForResource(act, now_ts, 0)

        elseif current_tab == "RES_MANAGE" then
            imgui.BeginChild("ResCreateCard", imgui.ImVec2(0, 142), true)
            imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "НОВЫЙ РЕСУРС И ЗАХВАТ ОБЪЕКТА")
            imgui.Separator()

            imgui.PushItemWidth(115)
            imgui.InputText("##resid", res_id_buf)
            drawInputPlaceholder(res_id_buf, "ID модели")
            imgui.PopItemWidth()
            imgui.SameLine()
            imgui.PushItemWidth(185)
            imgui.InputText("##resname", res_name_buf)
            drawInputPlaceholder(res_name_buf, "Название ресурса")
            imgui.PopItemWidth()
            imgui.SameLine()
            imgui.PushItemWidth(92)
            imgui.InputText("##pcd", res_pcd_buf)
            drawInputPlaceholder(res_pcd_buf, "КД сб (м)")
            imgui.PopItemWidth()
            imgui.SameLine()
            imgui.PushItemWidth(92)
            imgui.InputText("##ecd", res_ecd_buf)
            drawInputPlaceholder(res_ecd_buf, "КД пуст (м)")
            imgui.PopItemWidth()

            if imgui.Button("Создать вкладку ресурса", imgui.ImVec2(205, 28)) then
                local mid = tonumber(res_id_buf.v)
                if mid and mid > 0 then
                    local pcd = tonumber(res_pcd_buf.v) and (tonumber(res_pcd_buf.v) * 60) or PICKUP_COOLDOWN
                    local ecd = tonumber(res_ecd_buf.v) and (tonumber(res_ecd_buf.v) * 60) or EMPTY_RECHECK_COOLDOWN
                    local created = ensureResource(mid, res_name_buf.v, pcd, ecd, false, true, false)
                    active_res_id = math.floor(mid)
                    current_tab = "RES_" .. tostring(active_res_id)
                    syncResourceUIControls(created)
                    res_id_buf.v = ""
                    res_name_buf.v = ""
                    res_pcd_buf.v = ""
                    res_ecd_buf.v = ""
                    saveUIConfig()
                end
            end
            imgui.SameLine()
            if imgui.Button("Захватить ближайший объект", imgui.ImVec2(235, 28)) then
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
                                best_d = d
                                best_obj = { id = getObjectModel(o), x = ox, y = oy, z = oz }
                            end
                        end
                    end
                end
                if best_obj then
                    local lbl = (res_name_buf.v ~= "" and res_name_buf.v) or ("Ресурс_" .. best_obj.id)
                    local r = ensureResource(best_obj.id, lbl, PICKUP_COOLDOWN, EMPTY_RECHECK_COOLDOWN, false, true, false)
                    if r then
                        addCoordToResource(r, best_obj.x, best_obj.y, best_obj.z)
                        active_res_id = best_obj.id
                        current_tab = "RES_" .. tostring(best_obj.id)
                        syncResourceUIControls(r)
                        saveUIConfig()
                    end
                end
            end
            imgui.SameLine()
            if imgui.Button(id_render_enabled and "Рендер ID: ВКЛ" or "Рендер ID: ВЫКЛ", imgui.ImVec2(145, 28)) then
                id_render_enabled = not id_render_enabled
            end
            imgui.EndChild()

            imgui.BeginChild("ResListCard", imgui.ImVec2(0, 0), true)
            imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "ЗАРЕГИСТРИРОВАННЫЕ РЕСУРСЫ (" .. #res_order .. ")")
            imgui.Separator()

            for idx, mid in ipairs(res_order) do
                local r = resources[mid]
                if r then
                    imgui.Text(string.format("#%d  |  %s  (ID: %d)  |  Точек: %d", idx, r.name, r.id, #r.coords))
                    imgui.SameLine()
                    if imgui.SmallButton("Вкладка##openres" .. mid) then
                        current_tab = "RES_" .. tostring(mid)
                        active_res_id = mid
                        edit_res_id = nil
                        syncResourceUIControls(r)
                        saveUIConfig()
                    end
                    imgui.SameLine()
                    if imgui.SmallButton("На главную##mainres" .. mid) then
                        active_res_id = mid
                        current_tab = "MAIN"
                        syncResourceUIControls(r)
                        saveUIConfig()
                    end
                    imgui.SameLine()
                    if imgui.SmallButton("Удалить##delres" .. mid) then
                        deleteResourceTab(mid)
                        break
                    end
                end
            end
            imgui.EndChild()

        elseif current_tab == "UI_COLORS" then
            imgui.BeginChild("BindUpdateCard", imgui.ImVec2(0, 118), true)
            imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), string.format("FARM HELPER v%s  |  БИНАРНЫЙ КОНТРОЛЬ И ОБНОВЛЕНИЯ", SCRIPT_VERSION))
            imgui.Separator()

            imgui.Text("Хоткей меню: " .. FN_getComboLabel(UI.hotkey_combo))
            imgui.SameLine()
            if imgui.Button(UI.waiting_key and "Нажми клавиши..." or "Задать хоткей", imgui.ImVec2(180, 26)) then
                UI.waiting_key = not UI.waiting_key
                UI.captured_keys = {}
            end
            imgui.SameLine()
            if imgui.Button("Проверить обнову", imgui.ImVec2(150, 26)) then
                checkGithubUpdate(false)
            end
            imgui.TextDisabled("Открытие/закрытие по хоткею или клавише ESC.")
            imgui.EndChild()

            imgui.BeginChild("ThemeCard", imgui.ImVec2(0, 0), true)
            imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0), "ЦВЕТА И ПРЕСЕТЫ В СТИЛЕ VELOCITYHELPER")
            imgui.Separator()

            imgui.PushItemWidth(250)
            local ch = false
            if imgui.ColorEdit3("Акцент", UI.accent) then ch = true end
            if imgui.ColorEdit3("Фон меню", UI.panel_bg) then ch = true end
            if imgui.ColorEdit3("Фон элементов", UI.item_bg) then ch = true end
            if imgui.ColorEdit3("Текст", UI.text_col) then ch = true end
            imgui.PopItemWidth()

            if ch then saveUIConfig() end

            imgui.Spacing()
            if imgui.Button("Velocity Violet", imgui.ImVec2(155, 28)) then
                setImFloat3(UI.accent, 0.58, 0.44, 0.96)
                setImFloat3(UI.panel_bg, 0.06, 0.06, 0.09)
                setImFloat3(UI.item_bg, 0.11, 0.10, 0.17)
                setImFloat3(UI.text_col, 0.95, 0.95, 0.99)
                saveUIConfig()
            end
            imgui.SameLine()
            if imgui.Button("Neon Pulse", imgui.ImVec2(155, 28)) then
                setImFloat3(UI.accent, 0.68, 0.34, 0.94)
                setImFloat3(UI.panel_bg, 0.05, 0.04, 0.11)
                setImFloat3(UI.item_bg, 0.15, 0.08, 0.26)
                setImFloat3(UI.text_col, 0.96, 0.94, 1.00)
                saveUIConfig()
            end
            imgui.SameLine()
            if imgui.Button("Crimson Glow", imgui.ImVec2(155, 28)) then
                setImFloat3(UI.accent, 0.92, 0.28, 0.28)
                setImFloat3(UI.panel_bg, 0.08, 0.04, 0.05)
                setImFloat3(UI.item_bg, 0.18, 0.07, 0.09)
                setImFloat3(UI.text_col, 0.98, 0.94, 0.95)
                saveUIConfig()
            end
            imgui.SameLine()
            if imgui.Button("Amber Gold", imgui.ImVec2(155, 28)) then
                setImFloat3(UI.accent, 0.92, 0.72, 0.22)
                setImFloat3(UI.panel_bg, 0.08, 0.06, 0.03)
                setImFloat3(UI.item_bg, 0.18, 0.14, 0.05)
                setImFloat3(UI.text_col, 0.99, 0.97, 0.92)
                saveUIConfig()
            end
            imgui.EndChild()

        elseif current_tab:match("^RES_(%d+)$") then
            local mid = tonumber(current_tab:match("^RES_(%d+)$"))
            local r = mid and resources[mid]
            if r then
                local ready_c = 0
                for i = 1, #r.coords do
                    local ok_r, _ = isPointReady(r, r.coords[i].x, r.coords[i].y, r.coords[i].z, now_ts)
                    if ok_r then ready_c = ready_c + 1 end
                end

                imgui.BeginChild("ResHeaderCard", imgui.ImVec2(0, 132), true)
                imgui.TextColored(rgba(UI.accent.v[1], UI.accent.v[2], UI.accent.v[3], 1.0),
                    string.format("%s  |  ID: %d  |  Точек: %d  |  Готово: %d", r.name, r.id, #r.coords, ready_c))
                imgui.TextDisabled("Файл: " .. tostring(r.file))

                if edit_res_id ~= mid then
                    if imgui.SmallButton("Ред. имя / ID##startedit_" .. mid) then
                        edit_res_id = mid
                        edit_name_buf.v = r.name
                        edit_id_buf.v = tostring(r.id)
                    end
                else
                    imgui.PushItemWidth(160)
                    imgui.InputText("##editname_" .. mid, edit_name_buf)
                    drawInputPlaceholder(edit_name_buf, "Имя ресурса")
                    imgui.PopItemWidth()
                    imgui.SameLine()
                    imgui.PushItemWidth(90)
                    imgui.InputText("##editid_" .. mid, edit_id_buf)
                    drawInputPlaceholder(edit_id_buf, "ID")
                    imgui.PopItemWidth()
                    imgui.SameLine()
                    if imgui.SmallButton("Сохранить##saveedit_" .. mid) then
                        if renameAndRetargetResource(mid, edit_name_buf.v, tonumber(edit_id_buf.v)) then
                            edit_res_id = nil
                        end
                    end
                    imgui.SameLine()
                    if imgui.SmallButton("Отмена##canceledit_" .. mid) then
                        edit_res_id = nil
                    end
                end
                imgui.SameLine()
                if imgui.SmallButton("Удалить вкладку##deltab_" .. mid) then
                    deleteResourceTab(mid)
                    edit_res_id = nil
                end

                if imgui.Checkbox("Запись при виде##tabseen_" .. mid, res_auto_seen_bool) then
                    r.auto_seen = res_auto_seen_bool.v
                    saveExtraResourcesIndex()
                end
                imgui.SameLine()
                if imgui.Checkbox("Чистилка (20 ТП)##tabcln_" .. mid, res_cleaner_bool) then
                    r.cleaner_enabled = res_cleaner_bool.v
                    saveExtraResourcesIndex()
                end

                if imgui.Button("Сделать активным##setact_" .. mid, imgui.ImVec2(175, 26)) then
                    active_res_id = mid
                    farm_index = 1
                    syncResourceUIControls(r)
                    saveUIConfig()
                end
                imgui.SameLine()
                if imgui.Button(mode == "FARM" and active_res_id == mid and "Стоп FARM##rmode_" .. mid or "Старт FARM##rmode_" .. mid, imgui.ImVec2(155, 26)) then
                    if mode == "FARM" and active_res_id == mid then
                        setMode("OFF")
                    else
                        active_res_id = mid
                        syncResourceUIControls(r)
                        saveUIConfig()
                        if #r.coords > 0 then
                            setMode("FARM")
                        end
                    end
                end
                imgui.SameLine()
                if imgui.Button("Записать объект##capobj_" .. mid, imgui.ImVec2(175, 26)) then
                    local px, py, pz = getCharCoordinates(PLAYER_PED)
                    local all_objs = getAllObjects()
                    local best_o, best_d = nil, 12.0
                    for i = 1, #all_objs do
                        local o = all_objs[i]
                        if doesObjectExist(o) and getObjectModel(o) == r.id then
                            local ok, ox, oy, oz = getObjectCoordinates(o)
                            if ok then
                                local d = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                                if d >= 1.35 and d < best_d and not isIgnored(ox, oy, oz) then
                                    best_d = d
                                    best_o = { x = ox, y = oy, z = oz }
                                end
                            end
                        end
                    end
                    if best_o then
                        addCoordToResource(r, best_o.x, best_o.y, best_o.z)
                    end
                end
                imgui.EndChild()

                drawPointsTableForResource(r, now_ts, 0)
            end
        end

        imgui.EndChild()
        endCyrFont(pushed)
        imgui.End()
    end

    if not win_state.v and dirty_timers then
        dirty_timers = false
        saveTimersToFile()
    end
end

function FN_getComboLabel(combo)
    if not combo or #combo == 0 then return "None" end
    local parts = {}
    for _, vk in ipairs(combo) do
        local name = vkeys.id_to_name(vk)
        if name and name ~= "" then
            table.insert(parts, name)
        else
            table.insert(parts, tostring(vk))
        end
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
    if (msg == 256 or msg == 257) and tonumber(wparam) == vkeys.VK_ESCAPE and win_state.v and not isPauseMenuActive() then
        consumeWindowMessage(true, false)
        if msg == 257 then
            win_state.v = false
            UI.waiting_key = false
            if dirty_timers then
                dirty_timers = false
                saveTimersToFile()
            end
        end
    end
end

local function drawAllItemIDsRender(px, py, pz)
    if not id_render_enabled then return end

    local all_objs = getAllObjects()
    for i = 1, #all_objs do
        local obj = all_objs[i]
        if doesObjectExist(obj) then
            local ok, ox, oy, oz = getObjectCoordinates(obj)
            if ok then
                local dist = getDistanceBetweenCoords3d(px, py, pz, ox, oy, oz)
                if dist >= 1.35 and dist < 85.0 and isPointOnScreen(ox, oy, oz, 0.0) then
                    local sx, sy = convert3DCoordsToScreen(ox, oy, oz)
                    local mid = getObjectModel(obj)
                    local r = resources[mid]
                    local tag = r and (" [" .. toRenderText(r.name) .. "]") or ""
                    renderFontDrawText(font, string.format("ID: %d%s | %.1fm", mid, tag, dist), sx, sy - 14, 0xFF00FFAA)
                end
            end
        end
    end

    for pid = 0, 4095 do
        local handle = sampGetPickupHandleBySampId(pid)
        if handle and handle ~= 0 and doesPickupExist(handle) then
            local px_o, py_o, pz_o = getPickupCoordinates(handle)
            local dist = getDistanceBetweenCoords3d(px, py, pz, px_o, py_o, pz_o)
            if dist >= 1.35 and dist < 85.0 and isPointOnScreen(px_o, py_o, pz_o, 0.0) then
                local sx, sy = convert3DCoordsToScreen(px_o, py_o, pz_o)
                renderFontDrawText(font, string.format("Pickup ID: %d | %.1fm", pid, dist), sx, sy + 2, 0xFFFFCC00)
            end
        end
    end
end

function sortFarmRoute(res)
    if not res or #res.coords < 2 then return end
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local unvisited = {}
    for i = 1, #res.coords do unvisited[i] = res.coords[i] end
    local sorted = {}
    local cur_x, cur_y, cur_z = px, py, pz
    while #unvisited > 0 do
        local best_idx, best_dist = 1, math.huge
        for i = 1, #unvisited do
            local pt = unvisited[i]
            local d = getDistanceBetweenCoords3d(cur_x, cur_y, cur_z, pt.x, pt.y, pt.z)
            if d < best_dist then best_dist = d; best_idx = i end
        end
        local chosen = table.remove(unvisited, best_idx)
        table.insert(sorted, chosen)
        cur_x, cur_y, cur_z = chosen.x, chosen.y, chosen.z
    end
    res.coords = sorted
end

function buildScanGrid()
    scan_grid = {}
    local step = 280
    local dir = 1
    for y = -2950, 2950, step do
        if dir == 1 then
            for x = -2950, 2950, step do
                if not isDeepOcean(x, y) then table.insert(scan_grid, { x = x, y = y }) end
            end
        else
            for x = 2950, -2950, -step do
                if not isDeepOcean(x, y) then table.insert(scan_grid, { x = x, y = y }) end
            end
        end
        dir = -dir
    end
end

function isDeepOcean(x, y)
    if x < -2650 and y > 1550 then return true end
    if y < -2450 and x < -1300 then return true end
    if y < -2750 and x > 2200 then return true end
    if y > 2750 and x > 900 then return true end
    return false
end

function setMode(new_mode)
    mode = new_mode
    active_tp = nil
    force_sync_pos = nil
    current_farm_pt = nil
    step_timer = 0
    current_wait_needed = 0
    did_jump_this_lap = false
    farm_tick_last = 0

    if new_mode == "OFF" then
        freezeCharPosition(PLAYER_PED, false)
        setCharCollision(PLAYER_PED, true)
        saveTimersToFile()
    elseif new_mode == "SCAN" then
        scan_index = 1
    elseif new_mode == "FARM" then
        local act = getActiveRes()
        sortFarmRoute(act)
        farm_index = 1
        last_farm_start_ts = os.time()
        lap_start_time = last_farm_start_ts
        lap_collected = 0
        session_collected = 0
        session_farm_seconds = 0
        farm_tick_last = last_farm_start_ts
        stats_save_timer = last_farm_start_ts
    end
end

function moveCharacter(x, y, z)
    setCharCollision(PLAYER_PED, false)
    freezeCharPosition(PLAYER_PED, true)
    setCharCoordinates(PLAYER_PED, x, y, z)
    force_sync_pos = { x = x, y = y, z = z }
end

function teleportToTarget(tx, ty, tz, key, model_id)
    active_tp = { x = tx, y = ty, z = tz, key = key, model = model_id, time = os.clock() }
    current_farm_pt = nil
    setCharCollision(PLAYER_PED, true)
    freezeCharPosition(PLAYER_PED, false)
    setCharCoordinates(PLAYER_PED, tx, ty, tz + 0.8)
    setCharVelocity(PLAYER_PED, 0.0, 0.0, -0.5)
    force_sync_pos = { x = tx, y = ty, z = tz + 0.5 }
end

function sampev.onSendPlayerSync(data)
    if force_sync_pos then
        data.position.x = force_sync_pos.x
        data.position.y = force_sync_pos.y
        data.position.z = force_sync_pos.z
    end
end

function loadTimersFromFile()
    local file = io.open(TIMERS_PATH, "r")
    if not file then return end
    for line in file:lines() do
        local chat_flag = line:match("^CHAT_TIMER=([01])")
        local auto_flag = line:match("^AUTO_CD=([01])")
        local wh_flag = line:match("^WH_ENABLED=([01])")
        local ready_flag = line:match("^ONLY_READY=([01])")
        local delay_val = line:match("^FARM_DELAY=([%d%.]+)")
        local p_cd_val = line:match("^PICKUP_CD=(%d+)")
        local e_cd_val = line:match("^EMPTY_CD=(%d+)")
        local tot_col = line:match("^TOTAL_COLLECTED=(%d+)")
        local tot_sec = line:match("^TOTAL_FARM_SEC=(%d+)")
        local samples_str = line:match("^RESP_SAMPLES=(.+)")

        if chat_flag then respawn_chat_notify.v = (chat_flag == "1")
        elseif auto_flag then auto_cd_enabled.v = (auto_flag == "1")
        elseif wh_flag then wh_enabled = (wh_flag == "1")
        elseif ready_flag then only_ready_filter.v = (ready_flag == "1")
        elseif delay_val then
            local d = tonumber(delay_val)
            if d and d >= 0.35 and d <= 1.20 then farm_delay.v = d end
        elseif p_cd_val then
            local p = tonumber(p_cd_val)
            if p and p >= 0 then PICKUP_COOLDOWN = p end
        elseif e_cd_val then
            local e = tonumber(e_cd_val)
            if e and e >= 0 then EMPTY_RECHECK_COOLDOWN = e end
        elseif tot_col then total_collected_all_time = tonumber(tot_col) or 0
        elseif tot_sec then total_farm_seconds = tonumber(tot_sec) or 0
        elseif samples_str then
            respawn_samples = {}
            for num in samples_str:gmatch("(%d+)") do
                local v = tonumber(num)
                if v and v >= 60 and v <= MAX_VALID_RESPAWN_SEC then table.insert(respawn_samples, v) end
            end
        else
            local mid_s, key, p_ts, c_ts, st = line:match("^T|(%d+)|([^=]+)=(%d+),?(%d*),?(%d*)")
            local r = mid_s and resources[tonumber(mid_s)]
            if r and key and p_ts then
                local pt = tonumber(p_ts) or 0
                local ct = tonumber(c_ts) or pt
                local streak = tonumber(st) or 0
                if pt > 0 then r.pickup_times[key] = pt end
                if ct > 0 then r.check_times[key] = ct end
                if streak > 0 then r.empty_streaks[key] = streak end
            end
        end
    end
    file:close()
    syncResourceUIControls(getActiveRes())
end

function saveTimersToFile()
    ensureConfigDir()
    local file = io.open(TIMERS_PATH, "w")
    if not file then return end
    file:write(string.format("CHAT_TIMER=%d\n", respawn_chat_notify.v and 1 or 0))
    file:write(string.format("AUTO_CD=%d\n", auto_cd_enabled.v and 1 or 0))
    file:write(string.format("WH_ENABLED=%d\n", wh_enabled and 1 or 0))
    file:write(string.format("ONLY_READY=%d\n", only_ready_filter.v and 1 or 0))
    file:write(string.format("FARM_DELAY=%.2f\n", farm_delay.v))
    file:write(string.format("PICKUP_CD=%d\n", PICKUP_COOLDOWN))
    file:write(string.format("EMPTY_CD=%d\n", EMPTY_RECHECK_COOLDOWN))
    file:write(string.format("TOTAL_COLLECTED=%d\n", total_collected_all_time))
    file:write(string.format("TOTAL_FARM_SEC=%d\n", total_farm_seconds))
    if #respawn_samples > 0 then
        file:write("RESP_SAMPLES=" .. table.concat(respawn_samples, ",") .. "\n")
    end

    for _, mid in ipairs(res_order) do
        local r = resources[mid]
        if r then
            local keys = {}
            for k in pairs(r.pickup_times) do keys[k] = true end
            for k in pairs(r.check_times) do keys[k] = true end
            for key in pairs(keys) do
                file:write(string.format("T|%d|%s=%d,%d,%d\n",
                    mid, key, r.pickup_times[key] or 0, r.check_times[key] or 0, r.empty_streaks[key] or 0))
            end
        end
    end
    file:flush()
    file:close()
end

function sampev.onServerMessage(color, text)
    local clean = text:gsub("{%x+}", "")
    local now_clock = os.clock()
    if clean:find(MATCH_WOOD_PICKUP_CP1251, 1, true)
        or (clean:find("%|") and clean:find("!") and (clean:find(MATCH_PICKUP_CP1251, 1, true) or clean:find("Halloween"))) then
        handleChatResourcePickup(clean, now_clock)
    end
end

function unloadOtherScripts()
    if #unloaded_scripts > 0 then return end
    unloaded_scripts = {}
    local self_scr = thisScript()
    local list = script.list()
    for i = 1, #list do
        local s = list[i]
        if s ~= self_scr and s.path then
            table.insert(unloaded_scripts, s.path)
            s:unload()
        end
    end
end

function reloadOtherScripts()
    if #unloaded_scripts == 0 then return end
    for i = 1, #unloaded_scripts do
        local path = unloaded_scripts[i]
        if doesFileExist(path) then script.load(path) end
    end
    unloaded_scripts = {}
end

function onScriptTerminate(scr, quitGame)
    if scr == thisScript() and #unloaded_scripts > 0 then
        reloadOtherScripts()
    end
end

function main()
    while not isSampAvailable() do wait(100) end
    ensureConfigDir()
    loadUIConfig()
    loadIgnoreFile()
    loadResourcesIndex()
    loadTimersFromFile()
    recalcAutoCooldown(true)
    buildScanGrid()
    checkGithubUpdate(true)

    sampRegisterChatCommand("pmenu", function()
        win_state.v = not win_state.v
        UI.waiting_key = false
        if not win_state.v and dirty_timers then
            dirty_timers = false
            saveTimersToFile()
        end
    end)

    sampRegisterChatCommand("pwh", function()
        wh_enabled = not wh_enabled
        saveTimersToFile()
    end)

    sampRegisterChatCommand("pcd", function(arg)
        local m1, m2 = arg:match("^(%d+)%s*(%d*)$")
        local p_mins = tonumber(m1)
        local e_mins = tonumber(m2)
        if p_mins and p_mins >= 0 then
            auto_cd_enabled.v = false
            local act = getActiveRes()
            if act then
                act.pickup_cd = math.floor(p_mins * 60)
                if e_mins and e_mins >= 0 then
                    act.empty_cd = math.floor(e_mins * 60)
                end
                syncResourceUIControls(act)
            end
            saveExtraResourcesIndex()
            saveTimersToFile()
        end
    end)

    sampRegisterChatCommand("ascan", function()
        setMode(mode == "SCAN" and "OFF" or "SCAN")
    end)

    sampRegisterChatCommand("afarm", function()
        if mode == "FARM" then
            setMode("OFF")
        else
            local act = getActiveRes()
            if act and #act.coords > 0 then
                setMode("FARM")
            end
        end
    end)

    while true do
        wait(0)
        if pending_update_reload then
            pending_update_reload = false
            wait(200)
            thisScript():reload()
            return
        end

        local now_clock = os.clock()
        local now_unix = os.time()

        if UI.waiting_key then
            local any_down = false
            for vk = 1, 254 do
                if vk ~= vkeys.VK_ESCAPE and isKeyDown(vk) then
                    any_down = true
                    local already = false
                    for _, c in ipairs(UI.captured_keys) do
                        if c == vk then already = true; break end
                    end
                    if not already and #UI.captured_keys < 3 then
                        table.insert(UI.captured_keys, vk)
                    end
                end
            end
            if #UI.captured_keys > 0 and not any_down then
                UI.hotkey_combo = UI.captured_keys
                UI.captured_keys = {}
                UI.waiting_key = false
                UI.hotkey_just_toggled = now_clock + 0.25
                saveUIConfig()
                chatMsg(string.format("{00FF00}[Farm Helper] {FFFFFF}Hotkey saved: {FFFF00}%s", FN_getComboLabel(UI.hotkey_combo)))
            end
        elseif now_clock >= UI.hotkey_just_toggled and not sampIsChatInputActive() and not sampIsDialogActive() and not isSampfuncsConsoleActive() and not sampIsScoreboardOpen() then
            if isComboPressed(UI.hotkey_combo) then
                win_state.v = not win_state.v
                UI.hotkey_just_toggled = now_clock + 0.25
            end
        end

        imgui.Process = win_state.v

        if mode == "FARM" then
            if farm_tick_last == 0 then
                farm_tick_last = now_unix
            elseif now_unix > farm_tick_last then
                local delta = now_unix - farm_tick_last
                farm_tick_last = now_unix
                total_farm_seconds = total_farm_seconds + delta
                session_farm_seconds = session_farm_seconds + delta
                if (now_unix - stats_save_timer) >= 15 then
                    stats_save_timer = now_unix
                    dirty_timers = false
                    saveTimersToFile()
                end
            end
        else
            farm_tick_last = 0
            if dirty_timers and (now_unix - stats_save_timer) >= 15 then
                stats_save_timer = now_unix
                dirty_timers = false
                saveTimersToFile()
            end
        end

        local px, py, pz = getCharCoordinates(PLAYER_PED)
        local sx1, sy1 = convert3DCoordsToScreen(px, py, pz)
        local act = getActiveRes()
        local active_list = act and act.coords or {}

        if active_tp and (now_clock - active_tp.time) >= 1.2 then
            recordFailedTpForResource(active_tp.model, active_tp.x, active_tp.y, active_tp.z)
            active_tp = nil
            force_sync_pos = nil
            step_timer = now_clock
        end

        if (now_clock - scan_objects_timer) >= 0.12 then
            scan_objects_timer = now_clock
            refreshStreamObjects()
        end

        drawAllItemIDsRender(px, py, pz)

        local best_stream_target = nil
        for i = 1, #cached_targets do
            local p = cached_targets[i]
            local dist = getDistanceBetweenCoords3d(px, py, pz, p.x, p.y, p.z)
            local is_saved = act and act.seen_map[p.key] or false
            local is_ignored = isIgnored(p.x, p.y, p.z)

            if not is_ignored and (mode == "SCAN" or mode == "FARM") then
                if not best_stream_target or dist < best_stream_target.dist then
                    best_stream_target = { x = p.x, y = p.y, z = p.z, dist = dist, key = p.key, model = p.model }
                end
            end

            if wh_enabled and isPointOnScreen(p.x, p.y, p.z, 0.0) then
                local sx2, sy2 = convert3DCoordsToScreen(p.x, p.y, p.z)
                local line_color = is_saved and 0x8800FF00 or 0xFF00BFFF
                renderDrawLine(sx1, sy1, sx2, sy2, 1.5, line_color)
                local status = is_saved and "SAVED" or "NEW"
                renderFontDrawText(font, string.format("%s [%s] | %.1f m\nX: %.2f | Y: %.2f | Z: %.2f",
                    toRenderText(act and act.name or "RES"), status, dist, p.x, p.y, p.z), sx2, sy2, 0xFFFFFFFF)
            end
        end

        if mode ~= "OFF" and not active_tp then
            if best_stream_target then
                if mode == "FARM" then did_jump_this_lap = true end
                if act and act.auto_seen then
                    addCoordToResource(act, best_stream_target.x, best_stream_target.y, best_stream_target.z)
                end
                teleportToTarget(best_stream_target.x, best_stream_target.y, best_stream_target.z, best_stream_target.key, best_stream_target.model)
            else
                if mode == "SCAN" and (now_clock - step_timer) >= 0.95 then
                    step_timer = now_clock
                    if scan_index <= #scan_grid then
                        local pt = scan_grid[scan_index]
                        scan_index = scan_index + 1
                        local gz = getGroundZFor3dCoord(pt.x, pt.y, 600.0)
                        local target_z = (gz and gz > 0.5 and gz < 550.0) and (gz + 15.0) or 22.0
                        moveCharacter(pt.x, pt.y, target_z)
                        scan_objects_timer = 0
                    else
                        setMode("OFF")
                    end
                elseif mode == "FARM" and act then
                    if (now_clock - step_timer) >= current_wait_needed then
                        refreshStreamObjects()
                        local late_target = nil
                        for i = 1, #cached_targets do
                            local p = cached_targets[i]
                            if not isIgnored(p.x, p.y, p.z) then
                                late_target = p
                                break
                            end
                        end

                        if late_target then
                            did_jump_this_lap = true
                            teleportToTarget(late_target.x, late_target.y, late_target.z, late_target.key, late_target.model)
                        else
                            if current_farm_pt then
                                markPointChecked(act, current_farm_pt.x, current_farm_pt.y, current_farm_pt.z, now_unix)
                                current_farm_pt = nil
                            end

                            local found_ready = false
                            while farm_index <= #active_list do
                                local pt = active_list[farm_index]
                                farm_index = farm_index + 1
                                if not isIgnored(pt.x, pt.y, pt.z) then
                                    local ready, _ = isPointReady(act, pt.x, pt.y, pt.z, now_unix)
                                    if ready then
                                        local jump_dist = getDistanceBetweenCoords3d(px, py, pz, pt.x, pt.y, pt.z)
                                        current_wait_needed = (jump_dist < 240.0) and 0.18 or farm_delay.v
                                        step_timer = now_clock
                                        did_jump_this_lap = true
                                        current_farm_pt = { x = pt.x, y = pt.y, z = pt.z, time = now_clock }
                                        moveCharacter(pt.x, pt.y, pt.z + 1.0)
                                        scan_objects_timer = 0
                                        found_ready = true
                                        break
                                    end
                                end
                            end

                            if not found_ready and farm_index > #active_list then
                                farm_index = 1
                                lap_start_time = now_unix
                                lap_collected = 0
                                sortFarmRoute(act)
                                local any_ready, _ = hasAnyReadyPoint(act, now_unix)
                                if not any_ready then
                                    current_wait_needed = 2.0
                                    step_timer = now_clock
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end