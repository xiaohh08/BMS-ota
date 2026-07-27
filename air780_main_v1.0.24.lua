-- PROJECT 和 VERSION 是合宙 LuaTools 项目管理打包脚本区所必需的字段
PROJECT = "JK_BENFU_4G_OTA"
VERSION = "1.0.24"   -- 1.0.24:OTA_CHUNK 128->512 + OTA_FRAME_GAP 40->10, BMS 死循环已修, 安全提速~16x

-- 加载 LuatOS 多任务框架；脚本最后必须调用 sys.run()，否则任务不启动、VM 直接退出
sys = require("sys")
-- mcu / json 都是核心库，LuatOS 已自动加载，不需要 require

-- ================= Lua 自升级 bootstrap（安全回滚） =================
-- 启动顺序: 先尝试从候选目录下的 app.lua 运行 OTA 推送的新版；若该文件语法/运行出错，
--           自动清除 active 标记并回退到本文件内置的"最后已知良好"应用（即下面全部逻辑）。
-- 远程升级: 往 <root>/lua/ota 发 URL 或 base64 新脚本；发 "rollback" 回退到烧录版。
-- 注意: 不同固件 /luadb 可能只读, 故并列尝试多个候选目录, 找到第一个可写即用之。
local OTA_CANDIDATE_DIRS = {"/luadb", "/", "/lua", "/data"}
local function ota_app_file(dir)    return dir .. "/app.lua"  end
local function ota_active_file(dir) return dir .. "/.active"  end

local function read_file(path)
    local f = io.open(path, "r"); if not f then return nil end
    local c = f:read("*a"); f:close(); return c
end
local function validate_lua(path)
    local f = io.open(path, "r"); if not f then return nil, "open" end
    local c = f:read("*a"); f:close()
    if not c or #c < 100 then return nil, "too short" end
    local ok, fn = pcall(load, c, "@" .. path)   -- 仅编译校验, 不执行
    if not ok or type(fn) ~= "function" then return nil, tostring(fn) end
    return fn
end
-- 目录是否可写(写个临时文件再删掉)
local function dir_writable(dir)
    local t = dir .. "/.wtest"
    local f = io.open(t, "w")
    if not f then return false end
    f:write("1"); f:close()
    pcall(os.remove, t)
    return true
end
local function ota_writable_dirs()
    local lst = {}
    for _, d in ipairs(OTA_CANDIDATE_DIRS) do
        if dir_writable(d) then lst[#lst + 1] = d end
    end
    return lst
end
-- 扫描候选目录, 返回 (fn, dir) 或 nil
local function find_active_app()
    for _, dir in ipairs(OTA_CANDIDATE_DIRS) do
        if read_file(ota_active_file(dir)) == "app" then
            local fn, err = validate_lua(ota_app_file(dir))
            if fn then return fn, dir end
            log.warn("lua_ota", dir .. " app.lua 校验失败, 清除: " .. tostring(err))
            pcall(os.remove, ota_active_file(dir))
        end
    end
    return nil
end
local function boot_from_app()
    local fn, dir = find_active_app()
    if not fn then return false end
    log.info("lua_ota", "从 " .. dir .. "/app.lua 启动新版本")
    local ok, e = pcall(fn)   -- 执行业务(内部 sys.run 阻塞); 出错则回退
    if not ok then
        log.warn("lua_ota", "app.lua 运行失败, 回退烧录版: " .. tostring(e))
        pcall(os.remove, ota_active_file(dir))
        return false
    end
    return true   -- app 已接管, 不会返回
end
-- 防递归: 被委托的 app.lua 再次执行本块时跳过委托(直接跑业务)
if not _G.__LUA_OTA_DELEGATED then
    _G.__LUA_OTA_DELEGATED = true
    if boot_from_app() then
        return   -- 已交由 app.lua 运行
    end
    _G.__LUA_OTA_DELEGATED = false
end

-- base64 解码(纯 Lua, 无外部依赖), 用于直接把脚本内容经 MQTT 推送
local B64_TAB = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64dec(s)
    s = tostring(s):gsub("[^%w+/=]", "")
    local out, val, bits = {}, 0, 0
    for i = 1, #s do
        local ch = s:sub(i, i)
        if ch ~= "=" then
            local v = B64_TAB:find(ch, 1, true)
            if not v then return nil end
            val = val * 64 + (v - 1)
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                out[#out + 1] = string.char((val >> bits) & 0xFF)
                val = val & ((1 << bits) - 1)   -- 保留剩余低位, 防止高位污染
            end
        end
    end
    return table.concat(out)
end

-- =============================================================================
-- Air780 LuatOS 主程序 (用于 OTA 加速 + MQTT 桥接)
-- 设备: Air780EG / Air780EP 系列 (合宙 4G Cat.1 bis)
-- 作用:
--   1. 4G 联网 (mobile)
--   2. MQTT 客户端 -> broker.emqx.io:1883, 订阅 jk4g/BCEDDC020F3C/#
--   3. 收到 ota 话题 -> 原生 http 下载(32KB 缓冲) -> UART 流式发给 ESP32(带 ACK 流控)
--   4. ESP32 发来的上行数据(遥测/状态/日志) -> 转发到对应 MQTT 话题
--   5. 下行命令(charger/cmd, bms/cmd, at/cmd) -> 转发给 ESP32
--   6. 本机 Lua 自升级: 话题 <root>/lua/ota 收 URL 或 base64 新脚本 -> 写 /luadb/app.lua 并安全重启(语法/运行出错自动回退到烧录版)
--
-- 与 ESP32 端 luatos_link 共用同一套 UART 协议 (见 README_搭建指南.md)
-- 注意: 烧录本脚本后, Air780 不再响应 AT 指令, 4G 联网/MQTT/OTA 全部由本脚本接管。
-- =============================================================================

-- ------------------------- 配置区 -------------------------
local MQTT_BROKER   = "broker.emqx.io"   -- 公网 IPv4 broker (设备蜂窝仅 IPv4, NAS IPv6 不可达); NAS 集成由 EMQX Bridge 完成
local MQTT_PORT     = 1883
local MQTT_CLIENT   = "JK-BENFU-BCEDDC020F3C"
local MQTT_USER     = "jk"
local MQTT_PASS     = "jkpass"
local TOPIC_ROOT    = "jk4g/BCEDDC020F3C"
local UART_ID       = 1              -- Air780 与 ESP32 相连的 UART；EGP 外部可用 UART1(MAIN_TX/RX)，对应 ESP32 Serial1(RX18/TX17)
-- 注意：LuatOS 里 uart id 直接用数字 0/1/2/3，不是 uart.UART_1。uart0 是日志/USB 口，uart2 在 EGP 上被 GNSS 占用，外部只剩 uart1/uart3

-- OTA 流控: 每个 UART 分片后等 ESP32 回 ACK 再发下一片 (无硬件流控, 必须 ACK)
local OTA_CHUNK    = 512         -- v1.0.24:BMS死循环已修, 安全恢复512字节/帧(原128), 提速4倍
local OTA_TIMEOUT  = 8000        -- 等 ACK 超时(ms)
local OTA_MAX_RETRY = 8
local OTA_FRAME_GAP = 10         -- v1.0.24:BMS死循环已修, 安全恢复10ms(原40ms), 提速4倍
-- ESP32 OTA 临时落盘文件(根目录可写; 服务器不支持 Range 时整文件落盘, 避免大包占内存)
local OTA_TMP_FILE = "/.esp_ota.bin"

-- ------------------------- 指示灯配置 -------------------------
-- 重要: AT 固件下 NET 灯由模组固件自动闪烁; 刷成 LuatOS 后该行为消失,
--       必须由脚本自己驱动 GPIO, 否则灯永远不亮 (这就是"刷完灯灭"的原因)。
-- 合宙 Air780E/EG/EGP 系列板载 NET 灯标准接 GPIO27。
local NET_LED_PIN  = 27      -- 网络状态灯 (板载 NET 灯)

-- ------------------------- 全局状态 -------------------------
local mqttc = nil
local uart_ready = false
local ota_running = false
local ota_aborted = false   -- ESP32 主动报 JK,OTAERR 时置位, 立即中止流式下发
local seq = 0
local ota_byte_sent = 0     -- 累计已下发字节(用于失败时定位出错位置)
local last_sent_seq = -1
local last_sent_len = 0
local net_state = 0          -- 0=开机/找网中  1=4G已联网  2=MQTT已连上
local mqtt_pub               -- 前向声明: 实现在下方, LED 代码要提前引用

-- gpio.setup 返回一个函数, 调用它即可设置电平
local set_netled = gpio.setup(NET_LED_PIN, 0, gpio.PULLUP)

-- ---------- LED2 (RDY/STA 灯) 动态配置: 引脚未知, 通过 MQTT 命令在线设置 ----------
-- 用法(往话题 <root>/led/cmd 发布消息, 不用重烧脚本):
--   4         -> 把 LED2 试定为 GPIO4: RDY 灯立刻开始【持续闪烁】(0.25s亮/0.25s灭),
--                纯肉眼判断: 灯闪=这个脚对, 灯不闪=脚不对, 换个数字再试 (完全不用看串口)
--   lock      -> 停止闪烁, 锁定为当前引脚, 之后 RDY 灯跟随 MQTT 状态 (在线=常亮, 离线=灭)
--   scan      -> (备选)逐个候选 GPIO 各闪5秒, 适合同时看串口 log 定位
--   stop      -> 停止扫描/闪烁
--   off       -> 关闭 LED2 驱动
--   已确认: 本机 RDY 灯物理脚 = GPIO24 (2026-07-26 用户实测), 已写死为默认值(见下), 开机自动生效
local led2_pin = 24   -- RDY/STA 灯默认引脚 (实测 GPIO24); 设为 nil 则开机不亮, 需命令配置
local set_led2 = nil
local led_scan_running = false
local led2_test = false   -- true 时 RDY 灯持续闪烁, 供肉眼确认引脚; 主循环不再接管该灯

local function config_led2(pin)
    if led2_pin then pcall(gpio.close, led2_pin) end
    led2_pin = pin
    set_led2 = pin and gpio.setup(pin, 0, gpio.PULLUP) or nil
end

-- 开机自动把 RDY 灯锁定为 GPIO24 (用户 2026-07-26 实测确认); 之后由主循环 line149 跟随在线状态
pcall(config_led2, 24)

-- 候选引脚: 排除 GPIO27(NET灯)/18,19(与ESP32的UART1)/14,15(DBG口)/12,13(EG的GNSS串口)
local SCAN_PINS = {1, 2, 3, 4, 5, 6, 7, 20, 21, 22, 24, 25, 26}

local function led_scan()
    if led_scan_running then return end
    led_scan_running = true
    sys.taskInit(function()
        for _, p in ipairs(SCAN_PINS) do
            if not led_scan_running then break end
            mqtt_pub("log", "[LED] 正在闪 GPIO" .. p .. " (5秒), 观察 RDY 灯")
            local ok, f = pcall(gpio.setup, p, 0, gpio.PULLUP)
            if ok and f then
                for i = 1, 10 do f(1); sys.wait(250); f(0); sys.wait(250) end
                pcall(gpio.close, p)
            else
                mqtt_pub("log", "[LED] GPIO" .. p .. " 配置失败, 跳过")
            end
        end
        led_scan_running = false
        mqtt_pub("log", "[LED] 扫描结束. 找到后发数字(如 4)固定引脚")
    end)
end

function handle_led_cmd(p)
    p = tostring(p or ""):match("^%s*(.-)%s*$")
    if p == "scan" then
        mqtt_pub("log", "[LED] 开始扫描候选引脚...")
        led_scan()
    elseif p == "stop" then
        led_scan_running = false
        led2_test = false
        mqtt_pub("log", "[LED] 已停止 (扫描/闪烁)")
    elseif p == "off" then
        led2_test = false
        config_led2(nil)
        mqtt_pub("log", "[LED] LED2 已关闭")
    elseif p == "lock" or p == "ok" then
        led2_test = false
        mqtt_pub("log", "[LED] LED2 锁定为 GPIO" .. tostring(led2_pin) .. ", 之后跟随 MQTT 状态(在线常亮/离线灭)")
    else
        local n = tonumber(p)
        if n then
            led2_test = true   -- 进入"肉眼确认"模式: RDY 灯持续闪烁, 不用看串口
            config_led2(n)
            mqtt_pub("log", "[LED] LED2 试 GPIO" .. n .. ": RDY 灯应持续闪烁, 亮=对 不亮=错, 发 lock 锁定")
            sys.taskInit(function()
                while led2_test and led2_pin == n and set_led2 do
                    set_led2(1); sys.wait(250)
                    set_led2(0); sys.wait(250)
                end
            end)
        else
            mqtt_pub("log", "[LED] 未知命令: " .. p .. " (支持 scan/stop/off/lock/数字)")
        end
    end
end

-- 指示灯任务: 不同状态不同闪法, 一眼看出设备处于哪个阶段
--   找网中   : 快闪 (亮100ms / 灭400ms)
--   4G已联网 : 慢闪 (亮200ms / 灭1800ms)
--   MQTT在线 : 长亮短灭 (亮1800ms / 灭200ms)
sys.taskInit(function()
    while true do
        if net_state == 0 then
            set_netled(1); sys.wait(100)
            set_netled(0); sys.wait(400)
        elseif net_state == 1 then
            set_netled(1); sys.wait(200)
            set_netled(0); sys.wait(1800)
        else
            set_netled(1); sys.wait(1800)
            set_netled(0); sys.wait(200)
        end
        -- 第二个灯(若已配置): MQTT 在线常亮, 否则灭
        -- 注意: 处于 led2_test(持续闪烁确认) 模式时, 由 handle_led_cmd 的闪烁任务接管, 此处不碰
        if set_led2 and not led2_test then set_led2(net_state == 2 and 1 or 0) end
    end
end)

-- =============================================================================
-- UART 协议: Air780 -> ESP32
--   二进制 OTA 帧:  0xAA 0x55 <seq:2> <len:2> <data...> <sum:1>
--   ASCII 行(均以 \n 结尾):
--     JK,READY\n               LuatOS 已就绪(握手应答)
--     JK,CMD,<json>\n          下行命令转发给 ESP32
--     JK,OTASTART,<total>\n    OTA 开始, total=固件总字节
--     JK,OTAEND\n              OTA 数据流结束(等 ESP32 回 JK,OTAOK)
--     JK,OTAERR,<msg>\n        OTA 出错
--     JK,LOG,<msg>\n           日志转发到 MQTT log 话题
-- ESP32 -> Air780 (ASCII 行):
--     JK,SYNC\n                ESP32 开机握手
--     JK,U,<json>\n            上行数据(含 type 字段: bms_tele/scan/cells/status/charger_tele/charger_status/log/device_info)
--     JK,ACK,<seq>\n           OTA 分片确认
--     JK,OTAOK\n / JK,OTAFAIL\n  OTA 接收结果
-- =============================================================================

local function uart_send_line(s)
    uart.write(UART_ID, s .. "\n")
end

mqtt_pub = function(topic_suffix, payload)
    if mqttc and mqttc:ready() then
        mqttc:publish(TOPIC_ROOT .. "/" .. topic_suffix, payload, 1, 0)
    end
end

-- 把 ESP32 上行 json 按 type 路由到对应话题
local function route_uplink(json)
    -- json 形如 {"type":"bms/status","v":...} 或 {"type":"log","msg":"..."}
    local typ = json:match('"type"%s*:%s*"([^"]+)"')
    if not typ then
        mqtt_pub("log", json)
        return
    end
    -- typ 可能是 "bms/status" / "charger/cmd" 等, 直接拼到 root 下
    mqtt_pub(typ, json)
end

-- ------------------------- OTA 下载并流式下发 -------------------------
-- 可靠串口写出: 拆成小段(<=UART_TX_SEG 字节)逐段发送, 每段发完等 TX 缓冲排空再发下一段。
-- 修正关键 bug: 单帧 uart.write 过大时 LuatOS TX 缓冲不足会静默截断, 导致 ESP32 收帧错位/校验失败。
local UART_TX_SEG = 60
local function uart_write_all(id, data)
    local pos = 1
    while pos <= #data do
        uart.write(id, data:sub(pos, pos + UART_TX_SEG - 1))
        pos = pos + UART_TX_SEG
        sys.wait(6)   -- 60字节@115200≈5.2ms 发完, 留余量等 TX 缓冲排空, 杜绝丢字节
    end
end

local function ota_frame(seqn, data)
    -- 0xAA 0x55 seq(2) len(2) data sum(1)
    local len = #data
    local hdr = string.char(0xAA, 0x55,
        math.floor(seqn/256)%256, seqn%256,
        math.floor(len/256)%256, len%256)
    local sum = 0
    for i=1,len do sum = (sum + data:byte(i)) % 256 end
    uart_write_all(UART_ID, hdr .. data .. string.char(sum))
end

local last_ack = -1

local function wait_ack(seqn)
    -- 在 uart 接收回调里会把收到的 JK,ACK,<seq> 存入 last_ack
    local deadline = mcu.ticks() + OTA_TIMEOUT
    while mcu.ticks() < deadline do
        if last_ack == seqn then return true end
        sys.wait(20)
    end
    return false
end

local HTTP_OTA_CHUNK = 32768  -- 每次 HTTP Range 拉取 32KB（core http 内存上限）

local function stream_to_esp(b)
    local pos = 1
    while pos <= #b do
        if ota_aborted then
            mqtt_pub("log", "[OTA] 收到 ESP32 OTAERR, 立即中止流式下发 @ byte=" .. tostring(ota_byte_sent) .. " seq=" .. tostring(last_sent_seq))
            return false
        end
        local chunk = b:sub(pos, pos + OTA_CHUNK - 1)
        pos = pos + #chunk
        seq = (seq + 1) % 65536
        last_sent_seq = seq
        last_sent_len = #chunk
        ota_byte_sent = ota_byte_sent + #chunk
        local sent = false
        for retry = 1, OTA_MAX_RETRY do
            last_ack = -1
            ota_frame(seq, chunk)
            if wait_ack(seq) then sent = true; break end
            sys.wait(200)
        end
        if not sent then
            uart_send_line("JK,OTAERR,uart ack timeout @ byte=" .. tostring(ota_byte_sent))
            mqtt_pub("log", "[OTA] UART ACK 超时 @ byte=" .. tostring(ota_byte_sent) .. " seq=" .. tostring(seq))
            return false
        end
        -- 帧间节流: 等 ACK 收到后再停顿片刻, 让 ESP32 把 RX FIFO 排空、处理完后再发下一帧,
        -- 降低 115200 无硬件流控下的 UART 字节丢失概率
        sys.wait(OTA_FRAME_GAP)
    end
    return true
end

-- 从已落盘文件按 OTA_CHUNK 切片流式转发到 ESP32
local function stream_file_to_esp(path)
    local f = io.open(path, "rb")
    if not f then
        uart_send_line("JK,OTAERR,open tmp")
        return false
    end
    local ok = true
    while true do
        local chunk = f:read(OTA_CHUNK)
        if not chunk or #chunk == 0 then break end
        if not stream_to_esp(chunk) then ok = false; break end
    end
    f:close()
    return ok
end

-- 跟随 HTTP 重定向(301/302/303/307/308). 返回 (code, head, body, final_url).
-- 用于 GitHub Release 类「302 -> 签名 CDN」主机. 若 LuatOS 已自动跟随, 则 final_url==url, 无副作用.
-- 注意: 本函数内部会 http.request(...).wait() 让出协程, 必须在协程上下文中调用(本文件 do_ota 已在 sys.taskInit 内).
local function http_get_follow(method, url, headers, body, opts, max_redirects)
    max_redirects = max_redirects or 5
    local hops = 0
    local cur = url
    while true do
        local host = cur:match("^https?://([^/]+)")
        local h = {}
        for k, v in pairs(headers or {}) do h[k] = v end
        h["Host"] = host
        local code, head, b = http.request(method, cur, h, body, opts).wait()
        if (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) and head then
            local loc = head["Location"] or head["location"] or head["LOCATION"]
            if loc and #loc > 0 then
                hops = hops + 1
                if hops > max_redirects then return code, head, b, cur end
                if loc:match("^https?://") then
                    cur = loc
                else
                    local base = cur:match("^(https?://[^/]+)")
                    if loc:sub(1, 1) == "/" then
                        cur = base .. loc
                    else
                        cur = (cur:match("^(https?://.+)/") or base) .. "/" .. loc
                    end
                end
            else
                return code, head, b, cur
            end
        else
            return code, head, b, cur
        end
    end
end

-- 分块清单模式(用于 CloudStudio 等「不支持 Range」场景, 规避 714KB 整文件落盘超限)
-- 清单 URL 以 .manifest.json 结尾; 每块 <=100KB (< Air780 168KB 文件区), 逐块下载(落盘)再流式下发
local function do_ota_chunked(manifest_url)
    ota_byte_sent = 0
    ota_aborted = false
    mqtt_pub("log", "[OTA] 进入分块模式: " .. manifest_url)
    local host = manifest_url:match("^https?://([^/]+)")
    local code, head, body = http.request("GET", manifest_url,
        {["Host"] = host, ["User-Agent"] = "LuatOS-OTA", ["Accept"] = "*/*"}, nil,
        {timeout = 60000}).wait()
    if code ~= 200 or not body or #body == 0 then
        uart_send_line("JK,OTAERR,manifest " .. tostring(code))
        mqtt_pub("log", "[OTA] 清单下载失败 code=" .. tostring(code))
        ota_running = false; return
    end
    local m, err = json.decode(body)
    if not m or not m.chunks or not m.total then
        uart_send_line("JK,OTAERR,manifest parse")
        mqtt_pub("log", "[OTA] 清单解析失败: " .. tostring(err))
        ota_running = false; return
    end
    local total = tonumber(m.total) or 0
    if total <= 0 then
        uart_send_line("JK,OTAERR,manifest total")
        ota_running = false; return
    end
    uart_send_line("JK,OTASTART," .. total)
    mqtt_pub("log", "[OTA] 总大小 " .. total .. " (分块=" .. #m.chunks .. "), 开始逐块下载下发")
    local base = manifest_url:gsub("[^/]+$", "")  -- 清单所在目录(含末尾/)
    for i, ch in ipairs(m.chunks) do
        local chunk_url = ch
        if not ch:match("^https?://") then
            chunk_url = base .. ch  -- 相对路径 -> 拼到清单 base
        end
        local chost = chunk_url:match("^https?://([^/]+)")
        pcall(os.remove, OTA_TMP_FILE)
        local ok, ccode = pcall(function()
            return http.request("GET", chunk_url,
                {["Host"] = chost, ["User-Agent"] = "LuatOS-OTA", ["Accept"] = "*/*"}, nil,
                {dst = OTA_TMP_FILE, timeout = 120000}).wait()
        end)
        if not ok or (ccode ~= 200 and ccode ~= 206) then
            uart_send_line("JK,OTAERR,chunk " .. i .. " " .. tostring(ccode))
            mqtt_pub("log", "[OTA] 第 " .. i .. " 块下载失败 code=" .. tostring(ccode))
            pcall(os.remove, OTA_TMP_FILE); ota_running = false; return
        end
        if not stream_file_to_esp(OTA_TMP_FILE) then
            pcall(os.remove, OTA_TMP_FILE); ota_running = false; return
        end
        mqtt_pub("log", "[OTA] 第 " .. i .. "/" .. #m.chunks .. " 块已下发")
    end
    pcall(os.remove, OTA_TMP_FILE)
    uart_send_line("JK,OTAEND")
    mqtt_pub("log", "[OTA] 所有分块已发完, 等待 ESP32 校验重启")
    ota_running = false
end

local function do_ota(url)
    if ota_running then
        uart_send_line("JK,OTAERR,already running")
        return
    end
    ota_running = true
    seq = 0
    ota_byte_sent = 0
    ota_aborted = false
    -- 分块清单(CloudStudio 类不支持 Range 的托管): URL 以 .manifest.json 结尾
    if url:match("%.manifest%.json$") then
        sys.taskInit(function() do_ota_chunked(url) end)
        return
    end
    mqtt_pub("log", "[OTA] Lua 开始下载: " .. url)

    sys.taskInit(function()
        local host = url:match("^https?://([^/]+)")
        -- 优先 Range(最省资源, 不需要临时文件, 无内存峰值)
        -- http_get_follow 跟随 301/302/307/308(如 GitHub Release 302 -> 签名 CDN)
        local code, head, body, final_url = http_get_follow("GET", url,
            {["Range"] = "bytes=0-" .. (HTTP_OTA_CHUNK - 1), ["Host"] = host, ["User-Agent"] = "LuatOS-OTA", ["Accept"] = "*/*"},
            nil,
            {timeout = 60000}, 5)
        if final_url ~= url then
            mqtt_pub("log", "[OTA] 跟随重定向 -> " .. final_url)
        end

        if code == 206 then
            local cr = head and (head["Content-Range"] or head["content-range"])
            local total = cr and tonumber(cr:match("/(%d+)$"))
            if total and total > 0 then
                -- v1.0.23: 每次 Range 请求都用原始 URL(每次重新 302→新 CDN SAS), 避免 GitHub CDN 签名仅单次有效
                uart_send_line("JK,OTASTART," .. total)
                mqtt_pub("log", "[OTA] 总大小 " .. total .. " (Range), 开始流式下发")
                if not stream_to_esp(body) then ota_running = false; return end
                for start_pos = HTTP_OTA_CHUNK, total - 1, HTTP_OTA_CHUNK do
                    local end_pos = math.min(start_pos + HTTP_OTA_CHUNK - 1, total - 1)
                    local c, h, b = http_get_follow("GET", url,  -- v1.0.23: 用原始 URL 重新获取重定向
                        {["Range"] = "bytes=" .. start_pos .. "-" .. end_pos, ["Host"] = url:match("^https?://([^/]+)"), ["User-Agent"] = "LuatOS-OTA", ["Accept"] = "*/*"},
                        nil,
                        {timeout = 60000}, 5)
                    if c ~= 206 then
                        uart_send_line("JK,OTAERR,range " .. tostring(c))
                        mqtt_pub("log", "[OTA] Range " .. start_pos .. "-" .. end_pos .. " 失败 code=" .. tostring(c))
                        ota_running = false; return
                    end
                    if not stream_to_esp(b) then ota_running = false; return end
                end
                uart_send_line("JK,OTAEND")
                mqtt_pub("log", "[OTA] Lua 数据流已发完, 等待 ESP32 校验重启")
                ota_running = false; return
            end
        end

        -- 服务器不支持 Range(返回 200, 如 CloudStudio): 整文件落盘再转发, 规避内存占用
        mqtt_pub("log", "[OTA] 服务器不支持 Range(code=" .. tostring(code) .. "), 改用整文件落盘方式")
        pcall(os.remove, OTA_TMP_FILE)
        local dl_fallback = final_url or url
        local dl_host = dl_fallback:match("^https?://([^/]+)") or host
        local ok, dcode, dhead, dsize = pcall(function()
            return http.request("GET", dl_fallback,
                {["Host"] = dl_host, ["User-Agent"] = "LuatOS-OTA", ["Accept"] = "*/*"},
                nil,
                {dst = OTA_TMP_FILE, timeout = 200000}).wait()
        end)
        if not ok or (dcode ~= 200 and dcode ~= 206) then
            uart_send_line("JK,OTAERR,download " .. tostring(dcode))
            mqtt_pub("log", "[OTA] 整文件下载失败 code=" .. tostring(dcode))
            pcall(os.remove, OTA_TMP_FILE)
            ota_running = false; return
        end
        local total2 = dsize or (dhead and tonumber(dhead["Content-Length"])) or 0
        if not total2 or total2 <= 0 then
            uart_send_line("JK,OTAERR,no size")
            pcall(os.remove, OTA_TMP_FILE)
            ota_running = false; return
        end
        uart_send_line("JK,OTASTART," .. total2)
        mqtt_pub("log", "[OTA] 总大小 " .. total2 .. " (落盘), 开始流式下发")
        if not stream_file_to_esp(OTA_TMP_FILE) then
            pcall(os.remove, OTA_TMP_FILE)
            ota_running = false; return
        end
        uart_send_line("JK,OTAEND")
        mqtt_pub("log", "[OTA] Lua 数据流已发完, 等待 ESP32 校验重启")
        pcall(os.remove, OTA_TMP_FILE)
        ota_running = false
    end)
end

-- ------------------------- UART 接收 (来自 ESP32) -------------------------
local uart_buf = ""

uart.on(UART_ID, "receive", function(id, len)
    local d = uart.read(id, len)
    uart_buf = uart_buf .. d
    while true do
        local nl = uart_buf:find("\n")
        if not nl then break end
        local line = uart_buf:sub(1, nl-1):match("^%s*(.-)%s*$")  -- trim
        uart_buf = uart_buf:sub(nl+1)
        if #line > 0 then handle_esp_line(line) end
    end
end)

function handle_esp_line(line)
    if line == "JK,SYNC" then
        uart_send_line("JK,READY")
        return
    end
    if line:sub(1, 7) == "JK,ACK," then
        last_ack = tonumber(line:sub(8)) or -1
        return
    end
    if line == "JK,OTAOK" then
        mqtt_pub("log", "[OTA] ESP32 校验通过, 即将重启")
        return
    end
    if line == "JK,OTAFAIL" then
        mqtt_pub("log", "[OTA] ESP32 校验失败, 保留旧固件")
        return
    end
    if line:sub(1, 10) == "JK,OTAERR," then
        -- ESP32 主动报错(含 checksum / uart ack timeout 等): 立即中止本地流式下发, 避免对死会话空发
        ota_aborted = true
        mqtt_pub("log", "[OTA] ESP32 报 OTAERR: " .. line:sub(11) .. " | 最后已发帧 seq=" .. tostring(last_sent_seq) .. " len=" .. tostring(last_sent_len) .. " 累计字节=" .. tostring(ota_byte_sent))
        return
    end
    if line:sub(1, 5) == "JK,U," then
        route_uplink(line:sub(6))
        return
    end
    -- 其它: 作为 log 透传
    mqtt_pub("log", "[esp] " .. line)
end

-- ------------------------- Lua 自升级（远程升级本机脚本） -------------------------
local function do_lua_ota(payload)
    payload = tostring(payload or ""):match("^%s*(.-)%s*$")
    if payload == "rollback" then
        for _, dir in ipairs(OTA_CANDIDATE_DIRS) do
            pcall(os.remove, dir .. "/.active")
        end
        mqtt_pub("log", "[LUA_OTA] 已清除所有 active 标记, 重启回退到烧录版")
        sys.timerStart(rtos.reboot, 1500)
        return
    end
    -- 注意: http.request(...).wait() 必须在协程上下文中执行, 否则 "attempt to yield
    -- from outside a coroutine" 会直接让 Lua VM 崩溃并重启. 所以整个处理体用
    -- sys.taskInit 包起来 (URL 下载分支需要 yield; base64 分支同步也无妨).
    sys.taskInit(function()
        local content
        if payload:match("^https?://") then
            mqtt_pub("log", "[LUA_OTA] 下载新脚本: " .. payload)
            -- CloudStudio/GitHub Pages 等 CDN 强制要求正确 Host 头, 否则返回 400
            local host = payload:match("^https?://([^/]+)")
            local code, head, body = http.request("GET", payload,
                {["Host"] = host, ["User-Agent"] = "LuatOS-OTA", ["Accept"] = "*/*"},
                nil, {timeout = 30000}).wait()
            if code ~= 200 or not body or #body < 100 then
                mqtt_pub("log", "[LUA_OTA] 下载失败 code=" .. tostring(code) .. " len=" .. tostring(body and #body))
                return
            end
            content = body
        else
            mqtt_pub("log", "[LUA_OTA] 按 base64 解码新脚本")
            local ok, dec = pcall(b64dec, payload)
            if not ok or not dec or #dec < 100 then
                mqtt_pub("log", "[LUA_OTA] base64 解码失败或过短, 放弃")
                return
            end
            content = dec
        end
        -- 写临时文件并做语法校验, 遍历候选目录, 取第一个可写
        local ok_dir = nil
        for _, dir in ipairs(OTA_CANDIDATE_DIRS) do
            local t = dir .. "/app.lua.new"
            pcall(os.remove, t)
            local f = io.open(t, "w")
            if f then
                f:write(content); f:close()
                local fn, err = validate_lua(t)
                if fn then
                    -- 原子替换
                    local app = dir .. "/app.lua"
                    pcall(os.remove, app)
                    if not pcall(function() os.rename(t, app) end) then
                        local f2 = io.open(app, "w"); if f2 then f2:write(content); f2:close() end
                        pcall(os.remove, t)
                    end
                    -- 置 active 标记, 重启后由 bootstrap 加载
                    local af = io.open(dir .. "/.active", "w"); if af then af:write("app"); af:close() end
                    ok_dir = dir
                    break
                else
                    pcall(os.remove, t)
                    mqtt_pub("log", "[LUA_OTA] " .. dir .. " 校验失败: " .. tostring(err))
                end
            else
                mqtt_pub("log", "[LUA_OTA] " .. dir .. " 不可写, 跳过")
            end
        end
        if not ok_dir then
            mqtt_pub("log", "[LUA_OTA] 所有候选目录写入失败(均只读或无空间)")
            return
        end
        mqtt_pub("log", "[LUA_OTA] 已暂存新脚本(" .. (payload:match("^https?://") and "URL" or "base64") .. ") 到 " .. ok_dir .. ", 3 秒后重启生效")
        sys.timerStart(rtos.reboot, 3000)
    end)
end

-- ------------------------- MQTT 下行 -> 转发 ESP32 -------------------------
local function mqtt_incoming(topic, payload)
    -- 只处理本设备话题
    local prefix = TOPIC_ROOT .. "/"
    if #topic < #prefix or topic:sub(1, #prefix) ~= prefix then return end
    local sub = topic:sub(#TOPIC_ROOT + 2)
    if sub == "ota" then
        do_ota(payload)
    elseif sub == "charger/cmd" or sub == "bms/cmd" or sub == "at/cmd" then
        -- 转发给 ESP32 执行
        uart_send_line("JK,CMD,{\"topic\":\"" .. sub .. "\",\"payload\":" .. json.encode(payload) .. "}")
    elseif sub == "led/cmd" then
        -- LED2(RDY灯) 在线配置: scan / stop / off / 数字(GPIO号)
        handle_led_cmd(payload)
    elseif sub == "lua/ota" then
        -- 本机 Lua 自升级: URL / base64 / rollback
        do_lua_ota(payload)
    end
    -- 注意: 绝不能把"其它话题"也转发给 ESP32!
    -- 因为本机订阅范围如果覆盖了自己上报的话题, broker 会把自己发的遥测原样
    -- 回推回来, 再转发给 ESP32 就形成自回环, 表现为串口不停刷 [LUA] {\"topic\"...
end

-- ------------------------- 4G + MQTT 主流程 -------------------------
sys.taskInit(function()
    -- 等 4G 注册上网 (mobile.attach() 不存在, 直接等事件即可)
    sys.waitUntil("IP_READY", 60000)
    log.info("4G", "IP ready")
    net_state = 1   -- 指示灯切到"4G已联网"慢闪

    uart.setup(UART_ID, 115200, 8, 1, uart.NONE)   -- 与 ESP32 侧一致
    uart_send_line("JK,READY")   -- 主动声明 LuatOS 就绪

    log.info("mqtt", "connecting to", MQTT_BROKER, ":", MQTT_PORT, "as", MQTT_CLIENT)
    mqttc = mqtt.create(nil, MQTT_BROKER, MQTT_PORT)
    mqttc:auth(MQTT_CLIENT, MQTT_USER, MQTT_PASS)
    mqttc:keepalive(60)
    mqttc:on(function(client, event, data, payload)
        if event == "conack" then
            log.info("mqtt", "connected")
            net_state = 2   -- 指示灯切到"MQTT在线"长亮短灭
            -- 只订阅下行命令话题, 不订阅 "#"(会把自己上报的遥测收回来造成自回环刷屏)
            client:subscribe(TOPIC_ROOT .. "/ota", 1)
            client:subscribe(TOPIC_ROOT .. "/charger/cmd", 1)
            client:subscribe(TOPIC_ROOT .. "/bms/cmd", 1)
            client:subscribe(TOPIC_ROOT .. "/at/cmd", 1)
            client:subscribe(TOPIC_ROOT .. "/led/cmd", 1)
            client:subscribe(TOPIC_ROOT .. "/lua/ota", 1)
            mqtt_pub("device/info", json.encode({ver="LuatOS-Air780", mac="BCEDDC020F3C", ver_lua=VERSION, lua_ota_fixed=true, lua_ota_writable=ota_writable_dirs()}))
        elseif event == "recv" then
            mqtt_incoming(data, payload)
        elseif event == "disconnect" then
            log.warn("mqtt", "disconnected, will reconnect")
            net_state = 1   -- 回落到"4G已联网"慢闪
        end
    end)
    mqttc:connect()
end)

-- 自动重连守护
sys.taskInit(function()
    while true do
        sys.wait(10000)
        if mqttc and not mqttc:ready() then
            log.warn("mqtt", "reconnecting...")
            pcall(function() mqttc:connect() end)
        end
    end
end)

log.info("LuatOS", "Air780 OTA/MQTT bridge started")
sys.run()
