#!/bin/sh
# Unified Cross-Platform Software-Path USB Gadget Switcher for ZTE U60 Pro (SDX75 / OpenWrt 25.12.6)
# Replaces stock /sbin/usb/compositions/usb_switch (via bind-mount in init mountns):
#   - Primary default (macOS / iPhone / Windows 10 1903+ & 11 / Android 12+):
#     High-speed software CDC-NCM (0x19d2:0x1408, functions/ncm.0) with 16 KB NTB aggregation,
#     UAA unicast host_addr (eth0 on Android), and MS OS 1.0 WINNCM (vendor 0xbc) for 1.2+ Gbps & <1ms.
#   - Android legacy fallback: Pure software CDC-ECM (0x19d2:0x1405, functions/ecm.ecm) when a Linux/Android
#     host configures NCM without carrier (lacking cdc_ncm, having only cdc_ether).
#   - Windows legacy fallback: Pure software RNDIS 6.0 (0x19d2:0x1403, functions/rndis.rndis) when a
#     Windows host stays CONNECTED without SET_CONFIGURATION (lacking UsbNcm.sys), advertising both
#     IAD EF/04/01 and MS OS 1.0 Compat ID (RNDIS / 5162001, vendor 0xcd) for zero-driver plug & play.

LOG_FILE="/tmp/usb.log"
G1="/sys/kernel/config/usb_gadget/g1"
SYMLINK_F1="$G1/configs/c.1/f1"

# During quiet off-mode USB battery charging, keep USB Gadget UDC unbound so connected hosts
# only supply clean VBUS power without enumerating an unconfigured NIC or 0x0016 diag port.
if [ -f /tmp/.u60-offmode-charger ] || [ -f /proc/1/root/tmp/.u60-offmode-charger ]; then
	echo "" > "$G1/UDC" 2>/dev/null || :
	exit 0
fi

USB_DEV_PFX=""
USB_HOST_PFX=""
USB_SERIAL=""
for _ids in /tmp/.u60-usb-ids /proc/1/root/tmp/.u60-usb-ids; do
	if [ -f "$_ids" ]; then
		# shellcheck disable=SC1090
		. "$_ids" 2>/dev/null || :
		break
	fi
done
if [ -z "$USB_DEV_PFX" ] || [ -z "$USB_HOST_PFX" ]; then
	_bmac="$(tr 'A-F' 'a-f' < /sys/class/net/br-lan/address 2>/dev/null || echo "34:4b:50:00:01:fe")"
	_m1="${_bmac%%:*}"; _r="${_bmac#*:}"
	_m2="${_r%%:*}";    _r="${_r#*:}"
	_m3="${_r%%:*}";    _r="${_r#*:}"
	_m4="${_r%%:*}";    _r="${_r#*:}"
	_m5="${_r%%:*}"
	_d5="$(printf '%02x' $(( (0x${_m5:-01} + 1) & 0xff )) 2>/dev/null || echo 02)"
	_h5="$(printf '%02x' $(( (0x${_m5:-01} + 2) & 0xff )) 2>/dev/null || echo 03)"
	USB_DEV_PFX="${_m1:-02}:${_m2:-52}:${_m3:-50}:${_m4:-00}:${_d5}"
	USB_HOST_PFX="${_m1:-34}:${_m2:-4b}:${_m3:-50}:${_m4:-00}:${_h5}"
fi
[ -n "$USB_SERIAL" ] || USB_SERIAL="MU5250ZTED0000000"

# Clear multicast (bit 0) and locally-administered (bit 1) flags on host_addr's first byte:
# Linux/Android usbnet_probe() ONLY names cdc_ether/rndis_host interfaces 'eth%d' (matching
# Android EthernetTracker's eth\d regex) when (dev_addr[0] & 0x02) == 0!
_hm1="${USB_HOST_PFX%%:*}"
_hm_rest="${USB_HOST_PFX#*:}"
_hm1_uaa="$(printf '%02x' $(( 0x${_hm1:-34} & 0xfc )) 2>/dev/null || echo 34)"
[ "$_hm1_uaa" = "00" ] && _hm1_uaa="34"
USB_HOST_UAA_PFX="${_hm1_uaa}:${_hm_rest}"

# Keep DWC3 & eUSB2 PHY runtime PM in native 'auto' mode so Qualcomm dwc3-msm's
# LPM <-> usb_role_switch(device) state machine never races on fast unplug/replug.
for pm in /sys/devices/platform/soc/a600000.ssusb/power/control \
          /sys/devices/platform/soc/a600000.ssusb/a600000.dwc3/power/control \
          /sys/devices/platform/soc/ff4000.hsphy/power/control; do
	[ -f "$pm" ] && echo auto > "$pm" 2>/dev/null || :
done

quiesce_usb_netdevs() {
	_dyn_ifs=""
	for _ifp in "$G1"/functions/*/ifname; do
		[ -f "$_ifp" ] || continue
		_ifv="$(cat "$_ifp" 2>/dev/null || :)"
		case "$_ifv" in
			""|*"("*|*" "*) ;;
			*) _dyn_ifs="$_dyn_ifs $_ifv" ;;
		esac
	done
	_quiesced=0
	for uif in usb0 usb1 usb2 usb3 ecm0 rndis0 ncm0 $_dyn_ifs; do
		[ -d "/sys/class/net/$uif" ] || [ -L "/sys/class/net/$uif" ] || continue
		case "$uif" in
			usb*)
				devp="$(readlink "/sys/class/net/$uif" 2>/dev/null || :)"
				case "$devp" in *xhci*) continue ;; esac
				;;
		esac
		ip link set dev "$uif" down 2>/dev/null || :
		ip link set dev "$uif" nomaster 2>/dev/null || :
		_quiesced=1
	done
	if [ "$_quiesced" = "1" ]; then
		ucode -e 'sleep(150)' 2>/dev/null || sleep 1
	fi
}

enslave_usb_netdevs() {
	[ -d /sys/class/net/br-lan ] || return 0
	ip link set dev br-lan up 2>/dev/null || :
	_dyn_ifs=""
	for _ifp in "$G1"/functions/*/ifname; do
		[ -f "$_ifp" ] || continue
		_ifv="$(cat "$_ifp" 2>/dev/null || :)"
		case "$_ifv" in
			""|*"("*|*" "*) ;;
			*) _dyn_ifs="$_dyn_ifs $_ifv" ;;
		esac
	done
	for uif in usb0 usb1 usb2 usb3 ecm0 rndis0 ncm0 $_dyn_ifs; do
		[ -d "/sys/class/net/$uif" ] || [ -L "/sys/class/net/$uif" ] || continue
		case "$uif" in
			usb*)
				devp="$(readlink "/sys/class/net/$uif" 2>/dev/null || :)"
				case "$devp" in *xhci*) continue ;; esac
				;;
		esac
		ip link set dev "$uif" master br-lan 2>/dev/null || :
		ip link set dev "$uif" txqueuelen 2000 2>/dev/null || :
		ip link set dev "$uif" up 2>/dev/null || :
		for rxq in /sys/class/net/$uif/queues/rx-*; do
			[ -d "$rxq" ] || continue
			echo d > "$rxq/rps_cpus" 2>/dev/null || :
			echo 4096 > "$rxq/rps_flow_cnt" 2>/dev/null || :
		done
	done
	for irq in $(awk -F: '/dwc3/{gsub(/ /,"",$1); print $1}' /proc/interrupts 2>/dev/null); do
		echo 2 > "/proc/irq/$irq/smp_affinity" 2>/dev/null || :
	done
}

run_msconfig() {
	echo 1 > "$G1/functions/mass_storage.0/lun.0/cdrom" 2>/dev/null || :
	[ -d "$G1/functions/mass_storage.0/lun.1" ] && rm -rf "$G1/functions/mass_storage.0/lun.1" 2>/dev/null || :
	iso=""
	for cand in /usr/zte_web/*.ISO /proc/1/root/usr/zte_web/*.ISO; do
		if [ -f "$cand" ]; then
			iso="$cand"
			break
		fi
	done
	[ -n "$iso" ] && echo "$iso" > "$G1/functions/mass_storage.0/lun.0/file" 2>/dev/null || :
}

is_openwrt_active() {
	[ -f /tmp/u60-allow-diag-usb ] && return 1
	[ -f /proc/1/root/tmp/u60-allow-diag-usb ] && return 1
	[ "${container:-}" = "u60" ] && return 0
	[ "$(cat /tmp/.u60-boot-decision 2>/dev/null || :)" = "custom" ] && return 0
	[ "$(cat /proc/1/root/tmp/.u60-boot-decision 2>/dev/null || :)" = "custom" ] && return 0
	[ -f /tmp/.u60-custom-procd.pid ] && return 0
	[ -d /sys/class/net/br-lan ] && [ -f /etc/openwrt_release ] && grep -q "25\.12" /etc/openwrt_release 2>/dev/null && return 0
	return 1
}

# Keep ZTE kernel USB hook in passive mode (2) so Chromium/Electron WebUSB probes on macOS/Android
# never trigger kernel-side RNDIS switches; u60-modemd switches to RNDIS only when CDC-ECM stays
# configured without carrier (Windows hosts).
if is_openwrt_active && [ -f /sys/class/android_usb/android0/usb_op ]; then
	if [ "$(cat /sys/class/android_usb/android0/usb_op 2>/dev/null || :)" != "2" ]; then
		echo 2 > /sys/class/android_usb/android0/usb_op 2>/dev/null || :
	fi
fi

preferred_lan_comp() {
	if [ -f /data/openwrt-custom/state/usb_force_rndis ]; then
		echo "0x19d2 0x1403 rndis"
	elif [ -f /data/openwrt-custom/state/usb_force_ecm ]; then
		echo "0x19d2 0x1405 ecm"
	elif [ -d "$G1/functions/ncm.0" ]; then
		echo "0x19d2 0x1408 ncm"
	else
		echo "0x19d2 0x1405 ecm"
	fi
}

if [ "${1:-}" = "START_PERIPHERAL" ]; then
	if [ -L "$SYMLINK_F1" ]; then
		f1_tgt="$(readlink "$SYMLINK_F1" 2>/dev/null || :)"
		if is_openwrt_active; then
			_need_recomp=0
			if [ -f /data/openwrt-custom/state/usb_force_rndis ]; then
				case "$f1_tgt" in *rndis.rndis*) ;; *) _need_recomp=1 ;; esac
			elif [ -f /data/openwrt-custom/state/usb_force_ecm ]; then
				case "$f1_tgt" in *ecm.ecm*) ;; *) _need_recomp=1 ;; esac
			elif [ -f /data/openwrt-custom/state/usb_force_ncm ] && [ -d "$G1/functions/ncm.0" ]; then
				case "$f1_tgt" in *ncm.0*) ;; *) _need_recomp=1 ;; esac
			else
				case "$f1_tgt" in *ncm.0*|*ecm.ecm*|*rndis.rndis*) ;; *) _need_recomp=1 ;; esac
			fi
			if [ "$_need_recomp" = "1" ]; then
				# shellcheck disable=SC2046
				set -- $(preferred_lan_comp) "$USB_SERIAL"
			else
				udcname="$(ls -1 /sys/class/udc 2>/dev/null | head -n 1)"
				udc_setting="$(cat "$G1/UDC" 2>/dev/null || :)"
				if [ -z "$udc_setting" ] && [ -n "$udcname" ]; then
					echo "$udcname" > "$G1/UDC" 2>/dev/null || :
				fi
				enslave_usb_netdevs
				exit 0
			fi
		else
			udcname="$(ls -1 /sys/class/udc 2>/dev/null | head -n 1)"
			udc_setting="$(cat "$G1/UDC" 2>/dev/null || :)"
			if [ -z "$udc_setting" ] && [ -n "$udcname" ]; then
				echo "$udcname" > "$G1/UDC" 2>/dev/null || :
			fi
			enslave_usb_netdevs
			exit 0
		fi
	elif is_openwrt_active; then
		# shellcheck disable=SC2046
		set -- $(preferred_lan_comp) "$USB_SERIAL"
	else
		exit 0
	fi
fi

vid="${1:-0x19d2}"
pid="${2:-0x1408}"
fuctions="${3:-ncm}"
serial_num="${4:-$USB_SERIAL}"

# Normalize stock/MPSS composition requests to pure software-path LAN functions:
#   - Default & unplug ('ncm*'): 0x19d2:0x1408 functions/ncm.0 (1.2+ Gbps NCM + WINNCM)
#   - Android fallback ('ecm*'): 0x19d2:0x1405 functions/ecm.ecm (CDC-ECM)
#   - Windows fallback ('rndis*'): 0x19d2:0x1403 functions/rndis.rndis (RNDIS 6.0)
if is_openwrt_active; then
	if [ -f /data/openwrt-custom/state/usb_force_rndis ]; then
		vid="0x19d2"; pid="0x1403"; fuctions="rndis"
	elif [ -f /data/openwrt-custom/state/usb_force_ecm ]; then
		vid="0x19d2"; pid="0x1405"; fuctions="ecm"
	elif [ -f /data/openwrt-custom/state/usb_force_ncm ] && [ -d "$G1/functions/ncm.0" ]; then
		vid="0x19d2"; pid="0x1408"; fuctions="ncm"
	else
		case "$fuctions" in
			*rndis*)
				vid="0x19d2"; pid="0x1403"; fuctions="rndis"
				;;
			*ecm*)
				vid="0x19d2"; pid="0x1405"; fuctions="ecm"
				;;
			*ncm*)
				if [ -d "$G1/functions/ncm.0" ]; then
					vid="0x19d2"; pid="0x1408"; fuctions="ncm"
				else
					vid="0x19d2"; pid="0x1405"; fuctions="ecm"
				fi
				;;
			*)
				echo "$(date '+%Y-%m-%d %H:%M:%S') [u60-usb-switch] blocked non-LAN USB switch ($vid:$pid $fuctions); keeping ncm" >> "$LOG_FILE" 2>/dev/null || :
				if [ -d "$G1/functions/ncm.0" ]; then
					vid="0x19d2"; pid="0x1408"; fuctions="ncm"
				else
					vid="0x19d2"; pid="0x1405"; fuctions="ecm"
				fi
				;;
		esac
	fi
fi

in_progress="$(cat /tmp/usb_bind_in_progress 2>/dev/null || :)"
if [ -n "$in_progress" ] && [ "$in_progress" != "$$" ]; then
	case "$in_progress" in
		*[!0-9]*) rm -f /tmp/usb_bind_in_progress 2>/dev/null || : ;;
		*) kill -0 "$in_progress" 2>/dev/null && exit 0 || rm -f /tmp/usb_bind_in_progress 2>/dev/null || : ;;
	esac
fi

udc_setting="$(cat "$G1/UDC" 2>/dev/null || :)"
usb_role="$(cat /sys/bus/platform/devices/a600000.ssusb/mode 2>/dev/null || :)"
if [ "$udc_setting" = "a600000.dwc3" ] && [ "$usb_role" = "host" ]; then
	exit 0
fi

# Skip redundant UDC detach/re-attach if the exact requested function & PID are already bound
if [ "${FORCE_REBIND:-0}" != "1" ] && [ -n "$udc_setting" ] && [ -L "$SYMLINK_F1" ]; then
	cur_f1="$(readlink "$SYMLINK_F1" 2>/dev/null || :)"
	cur_pid="$(tr 'A-F' 'a-f' < "$G1/idProduct" 2>/dev/null || :)"
	cur_bcd="$(tr 'A-F' 'a-f' < "$G1/bcdDevice" 2>/dev/null || :)"
	want_pid_lc="$(printf '%s' "$pid" | tr 'A-F' 'a-f')"
	if [ "$cur_pid" = "$want_pid_lc" ] && [ "$cur_bcd" = "0x0519" ]; then
		case "$fuctions" in
			rndis) case "$cur_f1" in *rndis.rndis*) enslave_usb_netdevs; exit 0 ;; esac ;;
			ecm)   case "$cur_f1" in *ecm.ecm*)     enslave_usb_netdevs; exit 0 ;; esac ;;
			ncm)   case "$cur_f1" in *ncm.0*)       enslave_usb_netdevs; exit 0 ;; esac ;;
		esac
	fi
fi

# Cap /tmp/usb.log at 64 KiB so long uptimes never bloat tmpfs
if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -gt 65536 ]; then
	tail -c 32768 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE" 2>/dev/null || :
fi

echo "$$" > /tmp/usb_bind_in_progress
trap 'rm -f /tmp/usb_bind_in_progress' EXIT INT TERM
cd "$G1" || exit 1

# Quiesce & detach USB gadget netdevs from br-lan BEFORE unbinding UDC / unlinking f_ncm
# so active Wi-Fi bridge flood frames never hit ncm_wrap_ntb() / hrtimer during ncm_unbind()!
quiesce_usb_netdevs
echo "" > UDC 2>/dev/null || :
ucode -e 'sleep(150)' 2>/dev/null || sleep 1

rm -f os_desc/c* configs/c*/f* 2>/dev/null || :
rmdir configs/c.2/strings/* configs/c.3/strings/* 2>/dev/null || :
rm -rf configs/c.2 configs/c.3 2>/dev/null || :

if [ -n "$serial_num" ]; then
	if [ "$pid" = "0x1404" ] && [ -f /logfs/debug.serial ]; then
		s_adb="$(cat /logfs/debug.serial 2>/dev/null || :)"
		[ -n "$s_adb" ] && serial_num="$s_adb"
	fi
	echo "$serial_num" > strings/0x409/serialnumber 2>/dev/null || :
fi

echo "$vid" > idVendor 2>/dev/null || :
echo "$pid" > idProduct 2>/dev/null || :
echo 0x0519 > bcdDevice 2>/dev/null || :
echo "ZTE Mobile Broadband" > strings/0x409/product 2>/dev/null || :
echo "ZTE,Incorporated" > strings/0x409/manufacturer 2>/dev/null || :
echo 0x80 > configs/c.1/bmAttributes 2>/dev/null || :
echo 500 > configs/c.1/MaxPower 2>/dev/null || :

if [ "${from_adb:-y}" = "n" ] && [ -x /etc/launch_adbd ]; then
	pkill adbd 2>/dev/null || :
	/etc/launch_adbd start >/dev/null 2>&1 || :
	sleep 1
fi

link_os_desc=0
i=1
for element in $(printf '%s' "$fuctions" | tr ',' ' '); do
	case "$element" in
		*rndis*)
			echo 0xef > bDeviceClass 2>/dev/null || :
			echo 0x02 > bDeviceSubClass 2>/dev/null || :
			echo 0x01 > bDeviceProtocol 2>/dev/null || :
			echo "RNDIS" > configs/c.1/strings/0x409/configuration 2>/dev/null || :
			echo 1 > os_desc/use 2>/dev/null || :
			echo 0xcd > os_desc/b_vendor_code 2>/dev/null || :
			echo MSFT100 > os_desc/qw_sign 2>/dev/null || :
			echo ef > functions/rndis.rndis/class 2>/dev/null || :
			echo 04 > functions/rndis.rndis/subclass 2>/dev/null || :
			echo 01 > functions/rndis.rndis/protocol 2>/dev/null || :
			echo "${USB_DEV_PFX}:fd" > functions/rndis.rndis/dev_addr 2>/dev/null || :
			echo "${USB_HOST_UAA_PFX}:fd" > functions/rndis.rndis/host_addr 2>/dev/null || :
			echo 20 > functions/rndis.rndis/qmult 2>/dev/null || :
			echo RNDIS > functions/rndis.rndis/os_desc/interface.rndis/compatible_id 2>/dev/null || :
			echo 5162001 > functions/rndis.rndis/os_desc/interface.rndis/sub_compatible_id 2>/dev/null || :
			ln -s functions/rndis.rndis "configs/c.1/f$i" 2>/dev/null || :
			link_os_desc=1
			;;
		*ncm*)
			if [ -d functions/ncm.0 ]; then
				echo 0x00 > bDeviceClass 2>/dev/null || :
				echo 0x00 > bDeviceSubClass 2>/dev/null || :
				echo 0x00 > bDeviceProtocol 2>/dev/null || :
				echo "CDC_NCM" > configs/c.1/strings/0x409/configuration 2>/dev/null || :
				echo 1 > os_desc/use 2>/dev/null || :
				echo 0xbc > os_desc/b_vendor_code 2>/dev/null || :
				echo MSFT100 > os_desc/qw_sign 2>/dev/null || :
				echo "${USB_DEV_PFX}:fc" > functions/ncm.0/dev_addr 2>/dev/null || :
				echo "${USB_HOST_UAA_PFX}:fe" > functions/ncm.0/host_addr 2>/dev/null || :
				echo 20 > functions/ncm.0/qmult 2>/dev/null || :
				echo WINNCM > functions/ncm.0/os_desc/interface.ncm/compatible_id 2>/dev/null || :
				echo "" > functions/ncm.0/os_desc/interface.ncm/sub_compatible_id 2>/dev/null || :
				ln -s functions/ncm.0 "configs/c.1/f$i" 2>/dev/null || :
				link_os_desc=1
			fi
			;;
		*ecm*)
			echo 0x02 > bDeviceClass 2>/dev/null || :
			echo 0x00 > bDeviceSubClass 2>/dev/null || :
			echo 0x00 > bDeviceProtocol 2>/dev/null || :
			echo "CDC_ECM" > configs/c.1/strings/0x409/configuration 2>/dev/null || :
			# Disable MS OS Descriptors on CDC-ECM so WebUSB apps (Chrome/WeChat) on macOS/Android
			# never trigger ZTE's 0x04 kernel RNDIS switch; real Windows hosts are detected cleanly
			# via CDC-ECM configured + no-carrier state and switched to 0x1403 RNDIS.
			echo 0 > os_desc/use 2>/dev/null || :
			echo "${USB_DEV_PFX}:fe" > functions/ecm.ecm/dev_addr 2>/dev/null || :
			echo "${USB_HOST_UAA_PFX}:fe" > functions/ecm.ecm/host_addr 2>/dev/null || :
			echo 20 > functions/ecm.ecm/qmult 2>/dev/null || :
			ln -s functions/ecm.ecm "configs/c.1/f$i" 2>/dev/null || :
			;;
		*mass_storage*)
			run_msconfig
			ln -s functions/mass_storage.0 "configs/c.1/f$i" 2>/dev/null || :
			;;
		*ffs*)
			ln -s functions/ffs.adb "configs/c.1/f$i" 2>/dev/null || :
			;;
		*diag*)
			ln -s functions/ffs.diag "configs/c.1/f$i" 2>/dev/null || :
			;;
		*serial*)
			ln -s functions/cser.nmea.1 "configs/c.1/f$i" 2>/dev/null || :
			;;
		*modem*)
			ln -s functions/cser.dun.0 "configs/c.1/f$i" 2>/dev/null || :
			;;
		*rmnet*)
			ln -s functions/gsi.rmnet "configs/c.1/f$i" 2>/dev/null || :
			;;
		*dpl*)
			ln -s functions/gsi.dpl "configs/c.1/f$i" 2>/dev/null || :
			;;
		*qdss*)
			ln -s functions/qdss.qdss_mdm "configs/c.1/f$i" 2>/dev/null || :
			;;
	esac
	i=$((i + 1))
done

if [ "$link_os_desc" = "1" ]; then
	ln -s configs/c.1 os_desc 2>/dev/null || :
fi

tries=0
while [ "$tries" -lt 10 ]; do
	udcname="$(ls -1 /sys/class/udc 2>/dev/null | head -n 1)"
	if [ -n "$udcname" ]; then
		echo "$udcname" > UDC 2>/dev/null || :
		break
	fi
	tries=$((tries + 1))
	sleep 1
done

ucode -e 'sleep(180)' 2>/dev/null || sleep 1
enslave_usb_netdevs
rm -f /tmp/usb_bind_in_progress

echo "$(date '+%Y-%m-%d %H:%M:%S') [u60-usb-switch] bound $vid:$pid ($fuctions) -> ${udcname:-none}" >> "$LOG_FILE" 2>/dev/null || :
cd /
exit 0
