-- Modem communication for Fibocom FM350-GL (MBIM AT tunnel + serial AT)
--
-- In MBIM mode (default), AT commands are sent over the Fibocom MBIM vendor
-- service via `mbimcli [-p] -d <device> --fibocom-set-at-command='<CMD>'`.
-- Using `-p` (--device-open-proxy) lets these tools share /dev/wwan0mbim0 or
-- /dev/cdc-wdm0 cleanly with ModemManager via mbim-proxy without requiring a
-- separate ttyUSB AT port.
--
-- If a dedicated serial AT port (/dev/wwan0at0 or /dev/ttyUSB*) is available,
-- set `transport = "serial"` in /etc/config/fibocom to use direct luaposix I/O.

local posix = require("posix")
local parser = require("fibocom.parser")
local utils = require("fibocom.utils")
local lock = require("fibocom.lock")

local M = {}
M.__index = M

-- Default configuration
local DEFAULT_TRANSPORT = "mbim"
local DEFAULT_DEVICE = "/dev/wwan0mbim0"
local DEFAULT_TIMEOUT = 5   -- seconds
local COMMAND_DELAY = 0.1   -- seconds between serial commands
local LOCK_WAIT_MS_DEFAULT = 2000

-- Shared read cache (per-device subdirectory so multiple modems never collide)
local CACHE_BASE_DIR = "/var/run/fibocom-at-cache"
local CACHE_TTL_DEFAULT = 5

-- Only read-only queries are shareable. Anything that sets state must
-- always reach the modem and invalidate the cache.
local CACHEABLE = {
    ["ATI"] = true,
    ["AT+CGMI"] = true,
    ["AT+CGMM"] = true,
    ["AT+CGMR"] = true,
    ["AT+CGSN"] = true,
    ["AT+COPS?"] = true,
    ["AT+CESQ"] = true,
    ["AT+GTCCINFO?"] = true,
    ["AT+GTCAINFO?"] = true,
    ["AT+GTACT?"] = true,
    ["AT+EMMCHLCK?"] = true,
    ["AT+GTSENRDTEMP=0"] = true,
}

local function sanitize_id(s)
    return (tostring(s or "default"):gsub("[^%w%-_]", "_"))
end

--- Per-device lockfile path so two modems never contend on one lock.
function M.lock_path_for(device)
    return "/var/lock/fibocom-modem-" .. sanitize_id(device) .. ".lock"
end

--- Per-device cache directory so two modems never share cached AT replies.
function M.cache_dir_for(device)
    return CACHE_BASE_DIR .. "/" .. sanitize_id(device)
end

local function is_cacheable(cmd)
    return CACHEABLE[cmd] == true
end

local function cache_path(cache_dir, cmd)
    return cache_dir .. "/" .. cmd:gsub("[^%w]", "_")
end

local function cache_get(cache_dir, cmd, ttl)
    local f = io.open(cache_path(cache_dir, cmd), "r")
    if not f then return nil end
    local ts = tonumber(f:read("*l") or "")
    local body = f:read("*a")
    f:close()
    if not ts or not body or body == "" then return nil end
    if os.time() - ts > ttl then return nil end
    return body
end

local function cache_put(cache_dir, cmd, response)
    posix.mkdir(CACHE_BASE_DIR)  -- ignore error if exists
    posix.mkdir(cache_dir)       -- ignore error if exists
    local path = cache_path(cache_dir, cmd)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write(tostring(os.time()), "\n", response)
    f:close()
    os.rename(tmp, path)
end

local function cache_invalidate(cache_dir)
    if type(posix.dir) ~= "function" then return end
    local ok, names = pcall(posix.dir, cache_dir)
    if not ok or type(names) ~= "table" then return end
    for _, name in ipairs(names) do
        if name ~= "." and name ~= ".." then
            os.remove(cache_dir .. "/" .. name)
        end
    end
end

local function shell_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

--- Build the mbimcli command line for sending an AT command via Fibocom MBIM service.
function M.build_mbim_command(device, command, mbim_proxy)
    local parts = { "mbimcli" }
    if mbim_proxy ~= false then
        table.insert(parts, "-p")
    end
    table.insert(parts, "-d " .. shell_quote(device))
    table.insert(parts, "--fibocom-set-at-command=" .. shell_quote(command))
    return table.concat(parts, " ")
end

--- Create a new modem instance
-- @param device MBIM device (/dev/wwan0mbim0, /dev/cdc-wdm0) or serial port (/dev/wwan0at0, /dev/ttyUSB4)
-- @param timeout Read timeout in seconds (default: 5)
-- @param lock_wait_ms Optional max wait for the per-device lockfile
-- @param cache_ttl Optional seconds a read-only AT reply may be shared (0 = bypass)
-- @param lock_max_hold_seconds Optional hold declared when acquiring the lock
-- @param opts Optional table: { transport = "mbim"|"serial", mbim_proxy = true|false, runner = fn, lock_path = str, cache_dir = str }
-- @return Modem instance
function M.new(device, timeout, lock_wait_ms, cache_ttl, lock_max_hold_seconds, opts)
    opts = opts or {}
    local self = setmetatable({}, M)
    self.device = device or DEFAULT_DEVICE
    self.timeout = timeout or DEFAULT_TIMEOUT
    self.lock_wait_ms = lock_wait_ms or LOCK_WAIT_MS_DEFAULT
    self.cache_ttl = cache_ttl or CACHE_TTL_DEFAULT
    self.lock_max_hold_seconds = lock_max_hold_seconds
    self.transport = opts.transport or DEFAULT_TRANSPORT
    if opts.mbim_proxy == nil then
        self.mbim_proxy = true
    else
        self.mbim_proxy = opts.mbim_proxy
    end
    self.runner = opts.runner or utils.run
    self.lock_path = opts.lock_path or M.lock_path_for(self.device)
    self.cache_dir = opts.cache_dir or M.cache_dir_for(self.device)
    self.fd = nil
    self.opened = false
    self.has_lock = false
    return self
end

--- Open the modem transport (acquires per-device lock; opens fd for serial transport).
-- @return true on success, nil + error on failure
function M:open()
    if self.opened then return true end

    -- Acquire per-device lock so concurrent consumers on the same modem don't collide
    local ok, lock_err = lock.acquire({
        path = self.lock_path,
        wait_ms = self.lock_wait_ms,
        max_hold_seconds = self.lock_max_hold_seconds,
    })
    if not ok then
        return nil, lock_err
    end
    self.has_lock = true

    if self.transport == "mbim" then
        -- Verify the MBIM control device exists (unless using a mock runner in tests)
        if self.runner == utils.run then
            local f, err = io.open(self.device, "r")
            if not f then
                lock.release(self.lock_path)
                self.has_lock = false
                return nil, "MBIM device " .. self.device .. " not accessible: " .. tostring(err or "not found")
            end
            f:close()
        end
        self.opened = true
        return true
    end

    -- Serial AT transport
    local fd, err = posix.open(self.device, posix.O_RDWR + posix.O_NOCTTY + posix.O_NONBLOCK)
    if not fd then
        lock.release(self.lock_path)
        self.has_lock = false
        return nil, "Failed to open " .. self.device .. ": " .. (err or "unknown error")
    end
    self.fd = fd

    if posix.tcgetattr and posix.tcsetattr then
        local termios = posix.tcgetattr(fd)
        if termios then
            termios.iflag = 0
            termios.oflag = 0
            termios.lflag = 0
            -- CS8 | CREAD | CLOCAL (8N1, enable receiver, ignore modem control)
            termios.cflag = 0x8B0
            posix.tcsetattr(fd, posix.TCSANOW, termios)
        end
    end

    self.opened = true
    return true
end

--- Close the modem transport and release the lock.
function M:close()
    if self.fd then
        posix.close(self.fd)
        self.fd = nil
    end
    self.opened = false
    if self.has_lock then
        lock.release(self.lock_path)
        self.has_lock = false
    end
end

--- Send an AT command over MBIM using mbimcli --fibocom-set-at-command.
function M:_send_mbim(command)
    local cmd = M.build_mbim_command(self.device, command, self.mbim_proxy)
    local out, rc = self.runner(cmd)
    if rc ~= 0 then
        local detail = (out or ""):gsub("%s+$", ""):gsub("\n", " / ")
        return nil, string.format("mbimcli failed (rc=%d) on %s: %s", rc, self.device, detail)
    end
    if not out or out:match("^%s*$") then
        return nil, string.format("no response from %s over MBIM", self.device)
    end
    return out
end

--- Send an AT command over a serial AT port via luaposix.
function M:_send_serial(command)
    local cmd = command .. "\r\n"
    local written = posix.write(self.fd, cmd)
    if not written or written ~= #cmd then
        return nil, "Failed to write command"
    end

    utils.sleep(COMMAND_DELAY)

    local response = {}
    local start_time = utils.now()
    local last_read_time = utils.now()

    while true do
        if utils.now() - start_time > self.timeout then
            break
        end

        local data = posix.read(self.fd, 1024)
        if data and #data > 0 then
            table.insert(response, data)
            last_read_time = utils.now()

            local full = table.concat(response)
            if full:match("\r\nOK\r\n$") or full:match("\r\nERROR\r\n$")
               or full:match("\r\n%+CME ERROR:[^\r\n]+\r\n$") then
                break
            end
        else
            if utils.now() - last_read_time > 1 then
                break
            end
            utils.sleep(0.05)
        end
    end

    local full = table.concat(response)
    if full == "" then
        return nil, string.format("no response from %s (mute after %.1fs)",
            self.device, self.timeout)
    end
    return full
end

--- Send AT command and read response
-- @param command AT command (without trailing \r\n)
-- @return Response string, or nil + error
function M:send(command)
    local cacheable = self.cache_ttl > 0 and is_cacheable(command)
    if cacheable then
        local hit = cache_get(self.cache_dir, command, self.cache_ttl)
        if hit then return hit end
    end

    if not self.opened then
        local ok, err = self:open()
        if not ok then return nil, err end
    end

    local full, err
    if self.transport == "mbim" then
        full, err = self:_send_mbim(command)
    else
        full, err = self:_send_serial(command)
    end
    if not full then return nil, err end

    if cacheable then
        cache_put(self.cache_dir, command, full)
    else
        cache_invalidate(self.cache_dir)
    end

    return full
end

--- Get device info (ATI, with AT+CGMI/CGMM/CGMR fallback if needed)
function M:get_device_info()
    local resp, err = self:send("ATI")
    if not resp then return nil, err end
    local info = parser.parse_ati(resp)
    if info.model == "" then
        local gm = self:send("AT+CGMM")
        if gm then
            for line in gm:gmatch("[^\r\n]+") do
                line = line:match("^%s*(.-)%s*$")
                if line ~= "" and line ~= "OK" and not line:match("^ERROR") then
                    info.model = line:gsub("^%+CGMM:%s*", ""):gsub('^"(.*)"$', "%1")
                    break
                end
            end
        end
    end
    return info
end

--- Get operator info (AT+COPS?)
function M:get_operator()
    local resp, err = self:send("AT+COPS?")
    if not resp then return nil, err end
    return parser.parse_cops(resp)
end

--- Get IMEI (AT+CGSN)
function M:get_imei()
    local resp, err = self:send("AT+CGSN")
    if not resp then return nil, err end
    for line in resp:gmatch("[^\r\n]+") do
        line = line:match("^%s*(.-)%s*$")
        local imei = line:match("(%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d)")
        if imei then
            return imei
        end
    end
    return nil
end

--- Get serving cell + neighbour cells from AT+GTCCINFO? merged with AT+CESQ.
function M:get_serving_and_neighbours()
    local resp, err = self:send("AT+GTCCINFO?")
    if not resp then return nil, nil, err end
    local serving, neighbours = parser.parse_gtccinfo(resp)

    local cesq_resp = self:send("AT+CESQ")
    if cesq_resp then
        local cesq = parser.parse_cesq(cesq_resp)
        parser.merge_cesq(serving, cesq)
    end

    return serving, neighbours
end

--- Get serving cell info (AT+GTCCINFO? + AT+CESQ)
function M:get_serving_cell()
    local serving, _, err = self:get_serving_and_neighbours()
    if not serving then return nil, err end
    return serving
end

--- Get neighbour cells (AT+GTCCINFO?)
function M:get_neighbours()
    local _, neighbours, err = self:get_serving_and_neighbours()
    if not neighbours then return nil, err end
    return neighbours
end

--- Get carrier aggregation info (AT+GTCAINFO?)
function M:get_ca_info()
    local resp, err = self:send("AT+GTCAINFO?")
    if not resp then return nil, err end
    return parser.parse_gtcainfo(resp)
end

--- Get full RAT and band configuration from AT+GTACT?
function M:get_gtact()
    local resp, err = self:send("AT+GTACT?")
    if not resp then return nil, err end
    return parser.parse_gtact(resp)
end

--- Set LTE and/or 5G NR bands via AT+GTACT (non-persistent across reboot).
-- @param lte_bands list of LTE band numbers, or nil for all
-- @param nr5g_bands list of NR band numbers, or nil for all
-- @return true on success, nil + error on failure
function M:set_gtact(lte_bands, nr5g_bands)
    local parts = { "AT+GTACT=20,6,3" }
    local any = false
    if lte_bands and #lte_bands > 0 then
        for _, b in ipairs(lte_bands) do
            table.insert(parts, tostring(parser.encode_lte_band(b)))
            any = true
        end
    end
    if nr5g_bands and #nr5g_bands > 0 then
        for _, b in ipairs(nr5g_bands) do
            table.insert(parts, tostring(parser.encode_nr_band(b)))
            any = true
        end
    end
    if not any then
        table.insert(parts, "0")
    end
    local cmd = table.concat(parts, ",")
    local resp, err = self:send(cmd)
    if not resp then return nil, err end
    if resp:match("ERROR") then
        return nil, "AT+GTACT rejected: " .. resp:gsub("%s+$", "")
    end
    return resp:match("OK") ~= nil
end

--- Get current band/mode configuration (compatible with 5g-watchdog & 5g-lock)
-- @param setting "mode_pref", "lte_band", "nsa_nr5g_band", or "nr5g_band"
function M:get_band_config(setting)
    local gtact, err = self:get_gtact()
    if not gtact then return nil, err end
    if setting == "mode_pref" then
        return gtact.mode_pref
    elseif setting == "lte_band" then
        return gtact.lte_bands
    elseif setting == "nsa_nr5g_band" or setting == "nr5g_band" then
        return gtact.nr5g_bands
    end
    return nil
end

--- Get cell lock status (AT+EMMCHLCK? for 4G; 5G cell lock unsupported on FM350)
function M:get_cell_lock(lock_type)
    if lock_type == "common/5g" or lock_type == "5g" then
        return { type = "5g", num_cells = 0, cells = {}, unsupported = true }
    end
    local resp, err = self:send("AT+EMMCHLCK?")
    if not resp then return nil, err end
    return parser.parse_emmchlck(resp)
end

--- Set 4G LTE cell lock via AT+EMMCHLCK.
-- FM350-GL supports locking one LTE cell at a time:
--   Lock:   AT+EMMCHLCK=1,7,0,<earfcn>,<pci>
--   Unlock: AT+EMMCHLCK=0
function M:set_cell_lock_4g(cells)
    local cmd
    if not cells or #cells == 0 then
        cmd = "AT+EMMCHLCK=0"
    else
        local cell = cells[1]
        cmd = string.format("AT+EMMCHLCK=1,7,0,%d,%d", cell.earfcn, cell.pci)
    end
    local resp, err = self:send(cmd)
    if not resp then return nil, err end
    if resp:match("ERROR") then
        return nil, "AT+EMMCHLCK rejected: " .. resp:gsub("%s+$", "")
    end
    return resp:match("OK") ~= nil
end

--- Set 5G NR cell lock (unsupported on FM350-GL AT+EMMCHLCK).
function M:set_cell_lock_5g(cells)
    if not cells or #cells == 0 then
        return true
    end
    return nil, "Fibocom FM350-GL does not support 5G NR cell locking via AT+EMMCHLCK"
end

--- Clear cell lock
function M:clear_cell_lock(lock_type)
    if lock_type == "common/5g" or lock_type == "5g" then
        return true
    end
    return self:set_cell_lock_4g({})
end

--- Get complete modem status
function M:get_status()
    local status = {}

    status.device = self:get_device_info()
    status.operator = self:get_operator()
    status.imei = self:get_imei()

    local serving, neighbours = self:get_serving_and_neighbours()
    status.serving = serving
    status.neighbours = neighbours or {}
    status.ca = self:get_ca_info()

    -- Fill operator MCC+MNC from serving cell when AT+COPS? returned a name
    if status.operator and (not status.operator.mcc_mnc or status.operator.mcc_mnc == "") then
        local src = status.serving and (status.serving.lte or status.serving.nr5g)
        if src and src.mcc and src.mnc then
            status.operator.mcc_mnc = string.format("%d%02d", src.mcc, src.mnc)
        end
    end

    utils.add_frequency_info(status)
    utils.backfill_from_serving(status)

    return status
end

--- Get lightweight signal status (GTCCINFO + CESQ + GTCAINFO)
-- Used for frequent polling (Prometheus, 5g-led-bars, 5g-watchdog).
function M:get_signal_status()
    local serving, _, serr = self:get_serving_and_neighbours()
    if not serving then return nil, serr end

    local ca, cerr = self:get_ca_info()
    if not ca then return nil, cerr end

    local status = { serving = serving, ca = ca }

    utils.add_frequency_info(status)
    utils.backfill_from_serving(status)

    return status
end

return M
