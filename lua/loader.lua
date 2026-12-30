-- DFLang 中文化載入器：DFHack 啟動時當模組執行，載入本包 dflang/ 底下的引擎，以及 dflang/<語言>/ 的字典、字型與字圖集。
-- scripts/build.py 換掉 @MOD_ID@、@VERSION@、@AUTHOR@、@LANGS@。檔名沿用合併前繁中包的 dflang_zh_hant.lua：標題畫面的小工具名稱
-- （dflang_zh_hant.mascot、.hint）和玩家在 gui/overlay 存的位置不變
--@module = true

local MOD_ID = '@MOD_ID@'
-- workshop.json 的 version.displayed（標題畫面的名牌、設定視窗的標題顯示，玩家回報時看得到自己裝的是哪一版）
local VERSION = '@VERSION@'
-- 本包的語言（workshop.json 的 languages）：lang 也是 dflang/ 底下的資料夾名，label 是標題畫面名牌的語言標籤；
-- 第一種是系統判斷不出中文時用的
local LANGS = @LANGS@
local LABELS = {}
for _, l in ipairs(LANGS) do LABELS[l.lang] = l.label end
-- 會攔同一批寫字函式的其他翻譯引擎，依序檢查。DFCN 是遊戲啟動時由 dfhooks 載入的 DLL，看遊戲目錄有沒有它的入口檔
-- （check：dflang.lua 的 dfcn_installed；只訂閱、沒照它的說明複製入口檔就不會啟用）；放最前面：同時也裝了 DFI18n 時，
-- 只停用 DFI18n 解決不了 DFCN。DFHack 模組看它的載入腳本在不在（不只看 MOD ID）。
-- off：玩家在標題畫面的說明選「改用 DFLang」時呼叫的 dflang.lua 函式（見 notify），off_failed 是失敗時的訊息。
-- dfzh 沒有實測過本包字圖疊在它畫面上的樣子、也不知道怎麼安全停用，照英文說明請玩家自己移除
local CONFLICTS = {
    {check = 'dfcn_installed', name = 'DFCN', off = 'disable_dfcn', off_failed = 'Could not rename the DFCN files in the game folder.'},
    {id = 'dfi18n', script = 'scripts_modinstalled/dfi18n_loader.lua', name = 'DFI18n', off = 'hide_dfi18n',
        off_failed = 'Could not write to the mods folder.'},
    {id = 'dfzh_loader', script = 'scripts_modinstalled/dfzh_loader.lua', name = 'dfzh', notice = table.concat({
        'dfzh is also installed. Only one translation engine can run',
        'at a time, so DFLang is not running. To use DFLang, remove',
        'dfzh by following its own instructions, then restart the game.'}, '\n')},
}
local HOOKS = {'addst', 'addst_flag', 'top_addst', 'addcoloredst', 'add_anchored_tile'}
local GPS_FIELDS = {'screenx', 'screeny', 'dimx', 'dimy', 'clipx', 'clipy', 'screen', 'screen_limit',
                    'screentexpos', 'screentexpos_flag', 'screentexpos_lower', 'screen_top', 'screen_top_limit',
                    'screentexpos_top', 'screentexpos_top_flag', 'screentexpos_top_lower', 'screentexpos_anchored',
                    'screen_color_r', 'screen_color_g', 'screen_color_b'}
local CONFIG_FILE = 'dfhack-config/dflang.json'
-- 依遊戲啟動時的格子大小畫的字圖集（相對於遊戲目錄；語言、字重各一張，%s 是「語言-字重」）；可直接打開檢查字形
local ATLAS_FILE = 'dfhack-config/dflang-atlas-%s.png'
-- dflang misses on 之後每次啟動都把畫面上沒翻到的字串記到這裡（dflang.lua 共用同一個路徑）
local MISSES_FILE = 'dfhack-config/dflang-misses.tsv'
-- 標題畫面左下角的吉祥物：本包 dflang/mascot.png 依目前格子大小縮成高 MASCOT_ROWS 格，底部疊上名牌（語言標籤＋作者名與版本號）
local MASCOT_FILE = 'dfhack-config/dflang-mascot-%s.png'
local MASCOT_ROWS = 12
local AUTHOR = '@AUTHOR@'
-- 工作指令條件的「Type」「Mat」「Adj」：英文畫在原版的按鈕圖裡（data/vanilla/vanilla_interface/graphics/images/interface_bits_work_orders.png
-- 的 WORK_ORDERS_CHANGE_TYPE／_MAT／_ADJ，圖頁 INTERFACE_BITS_WORK_ORDERS 第 6 列起，各 4×3 格）。
-- 換成本包畫的中文圖：啟動與換語言時照格子大小畫好，交給引擎在條件畫面把那幾格換掉；關掉翻譯時不換（見 place_buttons）
local BUTTONS_FILE = 'dfhack-config/dflang-buttons-%s.png'
local BUTTON_PAGE, BUTTON_ROW = 'INTERFACE_BITS_WORK_ORDERS', 6
local BUTTON_FOCUS = 'dwarfmode/Info/WORK_ORDERS/Conditions'
local BUTTON_LABELS = {['zh-Hant'] = {'類型', '材料', '屬性'}, ['zh-Hans'] = {'类型', '材料', '属性'}}

local json = require('json')
local scriptmanager = require('script-manager')

local function log(fmt, ...) print(('[DFLang] ' .. fmt):format(...)) end
local function fail(fmt, ...) dfhack.printerr(('[DFLang] ' .. fmt):format(...)) end

-- 啟動失敗（start 中途 return 或丟錯）時標題畫面要說明哪一種原因（FAILURES 的鍵，見 notify_failure）；
-- started 是已經載入的引擎與語言，說明用它畫成中文
local failure, started
local function stop(kind, fmt, ...)
    failure = kind
    fail(fmt, ...)
end

-- 本包的 dflang/ 資料夾（start 時設）：引擎、特徵碼、吉祥物圖；各語言的字典與字型在底下的語言資料夾
local base
local function lang_dir(lang) return base .. lang .. '/' end

local function mod_dir(id)
    local path = scriptmanager.getModSourcePath(id)
    if not path then return nil end
    path = path:gsub('\\', '/')
    return path:sub(-1) == '/' and path or path .. '/'
end

local function read_file(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local s = f:read('a')
    f:close()
    return s
end

-- 用哪種語言：dfhack-config/dflang.json 的 lang（玩家在設定視窗或 dflang lang 選的），沒選過或選了 off（改用其他翻譯引擎，見 start）
-- 就照系統判斷（引擎的 system_lang：Steam 介面語言、Windows 顯示語言與地區格式），判斷不出中文用第一種
local function chosen_lang(engine, config)
    return LABELS[config.lang] and config.lang or engine.system_lang() or LANGS[1].lang
end

-- 本包的 dflang.lua（偵測、停用其他翻譯引擎的函式）。新舊版、已合併的簡中項目的 dflang.lua 可能同時在 DFHack 的腳本路徑上，
-- reqscript('dflang') 不一定找到本包這一份（實測找到舊版、沒有新函式），照路徑載入
local own_dflang
local function dflang()
    if not own_dflang then
        own_dflang = setmetatable({dfhack_flags = {module = true}}, {__index = _G})
        assert(loadfile(mod_dir(MOD_ID) .. 'scripts_modinstalled/dflang.lua', 't', own_dflang))()
    end
    return own_dflang
end

-- 合併前（0.4.0 以前）一種語言一個包，每次啟動都寫一張 dflang-atlas-<語言>.png（沒有字重）。玩家沒選過語言時照最後寫入的那張
-- 沿用同一種語言、記進 dflang.json，不讓更新後的系統判斷換掉；這些舊暫存檔新版用不到，一併刪掉
local function keep_old_lang(config)
    local lang, newest
    for _, l in ipairs(LANGS) do
        local path = ATLAS_FILE:format(l.lang)
        local t = dfhack.filesystem.mtime(path)
        if t >= 0 then
            if not newest or t > newest then lang, newest = l.lang, t end
            os.remove(path)
        end
    end
    if lang and config.lang == nil then
        dflang().set_lang(lang)
        config.lang = lang
    end
end

local function conflict()
    for _, c in ipairs(CONFLICTS) do
        if c.check then
            if dflang()[c.check]() then return c end
        else
            local dir = mod_dir(c.id)
            if dir and dfhack.filesystem.isfile(dir .. c.script) then return c end
        end
    end
end

local function gps_layout()
    local gps = df.global.gps
    local _, base = df.sizeof(gps)
    local layout = {}
    for _, name in ipairs(GPS_FIELDS) do
        local ok, field = pcall(gps._field, gps, name)
        if not ok then return nil, name end
        local _, addr = df.sizeof(field)
        layout[name] = addr - base
    end
    return layout
end

local function resolve(handles)
    local texpos = {}
    for i, handle in ipairs(handles) do texpos[i] = dfhack.textures.getTexposByHandle(handle) end
    return texpos
end

-- 目前畫面上一格的像素大小；字圖照這個大小畫，遊戲就不必縮放（最近鄰縮放會讓筆畫斷掉）
local function cell_size()
    local ok, w, h = pcall(function()
        local r = df.global.enabler.renderer
        return r.dispx_z, r.dispy_z
    end)
    if ok and w and w >= 4 and h >= 6 then return w, h end
    return 16, 24
end

-- 字圖集、字寬一律照遊戲啟動時的格子大小（遊戲中途換字重、語言時畫的字圖集也一樣，和啟動時畫的一致）
local cell
local function cell_px()
    cell = cell or {cell_size()}
    return cell[1], cell[2]
end

-- 其他模組自帶的字典（docs/mod-dictionaries.md）：已安裝的模組底下有 dflang/<語言>/strings.tsv 就一起載入。
-- dir 是本包那種語言的資料夾；回傳 {files = 字典檔, chars = 這些檔用到、本包字圖集沒有的字}，每種語言只掃一次（裝了新模組要重開遊戲）
local mod_dict_cache = {}
local function mod_dicts(dir)
    if mod_dict_cache[dir] then return mod_dict_cache[dir] end
    local own = (read_file(dir .. 'glyphs.txt') or ''):match('^([^\n]*)') or ''
    local have, extra, files = {}, {}, {}
    pcall(function() for _, c in utf8.codes(own) do have[c] = true end end)
    for _, m in ipairs(scriptmanager.get_mod_paths('dflang')) do
        local file = m.path:gsub('\\', '/') .. '/' .. dir:match('([^/]+)/$') .. '/strings.tsv'
        -- 本包與停用的舊簡中包（ID 都是 cat_df_lang_ 開頭）不算
        local text = not m.id:find('^cat_df_lang_') and read_file(file)
        if text then
            -- 檔案不是 UTF-8 時 utf8.codes 會丟錯：整個檔不載入
            local ok = pcall(function()
                for _, c in utf8.codes(text) do
                    if c >= 0x80 and not have[c] then
                        have[c] = true
                        table.insert(extra, utf8.char(c))
                    end
                end
            end)
            if ok then table.insert(files, {id = m.id, file = file}) else fail('%s 不是 UTF-8，沒有載入', file) end
        end
    end
    mod_dict_cache[dir] = {files = files, chars = table.concat(extra)}
    return mod_dict_cache[dir]
end

-- 模組字典用到本包字型沒有的字時，接在後面補字的系統字型（Windows 內建的微軟正黑體、微軟雅黑）
local SYSTEM_FONTS = {['zh-Hant'] = {bold = 'msjhbd.ttc', regular = 'msjh.ttc'}, ['zh-Hans'] = {bold = 'msyhbd.ttc', regular = 'msyh.ttc'}}

-- 一種語言（資料夾 dir）某個字重（bold、regular，見 scripts/build.py 的 WEIGHTS）的字型檔，檔名開頭的序號就是補字順序
local function font_files(dir, weight)
    local fonts, sub = {}, dir .. 'fonts/' .. weight .. '/'
    for _, name in ipairs(dfhack.filesystem.listdir(sub) or {}) do
        if name:match('%.[ot]tf$') then table.insert(fonts, sub .. name) end
    end
    table.sort(fonts)
    local system = SYSTEM_FONTS[dir:match('([^/]+)/$')]
    local path = system and mod_dicts(dir).chars ~= '' and (os.getenv('WINDIR') or 'C:/Windows') .. '/Fonts/' .. system[weight]
    if path and dfhack.filesystem.isfile(path) then table.insert(fonts, path) end
    return fonts
end

-- 一種語言的字圖集用字（glyphs.txt 第一行，加上模組字典多用到的字）
local function glyph_chars(dir)
    local chars = (read_file(dir .. 'glyphs.txt') or ''):match('^([^\n]*)')
    if chars and chars ~= '' then return chars .. mod_dicts(dir).chars end
end

-- 畫好、註冊過的字圖集：「語言-字重」→ 貼圖 handle；切回之前用過的語言、字重直接用這份
local atlases = {}
-- 註冊失敗過的字圖集再畫時換檔名用的序號：DFHack 依路徑記住載入過的貼圖，失敗的也照樣記著
local atlas_tries = {}
-- 遊戲讀取中、DFHack 沒辦法註冊新字圖時 atlas 回傳的訊息（apply 看到它就等一下再套用）
local LOADING = 'DFHack cannot register new textures while the game is loading'

local function atlas_name(lang, weight) return lang .. '-' .. weight end

-- DFHack 在遊戲讀取 raws 或存檔時（Textures.cpp 的 loading_state；開過建立世界的設定畫面後常常一直是，直到載入或建立世界）
-- 新貼圖一律放保留範圍，保留範圍滿了就註冊失敗（handle 是 0），而且畫好的貼圖不會釋放。先註冊一張 1×1 的試試：
-- 落在動態範圍（init_texture_size 以後）才是能註冊的時候。試的這張不刪：DFHack 53.16-r2 的 dfhack.textures.deleteHandle
-- 會讓遊戲當掉（實測當在它呼叫的 SDL_FreeSurface），留著只多一張 1×1 的貼圖
local function textures_ready()
    local handle = dfhack.textures.createTile({0}, 1, 1, false)
    local texpos = handle ~= 0 and dfhack.textures.getTexposByHandle(handle)
    return texpos and texpos >= df.global.enabler.textures.init_texture_size or false
end

-- lang 這種語言（資料夾 dir）的 chars 照 weight 字重畫成字圖集（見 engine/src/atlas.rs）並註冊，回傳貼圖 handle；失敗回傳 nil, 訊息
local function atlas(engine, lang, dir, chars, weight)
    local name = atlas_name(lang, weight)
    if atlases[name] then return atlases[name] end
    local png = ATLAS_FILE:format(atlas_tries[name] and ('%s-%d'):format(name, atlas_tries[name]) or name)
    local w, h = cell_px()
    local tiles, missing = engine.render_atlas(png, w, h, chars, font_files(dir, weight))
    if not tiles then return nil, missing end
    if missing ~= '' then fail('沒有字型能畫：%s', missing) end
    -- 字圖集最後一列可能沒排滿；每字取八張：左右兩格、半格位移的上下列各左右兩格（分頁標籤這類文字）、錨定貼圖標籤用的小一號字，
    -- 再一張透明記號（整句貼圖排段落時的佔位格），最後每字一張窄字（整句貼圖關著時名字放不下用，見 engine/src/atlas.rs）
    local n = utf8.len(chars) * 9 + 1
    local handles = table.move(dfhack.textures.loadTileset(png, w, h, true), 1, n, 1, {})
    for i = 1, n do
        if (handles[i] or 0) == 0 then
            -- 剛好碰上遊戲開始讀取（見 textures_ready）：這一批不用（不刪，理由同上），下次換檔名重畫
            atlas_tries[name] = (atlas_tries[name] or 0) + 1
            return nil, LOADING
        end
    end
    atlases[name] = handles
    return handles
end

-- 設定視窗的選項（dflang.json，預設值見 dflang.lua）：遊戲啟動時、玩家改了設定以後照這份套用（見 apply）。
-- ASCII 模式（init.txt 的 USE_CLASSIC_ASCII、官網免費版）遊戲不畫字圖，一字兩格的畫法整片空白（53.17 實機）：一律用整句貼圖
local function wanted(config)
    local function on(name) return dflang().option_on(config, name) end
    return {overlay = config.overlay ~= false or not dfhack.screen.inGraphicsMode(),
            overlay_size = config.overlay_size or 14, bold = config.bold ~= false,
            names = on('names'), keys = on('keys'), music = on('music'), partial = on('partial')}
end

-- 整句貼圖用的字型（字重）與字身（十六分之幾格高），引擎照它量段落的字寬
local function typeface(engine, dir, chars, s)
    local w, h = cell_px()
    return engine.set_typeface(font_files(dir, s.bold and 'bold' or 'regular'), chars, w, h, s.overlay_size)
end

-- 按鍵名、配樂曲名、段落缺句時其餘照翻（見 engine/src/dict.rs 的 Options）
local function options(s)
    return {keys = s.keys and 1 or 0, music = s.music and 1 or 0, partial = s.partial and 1 or 0}
end

-- 一種語言（資料夾 dir）的字典載入引擎並換上（記在 dir 底下，換語言時直接換回來）：回傳譯文、句型、依畫面譯文的條數；失敗回傳 nil, 訊息
local function load_dict(engine, dir, chars, handles, s)
    local n, err = engine.set_glyphs(chars, resolve(handles))
    if not n then return nil, err end
    local ok
    ok, err = engine.set_options(options(s))
    if not ok then return nil, err end
    -- 模組字典先載入：同一句原文本包也有時，後載入的本包譯文蓋過去
    local mods = 0
    for _, m in ipairs(mod_dicts(dir).files) do
        local n, bad, missing = engine.load(m.file)
        if not n then
            fail('模組 %s 的字典沒有載入：%s', m.id, bad)
        else
            mods = mods + n
            log('模組 %s 的字典：%d 條（%d 條原文無法比對、%d 個字沒有字圖）', m.id, n, bad, missing)
        end
    end
    local loaded, bad, missing_glyphs = engine.load(dir .. 'strings.tsv')
    if not loaded then return nil, bad end
    loaded = loaded + mods
    if bad > 0 or missing_glyphs > 0 then
        fail('字典有 %d 條原文無法比對、%d 個字沒有字圖', bad, missing_glyphs)
    end
    local rules, bad_rules, missing_rule_glyphs = engine.load_rules(dir .. 'rules.tsv')
    if not rules then return nil, bad_rules end
    if bad_rules > 0 or missing_rule_glyphs > 0 then
        fail('句型有 %d 條寫法不對、%d 個字沒有字圖', bad_rules, missing_rule_glyphs)
    end
    local screens, bad_screens, missing_screen_glyphs = engine.load_screens(dir .. 'screens.tsv')
    if not screens then return nil, bad_screens end
    if bad_screens > 0 or missing_screen_glyphs > 0 then
        fail('依畫面的譯文有 %d 條原文無法比對、%d 個字沒有字圖', bad_screens, missing_screen_glyphs)
    end
    ok, err = engine.commit(dir)
    if not ok then return nil, err end
    return loaded, rules, screens
end

-- 段落排版（教學、說明、彈出視窗的長文）用的結構位移與調色盤位址；這版 DFHack 沒有這些定義就回傳 nil，段落維持英文
local function mtb_layout()
    local ok, layout = pcall(function()
        local box, word = df.markup_text_boxst._fields, df.markup_text_wordst._fields
        return {word = box.word.offset, current_width = box.current_width.offset,
                str = word.str.offset, red = word.red.offset, link_index = word.link_index.offset,
                px = word.px.offset, py = word.py.offset, flags = word.flags.offset,
                palette = select(2, df.global.gps.uccolor:sizeof())}
    end)
    return ok and layout or nil
end

-- 彩色文字框（人物頁的想法、記憶、性格）用的結構位移；這版 DFHack 沒有這些定義就回傳 nil，這些文字維持英文
local function ctb_layout()
    local ok, layout = pcall(function()
        return {width = df.color_text_boxst._fields.width.offset, color = df.color_text_linest._fields.color.offset}
    end)
    return ok and layout or nil
end

-- 世界生成名稱（見引擎 names.rs）：名字的字號與詞性欄位、字表的位址；這版 DFHack 沒有這些定義就回傳 nil，名稱維持英文
local function name_layout()
    local ok, layout = pcall(function()
        local name, word = df.language_name._fields, df.language_word._fields
        return {words = name.words.offset, parts = name.parts_of_speech.offset,
                word_vec = select(2, df.global.world.raws.language.words:sizeof()),
                word_token = word.word.offset, word_forms = word.forms.offset}
    end)
    return ok and layout or nil
end

local function attach_hooks(engine, hooks)
    local patterns = {}
    for name, pattern in (read_file(base .. 'patterns.tsv') or ''):gmatch('([%w_]+)\t([^\t\n]+)') do
        patterns[name] = pattern
    end
    -- 先全部掃到再掛：遊戲更新後只中一部分時一個都不掛，啟動失敗的說明才能放心用引擎畫成中文（見 notice_engine）。
    -- 失敗時第三個回傳值是 FAILURES 的鍵
    local addrs = {}
    for i, name in ipairs(hooks) do
        if not patterns[name] then return nil, ('patterns.tsv 沒有 %s'):format(name), 'files' end
        -- 特徵碼寫壞時 scan 回傳 nil, 訊息：hits 是字串
        local addr, hits = engine.scan(patterns[name])
        if hits ~= 1 then
            return nil, ('%s 的特徵碼命中 %s 次，這版遊戲可能還不支援'):format(name, hits), 'version'
        end
        addrs[i] = addr
    end
    for i, name in ipairs(hooks) do
        local ok, err = engine.attach(name, addrs[i])
        if not ok then return nil, err, 'other' end
    end
    return true
end

-- 吉祥物圖不是必要的；讀不到就略過，翻譯照常啟用。名牌第一行是 lang 的語言標籤，用那種語言的字型畫
local function load_mascot(engine, lang)
    local src = base .. 'mascot.png'
    if not dfhack.filesystem.isfile(src) then return nil end
    local w, h = cell_px()
    local png = MASCOT_FILE:format(lang)
    -- 名牌是設計過的樣子，一律用粗體，不跟著字重設定。第二行是作者名與版本號（回報問題時，標題畫面就看得到自己裝的是哪一版）
    local cols, err = engine.render_mascot(src, png, w, h, MASCOT_ROWS, LABELS[lang], ('%s v%s'):format(AUTHOR, VERSION),
        font_files(lang_dir(lang), 'bold'))
    if not cols then
        fail('吉祥物圖片讀取失敗：%s', err)
        return nil
    end
    return {handles = dfhack.textures.loadTileset(png, w, h, true), cols = cols}
end

-- 工作指令按鈕的中文圖（見 BUTTONS_FILE）：只在圖形模式、找得到原版圖時畫；畫不出來就照英文。回傳切好的格子貼圖（12×3 格）
local function load_buttons(engine, lang)
    local src = dfhack.getDFPath() .. '/data/vanilla/vanilla_interface/graphics/images/interface_bits_work_orders.png'
    if not BUTTON_LABELS[lang] or not dfhack.screen.inGraphicsMode() or not dfhack.filesystem.isfile(src) then return nil end
    local w, h = cell_px()
    local png = BUTTONS_FILE:format(lang)
    local ok, err = engine.render_buttons(src, png, w, h, BUTTON_LABELS[lang], font_files(lang_dir(lang), 'bold'))
    if not ok then
        fail('工作指令按鈕圖產生失敗（照英文）：%s', err)
        return nil
    end
    return dfhack.textures.loadTileset(png, w, h, true)
end

-- 遊戲畫這三個按鈕用的是自己記下的原版貼圖編號：改 gps.graphical_interface.texpos_button_main 或圖頁的 texpos 都沒用
-- （2026-10-19 實測，畫面上照樣是原版編號）。所以把「原版編號 → 本包編號」交給引擎，引擎每幀畫完後在畫面緩衝區換掉那幾格
-- （只在條件畫面，見 engine/src/hooks.rs 的 swap_tiles）。handles 為 nil 是不換（翻譯關著）。兩邊的編號在重載貼圖後都會變，
-- 畫面切換時都重送一次（見 start 的 onStateChange）；讀不到圖頁（版本改了）就不換，照英文
local function place_buttons(engine, handles)
    local swaps = {}
    if handles then
        pcall(function()
            for _, page in ipairs(df.global.texture.page) do
                if page.token == BUTTON_PAGE then
                    for b = 0, 2 do for x = 0, 3 do for y = 0, 2 do
                        table.insert(swaps, page.texpos[(BUTTON_ROW + y) * page.page_dim_x + b * 4 + x])
                        table.insert(swaps, dfhack.textures.getTexposByHandle(handles[y * 12 + b * 4 + x + 1]))
                    end end end
                    return
                end
            end
        end)
    end
    local _, gps = df.sizeof(df.global.gps)
    engine.set_tile_swaps(gps, BUTTON_FOCUS, table.concat(swaps, ' '))
end

-- 玩家在 DFHack 輸入框打的字（搜尋框、gm-editor 的欄位、gui/journal）照原樣畫：畫輸入框內容與切行時為 true，不查字典（見 install_typing）
local typing = false
-- DFHack 依英文長度置中的字（視窗標題、分頁標籤）畫的時候為 true：譯文在原文寬度的正中間（見 engine/src/hooks.rs dfhack_translate）
local centered = false

-- 回傳貼字圖的函式：把 engine.dh_translate 查到的字圖貼在 (x, y)；DFHack 在頂層開著時只寫頂層，字圖跟著貼頂層
local function stamper(engine)
    local gps = df.global.gps
    local _, gps_addr = df.sizeof(gps)
    return function(x, y) engine.dh_stamp(gps_addr, x, y, gps.top_in_use and 1 or 0) end
end

local function install_paint_string(engine, stamp)
    local screen = dfhack.screen
    if screen.dflang_paint_string then return end -- 只包一層
    local orig = screen.paintString
    screen.dflang_paint_string = orig
    -- 沒有譯文、照原樣畫的字也告訴引擎：整句貼圖用本包的字型重畫，不用遊戲的點陣字（見 engine/src/overlay.rs）
    local gps = df.global.gps
    local _, gps_addr = df.sizeof(gps)
    local function plain(x, y, text) engine.dh_plain(gps_addr, x, y, gps.top_in_use and 1 or 0, text) end
    screen.paintString = function(pen, x, y, text, map)
        if map or type(text) ~= 'string' then return orig(pen, x, y, text, map) end
        -- 輸入框裡照原樣畫；輸入法打的中文（UTF-8，見 install_ime）照中文畫
        local shadow
        if typing then
            shadow = text:find('[\128-\255]') and engine.dh_typed(text)
        else
            shadow = engine.dh_translate(text, y, centered and 1)
        end
        if not shadow then
            local ok = orig(pen, x, y, text, map)
            plain(x, y, text)
            return ok
        end
        local ok = orig(pen, x, y, shadow, map)
        stamp(x, y)
        return ok
    end
end

-- DFHack 的視窗框（gui.paint_frame）依英文標題長度把標題置中、「PAUSE FORCED」畫成有底色的小框：畫框時 centered 為 true。
-- 函式不在就略過，標題照原文起點畫
local function install_frame()
    local gui = require('gui')
    local orig = gui.paint_frame
    if type(orig) ~= 'function' or gui.dflang_paint_frame then return end
    gui.dflang_paint_frame = orig
    gui.paint_frame = function(...)
        centered = true
        return dfhack.with_finalize(function() centered = false end, orig, ...)
    end
end

-- DFHack 有些腳本讀畫面上的字找版面位置（overall-mood 找人物頁的「Overview」分頁、stressicons 找頂列的「Pop」）：
-- 翻成中文的格子回報原本的英文字元，腳本才找得到（見 engine/src/hooks.rs 的 English）。讀地圖緩衝區時照原樣
local function install_read_tile(engine)
    local screen = dfhack.screen
    if screen.dflang_read_tile then return end
    local orig = screen.readTile
    screen.dflang_read_tile = orig
    screen.readTile = function(x, y, map, ...)
        local pen = orig(x, y, map, ...)
        local ch = pen and not map and engine.english_at(x, y)
        if ch then pen.ch = ch end
        return pen
    end
end

-- 拼音搜尋（見 engine/src/pinyin.rs）：DFHack 視窗的搜尋（FilteredList、sort 的清單、控制面板…都經過 utils.search_text）
-- 英文比不到的詞，照字典把項目翻成中文再比拼音（全拼、首字母）。函式不在就略過，搜尋照舊只比英文
local function install_search(engine)
    local utils = require('utils')
    local orig = utils.search_text
    if type(orig) ~= 'function' or utils.dflang_search_text then return end
    utils.dflang_search_text = orig
    utils.search_text = function(text, search_tokens)
        if orig(text, search_tokens) then return true end
        if type(text) ~= 'string' then return false end
        local tokens = type(search_tokens) == 'table' and search_tokens or tostring(search_tokens or ''):split()
        for _, token in ipairs(tokens) do
            if token ~= '' and not orig(text, {token}) and not engine.search_match(text, token) then return false end
        end
        return true
    end
end

-- 輸入法打的中文（見 engine/src/typed.rs）：DFHack 只把 SDL 送來的文字的第一個位元組變成按鍵（Screen::normalize_text_keys），
-- 中文字會變成一個亂碼。搜尋框（FilteredList 的、view_id 或標籤有 search、filter 的 EditField）改收 enabler.last_text_input
-- 裡完整的字，退格一次刪一個字，游標不停在字的中間；其他輸入框（gui/journal、改名，字會進存檔）照舊。函式不在就略過
local function ime_text()
    local ok, buf = pcall(function() return df.global.enabler.last_text_input end)
    if not ok or not buf then return nil end
    local bytes = {}
    for i = 0, 31 do
        local c = buf[i]
        if not c or c == 0 then break end
        bytes[#bytes + 1] = c
    end
    local text = string.char(table.unpack(bytes))
    return text:find('[\128-\255]') and utf8.len(text) and text or nil
end

local function is_search_field(field)
    local function named(s)
        s = type(s) == 'string' and s:lower() or ''
        return s:find('search', 1, true) or s:find('filter', 1, true)
    end
    local parent = field.parent_view
    return named(field.view_id) or named(field.label_text)
        or (type(parent) == 'table' and parent.edit == field and type(parent.setFilter) == 'function')
end

local function install_ime()
    local ok, EditField = pcall(require, 'gui.widgets.edit_field')
    if not ok or type(EditField) ~= 'table' or type(EditField.onInput) ~= 'function' or EditField.dflang_on_input then return end
    local orig = EditField.onInput
    EditField.dflang_on_input = orig
    local function cont(b) return b and b >= 0x80 and b < 0xC0 end
    EditField.onInput = function(self, keys)
        local content = self.text_area and self.text_area.text_area
        if not self.focus or type(content) ~= 'table' or type(content.insert) ~= 'function' or not is_search_field(self) then
            return orig(self, keys)
        end
        local code, text, cursor = keys._STRING, content.text, content.cursor
        if code and code >= 128 then
            local typed = ime_text()
            if typed then
                content:insert(typed)
                return true
            end
        elseif code == 0 and cursor > 1 and not content:hasSelection() then
            local start = cursor - 1
            while start > 1 and cont(text:byte(start)) do start = start - 1 end
            if start < cursor - 1 and utf8.len(text:sub(start, cursor - 1)) == 1 then
                content:setSelection(start, cursor - 1)
                content:eraseSelection()
                return true
            end
        end
        local handled = orig(self, keys)
        -- 左右鍵、滑鼠把游標放進中文字中間時，往移動的方向移到字的邊界（整段是合法 UTF-8 才算：CP437 的重音字也在 0x80～0xBF）
        local c, now = content.cursor, content.text
        if c ~= cursor and cont(now:byte(c)) and now:find('[\128-\255]') and utf8.len(now) then
            local step = c < cursor and -1 or 1
            while cont(now:byte(c)) do c = c + step end
            content:setCursor(c)
        end
        return handled
    end
end

-- 圖形模式的分頁標籤一格一字畫兩列（上列標 top_of_text、下列標 bottom_of_text，字往下位移半格），不經 paintString：
-- 標籤有譯文時兩列都畫影子字串，上下列各貼一次字圖，引擎依格子的旗標貼字的上半與下半（見 engine/src/hooks.rs paint）。
-- 分頁寬度照英文標籤算，譯文在標籤寬度裡置中。函式不在就略過，分頁照英文
local function install_tab(engine, stamp)
    local ok, TabBar = pcall(require, 'gui.widgets.tab_bar')
    local Tab = ok and type(TabBar) == 'table' and TabBar.Tab
    if type(Tab) ~= 'table' or type(Tab.onRenderBody) ~= 'function' or Tab.dflang_render then return end
    local orig = Tab.onRenderBody
    Tab.dflang_render = orig
    Tab.onRenderBody = function(self, dc)
        local shadow = dfhack.screen.inGraphicsMode() and type(self.label) == 'string' and engine.dh_translate(self.label, -1, 1)
        if not shadow or #shadow ~= #self.label then return orig(self, dc) end
        -- 標籤整個畫得出來才換（分頁列捲動時左右會被切掉一截，影子字串畫了字圖卻貼不上），否則照英文
        dc:seek(2, 0)
        local x, y = dc.x, dc.y
        if y < dc.clip_y1 or y + 1 > dc.clip_y2 or x < dc.clip_x1 or x + #shadow - 1 > dc.clip_x2 then return orig(self, dc) end
        local pens = self.get_pens()
        for row, p in ipairs{{pens.lt, pens.lt2, pens.t, pens.rt2, pens.rt}, {pens.lb, pens.lb2, pens.b, pens.rb2, pens.rb}} do
            dc:seek(0, row - 1)
            dc:char(nil, p[1]):char(nil, p[2])
            for i = 1, #shadow do dc:char(shadow:sub(i, i), p[3]) end
            dc:char(nil, p[4]):char(nil, p[5])
        end
        stamp(x, y)
        engine.dh_translate(self.label, -1, 1) -- 貼過的字圖會被清掉，下列再查一次
        stamp(x, y + 1)
    end
end

-- DFHack 的 Label 有兩種字不是一段一段查得到的：
-- 大按鈕（widgets.makeButtonLabelText：civ-alert 的「Activate civilian alert」、buildingplan 選料的「Autoselect」）一格一字畫圖格，不經 paintString。
-- 只有字的按鈕（沒有圖格、框線字元）照原樣畫完後，英文有字的列串成一句查譯文，每一列換成平分到的中文、放在那一列正中間，
-- 字色照英文畫好的格子（滑過時的顏色也是），見 engine/src/hooks.rs 的 dfhack_button。
-- 作者手動斷成好幾列的說明（每列只有一段字，open-legends 的警告、確認框）：畫之前接回一段交給 dh_wrap，整段有譯文就依中文重新換行、
-- 登記每一列要畫的中文（見 engine/src/hooks.rs 的 dfhack_wrap）；整段查不到時每列照舊各自查。函式不在就略過，照英文
local function install_label(engine, stamp)
    local ok, widgets = pcall(require, 'gui.widgets')
    local Label = ok and type(widgets) == 'table' and widgets.Label
    if type(Label) ~= 'table' or type(Label.onRenderBody) ~= 'function' or Label.dflang_render then return end
    local orig = Label.onRenderBody
    Label.dflang_render = orig
    local screen = dfhack.screen
    -- Label 的 text 表 → 按鈕的英文列；不是只有字的按鈕記 false。text 換了就重算
    local rows_of = setmetatable({}, {__mode = 'k'})
    local function button_rows(text)
        local first = type(text) == 'table' and text[1]
        if type(first) ~= 'table' or first.width ~= 1 or not first.htile then return nil end
        if rows_of[text] == nil then
            local rows = {''}
            for _, token in ipairs(text) do
                -- 按鈕的每格是 dfhack.pen（ch 是字碼）；讀不到的（不是 pen）就不是按鈕
                local pen = type(token) == 'table' and token.tile
                local ch, tile
                if type(pen) == 'userdata' then
                    local got, c, t = pcall(function() return pen.ch, pen.tile end)
                    if got then ch, tile = c, t end
                end
                if token == NEWLINE then
                    table.insert(rows, '')
                elseif type(ch) ~= 'number' or ch < 32 or ch > 126 or (tile or 0) ~= 0 then
                    rows = nil
                    break
                else
                    rows[#rows] = rows[#rows] .. string.char(ch)
                end
            end
            rows_of[text] = rows ~= nil and table.concat(rows):find('%a') ~= nil and rows
        end
        return rows_of[text] or nil
    end
    -- Label 的 text_lines 表 → 登記過了沒（weak 鍵，text 換了就是新的表）。最後以句末標點結尾的才接，清單、表格不接
    local paragraphs = setmetatable({}, {__mode = 'k'})
    local function register_paragraph(self)
        local lines = self.text_lines
        if type(lines) ~= 'table' or #lines < 2 or paragraphs[lines] ~= nil then return end
        paragraphs[lines] = false
        local texts, paras, para, width = {}, {}, {}, 0
        for _, line in ipairs(lines) do
            local token = line[1]
            if #line > 1 or (token and (type(token) ~= 'table' or token.key or token.tile or token.width or type(token.text) ~= 'string')) then
                return
            end
            local text = token and token.text or ''
            if text:find('%S') then
                table.insert(texts, text)
                table.insert(para, text:match('^%s*(.-)%s*$'))
                width = math.max(width, #text)
            elseif #para > 0 then
                table.insert(paras, table.concat(para, ' '))
                para = {}
            end
        end
        if #para > 0 then table.insert(paras, table.concat(para, ' ')) end
        local whole = table.concat(paras, '\n')
        if #texts < 2 or not whole:find('[%.!%?:%)]$') then return end
        paragraphs[lines] = engine.dh_wrap(whole, width, texts)
    end
    Label.onRenderBody = function(self, dc)
        register_paragraph(self)
        orig(self, dc)
        local rows = button_rows(self.text)
        if not rows or (self.start_line_num or 1) ~= 1 then return end
        local words = {}
        for _, row in ipairs(rows) do
            local word = row:match('^%s*(.-)%s*$')
            if word ~= '' then table.insert(words, word) end
        end
        local phrase, k = table.concat(words, ' '), 0
        local paint = screen.dflang_paint_string or screen.paintString
        for i, row in ipairs(rows) do
            if row:find('%S') then
                dc:seek(0, i - 1)
                local x, y = dc.x, dc.y
                if y < dc.clip_y1 or y > dc.clip_y2 or x < dc.clip_x1 or x + #row - 1 > dc.clip_x2 then return end
                local shadow = engine.dh_button(phrase, k, #words, #row, y)
                if not shadow then return end
                local p = screen.readTile(x, y)
                if not p then return end
                paint(dfhack.pen.parse{fg = p.fg, bg = p.bg, bold = p.bold}, x, y, shadow)
                stamp(x, y)
                k = k + 1
            end
        end
    end
end

-- DFHack 的說明段落（WrappedLabel、確認對話框…）在 Lua 先用 string:wrap 切成英文行再一行行畫：原函式切完後把整段與英文行交給引擎，
-- 整段有譯文就依中文規則以同樣寬度重新換行，登記每一行要畫的中文（見 engine/src/hooks.rs 的 dfhack_wrap）。函式不在就略過，這些段落照英文
local function install_wrap(engine)
    local orig = string.wrap
    if type(orig) ~= 'function' or string.dflang_wrap then return end
    string.dflang_wrap = orig
    string.wrap = function(self, width, opts)
        local out = orig(self, width, opts)
        if typing then return out end
        local lines = out
        if type(out) == 'string' then
            lines = {}
            for line in (out .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = line end
        end
        if type(lines) == 'table' and #lines > 0 and self:find('%a') then engine.dh_wrap(self, width or 72, lines) end
        return out
    end
end

-- 輸入框（EditField 也是 TextArea）畫內容、依框寬切行的時候把 typing 設成 true：玩家打的字照原樣，也不拿去查字典登記段落。
-- 函式不在就略過
local function install_typing()
    for _, spec in ipairs{{'gui.widgets.text_area.text_area_content', 'onRenderBody'}, {'gui.widgets.text_area.wrapped_text', 'update'}} do
        local ok, class = pcall(require, spec[1])
        local name = spec[2]
        local fn = ok and type(class) == 'table' and class[name]
        if type(fn) == 'function' and not class['dflang_' .. name] then
            class['dflang_' .. name] = fn
            class[name] = function(...)
                local was = typing
                typing = true
                return dfhack.with_finalize(function() typing = was end, fn, ...)
            end
        end
    end
end

-- 遊戲自己的輸入框（篩選、搜尋、命名、數量）：main_interface 裡名字含 filter、search 或以 _str 結尾的字串欄位。
-- main_interface 是遊戲的全域物件，欄位位址整局不變：啟動時找一次交給引擎，引擎每幀讀裡面的字，畫到相同的字串就照原樣（見 engine/src/typed.rs）。
-- 第二個回傳值是其中的搜尋／篩選框（名字含 filter、search，不含 name）：輸入法打的中文只收進這些框，命名框（_str）的字會進存檔。
-- 向量裡的元素不找（數量會變）；只有名字含 filter 的字串陣列（交易畫面左右兩邊的 item_filter[2]）放進搜尋框清單：引擎只拿來比位址，不讀。
-- 欄位隨版本改名時照 DFHack 的結構定義找，找不到的就少一個
local function typed_fields()
    local addrs, search = {}, {}
    local function scan(obj, depth)
        for name, value in pairs(obj) do
            name = tostring(name)
            local filter = (name:find('filter', 1, true) or name:find('search', 1, true)) and not name:find('name', 1, true)
            if type(value) == 'string' then
                if name:find('filter', 1, true) or name:find('search', 1, true) or name:find('_str$') then
                    local ok, _, addr = pcall(function() return df.sizeof(obj:_field(name)) end)
                    if ok and addr then
                        table.insert(addrs, addr)
                        if filter then table.insert(search, addr) end
                    end
                end
            elseif type(value) == 'userdata' then
                local ok, n = pcall(function() return #value end)
                if not ok then
                    if depth < 4 then pcall(scan, value, depth + 1) end
                elseif filter and n <= 8 then
                    for i = 0, n - 1 do
                        local got, _, addr = pcall(function()
                            if type(value[i]) ~= 'string' then error('not a string') end
                            return df.sizeof(value:_field(i))
                        end)
                        if got and addr then table.insert(search, addr) end
                    end
                end
            end
        end
    end
    pcall(scan, df.global.game.main_interface, 0)
    return addrs, search
end

-- 遊戲的 widgets::textbox（新式介面的輸入框）：interfacest.cur_textbox 是有鍵盤焦點的那個框，textbox_type 是 FILTER 的才是篩選框。
-- 回傳 cur_textbox 指標的位址、框裡 str 與 textbox_type 的位移；結構定義沒有這些欄位時三個 0（新式介面的篩選框就不收中文）
local function textbox_fields()
    local ok, ptr, str_at, type_at = pcall(function()
        local _, addr = df.sizeof(df.global.gview:_field('cur_textbox'))
        local fields = df.widget_textbox._fields
        return addr, fields.str.offset, fields.textbox_type.offset
    end)
    if not ok then return 0, 0, 0 end
    return ptr or 0, str_at or 0, type_at or 0
end

-- 傳說清單的篩選在畫面物件裡（畫面關掉後位址無效）：在傳說畫面時每幀把現在的字與它的位址送給引擎，離開時送空的與 0
local function legends_filter(focus)
    if not focus:find('^legends/') then return '', 0 end
    local ok, text, addr = pcall(function()
        local vs = dfhack.gui.getDFViewscreen(true)
        local page = vs.page[vs.active_page_index]
        local _, a = df.sizeof(page:_field('filter_str'))
        return page.filter_str, a
    end)
    if not ok or type(text) ~= 'string' then return '', 0 end
    return text, addr or 0
end

-- 本 MOD 讓位時在標題畫面跳出說明：主控台的訊息玩家看不到，也不知道怎麼停用別的 MOD。
-- DFCN、DFI18n（都實測過）：只包住 DFHack 的畫字函式、不掛遊戲的 hook，用本包的字圖把說明畫成中文，讓玩家選要用哪一個；
-- 選「改用 DFLang」就呼叫 dflang.lua 對應的停用函式，重開遊戲生效。DFI18n 的字畫在 DFHack 視窗之後，
-- 標題選單的中文會透到說明框上，所以說明開著時用它自己的 dfi18n disable 暫停翻譯，關掉後恢復、拆掉本包的包裝
-- （DFCN 沒有從 Lua 暫停的方法，它自己會避開 DFHack 視窗蓋住的格子）
local NOTICE_TITLE = 'DFLang: another translation mod is active'

-- engine 是載入過、還沒啟用的引擎；只換 DFHack 的畫字函式，用 lang 的字典與字圖把說明畫成中文
local function notice_engine(engine, lang)
    -- ASCII 模式遊戲不畫字圖（見 wanted），中文會整片空白；遊戲的 hook 掛了一部分時 enable 會連它們一起打開：都照英文
    if not dfhack.screen.inGraphicsMode() or engine.status().hooks > 0 then return nil end
    local dir = lang_dir(lang)
    local layout = gps_layout()
    local chars = glyph_chars(dir)
    local weight = json.open(CONFIG_FILE).data.bold == false and 'regular' or 'bold'
    local handles = layout and chars and engine.set_layout(layout) and atlas(engine, lang, dir, chars, weight)
    -- 啟動失敗在字典換上之後（status 的 entries）就不再載入一次
    local ready = handles and (engine.status().entries > 0
        or engine.set_glyphs(chars, resolve(handles)) and engine.load(dir .. 'strings.tsv'))
    if not ready or not engine.enable() then return nil end
    install_paint_string(engine, stamper(engine))
    install_frame()
    install_wrap(engine)
    dfhack.run_command_silent('dfi18n', 'disable')
    return engine
end

local function release_notice(engine)
    if not engine then return end
    engine.disable()
    local screen = dfhack.screen
    if screen.dflang_paint_string then screen.paintString, screen.dflang_paint_string = screen.dflang_paint_string, nil end
    if string.dflang_wrap then string.wrap, string.dflang_wrap = string.dflang_wrap, nil end
    local gui = require('gui')
    if gui.dflang_paint_frame then gui.paint_frame, gui.dflang_paint_frame = gui.dflang_paint_frame, nil end
    dfhack.run_command_silent('dfi18n', 'enable')
end

local function notify(c, engine, lang)
    local dialogs = require('gui.dialogs')
    local function show()
        if not dfhack.gui.matchFocusString('title/Default') then return dfhack.timeout(10, 'frames', show) end
        if c.notice then return dialogs.showMessage(NOTICE_TITLE, c.notice, COLOR_WHITE) end
        local notice = notice_engine(engine, lang)
        local text = table.concat({
            ('%s is also installed. Only one translation engine'):format(c.name),
            'can run at a time, so DFLang is not running.',
            '',
            'Choose the one to use; it takes effect after you',
            'restart the game. To switch again later, type',
            ('dflang lang off (back to %s) or'):format(c.name),
            ('dflang lang %s (DFLang) in the DFHack console.'):format(lang)}, '\n')
        dialogs.showListPrompt(NOTICE_TITLE, text, COLOR_WHITE,
            {('Turn off %s and use DFLang'):format(c.name), ('Keep using %s'):format(c.name)},
            function(choice)
                if choice ~= 1 then
                    dflang().set_lang('off')
                    return release_notice(notice)
                end
                dialogs.showMessage('DFLang', dflang()[c.off]() and ('%s has been turned off.\nRestart the game to use DFLang.'):format(c.name)
                    or c.off_failed, COLOR_WHITE, function() release_notice(notice) end)
            end,
            function() release_notice(notice) end)
    end
    dfhack.timeout(1, 'frames', show)
end

-- 啟動失敗時標題畫面的說明（見 notify_failure）：原因分三類，玩家該做的事不同；精確原因只寫在 stderr.log。
-- 每行一個單引號字串、表的結尾頂格：scripts/verify_mod.py 照這個排版擷取，檢查每行在 data/strings/dflang_notice.tsv 都有譯文
local FAILURE_TITLE = 'DFLang could not start'
local FAILURES = {
    -- 這版遊戲或 DFHack 還不支援（特徵碼不中、DFHack 的結構定義缺欄位）
    version = {
        'DFLang does not support this version of the game',
        'or of DFHack yet, so the game stays in English.',
        '',
        'If the game has just been updated, please wait for',
        'a DFLang update; Steam will download it for you.',
        'Otherwise, update the game, DFHack and DFLang.',
    },
    -- 本包的檔案讀不到或不全（防毒擋掉、下載不完整、不是 Windows）
    files = {
        'DFLang could not load its own files, so the',
        'game stays in English.',
        '',
        'Antivirus software may have blocked dflang.dll;',
        'if so, add the DFLang folder to its exceptions.',
        'Then reinstall DFLang (on Steam: unsubscribe in the',
        'Workshop, then subscribe again) and restart.',
        'DFLang only runs on the Windows version of the game.',
    },
    other = {
        'DFLang ran into an unexpected error while starting,',
        'so the game stays in English.',
        '',
        'Please report it on the DFLang Workshop page or on',
        'GitHub, and attach the file named below.',
    },
    -- 三類共用的尾段
    details = {
        'Details: see the file stderr.log in the game folder,',
        'the lines that start with [DFLang].',
    },
}

-- 啟動失敗時在標題畫面跳出說明：每次啟動都跳，本 MOD 更新好了自然不再出現。engine 是載入過、沒有啟用的引擎（沒載入是 nil），
-- 能畫就用 lang 的字典畫成中文（見 notice_engine），否則照英文
local function notify_failure(kind, engine, lang)
    local lines = {}
    for _, part in ipairs{FAILURES[kind], {''}, FAILURES.details} do table.move(part, 1, #part, #lines + 1, lines) end
    -- 版本照原樣（字典沒有這行）：玩家截圖回報時看得到
    table.insert(lines, ('DFLang %s, DFHack %s, DF %s'):format(VERSION, dfhack.getDFHackVersion(), dfhack.getDFVersion()))
    local text = table.concat(lines, '\n')
    local function show()
        if not dfhack.gui.matchFocusString('title/Default') then return dfhack.timeout(10, 'frames', show) end
        -- 說明一定要跳得出來：畫中文的準備出錯就照英文
        local notice
        if engine then
            local ok, e = pcall(notice_engine, engine, lang)
            notice = ok and e or nil
        end
        require('gui.dialogs').showMessage(FAILURE_TITLE, text, COLOR_WHITE, function() release_notice(notice) end)
    end
    dfhack.timeout(1, 'frames', show)
end

-- 換上 lang 這種語言的字典、字型、名稱字表、音譯表與名牌，和 s 這組設定。all 為 true 時不管有沒有變一律重新換上
-- （換回原本的設定時用）。中途出錯拋出錯誤，已經換上的由 apply 換回來
local function use(state, lang, s, all)
    local engine, cur = state.engine, state.current
    local new_lang = all or lang ~= state.lang
    local same = true
    for k, v in pairs(s) do same = same and cur[k] == v end
    if not new_lang and same then return end
    local dir = lang_dir(lang)
    local chars = new_lang and assert(glyph_chars(dir), dir .. 'glyphs.txt 是空的') or state.chars
    local new_weight = new_lang or s.bold ~= cur.bold
    if new_weight then
        local handles = assert(atlas(engine, lang, dir, chars, s.bold and 'bold' or 'regular'))
        if new_lang and not engine.use_dict(dir) then
            assert(load_dict(engine, dir, chars, handles, s))
        else
            assert(engine.update_texpos(resolve(handles)))
        end
        state.handles, state.last = handles, dfhack.textures.getTexposByHandle(handles[#handles])
    end
    if new_weight or s.overlay_size ~= cur.overlay_size then
        assert(typeface(engine, dir, chars, s))
    end
    if new_lang then
        if state.names_ok then assert(engine.load_names(dir .. 'names.tsv')) end
        assert(engine.load_translit(dir .. 'translit.tsv'))
        state.mascot = load_mascot(engine, lang)
        state.buttons = load_buttons(engine, lang)
        if state.sync_buttons then state.sync_buttons() end
    end
    state.lang, state.dir, state.chars = lang, dir, chars
    engine.set_overlay(s.overlay and state.overlay_ok and 1 or 0)
    engine.set_translit(s.names and 1 or 0)
    assert(engine.set_options(options(s)))
    -- 算好的譯文與段落、提示的畫字計畫照新設定重算（世界生成名稱查的時候就照目前語言的字表組，不用重新登記）
    engine.refresh()
    state.current = s
end

-- 套用 dflang.json 的設定（設定視窗、dflang 指令改了以後呼叫，見 lua/dflang.lua），不必重開遊戲。回傳 true 表示有設定要重開遊戲才生效：
-- 改用其他翻譯 MOD（dflang lang off），重開之前照舊翻譯，其他設定照套。
-- 換語言、字重要註冊新的字圖集，DFHack 正在讀取時註冊不了（見 textures_ready）：這兩項先照舊、其他照新設定，記下 state.pending，
-- 畫面切換或世界載入後再套用一次（見 start 的 onStateChange）。
-- 中途出錯（讀不到檔案）時換回原本的語言與設定（都載入過，從快取取），再拋出錯誤
local function apply()
    local state = dfhack.BASE_G.DFLANG
    local config = json.open(CONFIG_FILE).data
    local want = wanted(config)
    local lang = config.lang == 'off' and state.lang or chosen_lang(state.engine, config)
    state.pending = not atlases[atlas_name(lang, want.bold and 'bold' or 'regular')] and not textures_ready() or nil
    if state.pending then
        lang, want.bold = state.lang, state.current.bold
    end
    local prev_lang, prev = state.lang, state.current
    local ok, err = pcall(use, state, lang, want)
    if not ok then
        use(state, prev_lang, prev, true)
        if err ~= LOADING then error(err, 0) end
        state.pending = true
    end
    return config.lang == 'off'
end

-- 冒險者與隊伍成員的原名：問候句（FUN_14067d390 L900567-900580「Hello, Dolil.」）直接拿 first_name、不經組原名的函式，
-- 只有碰巧組過整個原名時才認得。note_native 同時登記整個原名與第一個字（engine/src/names.rs），所以單獨的「Dolil」也查得到。
-- 沒有語言的名字照上面人物的做法，只收單一個字的。讀檔（世界載入）時冒險者的單位可能還沒載入，讀進地圖時再跑一次（見 start 的 onStateChange）
local function note_adventurers(engine)
    local names = {}
    local adv = dfhack.world.getAdventurer()
    if adv then table.insert(names, adv.name) end
    local party = df.global.adventure.interactions
    for _, list in ipairs{party.party_core_members, party.party_extra_members} do
        for _, id in ipairs(list) do
            local f = df.historical_figure.find(id)
            if f then table.insert(names, f.name) end
        end
    end
    for _, name in ipairs(names) do
        if name.has_name then
            local s = dfhack.translation.translateName(name, false)
            if name.language >= 0 or not s:find(' ', 1, true) then engine.note_native(s) end
        end
    end
end

-- 世界裡的名字（勢力、據點、神器、地區、樂曲／詩／舞蹈形式、戰爭與戰役、小隊、人物…）讀檔時一次交給引擎登記：書名、清單裡嵌的名字遊戲不會再組，
-- 沒畫過的原本查不到（著作「Errors In Estrur Plaguesevere」「Question The Chant of Drumming」；DFHack gui/autotraining 的小隊名
-- 用 translateName 組、沒開過小隊畫面時遊戲沒組過）。英文照 DFHack 的 translateName，和遊戲組的一樣。小隊的別名（alias）是玩家取的，不登記（見 player_names）。
-- 人物最多、放最後：引擎登記到上限的一半就回傳 false，停在那裡
local function note_world_names(engine)
    local w = df.global.world
    local data = w.world_data
    local function note(name)
        return not name.has_name or engine.note_name(select(2, df.sizeof(name)), dfhack.translation.translateName(name, true))
    end
    -- 原名：戰報只寫神器的原名（「with his Sherikdan」）；樂器名是世界生成的原生語言字（工坊的「Assemble astesh」「Make bukog hammers」）。
    -- 沒有原生語言的名字（language -1）不是原名：書冊、卷軸類神器（九成以上）的名字是英文書名（first_name「Fortress Within Reason」），
    -- 記了以後書名的第一個字也算原名，句型的片段會把 The、Fortress 照抄（「哥布林Fortress」）
    for _, a in ipairs(w.artifacts.all) do
        if a.name.has_name and a.name.language >= 0 then engine.note_native(dfhack.translation.translateName(a.name, false)) end
    end
    -- 沒有語言的人物與文明（狗頭人）名字只有一個字，英文名就是原名（「Chrakadogus」「Krukudufirsnus」）：登記成原名，名字音譯開著時才音譯得出來。
    -- 人物的英文名在最後一段登記，到名稱表上限的一半會停，所以這裡另外跑一次
    for _, list in ipairs{w.history.figures, w.entities.all} do
        for _, f in ipairs(list) do
            if f.name.has_name and f.name.language < 0 then
                local s = dfhack.translation.translateName(f.name, false)
                if not s:find(' ', 1, true) then engine.note_native(s) end
            end
        end
    end
    -- 句子再提到同一個人時只寫名（「In 100, Jasmuk became …」）。遊戲直接拿 first_name、第一個字母大寫，不受 DFHack 的綽號設定影響
    for _, f in ipairs(w.history.figures) do
        local name = f.name
        if name.has_name and name.language >= 0 and name.first_name ~= '' then
            engine.note_first((name.first_name:gsub('^%l', string.upper)))
        end
    end
    for _, d in ipairs(w.raws.itemdefs.instruments) do
        engine.note_native(d.name)
        engine.note_native(d.name_plural)
    end
    -- 原名放在其他原名後面登記：原名表滿了會整批清掉，最後登記的冒險者才留得住。欄位改版讀不到時只略過這一項
    local adv_ok, adv_err = pcall(note_adventurers, engine)
    if not adv_ok then fail('登記冒險者的名字時出錯（%s），問候句裡的名字照原文', adv_err) end
    -- 只有一個字的書名（「Perishment」）：單獨畫出的單字是這個世界的書名時才當書名翻，整批換掉上一個世界的（見 engine/src/names.rs 的 set_titles）
    local titles = {}
    for _, wc in ipairs(w.written_contents.all) do
        if wc.title ~= '' and not wc.title:find(' ', 1, true) then table.insert(titles, wc.title) end
    end
    engine.set_titles(table.concat(titles, '\n'))
    for _, list in ipairs{w.entities.all, data.sites, w.artifacts.all, data.regions, data.underground_regions,
                          data.landmasses, data.mountain_peaks, data.rivers, w.musical_forms.all, w.poetic_forms.all,
                          w.dance_forms.all, w.identities.all, w.squads.all} do
        for _, x in ipairs(list) do
            if not note(x.name) then return end
        end
    end
    for _, site in ipairs(data.sites) do
        for _, b in ipairs(site.buildings) do
            if not note(b.name) then return end
        end
    end
    -- 事件集合只有戰爭、戰役有名字（傳說頁的連結「Rislu Strepuv, "The Sieges of Scolding"」）
    local named = {[df.history_event_collection_type.WAR] = true, [df.history_event_collection_type.BATTLE] = true}
    for _, ec in ipairs(w.history.event_collections.all) do
        if named[ec:getType()] and not note(ec.name) then return end
    end
    for _, f in ipairs(w.history.figures) do
        if not note(f.name) then return end
    end
end

-- 玩家取的名字照原樣畫（見 engine/src/names.rs 的 set_player_names）：倉儲區、區域、活動區、工作細項、警戒狀態、制服、居民的自訂職業、
-- 本要塞的小隊與小隊排程每個月的名稱（「Dense Training」）。讀不到的一類（欄位隨版本改了）略過，其他照收
local function player_names()
    local names = {}
    local function add(s)
        if type(s) == 'string' and s ~= '' then table.insert(names, s) end
    end
    local function each(list, field)
        pcall(function()
            for _, x in ipairs(list()) do add(x[field]) end
        end)
    end
    local buildings, plotinfo = df.global.world.buildings.other, df.global.plotinfo
    each(function() return buildings.STOCKPILE end, 'name')
    each(function() return buildings.ANY_ZONE end, 'name')
    each(function() return plotinfo.burrows.list end, 'name')
    each(function() return plotinfo.labor_info.work_details end, 'name')
    each(function() return plotinfo.alerts.routines end, 'name')
    each(function() return plotinfo.main.fortress_entity.uniforms end, 'name')
    each(function() return dfhack.units.getCitizens() end, 'custom_profession')
    local function squads()
        local list = {}
        for _, id in ipairs(plotinfo.main.fortress_entity.squads) do table.insert(list, df.squad.find(id)) end
        return list
    end
    each(squads, 'alias')
    each(function()
        local months = {}
        for _, squad in ipairs(squads()) do
            for _, routine in ipairs(squad.schedule.routine) do
                for m = 0, 11 do table.insert(months, routine.month[m]) end
            end
        end
        return months
    end, 'name')
    return table.concat(names, '\n')
end

-- 第三方模組的名稱、作者、說明（標題的模組管理員、建立世界與競技場的模組選擇）照原文：沒有讀進地圖時代替玩家取的名字送給引擎，
-- 模組畫面上和字典同字的也照原文（見 engine/src/dict.rs 的 keeps_player_name）。原版模組（flags.vanilla）照翻。
-- 建立世界與競技場的模組清單一列是「名稱 版本」（FUN_140df5e90）：原版的由句型 {@1} {#2}.{#3} 翻（data/rules/worldgen.tsv），
-- 第三方的整列也送，名稱和字典同字時才不會被那條句型翻掉
local function mod_texts()
    local texts = {}
    for _, m in ipairs(df.global.game.mod_manager.mod_header) do
        if not m.flags.vanilla then
            for _, s in ipairs({m.name, m.author, m.description, m.steam_title, m.steam_description}) do
                if s ~= '' then table.insert(texts, s) end
            end
            if m.name ~= '' and m.displayed_version ~= '' then table.insert(texts, m.name .. ' ' .. m.displayed_version) end
        end
    end
    return table.concat(texts, '\n')
end

-- 標題畫面讀檔清單的冒險者名字：存檔清單（FUN_140258c60）畫存檔標頭的 fort_name，冒險存檔是冒險者的整個原名（「Dolil Bistkashurde」，
-- 沒有英文名部分，句型收不到）。讀檔前世界還沒載入、遊戲也沒組過這個原名，登記成原名，名字音譯開著時才音譯得出來。
-- 列舉在函式裡取：DFHack 改版少了哪一項時只有這裡出錯（pcall），不會讓整個載入器失敗
local function note_save_names(engine)
    local title = dfhack.gui.getDFViewscreen(true)
    if not df.viewscreen_titlest:is_instance(title) then return end
    local adventure = {[df.game_type.ADVENTURE_MAIN] = true, [df.game_type.ADVENTURE_WORLD_DEBUG] = true}
    for _, list in ipairs{title.savegame_header, title.savegame_header_world, title.savegame_header_game} do
        for _, h in ipairs(list) do
            if adventure[h.gametype] and h.fort_name ~= '' then engine.note_native(h.fort_name) end
        end
    end
end

-- 遊戲沒有改名事件：每 100 幀重送一次，內容沒變引擎不動。讀進地圖時送玩家取的名字，其他時候（標題、建立世界）送模組的。
-- 換了（讀檔後第一次、玩家改名）就清掉翻好的快取與段落計畫：翻好的整句不會因為名稱表換版本重算（engine.refresh）。
-- 沒有載入世界時順便登記存檔清單的冒險者名字（見 note_save_names；同一個名字只換一次名稱表版本）
local function track_player_names(engine)
    local saves_ok = true
    local function send()
        local ok, list = pcall(dfhack.isMapLoaded() and player_names or mod_texts)
        if ok and engine.set_player_names(list) then engine.refresh() end
        if saves_ok and not dfhack.isWorldLoaded() then
            local err
            saves_ok, err = pcall(note_save_names, engine)
            if not saves_ok then fail('登記存檔清單的冒險者名字時出錯（%s），存檔清單的冒險者名字照原文', err) end
        end
        dfhack.timeout(100, 'frames', send)
    end
    send()
end

local function start()
    if dfhack.BASE_G.DFLANG then return end
    local mod = mod_dir(MOD_ID)
    if not mod then return stop('files', '找不到本 MOD 的目錄（%s）', MOD_ID) end
    base = mod .. 'dflang/'
    local config = json.open(CONFIG_FILE).data
    keep_old_lang(config)
    local other = conflict()
    -- 選了改用的翻譯 MOD 已經移除：照常啟用（照系統判斷語言），免得玩家以為本 MOD 壞了
    if config.lang == 'off' and other then
        return fail('已設定為改用 %s，本 MOD 不啟用（dflang lang zh-Hant 或 zh-Hans 可改回）', other.name)
    end

    local open, err = package.loadlib(base .. 'dflang.dll', 'luaopen_dflang')
    if not open then return stop('files', '載入引擎失敗：%s', err) end
    local engine = open()
    if not engine then return stop('version', '引擎找不到 DFHack 的 lua53.dll') end
    local lang = chosen_lang(engine, config)
    started = {engine = engine, lang = lang}
    if other then
        fail('偵測到 %s：兩個翻譯引擎會攔同一批函式，本 MOD 不啟動；標題畫面會說明怎麼切換。', other.name)
        return notify(other, engine, lang)
    end
    -- 之前選過「關閉 DFI18n」的：遮蔽資料夾換成現在的版本號（見 dflang.lua 的 update_hide_dfi18n）
    dflang().update_hide_dfi18n()

    local layout, missing = gps_layout()
    if not layout then return stop('version', '這版 DFHack 的 gps 沒有欄位 %s', missing) end
    local ok
    ok, err = engine.set_layout(layout)
    if not ok then return stop('version', '%s', err) end
    -- 出發準備畫面的分頁標籤逐字畫成字型表的貼圖；引擎要知道字型表在哪才認得出來。拿不到就只有那幾個標籤維持英文
    local fonts_ok, small, large = pcall(function()
        local font = df.global.init.font
        return select(2, font.small_font_texpos:sizeof()), select(2, font.large_font_texpos:sizeof())
    end)
    if fonts_ok then fonts_ok, err = engine.set_fonts(small, large) else err = small end
    if not fonts_ok then fail('找不到遊戲字型表（%s），出發準備畫面的分頁標籤維持英文', err) end
    local hooks = {table.unpack(HOOKS)}
    local mtb = mtb_layout()
    if mtb and engine.set_mtb_layout(mtb) then
        table.insert(hooks, 'mtb_set_width')
    else
        fail('這版 DFHack 沒有段落結構定義，教學與說明文字維持英文')
    end
    local ctb = ctb_layout()
    local ctb_ok = ctb and engine.set_ctb_layout(ctb)
    if not ctb_ok then fail('這版 DFHack 沒有彩色文字框的結構定義，人物頁的想法與性格維持英文') end
    local name = name_layout()
    local names_ok = name and engine.set_name_layout(name)
    if not names_ok then fail('這版 DFHack 沒有名稱的結構定義，世界生成的名稱維持英文') end

    -- 字圖集、整句貼圖的字型與字身（設定視窗的字重、中文字型大小；段落量字寬也照它），再載入字典：
    -- 「也翻成中文」的選項（按鍵名、配樂曲名、段落缺句時其餘照翻）一起交給引擎，名字音譯見下面。之後都可以在遊戲中途改（見 apply）
    local s = wanted(config)
    local dir = lang_dir(lang)
    local chars = glyph_chars(dir)
    if not chars then return stop('files', '%sglyphs.txt 是空的', dir) end
    local handles
    handles, err = atlas(engine, lang, dir, chars, s.bold and 'bold' or 'regular')
    if not handles then return stop(err == LOADING and 'other' or 'files', '%s', err) end
    ok, err = typeface(engine, dir, chars, s)
    if not ok then return stop('files', '%s', err) end
    local loaded, rules, screens = load_dict(engine, dir, chars, handles, s)
    if not loaded then return stop('files', '%s', rules) end
    if names_ok then
        local words
        words, err = engine.load_names(dir .. 'names.tsv')
        if not words then
            fail('%s；世界生成的名稱維持英文', err)
            names_ok = false
        end
    end
    -- 原生語言的名字音譯（見引擎 translit.rs）：音譯表一律載入，開關照設定、隨時可切；載不到只有原名照原文
    local syllables
    syllables, err = engine.load_translit(dir .. 'translit.tsv')
    if not syllables then fail('%s；原名照原文', err) end
    engine.set_translit(s.names and 1 or 0)

    local kind
    ok, err, kind = attach_hooks(engine, hooks)
    if not ok then return stop(kind, '%s', err) end
    -- 提示框等自動換行的文字：wrap_lines 實際切行（wrap_text 只登記位址，enable 時用來補做遊戲啟動時就切好的提示）；找不到只有這些維持英文
    ok, err = attach_hooks(engine, {'wrap_text', 'wrap_lines'})
    if not ok then fail('%s；提示框文字維持英文', err) end
    -- 遊戲截成「開頭...」的清單字串：記下截短前的原文來翻；找不到只有截短的字串維持英文
    ok, err = attach_hooks(engine, {'string_resize'})
    if not ok then fail('%s；截短的清單字串維持英文', err) end
    -- 冒險者開局畫面的外觀、性格段落（遊戲自己切行）；找不到只有這幾段維持英文
    ok, err = attach_hooks(engine, {'adv_appearance', 'adv_personality'})
    if not ok then fail('%s；冒險者開局畫面的外觀與性格維持英文', err) end
    -- 冒險模式選擇命運畫面的說明框（53.17 起「平凡」那框的切行被編譯器內嵌）；找不到只有那框維持英文
    ok, err = attach_hooks(engine, {'adv_fate'})
    if not ok then fail('%s；選擇命運畫面「平凡」的說明維持英文', err) end
    -- 冒險模式上方的訊息框（交談紀錄，遊戲自己切行）；找不到只有這個框維持英文
    ok, err = attach_hooks(engine, {'adv_log', 'adv_talk_log'})
    if not ok then fail('%s；冒險模式的交談紀錄維持英文', err) end
    -- 冒險模式的通知清單（整份通知，遊戲自己切行）；找不到只有這份清單的多行通知維持英文
    ok, err = attach_hooks(engine, {'adv_announcements'})
    if not ok then fail('%s；冒險模式通知清單的多行通知維持英文', err) end
    ok, err = attach_hooks(engine, {'text_multiline'})
    if not ok then fail('%s；要塞警報紀錄改為逐行翻譯', err) end
    -- 遊戲自己切行的幾處：工坊新增任務提示框的條件（字從中間切開）、世界地圖的據點歷史、交易時神器的商人台詞；找不到只有這幾處維持原樣
    ok, err = attach_hooks(engine, {'tool_tip'})
    if not ok then fail('%s；工坊提示框被切開的長條件維持英文', err) end
    ok, err = attach_hooks(engine, {'world_site_history'})
    if not ok then fail('%s；世界地圖據點歷史的多行事件維持英文', err) end
    ok, err = attach_hooks(engine, {'trade_artifact_speech'})
    if not ok then fail('%s；交易時神器的商人台詞維持英文', err) end
    -- 拼音搜尋：遊戲搜尋框比對清單項目的 std::string::find，以及輸入框打字的函式（見 engine/src/pinyin.rs）；找不到只有搜尋照舊只比英文
    ok, err = attach_hooks(engine, {'stock_string_find', 'text_input'})
    if not ok then fail('%s；搜尋框只比英文', err) end
    -- DFHack 自己的段落排版（dfhack.gui.showPopupAnnouncement 的彈出視窗不經遊戲的 mtb_set_width）：照 dfhack.dll 的匯出名找
    if mtb then
        local addr = engine.dfhack_export('MTB_set_width@Gui@DFHack')
        if addr then ok, err = engine.attach('dfhack_mtb_set_width', addr) else ok, err = nil, '找不到 dfhack.dll 的 MTB_set_width' end
        if not ok then fail('%s；DFHack 彈出視窗的段落維持英文', err) end
    end
    -- 彩色文字框（人物頁的想法、記憶、性格）；找不到只有這些維持英文
    if ctb_ok then
        ok, err = attach_hooks(engine, {'ctb_add_string'})
        if not ok then fail('%s；人物頁的想法與性格維持英文', err) end
    end
    -- 世界生成的名稱（攔遊戲把名字轉成英文的函式）；找不到只有名稱維持英文
    if names_ok then
        ok, err = attach_hooks(engine, {'translate_name'})
        if not ok then fail('%s；世界生成的名稱維持英文', err) end
    end
    -- 原名（攔遊戲把名字轉成原文的函式）：名字音譯關著也掛，記下的原名在打開選項時就查得到音譯；找不到只有原名照原文
    if syllables then
        ok, err = attach_hooks(engine, {'native_name'})
        if not ok then fail('%s；原名照原文', err) end
    end
    -- 整句貼圖：畫面上的字改用本包的字型、照字寬整句畫（見 engine/src/overlay.rs）。預設開啟，設定視窗或
    -- dflang overlay off 隨時改回一字兩格的字圖。掛不上時一律一字兩格
    ok, err = attach_hooks(engine, {'render_things'})
    if ok then ok, err = engine.overlay_install(select(2, df.sizeof(df.global.enabler.renderer))) end
    local overlay_ok = ok
    if not overlay_ok then fail('%s；整句貼圖不能用，改用一字兩格的字圖', err) end
    engine.set_overlay(s.overlay and overlay_ok and 1 or 0)
    ok, err = engine.enable()
    if not ok then return stop('other', '%s', err) end
    -- DFHack 自己的視窗（overlay、gui/ 腳本）不經遊戲的畫字函式：包住 dfhack.screen.paintString，有譯文就畫影子字串
    -- （格數照英文，版面、點擊不變）再貼字圖。引擎啟用時就裝，趕在腳本把它存成區域變數之前（gui/load-screen.lua）
    local stamp = stamper(engine)
    install_paint_string(engine, stamp)
    install_wrap(engine)
    install_tab(engine, stamp)
    install_label(engine, stamp)
    install_frame()
    install_read_tile(engine)
    install_search(engine)
    install_ime()
    install_typing()
    local fields, search = typed_fields()
    engine.set_typed_fields(table.concat(fields, ' '))
    engine.set_search_fields(table.concat(search, ' '), textbox_fields())
    -- 依畫面套用的譯文要知道現在在哪個畫面：每幀把 DFHack 的焦點字串告訴引擎（'frames' 計時器在世界卸載後也繼續）。
    -- DFHack 的視窗開著時（焦點是 dfhack/…）也加上底下遊戲畫面的焦點：遊戲照樣畫的上方資訊列（「酒類」）才不會換成別的譯法。
    -- 只在那時才找底下的畫面：dfhack.gui 每呼叫一次約 40 µs，計時器每個模擬幀都跑。傳說畫面另外送篩選框的字（見 legends_filter）
    if screens > 0 then
        local last_typed, last_addr = '', 0
        local function track_focus()
            local focus = dfhack.gui.getCurFocus(true)
            if (focus[1] or ''):find('^dfhack/') then
                local dfvs = dfhack.gui.getDFViewscreen(true)
                for _, f in ipairs(dfvs and dfhack.gui.getFocusStrings(dfvs) or {}) do table.insert(focus, f) end
            end
            engine.set_focus(table.concat(focus, '\n'))
            local typed, addr = legends_filter(focus[1] or '')
            if typed ~= last_typed or addr ~= last_addr then
                last_typed, last_addr = typed, addr
                engine.set_typed_text(typed, addr)
            end
            dfhack.timeout(1, 'frames', track_focus)
        end
        track_focus()
    end
    if json.open(CONFIG_FILE).data.misses then
        ok, err = engine.log_misses(MISSES_FILE)
        if not ok then fail('無法記錄未翻譯字串：%s', err) end
    end

    -- 每字九張，保留範圍（約 8,800 張可用）放不下，後面的落在 DFHack 的動態範圍：遊戲重載貼圖後 texpos 會變，
    -- 最後一張一定在動態範圍（或全部都在保留範圍、永遠不變），看它就知道要不要重查。
    -- handles、chars、dir、lang 是目前用的字圖集與語言（遊戲中途換字重、語言時換，見 use）；current 是目前套用的設定
    local state = {engine = engine, lang = lang, version = VERSION, dir = dir, config = CONFIG_FILE, chars = chars,
                   handles = handles, last = dfhack.textures.getTexposByHandle(handles[#handles]),
                   mascot = load_mascot(engine, lang), buttons = load_buttons(engine, lang),
                   current = s, names_ok = names_ok, overlay_ok = overlay_ok, apply = apply}
    -- 工作指令按鈕的中文圖跟著翻譯開關（dflang on|off、設定視窗的「Show translation」也叫它）
    state.sync_buttons = function() place_buttons(engine, engine.status().enabled and state.buttons or nil) end
    state.sync_buttons()
    dfhack.BASE_G.DFLANG = state
    track_player_names(engine)
    local noted_figures = 0
    dfhack.onStateChange.dflang = function(sc)
        -- 冒險者的單位在讀進地圖時才有（世界載入時可能還沒有），再登記一次（見 note_adventurers）
        if sc == SC_MAP_LOADED and state.names_ok then
            local ok, err = pcall(note_adventurers, engine)
            if not ok then fail('登記冒險者的名字時出錯（%s），問候句裡的名字照原文', err) end
            return
        end
        if sc ~= SC_VIEWSCREEN_CHANGED and sc ~= SC_WORLD_LOADED and sc ~= SC_WORLD_UNLOADED then return end
        state.sync_buttons()
        local now = dfhack.textures.getTexposByHandle(state.handles[#state.handles])
        if now ~= state.last then
            state.last = now
            engine.update_texpos(resolve(state.handles))
        end
        -- 遊戲讀取時擱著的換語言、字重（見 apply）：畫面切換、世界載入後再試
        if state.pending then
            local ok, err = pcall(apply)
            if not ok then
                state.pending = nil
                fail('%s', err)
            end
        end
        -- 從標題開既有的世界（傳說、新的要塞或冒險）時，世界載入的通知時人物還沒讀進來：進遊戲前（沒有地圖）換畫面時人數變了就再登記一次
        if state.names_ok and (sc == SC_WORLD_LOADED or sc == SC_VIEWSCREEN_CHANGED and dfhack.isWorldLoaded()
            and not dfhack.isMapLoaded() and #df.global.world.history.figures ~= noted_figures) then
            noted_figures = #df.global.world.history.figures
            local ok, err = pcall(note_world_names, engine)
            if not ok then fail('登記世界裡的名字時出錯（%s），沒畫過的名字維持英文', err) end
        end
        -- 上一個世界的玩家取的名字、單字書名不留到標題畫面與下一個世界；照它們翻好的快取一起清掉
        if sc == SC_WORLD_UNLOADED then
            engine.set_player_names('')
            engine.set_titles('')
            engine.refresh()
        end
    end
    log('已啟用：%d 條譯文、%d 條句型、%d 個字圖', loaded, rules, utf8.len(chars))
end

local ok, err = pcall(start)
if not ok then
    -- 丟錯時可能已經登記成在跑（start 的最後幾行）：收回，當成沒啟動
    dfhack.BASE_G.DFLANG = nil
    dfhack.onStateChange.dflang = nil
    stop('other', '啟動失敗：%s', err)
end
if failure then
    local engine = started and started.engine
    -- 啟用途中或啟用後才失敗：遊戲的 hook 關掉、畫面回英文；沒啟用過的引擎呼叫了也沒事
    if engine then engine.disable() end
    notify_failure(failure, engine, started and started.lang)
end

-- 設定視窗的快捷鍵：只在記憶體註冊、不寫進 init 檔，MOD 移除後下次啟動就沒有（玩家在 gui/keybinds 存過檔的除外，
-- 按了只會顯示找不到指令）。已經有綁到同一個指令的（玩家自己存的鍵）就不再加。
-- 讓位給其他翻譯 MOD 時也註冊：視窗裡可以改回 DFLang
local HOTKEY, HOTKEY_COMMAND = 'Ctrl-Shift-L', 'dflang ui'
local function bind_hotkey()
    for _, bind in ipairs(dfhack.hotkey.listAllKeybinds()) do
        if bind.command == HOTKEY_COMMAND then return end
    end
    if not dfhack.hotkey.addKeybind(HOTKEY, HOTKEY_COMMAND) then fail('無法註冊快捷鍵 %s', HOTKEY) end
end
ok, err = pcall(bind_hotkey)
if not ok then fail('無法註冊快捷鍵 %s：%s', HOTKEY, err) end

-- DFHack overlay 會掃描所有模組腳本的 OVERLAY_WIDGETS；玩家可在 gui/overlay 移動或關閉這個圖示。引擎沒在跑（讓位給其他翻譯 MOD）時不畫
local overlay = require('plugins.overlay')

local function active() return dfhack.BASE_G.DFLANG end

MascotOverlay = defclass(MascotOverlay, overlay.OverlayWidget)
MascotOverlay.ATTRS{
    -- gui/overlay 照 CP437 畫說明：寫英文，譯文在 data/strings/dflang_ui.tsv
    desc = 'DFLang mascot on the title page; click it to open the Chinese translation settings.',
    default_pos = {x = 21, y = -5},
    default_enabled = true,
    viewscreens = 'title/Default',
    frame = {w = 16, h = MASCOT_ROWS},
}

-- 畫在頂層（screentexpos_top）：主層有貼圖的格子會先填底色，圖片透明處會變成黑框；頂層直接疊在標題背景上。
-- 標題畫面本來沒開頂層，要設 top_in_use；遊戲每幀會清空頂層，離開標題畫面後不會殘留。
function MascotOverlay:onRenderBody()
    local state = active()
    local mascot = state and state.mascot
    if not mascot then return end
    local gps, rect = df.global.gps, self.frame_rect
    gps.top_in_use = true
    for i, handle in ipairs(mascot.handles) do
        local x, y = rect.x1 + (i - 1) % mascot.cols, rect.y1 + (i - 1) // mascot.cols
        if x < gps.dimx and y < gps.dimy then
            local index = x * gps.dimy + y
            gps.screentexpos_top[index] = dfhack.textures.getTexposByHandle(handle)
            gps.screentexpos_top_flag[index] = 0
        end
    end
end

-- 點吉祥物開設定視窗（同 Ctrl-Shift-L）。呼叫本包的 dflang.lua，不經腳本路徑（新舊版、已合併的簡中項目可能同時在路徑上）
function MascotOverlay:onInput(keys)
    local state = active()
    if keys._MOUSE_L and state and state.mascot and self:getMousePos() then
        dflang().show_ui()
        return true
    end
end

-- 名牌正下方提示設定視窗的快捷鍵，樣式照 DFHack 標題畫面的「?: 快速入門指南」（綠色按鍵名＋白字、黑底）；點一下也開視窗。
-- 顯示實際綁到 dflang ui 的鍵（玩家可能改綁），沒有綁定就不畫。三段各自畫，說明那段由引擎查字典畫成中文；
-- 黑底照英文的格數畫，英文寫短一點，中文後面才不會拖一長段黑底
local HINT_TEXT = 'DFLang settings'

local function bound_key()
    for _, bind in ipairs(dfhack.hotkey.listAllKeybinds()) do
        if bind.command == HOTKEY_COMMAND then return (bind.spec:gsub('@.*', '')) end
    end
end

HintOverlay = defclass(HintOverlay, overlay.OverlayWidget)
HintOverlay.ATTRS{
    desc = 'DFLang hotkey hint on the title page: the key that opens the Chinese translation settings.',
    default_pos = {x = 21, y = -4},
    default_enabled = true,
    viewscreens = 'title/Default',
    frame = {w = 48, h = 1},
}

function HintOverlay:onRenderBody(dc)
    local key = active() and bound_key()
    if not key then return end
    dc:pen(COLOR_LIGHTGREEN):string(key):pen(COLOR_WHITE):string(': '):string(HINT_TEXT)
end

function HintOverlay:onInput(keys)
    if keys._MOUSE_L and active() and self:getMousePos() then
        dflang().show_ui()
        return true
    end
end

OVERLAY_WIDGETS = {mascot = MascotOverlay, hint = HintOverlay}
