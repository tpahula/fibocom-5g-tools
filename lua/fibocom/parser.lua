-- AT command response parsing for Fibocom FM350-GL (MediaTek T700)
--
-- Handles:
--   ATI / AT+CGMI / AT+CGMM / AT+CGMR   device info
--   AT+COPS?                            operator name and access tech
--   AT+CESQ                             3GPP TS 27.007 signal indices (LTE & NR)
--   AT+GTCCINFO?                        serving + neighbour cells (LTE & NR)
--   AT+GTCAINFO?                        carrier aggregation (PCC + SCC)
--   AT+GTACT?                           RAT & band configuration
--   AT+EMMCHLCK?                        LTE cell lock status

local frequency = require("fibocom.frequency")

local M = {}

-- ---------------------------------------------------------------------
-- Generic CSV / AT line helpers
-- ---------------------------------------------------------------------

local function trim(s)
    return (tostring(s or ""):match("^%s*(.-)%s*$"))
end

--- Split a comma-separated AT payload, respecting quoted strings.
function M.split_csv(content)
    local values = {}
    local pos = 1
    while pos <= #content do
        local char = content:sub(pos, pos)
        if char == '"' then
            local end_quote = content:find('"', pos + 1)
            if end_quote then
                table.insert(values, content:sub(pos + 1, end_quote - 1))
                pos = end_quote + 1
                if content:sub(pos, pos) == "," then
                    pos = pos + 1
                end
            else
                break
            end
        elseif char == "," then
            table.insert(values, "")
            pos = pos + 1
        else
            local comma = content:find(",", pos)
            local val
            if comma then
                val = content:sub(pos, comma - 1)
                pos = comma + 1
            else
                val = content:sub(pos)
                pos = #content + 1
            end
            table.insert(values, trim(val))
        end
    end
    return values
end

--- Parse a single line of AT response, extracting values after prefix.
function M.parse_line(line, prefix)
    line = trim(line)
    if line == "" or line == "OK" or line == "ERROR" then
        return nil
    end

    local expected = prefix .. ":"
    if line:sub(1, #expected) ~= expected then
        return nil
    end

    local content = trim(line:sub(#expected + 1))
    return M.split_csv(content)
end

--- Parse multi-line AT response, yielding all matching lines.
function M.parse_response(text, prefix)
    local lines = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
        table.insert(lines, line)
    end

    local i = 0
    return function()
        while true do
            i = i + 1
            if i > #lines then return nil end
            local values = M.parse_line(lines[i], prefix)
            if values then return values end
        end
    end
end

-- ---------------------------------------------------------------------
-- FM350 band code encoding / decoding (AT Manual V2.10 §11.1.14 / §11.1.16)
-- ---------------------------------------------------------------------
--
-- LTE: 100 + band (101 = B1 .. 171 = B71). Also accepts raw 1..88 fallback.
-- NR:  "50" concatenated with band number (501 = n1, 5028 = n28, 5078 = n78).
-- UMTS: 1..10.

local function round1(v)
    return math.floor(v * 10 + 0.5) / 10
end

--- Decode FM350 LTE band code to 3GPP band number.
function M.decode_lte_band(code)
    local n = tonumber(code)
    if not n then return nil end
    if n >= 101 and n <= 171 then
        return n - 100
    end
    if n >= 1 and n <= 88 and n ~= 16 then
        return n
    end
    return nil
end

--- Decode FM350 NR band code ("50" .. band) to 3GPP NR band number.
function M.decode_nr_band(code)
    local s = trim(code)
    local rest = s:match("^50(%d+)$")
    if not rest then return nil end
    local n = tonumber(rest)
    if not n or n < 1 then return nil end
    return n
end

--- Decode any FM350 band code (LTE or NR) -> band_num, is_nr.
function M.decode_band(code)
    local s = trim(code)
    local nr = M.decode_nr_band(s)
    if nr then return nr, true end
    local lte = M.decode_lte_band(s)
    if lte then return lte, false end
    return nil, false
end

--- Encode 3GPP LTE band number to FM350 AT+GTACT code (100 + n).
function M.encode_lte_band(band)
    return 100 + tonumber(band)
end

--- Encode 3GPP NR band number to FM350 AT+GTACT code ("50" .. n).
function M.encode_nr_band(band)
    return tonumber("50" .. tostring(tonumber(band)))
end

-- ---------------------------------------------------------------------
-- 3GPP TS 27.007 / FM350 signal index converters
-- ---------------------------------------------------------------------
--
-- CESQ and GTCCINFO report step indices (255 = unknown).
-- If a value is already negative (raw dBm/dB), pass it through unchanged.

function M.lte_rsrp_dbm(idx)
    idx = tonumber(idx)
    if not idx or idx == 255 then return nil end
    if idx < 0 then return idx end
    if idx > 97 then return nil end
    if idx == 0 then return -141 end
    return -140 + (idx - 1)
end

function M.lte_rsrq_db(idx)
    idx = tonumber(idx)
    if not idx or idx == 255 then return nil end
    if idx < 0 then return idx end
    if idx > 34 then return nil end
    if idx == 0 then return -20.0 end
    return round1(-19.5 + (idx - 1) * 0.5)
end

function M.nr_rsrp_dbm(idx)
    idx = tonumber(idx)
    if not idx or idx == 255 then return nil end
    if idx < 0 then return idx end
    if idx > 126 then return nil end
    if idx == 0 then return -157 end
    return -156 + (idx - 1)
end

function M.nr_rsrq_db(idx)
    idx = tonumber(idx)
    if not idx or idx == 255 then return nil end
    if idx < 0 then return idx end
    if idx > 126 then return nil end
    if idx == 0 then return -43.5 end
    return round1(-43.0 + (idx - 1) * 0.5)
end

function M.nr_sinr_db(idx)
    idx = tonumber(idx)
    if not idx or idx == 255 then return nil end
    if idx > 127 then return nil end
    if idx == 0 then return -23.5 end
    return round1(-23.0 + (idx - 1) * 0.5)
end

--- Parse raw dB SINR from FM350 AT+GTCCINFO? field 11.
-- Hardware-verified on FM350-GL: field 11 reports raw dB (not 0.5 dB step
-- index), with 255 indicating unknown.
local function parse_gtccinfo_sinr(val)
    local n = tonumber(val)
    if not n or n == 255 or n < -100 or n > 100 then return nil end
    return n
end

-- ---------------------------------------------------------------------
-- Device & operator parsers
-- ---------------------------------------------------------------------

--- Parse ATI response for device info.
-- Handles both labeled format ("Manufacturer: ...", "Model: ...",
-- "Revision: ...") and bare 3-line format.
function M.parse_ati(text)
    local manufacturer, model, revision
    local bare = {}

    for line in (text or ""):gmatch("[^\r\n]+") do
        line = trim(line)
        if line ~= "" and line ~= "OK" and line ~= "ATI" and not line:match("^ERROR") then
            local m = line:match("^Manufacturer:%s*(.+)$")
            local mod = line:match("^Model:%s*(.+)$")
            local rev = line:match("^Revision:%s*(.+)$")
            if m then
                manufacturer = m
            elseif mod then
                model = mod
            elseif rev then
                revision = rev
            elseif not line:match("^IMEI:") and not line:match("^%+GCAP:") then
                table.insert(bare, line)
            end
        end
    end

    return {
        manufacturer = manufacturer or bare[1] or "",
        model = model or bare[2] or "",
        revision = revision or (bare[3] or ""):gsub("^Revision:%s*", ""),
    }
end

--- Parse AT+COPS? response for operator info.
-- Example: +COPS: 0,0,"Elisa",13
-- Example: +COPS: 0,2,"24405",11
function M.parse_cops(text)
    local iter = M.parse_response(text, "+COPS")
    local values = iter()
    if not values then return nil end

    local format = tonumber(values[2])
    local oper = values[3] or ""
    local act = tonumber(values[4])

    local mcc_mnc = ""
    if format == 2 or oper:match("^%d%d%d%d%d%d?$") then
        mcc_mnc = oper
    end

    return {
        operator = oper,
        operator_short = oper,
        mcc_mnc = mcc_mnc,
        act = act,
    }
end

--- Parse AT+CESQ response for authoritative 3GPP signal metrics.
-- Format: +CESQ: <rxlev>,<ber>,<rscp>,<ecno>,<rsrq>,<rsrp>,<ss_rsrq>,<ss_rsrp>,<ss_sinr>
function M.parse_cesq(text)
    local iter = M.parse_response(text, "+CESQ")
    local v = iter()
    if not v or #v < 6 then return nil end

    return {
        lte_rsrq = M.lte_rsrq_db(v[5]),
        lte_rsrp = M.lte_rsrp_dbm(v[6]),
        nr_rsrq  = v[7] and M.nr_rsrq_db(v[7]) or nil,
        nr_rsrp  = v[8] and M.nr_rsrp_dbm(v[8]) or nil,
        nr_sinr  = v[9] and M.nr_sinr_db(v[9]) or nil,
    }
end

-- ---------------------------------------------------------------------
-- AT+GTCCINFO? parser (serving cells + neighbour cells, LTE & NR)
-- ---------------------------------------------------------------------
--
-- Format (FM350 AT Manual V2.10 §11.1.15):
--   +GTCCINFO:
--   1,4,<mcc>,<mnc>,<tac>,<cellid>,<earfcn>,<pci>,<band>,<bw>,<sinr>,<rxlev>,<rsrp>,<rsrq>
--   1,9,<mcc>,<mnc>,<tac>,<cellid>,<arfcn>,<pci>,<band>,<bw>,<sinr>,<rxlev>,<ss_rsrp>,<ss_rsrq>
--   2,4,<mcc>,<mnc>,<tac>,<cellid>,<earfcn>,<pci>,<band>,<bw>,<sinr>,<rxlev>,<rsrp>,<rsrq>
--   OK
--
-- Some firmware builds prefix each row with "+GTCCINFO: "; both are handled.
-- <IsServiceCell>: 1 = serving, 2 = neighbour
-- <rat>: 2 = WCDMA, 4 = LTE, 9 = NR

--- Parse AT+GTCCINFO? into serving cell table + neighbour list.
-- @param text Raw AT+GTCCINFO? response
-- @return serving table { state, mode, lte, nr5g }, neighbours list
function M.parse_gtccinfo(text)
    local serving = {
        state = nil,
        mode = nil,
        lte = nil,
        nr5g = nil,
    }
    local neighbours = {}

    for raw_line in (text or ""):gmatch("[^\r\n]+") do
        local line = trim(raw_line)
        if line ~= "" and line ~= "OK" and line ~= "ERROR"
           and line ~= "AT+GTCCINFO?" and line ~= "+GTCCINFO:" then
            -- Strip optional "+GTCCINFO: " prefix on data rows
            local payload = line:match("^%+GTCCINFO:%s*(.+)$") or line
            -- Only parse CSV rows starting with <IsServiceCell>,<rat>,...
            if payload:match("^[12],%d+,") then
                local v = M.split_csv(payload)
                local is_srv = tonumber(v[1])
                local rat = tonumber(v[2])

                if is_srv == 1 and rat == 4 then
                    -- LTE serving cell
                    local arfcn = tonumber(v[7])
                    local band = M.decode_lte_band(v[9])
                    if not band and arfcn then
                        local _, derived = frequency.earfcn_to_mhz(arfcn)
                        band = derived
                    end
                    local bw = tonumber(v[10])
                    serving.lte = {
                        duplex = (band and band >= 33 and band <= 53) and "TDD" or "FDD",
                        mcc = tonumber(v[3]),
                        mnc = tonumber(v[4]),
                        tac = v[5] ~= "" and v[5] or nil,
                        cell_id = v[6] ~= "" and v[6] or nil,
                        arfcn = arfcn,
                        pci = tonumber(v[8]),
                        band = band,
                        bandwidth_dl = bw,
                        bandwidth_ul = bw,
                        sinr = parse_gtccinfo_sinr(v[11]),
                        rsrp = M.lte_rsrp_dbm(v[13]),
                        rsrq = M.lte_rsrq_db(v[14]),
                    }
                elseif is_srv == 1 and rat == 9 then
                    -- 5G NR serving cell (SA or NSA)
                    local arfcn = tonumber(v[7])
                    local band = M.decode_nr_band(v[9])
                    if not band and arfcn then
                        local _, derived = frequency.nrarfcn_to_mhz(arfcn)
                        band = derived
                    end
                    serving.nr5g = {
                        duplex = (band and (band == 38 or band == 40 or band == 41
                                            or band == 48 or band == 77
                                            or band == 78 or band == 79)) and "TDD" or "FDD",
                        mcc = tonumber(v[3]),
                        mnc = tonumber(v[4]),
                        tac = v[5] ~= "" and v[5] or nil,
                        cell_id = v[6] ~= "" and v[6] or nil,
                        arfcn = arfcn,
                        pci = tonumber(v[8]),
                        band = band,
                        bandwidth = tonumber(v[10]),
                        sinr = parse_gtccinfo_sinr(v[11]),
                        rsrp = M.nr_rsrp_dbm(v[13]),
                        rsrq = M.nr_rsrq_db(v[14]),
                    }
                elseif is_srv == 2 and (rat == 4 or rat == 9) then
                    -- Neighbour cell (LTE or NR)
                    local is_nr = (rat == 9)
                    local arfcn = tonumber(v[7])
                    local rsrp = is_nr and M.nr_rsrp_dbm(v[13]) or M.lte_rsrp_dbm(v[13])
                    local rsrq = is_nr and M.nr_rsrq_db(v[14]) or M.lte_rsrq_db(v[14])
                    local scope = "inter"
                    if not is_nr and serving.lte and serving.lte.arfcn and arfcn == serving.lte.arfcn then
                        scope = "intra"
                    elseif is_nr and serving.nr5g and serving.nr5g.arfcn and arfcn == serving.nr5g.arfcn then
                        scope = "intra"
                    end
                    table.insert(neighbours, {
                        scope = scope,
                        rat = is_nr and "5g" or "lte",
                        arfcn = arfcn,
                        pci = tonumber(v[8]),
                        rsrp = rsrp,
                        rsrq = rsrq,
                    })
                end
            end
        end
    end

    if serving.lte and serving.nr5g then
        serving.mode = "NSA"
        serving.state = "CONNECT"
    elseif serving.nr5g then
        serving.mode = "SA"
        serving.state = "CONNECT"
    elseif serving.lte then
        serving.mode = "LTE"
        serving.state = "CONNECT"
    else
        serving.state = "NOCONN"
    end

    return serving, neighbours
end

--- Merge authoritative AT+CESQ signal metrics into serving cell.
-- CESQ provides 3GPP TS 27.007 SS-RSRP/SS-RSRQ/SS-SINR for NR and
-- RSRP/RSRQ for LTE; fills missing values and upgrades NR SINR.
function M.merge_cesq(serving, cesq)
    if not serving or not cesq then return serving end
    if serving.lte then
        if cesq.lte_rsrp and not serving.lte.rsrp then
            serving.lte.rsrp = cesq.lte_rsrp
        end
        if cesq.lte_rsrq and not serving.lte.rsrq then
            serving.lte.rsrq = cesq.lte_rsrq
        end
    end
    if serving.nr5g then
        if cesq.nr_rsrp and not serving.nr5g.rsrp then
            serving.nr5g.rsrp = cesq.nr_rsrp
        end
        if cesq.nr_rsrq and not serving.nr5g.rsrq then
            serving.nr5g.rsrq = cesq.nr_rsrq
        end
        if cesq.nr_sinr and not serving.nr5g.sinr then
            serving.nr5g.sinr = cesq.nr_sinr
        end
    end
    return serving
end

-- ---------------------------------------------------------------------
-- AT+GTCAINFO? parser (Carrier Aggregation)
-- ---------------------------------------------------------------------
--
-- Real FM350-GL outputs:
--
-- NSA (LTE PCC + NR PSCell PCC + LTE SCC):
--   +GTCAINFO: PCC:5078,940,641760,450,2,1,1,3,19,-1,-80
--   +GTCAINFO: PCC:103,358,1300,100,2,1,1,4
--   SCC 1:2,0,107,314,3050,100,255,2,255,2,255
--
-- SA (NR PCC + NR SCC):
--   +GTCAINFO: PCC:5041,979,504990,500,500,3,1,1,4,-81
--   SCC 1:1,0,5079,254,721824,500,4095,2,255,...
--
-- LTE CA:
--   +GTCAINFO: PCC:101,34,375,75,75,1,1,1,3,-111
--   SCC 1:2,0,103,34,1802,100,...
--
-- Normalization:
--   In NSA, LTE PCC is placed in result.pcc (anchor) and NR PCC (PSCell)
--   is placed in result.scc with role="scc", rat="5g", so downstream tools
--   (5g-watchdog anchor tracking, 5g-led-bars, 5g-info, Prometheus) see the
--   same canonical structure as SA and LTE-CA.

local function extract_tail_rsrp(values, min_idx)
    local last = tonumber(values[#values])
    if #values >= min_idx and last and last <= -40 and last >= -160 then
        return last
    end
    return nil
end

function M.parse_gtcainfo(text)
    local result = {
        pcc = nil,
        scc = {},
    }

    local lte_pcc = nil
    local nr_pcc = nil

    for raw_line in (text or ""):gmatch("[^\r\n]+") do
        local line = trim(raw_line)
        if line ~= "" and line ~= "OK" and line ~= "ERROR"
           and line ~= "AT+GTCAINFO?" then
            -- Strip optional "+GTCAINFO: " prefix
            local body = line:match("^%+GTCAINFO:%s*(.+)$") or line

            -- PCC:<band>,<pci>,<arfcn>,<dl_bw>,...
            local pcc_payload = body:match("^PCC:%s*(.+)$")
            if pcc_payload then
                local v = M.split_csv(pcc_payload)
                if #v >= 4 then
                    local band, is_nr = M.decode_band(v[1])
                    local pci = tonumber(v[2])
                    local arfcn = tonumber(v[3])
                    local bw_raw = tonumber(v[4])
                    local rsrp = extract_tail_rsrp(v, 9)

                    local carrier = {
                        role = "pcc",
                        rat = is_nr and "5g" or "lte",
                        band = band,
                        pci = pci,
                        arfcn = arfcn,
                        bandwidth_rb = bw_raw,
                        rsrp = rsrp,
                    }
                    if is_nr then
                        nr_pcc = carrier
                    else
                        lte_pcc = carrier
                    end
                end
            else
                -- SCC <idx>:<status>,<ul_cfg>,<band>,<pci>,<arfcn>,<dl_bw>,...
                local scc_payload = body:match("^SCC%s*%d*:%s*(.+)$")
                if scc_payload then
                    local v = M.split_csv(scc_payload)
                    if #v >= 6 then
                        local state = tonumber(v[1])
                        local ul_cfg = tonumber(v[2])
                        local band, is_nr = M.decode_band(v[3])
                        local pci = tonumber(v[4])
                        local arfcn = tonumber(v[5])
                        local bw_raw = tonumber(v[6])
                        local rsrp = extract_tail_rsrp(v, 10)

                        if band or arfcn then
                            table.insert(result.scc, {
                                role = "scc",
                                rat = is_nr and "5g" or "lte",
                                state = state,
                                ul_configured = ul_cfg,
                                band = band,
                                pci = pci,
                                arfcn = arfcn,
                                bandwidth_rb = bw_raw,
                                rsrp = rsrp,
                            })
                        end
                    end
                end
            end
        end
    end

    if lte_pcc and nr_pcc then
        -- NSA: LTE is primary anchor, NR PSCell goes into scc list
        result.pcc = lte_pcc
        nr_pcc.role = "scc"
        nr_pcc.is_pscell = true
        table.insert(result.scc, 1, nr_pcc)
    elseif nr_pcc then
        -- 5G SA: NR is primary carrier
        result.pcc = nr_pcc
    elseif lte_pcc then
        -- LTE only / LTE-CA
        result.pcc = lte_pcc
    end

    return result
end

-- ---------------------------------------------------------------------
-- AT+GTACT? parser (RAT & band configuration)
-- ---------------------------------------------------------------------
--
-- Format: +GTACT: <rat>,<pref1>,<pref2>,<band1>,<band2>,...
-- <rat>: 1=WCDMA, 2=LTE, 4=WCDMA+LTE, 10=AUTO, 14=NR, 16=WCDMA+NR,
--        17=LTE+NR, 20=WCDMA+LTE+NR (AUTO)

local GTACT_RAT_MODES = {
    [1]  = "WCDMA",
    [2]  = "LTE",
    [4]  = "WCDMA:LTE",
    [10] = "AUTO",
    [14] = "NR5G",
    [16] = "WCDMA:NR5G",
    [17] = "LTE:NR5G",
    [20] = "AUTO",
}

function M.parse_gtact(text)
    local iter = M.parse_response(text, "+GTACT")
    local v = iter()
    if not v or #v < 1 then return nil end

    local rat = tonumber(v[1])
    if not rat then return nil end

    local lte_bands = {}
    local nr5g_bands = {}
    local umts_bands = {}

    for i = 4, #v do
        local token = trim(v[i])
        if token ~= "" and token ~= "0" then
            local nr = M.decode_nr_band(token)
            if nr then
                table.insert(nr5g_bands, nr)
            else
                local n = tonumber(token)
                if n and n >= 101 and n <= 171 then
                    table.insert(lte_bands, n - 100)
                elseif n and n >= 1 and n <= 10 then
                    table.insert(umts_bands, n)
                end
            end
        end
    end

    table.sort(lte_bands)
    table.sort(nr5g_bands)
    table.sort(umts_bands)

    return {
        rat = rat,
        pref1 = tonumber(v[2]),
        pref2 = tonumber(v[3]),
        mode_pref = GTACT_RAT_MODES[rat] or tostring(rat),
        lte_bands = lte_bands,
        nr5g_bands = nr5g_bands,
        umts_bands = umts_bands,
    }
end

-- ---------------------------------------------------------------------
-- AT+EMMCHLCK? parser (LTE cell lock)
-- ---------------------------------------------------------------------
--
-- Hardware-verified on FM350-GL:
--   Unlocked: +EMMCHLCK: 0
--   Locked:   +EMMCHLCK: 1,7,0,<earfcn>,<pci>[,<status>]
--   (p2=7 is E-UTRAN/LTE; FM350 AT+EMMCHLCK does not support 5G NR lock)

function M.parse_emmchlck(text)
    for v in M.parse_response(text, "+EMMCHLCK") do
        local enabled = tonumber(v[1])
        if enabled == 0 then
            return { type = "4g", num_cells = 0, cells = {} }
        elseif enabled == 1 and #v >= 5 then
            local earfcn = tonumber(v[4])
            local pci = tonumber(v[5])
            if earfcn and pci then
                return {
                    type = "4g",
                    num_cells = 1,
                    cells = { { earfcn = earfcn, pci = pci } },
                }
            end
        end
        return nil
    end
    return nil
end

return M
