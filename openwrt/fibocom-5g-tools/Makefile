# OpenWrt package Makefile for fibocom-5g-tools (FM350-GL in MBIM mode)
#
# To build as a local feed:
#   1. Clone this repo somewhere persistent on the build host
#   2. Add to <openwrt>/feeds.conf:
#        src-link custom /path/to/feeds-local
#   3. Symlink this package dir into feeds-local/:
#        ln -s /path/to/quectel-5g-tools/openwrt/fibocom-5g-tools \
#              <openwrt>/feeds-local/fibocom-5g-tools
#   4. ./scripts/feeds update custom && ./scripts/feeds install -a -p custom
#   5. make menuconfig (Network -> fibocom-5g-tools)
#   6. make package/fibocom-5g-tools/compile

include $(TOPDIR)/rules.mk

PKG_NAME:=fibocom-5g-tools
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) $(CURDIR)/../../* $(PKG_BUILD_DIR)/
endef

define Package/fibocom-5g-tools
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Fibocom FM350-GL 5G Modem Tools (MBIM)
  DEPENDS:=+lua +luaposix +libuci-lua +luci-lib-jsonc +modemmanager +libmbim +curl
  URL:=https://github.com/tpahula/fibocom-5g-tools
endef

define Package/fibocom-5g-tools/description
  A collection of Lua tools for monitoring and configuring Fibocom FM350-GL
  5G modems in MBIM mode on OpenWrt (PCIe mtk_t7xx or USB cdc_mbim).
  Tunnels AT commands over MBIM via mbimcli --fibocom-set-at-command (with
  mbim-proxy coexistence alongside ModemManager), or uses a serial AT port.
  Includes:
    - 5g-info: CLI tool for displaying modem/cell/CA information
    - 5g-monitor: Real-time TUI monitor with signal quality display and beeps
    - 5g-led-bars: procd service driving panel 5G signal LEDs from RSRP
    - 5g-watchdog: procd service detecting NSA NR SCG drops and forcing re-attach
    - fibocom-at: Simple AT command wrapper
    - 5g-lock: Band (mmcli / AT+GTACT) and LTE cell (AT+EMMCHLCK) locking utility
    - Prometheus collectors for prometheus-node-exporter-lua
endef

define Build/Compile
endef

define Package/fibocom-5g-tools/install
	# Install Lua library
	$(INSTALL_DIR) $(1)/usr/lib/lua/fibocom
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/lua/fibocom/*.lua $(1)/usr/lib/lua/fibocom/

	# Install Prometheus collectors
	$(INSTALL_DIR) $(1)/usr/lib/lua/prometheus-collectors
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/lua/prometheus-collectors/*.lua $(1)/usr/lib/lua/prometheus-collectors/

	# Install binaries
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/5g-info $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/5g-monitor $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/5g-led-bars $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/5g-watchdog $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/at $(1)/usr/bin/fibocom-at
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/5g-lock $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/5g-check-deps $(1)/usr/bin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/bin/modem-debug $(1)/usr/bin/

	# Install procd init scripts
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/etc/init.d/5g-led-bars $(1)/etc/init.d/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/etc/init.d/5g-watchdog $(1)/etc/init.d/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/etc/init.d/5g-cell-lock $(1)/etc/init.d/

	# Install UCI config
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) $(PKG_BUILD_DIR)/config/fibocom.uci $(1)/etc/config/fibocom
endef

define Package/fibocom-5g-tools/conffiles
/etc/config/fibocom
endef

define Package/fibocom-5g-tools/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
for s in 5g-led-bars 5g-watchdog prometheus-node-exporter-lua; do
	[ -x /etc/init.d/$$s ] && /etc/init.d/$$s running >/dev/null 2>&1 && \
		/etc/init.d/$$s restart
done
exit 0
endef

$(eval $(call BuildPackage,fibocom-5g-tools))
