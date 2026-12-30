-- Fibocom FM350-GL modem library for OpenWrt (MBIM + serial AT, multi-modem)
-- Main module providing high-level API

local M = {}

-- Re-export submodules
M.modem = require("fibocom.modem")
M.parser = require("fibocom.parser")
M.frequency = require("fibocom.frequency")
M.thresholds = require("fibocom.thresholds")
M.display = require("fibocom.display")
M.utils = require("fibocom.utils")
M.uci = require("fibocom.uci")
M.deps = require("fibocom.deps")

-- Module version
M.VERSION = "1.1.0"

--- Return list of configured `config modem '<name>'` section names in /etc/config/fibocom.
-- Falls back to { "modem" } when UCI is unavailable or no modem section exists.
function M.list_modems()
    local names = M.uci.list_sections("fibocom", "modem")
    if names and #names > 0 then
        return names
    end
    return { "modem" }
end

--- Return the default modem section name (first configured `config modem` section, or "modem").
function M.default_modem()
    return M.list_modems()[1]
end

--- Auto-detect default MBIM/serial device when UCI device is unset or "auto".
-- Prefers PCIe mtk_t7xx (/dev/wwan0mbim0), then USB cdc_mbim (/dev/cdc-wdm0).
function M.detect_device(transport)
    if transport == "serial" then
        for _, path in ipairs({ "/dev/wwan0at0", "/dev/ttyUSB4", "/dev/ttyUSB3", "/dev/ttyUSB2" }) do
            local f = io.open(path, "r")
            if f then f:close(); return path end
        end
        return "/dev/wwan0at0"
    end
    for _, path in ipairs({ "/dev/wwan0mbim0", "/dev/cdc-wdm0", "/dev/wwan1mbim0", "/dev/cdc-wdm1" }) do
        local f = io.open(path, "r")
        if f then f:close(); return path end
    end
    return "/dev/wwan0mbim0"
end

--- Load configuration from UCI (/etc/config/fibocom) for a given modem section.
-- @param modem_name Optional UCI section name (defaults to first configured modem or "modem")
-- @return Table with name, transport, device, mbim_proxy, mm_modem, bearer_iface, bands, etc.
function M.load_config(modem_name)
    local uci = M.uci
    local section = (modem_name and modem_name ~= "") and modem_name or M.default_modem()

    local transport = uci.get_string("fibocom", section, "transport", "mbim")
    local device = uci.get_string("fibocom", section, "device", "auto")
    if not device or device == "" or device == "auto" then
        device = M.detect_device(transport)
    end

    -- Per-modem bearer_iface overrides global watchdog.bearer_iface
    local default_iface = uci.get_string("fibocom", "watchdog", "bearer_iface", "wwan")
    local bearer_iface = uci.get_string("fibocom", section, "bearer_iface", default_iface)

    local config = {
        name             = section,
        transport        = transport,
        device           = device,
        mbim_proxy       = uci.get_bool  ("fibocom", section, "mbim_proxy", true),
        mm_modem         = uci.get_string("fibocom", section, "mm_modem", "any"),
        bearer_iface     = bearer_iface,
        led_prefix       = uci.get_string("fibocom", section, "led_prefix", nil),
        band_backend     = uci.get_string("fibocom", section, "band_backend", "auto"),
        timeout          = uci.get_number("fibocom", section, "timeout", 5),
        lock_wait_ms     = uci.get_number("fibocom", section, "lock_wait_ms", 2000),
        lock_max_hold_seconds =
                           uci.get_number("fibocom", section,
                                          "lock_max_hold_seconds", 15),
        cache_ttl        = uci.get_number("fibocom", section, "cache_ttl", 15),
        beeps_enabled    = uci.get_bool  ("fibocom", section, "beeps_enabled", true),
        refresh_interval = uci.get_number("fibocom", section, "refresh_interval", 5),
        lte_bands  = nil,   -- nil = don't change, {} = all bands
        nr5g_bands = nil,
        lte_cells  = nil,   -- nil = don't change, {} = clear locks
        nr5g_cells = nil,
    }

    local lte = uci.get_list("fibocom", section, "lte_bands")
    if lte then
        config.lte_bands = {}
        for _, band in ipairs(lte) do
            table.insert(config.lte_bands, tonumber(band))
        end
    end

    local nr5g = uci.get_list("fibocom", section, "nr5g_bands")
    if nr5g then
        config.nr5g_bands = {}
        for _, band in ipairs(nr5g) do
            table.insert(config.nr5g_bands, tonumber(band))
        end
    end

    -- Cell lock lists (earfcn,pci for LTE; FM350 AT+EMMCHLCK supports 1 LTE cell)
    local lte_cells = uci.get_list("fibocom", section, "lte_cells")
    if lte_cells then
        config.lte_cells = {}
        for _, entry in ipairs(lte_cells) do
            local earfcn, pci = entry:match("^(%d+),(%d+)$")
            if earfcn and pci then
                table.insert(config.lte_cells, {
                    earfcn = tonumber(earfcn),
                    pci    = tonumber(pci),
                })
            end
        end
    end

    local nr5g_cells = uci.get_list("fibocom", section, "nr5g_cells")
    if nr5g_cells then
        config.nr5g_cells = {}
        for _, entry in ipairs(nr5g_cells) do
            local pci, arfcn, scs, band = entry:match("^(%d+),(%d+),(%d+),(%d+)$")
            if pci and arfcn and scs and band then
                table.insert(config.nr5g_cells, {
                    pci   = tonumber(pci),
                    arfcn = tonumber(arfcn),
                    scs   = tonumber(scs),
                    band  = tonumber(band),
                })
            end
        end
    end

    return config
end

--- Create a modem instance with UCI configuration for a given modem section.
-- @param modem_name Optional UCI section name (defaults to first configured modem)
-- @return Modem instance
function M.create_modem(modem_name)
    local config = M.load_config(modem_name)
    return M.modem.new(config.device, config.timeout,
                       config.lock_wait_ms, config.cache_ttl,
                       config.lock_max_hold_seconds, {
                           transport  = config.transport,
                           mbim_proxy = config.mbim_proxy,
                       })
end

--- State file path for 5g-watchdog (per-modem; preserves legacy path for default 'modem').
function M.watchdog_state_path(modem_name)
    if not modem_name or modem_name == "" or modem_name == "modem" then
        return "/var/run/5g-watchdog.state"
    end
    return "/var/run/5g-watchdog-" .. modem_name:gsub("[^%w%-_]", "_") .. ".state"
end

--- Cell-lock failure marker path for 5g-lock (per-modem; preserves legacy path for 'modem').
function M.cell_lock_fail_marker(modem_name)
    if not modem_name or modem_name == "" or modem_name == "modem" then
        return "/etc/5g-cell-lock.failed"
    end
    return "/etc/5g-cell-lock-" .. modem_name:gsub("[^%w%-_]", "_") .. ".failed"
end

-- Re-export common utility functions for convenience
M.format_band = M.utils.format_band
M.format_cell_id = M.utils.format_cell_id
M.extract_enodeb = M.utils.extract_enodeb

return M
