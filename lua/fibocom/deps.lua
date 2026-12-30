-- Dependency checks for fibocom-5g-tools (FM350-GL MBIM / serial)
--
-- Verifies Lua modules, external binaries (including libmbim >= 1.30
-- `--fibocom-set-at-command` support), and modem device nodes, and reports
-- the corresponding OpenWrt package names when anything is missing.
--
-- All system probes are injectable via `opts` so every branch is unit-testable.

local M = {}

local function default_module_exists(name)
    local ok = pcall(require, name)
    return ok
end

local function default_run(cmd)
    local p = io.popen("(\n" .. cmd .. '\n) 2>&1; echo "__rc=$?"', "r")
    if not p then return "", -1 end
    local out = p:read("*a") or ""
    p:close()
    local body, rc = out:match("^(.-)__rc=(%d+)%s*$")
    if not body then return out, -1 end
    return body, tonumber(rc)
end

local function default_command_exists(bin, run)
    local _, rc = run("command -v " .. bin .. " >/dev/null 2>&1")
    return rc == 0
end

local function default_file_exists(path)
    local f = io.open(path, "r")
    if f then
        f:close()
        return true
    end
    return false
end

--- Check whether `mbimcli` supports Fibocom AT command tunneling (libmbim >= 1.30).
function M.mbimcli_supports_fibocom(run)
    run = run or default_run
    local out, rc = run("mbimcli --help-fibocom")
    if rc == 0 and out:find("fibocom-set-at-command", 1, true) then
        return true
    end
    -- Fallback: some builds only list options under --help-all
    out, rc = run("mbimcli --help-all")
    if rc == 0 and out:find("fibocom-set-at-command", 1, true) then
        return true
    end
    return false
end

-- Profiles define what each tool requires vs uses optionally.
local PROFILES = {
    all = {
        lua = {
            { name = "posix", pkg = "luaposix", required = true },
            { name = "uci", alt = "luci.model.uci", pkg = "libuci-lua", required = false, note = "needed for /etc/config/fibocom" },
            { name = "luci.jsonc", pkg = "luci-lib-jsonc", required = true, note = "needed by 5g-lock and 5g-watchdog" },
        },
        bins = {
            { name = "mbimcli", pkg = "libmbim", required_for = "mbim", check_fibocom = true },
            { name = "mmcli", pkg = "modemmanager", required = false, note = "needed by 5g-lock (bands/SIM) and ModemManager bearer" },
            { name = "ifstatus", pkg = "netifd", required = false, note = "needed by 5g-watchdog and 5g-lock --verify" },
            { name = "logger", pkg = "busybox", required = false, note = "syslog logging for daemons" },
            { name = "curl", pkg = "curl", required = false, note = "optional: Telegram alerts in 5g-watchdog" },
        },
    },
    info = {
        lua = {
            { name = "posix", pkg = "luaposix", required = true },
        },
        bins = {
            { name = "mbimcli", pkg = "libmbim", required_for = "mbim", check_fibocom = true },
        },
    },
    lock = {
        lua = {
            { name = "posix", pkg = "luaposix", required = true },
            { name = "luci.jsonc", pkg = "luci-lib-jsonc", required = true },
        },
        bins = {
            { name = "mbimcli", pkg = "libmbim", required_for = "mbim", check_fibocom = true },
            { name = "mmcli", pkg = "modemmanager", required = false, note = "optional when band_backend='at'" },
            { name = "ifstatus", pkg = "netifd", required = false, note = "needed with --verify" },
        },
    },
    watchdog = {
        lua = {
            { name = "posix", pkg = "luaposix", required = true },
            { name = "luci.jsonc", pkg = "luci-lib-jsonc", required = true },
        },
        bins = {
            { name = "mbimcli", pkg = "libmbim", required_for = "mbim", check_fibocom = true },
            { name = "ifstatus", pkg = "netifd", required = true },
            { name = "ifdown", pkg = "netifd", required = true },
            { name = "ifup", pkg = "netifd", required = true },
            { name = "curl", pkg = "curl", required = false, note = "optional: Telegram alerts" },
        },
    },
}

--- Run dependency checks for a given profile.
-- @param opts table:
--   profile        "all" | "info" | "lock" | "watchdog" (default "all")
--   transport      "mbim" | "serial" (default "mbim")
--   device         modem device path to check (optional)
--   check_device   boolean (default true when device is provided)
--   module_exists  fn(name) -> bool (test seam)
--   command_exists fn(bin) -> bool (test seam)
--   run            fn(cmd) -> out, rc (test seam)
--   file_exists    fn(path) -> bool (test seam)
-- @return result table: { ok = bool, checks = { ... }, missing_required = { ... }, missing_optional = { ... } }
function M.check(opts)
    opts = opts or {}
    local profile_name = opts.profile or "all"
    local profile = PROFILES[profile_name] or PROFILES.all
    local transport = opts.transport or "mbim"

    local run = opts.run or default_run
    local mod_exists = opts.module_exists or default_module_exists
    local cmd_exists = opts.command_exists or function(bin)
        return default_command_exists(bin, run)
    end
    local file_exists = opts.file_exists or default_file_exists

    local checks = {}
    local missing_required = {}
    local missing_optional = {}

    local function record(item)
        table.insert(checks, item)
        if not item.ok then
            if item.required then
                table.insert(missing_required, item)
            else
                table.insert(missing_optional, item)
            end
        end
    end

    -- 1. Lua modules
    for _, spec in ipairs(profile.lua) do
        local ok = mod_exists(spec.name) or (spec.alt and mod_exists(spec.alt)) or false
        record({
            kind = "lua",
            name = spec.name,
            pkg = spec.pkg,
            required = spec.required == true,
            ok = ok,
            detail = ok and "found" or ("missing Lua module '" .. spec.name .. "' (install package: " .. spec.pkg .. ")"),
            note = spec.note,
        })
    end

    -- 2. External binaries
    for _, spec in ipairs(profile.bins) do
        local req = spec.required == true
        if spec.required_for then
            req = (spec.required_for == transport)
        end
        local present = cmd_exists(spec.name)
        if not present then
            record({
                kind = "bin",
                name = spec.name,
                pkg = spec.pkg,
                required = req,
                ok = false,
                detail = "not found on PATH (install package: " .. spec.pkg .. ")",
                note = spec.note,
            })
        else
            record({
                kind = "bin",
                name = spec.name,
                pkg = spec.pkg,
                required = req,
                ok = true,
                detail = "found",
                note = spec.note,
            })
            if spec.check_fibocom and transport == "mbim" then
                local supported = M.mbimcli_supports_fibocom(run)
                record({
                    kind = "feature",
                    name = "mbimcli --fibocom-set-at-command",
                    pkg = "libmbim (>= 1.30)",
                    required = true,
                    ok = supported,
                    detail = supported and "supported"
                        or "mbimcli lacks --fibocom-set-at-command (upgrade libmbim to >= 1.30 or switch transport='serial')",
                })
            end
        end
    end

    -- 3. Modem device node (optional check when requested)
    if opts.device and opts.check_device ~= false then
        local exists = file_exists(opts.device)
        record({
            kind = "device",
            name = opts.device,
            pkg = (transport == "mbim") and "kmod-mtk-t7xx / kmod-usb-net-cdc-mbim" or "kmod-usb-serial-option",
            required = false,
            ok = exists,
            detail = exists and ("accessible (" .. transport .. ")")
                or ("device not found (" .. transport .. " transport); verify modem driver"),
        })
    end

    return {
        ok = (#missing_required == 0),
        checks = checks,
        missing_required = missing_required,
        missing_optional = missing_optional,
    }
end

--- Format a human-readable dependency report.
function M.format_report(result)
    local lines = {}
    for _, c in ipairs(result.checks) do
        local status
        if c.ok then
            status = "OK  "
        elseif c.required then
            status = "FAIL"
        else
            status = "WARN"
        end
        local line = string.format("[%s] %-34s %s", status, c.name, c.detail)
        if not c.ok and c.note then
            line = line .. " — " .. c.note
        end
        table.insert(lines, line)
    end
    return table.concat(lines, "\n")
end

--- Build a concise error message for missing required dependencies, or nil if all ok.
function M.format_missing_error(result)
    if result.ok then return nil end
    local pkgs = {}
    local seen = {}
    local lines = { "Missing required dependencies:" }
    for _, item in ipairs(result.missing_required) do
        table.insert(lines, "  - " .. item.name .. ": " .. item.detail)
        if item.pkg and not seen[item.pkg] and not item.pkg:find("%s") then
            seen[item.pkg] = true
            table.insert(pkgs, item.pkg)
        end
    end
    if #pkgs > 0 then
        table.insert(lines, "OpenWrt install:")
        table.insert(lines, "  apk add " .. table.concat(pkgs, " ") .. "   # OpenWrt 25.12+")
        table.insert(lines, "  opkg install " .. table.concat(pkgs, " ") .. "   # OpenWrt <= 24.10")
    end
    return table.concat(lines, "\n")
end

--- Assert required dependencies for a CLI tool; returns true or nil + error message.
function M.require_for(profile, transport, opts)
    opts = opts or {}
    opts.profile = profile
    opts.transport = transport or "mbim"
    opts.check_device = false
    local res = M.check(opts)
    if res.ok then return true end
    return nil, M.format_missing_error(res)
end

return M
