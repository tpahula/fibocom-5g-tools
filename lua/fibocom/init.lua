-- Fibocom FM350-GL modem library for OpenWrt (MBIM + serial AT)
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
M.VERSION = "1.0.0"

--- Auto-detect default MBIM device when UCI device is unset or "auto".
-- Prefers PCIe mtk_t7xx (/dev/wwan0mbim0), then USB cdc_mbim (/dev/cdc-wdm0).
function M.detect_device(transport)
    if transport == "serial" then
        for _, path in ipairs({ "/dev/wwan0at0", "/dev/ttyUSB4", "/dev/ttyUSB3", "/dev/ttyUSB2" }) do
            local f = io.open(path, "r")
            if f then f:close(); return path end
        end
        return "/dev/wwan0at0"
    end
    for _, path in ipairs({ "/dev/wwan0mbim0", "/dev/cdc-wdm0" }) do
        local f = io.open(path, "r")
        if f then f:close(); return path end
    end
    return "/dev/wwan0mbim0"
end

--- Load configuration from UCI (/etc/config/fibocom)
-- @return Table with transport, device, mbim_proxy, timeout, bands, etc.
function M.load_config()
    local uci = M.uci

    local transport = uci.get_string("fibocom", "modem", "transport", "mbim")
    local device = uci.get_string("fibocom", "modem", "device", "auto")
    if not device or device == "" or device == "auto" then
        device = M.detect_device(transport)
    end

    local config = {
        transport        = transport,
        device           = device,
        mbim_proxy       = uci.get_bool  ("fibocom", "modem", "mbim_proxy", true),
        band_backend     = uci.get_string("fibocom", "modem", "band_backend", "auto"),
        timeout          = uci.get_number("fibocom", "modem", "timeout", 5),
        lock_wait_ms     = uci.get_number("fibocom", "modem", "lock_wait_ms", 2000),
        lock_max_hold_seconds =
                           uci.get_number("fibocom", "modem",
                                          "lock_max_hold_seconds", 15),
        cache_ttl        = uci.get_number("fibocom", "modem", "cache_ttl", 15),
        beeps_enabled    = uci.get_bool  ("fibocom", "modem", "beeps_enabled", true),
        refresh_interval = uci.get_number("fibocom", "modem", "refresh_interval", 5),
        lte_bands  = nil,   -- nil = don't change, {} = all bands
        nr5g_bands = nil,
        lte_cells  = nil,   -- nil = don't change, {} = clear locks
        nr5g_cells = nil,
    }

    local lte = uci.get_list("fibocom", "modem", "lte_bands")
    if lte then
        config.lte_bands = {}
        for _, band in ipairs(lte) do
            table.insert(config.lte_bands, tonumber(band))
        end
    end

    local nr5g = uci.get_list("fibocom", "modem", "nr5g_bands")
    if nr5g then
        config.nr5g_bands = {}
        for _, band in ipairs(nr5g) do
            table.insert(config.nr5g_bands, tonumber(band))
        end
    end

    -- Cell lock lists (earfcn,pci for LTE; FM350 AT+EMMCHLCK supports 1 LTE cell)
    local lte_cells = uci.get_list("fibocom", "modem", "lte_cells")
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

    local nr5g_cells = uci.get_list("fibocom", "modem", "nr5g_cells")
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

--- Create a modem instance with UCI configuration
-- @return Modem instance
function M.create_modem()
    local config = M.load_config()
    return M.modem.new(config.device, config.timeout,
                       config.lock_wait_ms, config.cache_ttl,
                       config.lock_max_hold_seconds, {
                           transport  = config.transport,
                           mbim_proxy = config.mbim_proxy,
                       })
end

-- Re-export common utility functions for convenience
M.format_band = M.utils.format_band
M.format_cell_id = M.utils.format_cell_id
M.extract_enodeb = M.utils.extract_enodeb

return M
