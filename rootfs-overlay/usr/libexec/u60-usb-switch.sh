#!/bin/sh
# Unified Software-Path USB Gadget Composition Switcher for ZTE U60 Pro (SDX75 / OpenWrt 25.12.6)
# Replaces stock /sbin/usb/compositions/usb_switch (via bind-mount in init mountns) so USB LAN
# always uses mainline CPU u_ether functions (functions/ecm.ecm & functions/rndis.rndis) instead of
# Qualcomm's ipacm-dependent IPA GSI rings (gsi.ecm / gsi.rndis) which stall ep1in after LPM idle.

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
	_bmac="$(tr 'A-F' 'a-f' < /sys/class/net/br-lan/address 2>/dev/null || echo "02:52:50:00:01:fe")"
	_m1="${_bmac%%:*}"; _r="${_bmac#*:}"
	_m2="${_r%%:*}";    _r="${_r#*:}"
	_m3="${_r%%:*}";    _r="${_r#*:}"
	_m4="${_r%%:*}";    _r="${_r#*:}"
	_m5="${_r%%:*}"
	_d5="$(printf '%02x' $(( (0x${_m5:-01} + 1) & 0xff )) 2>/dev/null || echo 02)"
	_h5="$(printf '%02x' $(( (0x${_m5:-01} + 2) & 0xff )) 2>/dev/null || echo 03)"
	USB_DEV_PFX="${_m1:-02}:${_m2:-52}:${_m3:-50}:${_m4:-00}:${_d5}"
	USB_HOST_PFX="${_m1:-02}:${_m2:-52}:${_m3:-50}:${_m4:-00}:${_h5}"
fi
[ -n "$USB_SERIAL" ] || USB_SERIAL="MU5250ZTED0000000"

# Keep DWC3 & eUSB2 PHY runtime PM in native 'auto' mode so Qualcomm dwc3-msm's
# LPM <-> usb_role_switch(device) state machine never races on fast unplug/replug.
for pm in /sys/devices/platform/soc/a600000.ssusb/power/control \
          /sys/devices/platform/soc/a600000.ssusb/a600000.dwc3/power/control \
          /sys/devices/platform/soc/ff4000.hsphy/power/control; do
	[ -f "$pm" ] && echo auto > "$pm" 2>/dev/null || :
done

enslave_usb_netdevs() {
	[ -d /sys/class/net/br-lan ] || return 0
	ip link set dev br-lan up 2>/dev/null || :
	for uif in usb0 usb1 ecm0 rndis0 ncm0; do
		[ -d "/sys/class/net/$uif" ] || [ -L "/sys/class/net/$uif" ] || continue
		case "$uif" in
			usb0|usb1)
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

preferred_lan_comp() {
	if [ -f /data/openwrt-custom/state/usb_force_rndis ]; then
		echo "0x19d2 0x1403 rndis,mass_storage"
	elif [ -f /data/openwrt-custom/state/usb_force_ecm ] || [ ! -d "$G1/functions/ncm.0" ]; then
		echo "0x19d2 0x1405 ecm,mass_storage"
	else
		echo "0x19d2 0x1405 ncm,mass_storage"
	fi
}

if [ "${1:-}" = "START_PERIPHERAL" ]; then
	if [ -L "$SYMLINK_F1" ]; then
		f1_tgt="$(readlink "$SYMLINK_F1" 2>/dev/null || :)"
		if is_openwrt_active; then
			_need_recomp=0
			if [ -f /data/openwrt-custom/state/usb_force_rndis ]; then
				case "$f1_tgt" in *rndis.rndis*) ;; *) _need_recomp=1 ;; esac
			elif [ -f /data/openwrt-custom/state/usb_force_ecm ] || [ ! -d "$G1/functions/ncm.0" ]; then
				case "$f1_tgt" in *ecm.ecm*) ;; *) _need_recomp=1 ;; esac
			else
				case "$f1_tgt" in *ncm*) ;; *) _need_recomp=1 ;; esac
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
pid="${2:-0x1405}"
fuctions="${3:-ncm,mass_storage}"
serial_num="${4:-$USB_SERIAL}"

# Block Stock early-boot / MPSS pil_ready_nb / SSR daemons from switching g1 to diag-only (0x0016),
# CD-ROM-only (0x1225), or RNDIS-only (0x1404, unsupported on macOS/iOS) whenever OpenWrt is active
if is_openwrt_active; then
	if [ -f /data/openwrt-custom/state/usb_force_rndis ]; then
		case "$fuctions" in
			*rndis*) ;;
			*)
				vid="0x19d2"; pid="0x1403"; fuctions="rndis,mass_storage"
				;;
		esac
	elif [ -f /data/openwrt-custom/state/usb_force_ecm ] || [ ! -d "$G1/functions/ncm.0" ]; then
		case "$fuctions" in
			*ecm*) ;;
			*)
				echo "$(date '+%Y-%m-%d %H:%M:%S') [u60-usb-switch] normalized ($vid:$pid $fuctions) -> ecm,mass_storage" >> "$LOG_FILE" 2>/dev/null || :
				vid="0x19d2"; pid="0x1405"; fuctions="ecm,mass_storage"
				;;
		esac
	else
		case "$fuctions" in
			*ncm*|*ecm*)
				vid="0x19d2"; pid="0x1405"; fuctions="ncm,mass_storage"
				;;
			*)
				echo "$(date '+%Y-%m-%d %H:%M:%S') [u60-usb-switch] blocked non-NCM USB switch ($vid:$pid $fuctions); keeping ncm,mass_storage" >> "$LOG_FILE" 2>/dev/null || :
				vid="0x19d2"; pid="0x1405"; fuctions="ncm,mass_storage"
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

# Cap /tmp/usb.log at 64 KiB so long uptimes never bloat tmpfs
if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -gt 65536 ]; then
	tail -c 32768 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE" 2>/dev/null || :
fi

echo "$$" > /tmp/usb_bind_in_progress
trap 'rm -f /tmp/usb_bind_in_progress' EXIT INT TERM
cd "$G1" || exit 1

# Always cleanly detach UDC before mutating ConfigFS function symlinks
echo "" > UDC 2>/dev/null || :
ucode -e 'sleep(120)' 2>/dev/null || sleep 1

rm -f os_desc/c* configs/c*/f* 2>/dev/null || :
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
echo "ZTE Mobile Broadband" > strings/0x409/product 2>/dev/null || :
echo "ZTE,Incorporated" > strings/0x409/manufacturer 2>/dev/null || :
echo 1 > os_desc/use 2>/dev/null || :
echo 0x04 > os_desc/b_vendor_code 2>/dev/null || :
echo MSFT100 > os_desc/qw_sign 2>/dev/null || :

if [ "${from_adb:-y}" = "n" ] && [ -x /etc/launch_adbd ]; then
	pkill adbd 2>/dev/null || :
	/etc/launch_adbd start >/dev/null 2>&1 || :
	sleep 1
fi

i=1
for element in $(printf '%s' "$fuctions" | tr ',' ' '); do
	case "$element" in
		*rndis*)
			echo "${USB_DEV_PFX}:fd" > functions/rndis.rndis/dev_addr 2>/dev/null || :
			echo "${USB_HOST_PFX}:fd" > functions/rndis.rndis/host_addr 2>/dev/null || :
			echo 20 > functions/rndis.rndis/qmult 2>/dev/null || :
			ln -s functions/rndis.rndis "configs/c.1/f$i" 2>/dev/null || :
			echo 0x0 > bDeviceClass 2>/dev/null || :
			;;
		*ecm*|*ncm*)
			if [ ! -f /data/openwrt-custom/state/usb_force_ecm ] && [ -d functions/ncm.0 ]; then
				# High-speed CDC-NCM (16KB NTB multi-frame aggregation, 1.2-1.5+ Gbps on SuperSpeedPlus;
				# natively supported in-kernel by macOS AppleUSBNCM, iOS, Linux, Android & Windows 10/11)
				echo "${USB_DEV_PFX}:fc" > functions/ncm.0/dev_addr 2>/dev/null || :
				echo "${USB_HOST_PFX}:fe" > functions/ncm.0/host_addr 2>/dev/null || :
				echo 20 > functions/ncm.0/qmult 2>/dev/null || :
				ln -s functions/ncm.0 "configs/c.1/f$i" 2>/dev/null || :
				echo 0x0 > bDeviceClass 2>/dev/null || :
			else
				echo "${USB_DEV_PFX}:fe" > functions/ecm.ecm/dev_addr 2>/dev/null || :
				echo "${USB_HOST_PFX}:fe" > functions/ecm.ecm/host_addr 2>/dev/null || :
				echo 20 > functions/ecm.ecm/qmult 2>/dev/null || :
				ln -s functions/ecm.ecm "configs/c.1/f$i" 2>/dev/null || :
				echo 0x2 > bDeviceClass 2>/dev/null || :
			fi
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

rm -f /tmp/usb_bind_in_progress
ucode -e 'sleep(180)' 2>/dev/null || sleep 1
enslave_usb_netdevs

echo "$(date '+%Y-%m-%d %H:%M:%S') [u60-usb-switch] bound $vid:$pid ($fuctions) -> ${udcname:-none}" >> "$LOG_FILE" 2>/dev/null || :
cd /
exit 0
