-- Prometheus collector for Fibocom FM350-GL 5G modems (MBIM / serial AT, multi-modem)
-- Install to /usr/lib/lua/prometheus-collectors/fibocom.lua
--
-- Scrapes every configured `config modem '<name>'` section in /etc/config/fibocom
-- and tags every metric with `modem="<name>"`.

-- luacheck: globals metric

local fibocom = require("fibocom")

local function scrape()
    if not metric then
        error("No metric function available - check prometheus-node-exporter-lua installation")
    end

    local cell_state = metric("modem_cell_state", "gauge")
    local signal_rsrp = metric("modem_signal_rsrp_dbm", "gauge")
    local signal_rsrq = metric("modem_signal_rsrq_db", "gauge")
    local signal_sinr = metric("modem_signal_sinr_db", "gauge")
    local freq = metric("modem_frequency_mhz", "gauge")
    local bw = metric("modem_bandwidth_mhz", "gauge")
    local op_metric = metric("modem_operator_info", "gauge")

    for _, modem_name in ipairs(fibocom.list_modems()) do
        local modem = fibocom.create_modem(modem_name)
        local ok, status = pcall(function() return modem:get_signal_status() end)
        modem:close()

        if ok and status then
            local cells = {}

            if status.serving and status.serving.lte then
                local lte = status.serving.lte
                table.insert(cells, {
                    role = "pcc",
                    technology = "lte",
                    band = lte.band,
                    pci = lte.pci,
                    enodeb = fibocom.extract_enodeb(lte.cell_id),
                    cell_id = lte.cell_id,
                    rsrp = lte.rsrp,
                    rsrq = lte.rsrq,
                    sinr = lte.sinr,
                    frequency_mhz = lte.frequency_mhz,
                    bandwidth_dl_mhz = lte.bandwidth_dl_mhz,
                    bandwidth_ul_mhz = lte.bandwidth_ul_mhz,
                })
            end

            if status.serving and status.serving.nr5g then
                local nr = status.serving.nr5g
                local role = (status.serving.mode == "SA") and "pcc" or "nsa"
                table.insert(cells, {
                    role = role,
                    technology = "5g",
                    band = nr.band,
                    pci = nr.pci,
                    enodeb = 0,
                    cell_id = nr.cell_id or "0",
                    rsrp = nr.rsrp,
                    rsrq = nr.rsrq,
                    sinr = nr.sinr,
                    frequency_mhz = nr.frequency_mhz,
                    bandwidth_dl_mhz = nr.bandwidth_mhz,
                })
            end

            local nr5g = status.serving and status.serving.nr5g
            if status.ca and status.ca.scc then
                for _, scc in ipairs(status.ca.scc) do
                    local is_duplicate = (scc.rat == "5g" and nr5g and fibocom.utils.same_cell(scc, nr5g))
                    if not is_duplicate then
                        table.insert(cells, {
                            role = "scc",
                            technology = scc.rat,
                            band = scc.band,
                            pci = scc.pci,
                            enodeb = 0,
                            cell_id = "0",
                            rsrp = scc.rsrp,
                            rsrq = scc.rsrq,
                            sinr = scc.sinr,
                            frequency_mhz = scc.frequency_mhz,
                            bandwidth_dl_mhz = scc.bandwidth_mhz,
                        })
                    end
                end
            end

            local op_src = status.serving and (status.serving.lte or status.serving.nr5g)
            if op_src and op_src.mcc and op_src.mnc then
                op_metric({
                    modem = modem_name,
                    mcc = tostring(op_src.mcc),
                    mnc = tostring(op_src.mnc),
                }, 1)
            end

            for _, cell in ipairs(cells) do
                local base_labels = {
                    modem = modem_name,
                    role = cell.role,
                    technology = cell.technology,
                    band = fibocom.format_band(cell.band, cell.technology == "5g"),
                    pci = tostring(cell.pci or 0),
                }

                local state_labels = {
                    modem = modem_name,
                    role = cell.role,
                    technology = cell.technology,
                    band = fibocom.format_band(cell.band, cell.technology == "5g"),
                    pci = tostring(cell.pci or 0),
                    enodeb = tostring(cell.enodeb or 0),
                    cell_id = cell.cell_id or "0",
                }
                cell_state(state_labels, 1)

                if cell.rsrp then signal_rsrp(base_labels, cell.rsrp) end
                if cell.rsrq then signal_rsrq(base_labels, cell.rsrq) end
                if cell.sinr then signal_sinr(base_labels, cell.sinr) end
                if cell.frequency_mhz then freq(base_labels, cell.frequency_mhz) end

                if cell.bandwidth_dl_mhz then
                    local dl_labels = {}
                    for k, v in pairs(base_labels) do dl_labels[k] = v end
                    dl_labels.direction = "dl"
                    bw(dl_labels, cell.bandwidth_dl_mhz)
                end
                if cell.bandwidth_ul_mhz then
                    local ul_labels = {}
                    for k, v in pairs(base_labels) do ul_labels[k] = v end
                    ul_labels.direction = "ul"
                    bw(ul_labels, cell.bandwidth_ul_mhz)
                end
            end
        end
    end
end

return { scrape = scrape }
