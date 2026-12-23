#!/usr/bin/env bash
# =============================================================================
# PVEMigration.sh – prepare Linux VMs for migration from VMware to Proxmox
#
#   PVEMigration.sh                          check only (default, changes nothing)
#   PVEMigration.sh --apply                  make virtio persistent in initramfs, install qemu-guest-agent
#   PVEMigration.sh --apply --pin-nic-names  additionally pin NIC names by MAC
#   PVEMigration.sh --post                   run after the first boot on Proxmox
#   --force                                  continue on an unexpected platform (bare metal, KVM, ...)
#   --no-color                               disable colored output (also: NO_COLOR=1)
#
# Exit code: 0 = ok, 1 = warnings, 2 = errors
# =============================================================================
set -uo pipefail

MODE=check; PIN_NIC=0; USE_COLOR=1; FORCE=0
for a in "$@"; do
  case "$a" in
    --apply)         MODE=apply ;;
    --post)          MODE=post ;;
    --pin-nic-names) PIN_NIC=1 ;;
    --force)         FORCE=1 ;;
    --no-color)      USE_COLOR=0 ;;
    -h|--help)       sed -n '3,12p' "$0"; exit 0 ;;
    *) echo "Unknown option: $a" >&2; exit 2 ;;
  esac
done
[ "$(id -u)" -eq 0 ] || { echo "Please run as root." >&2; exit 2; }

# Colors only on an interactive terminal (decided before stdout is redirected to tee)
if [ "$USE_COLOR" -eq 1 ] && [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
  C_OK=$'\e[32m'; C_INFO=$'\e[36m'; C_WARN=$'\e[33m'; C_FAIL=$'\e[1;31m'; C_HDR=$'\e[1m'; C_RST=$'\e[0m'
else
  C_OK=''; C_INFO=''; C_WARN=''; C_FAIL=''; C_HDR=''; C_RST=''
fi

STAMP=$(date +%Y%m%d-%H%M%S)
LOG=/var/log/PVEMigration-$STAMP.log
BACKUP=/root/PVEMigration-$STAMP
# Screen gets colors, log file gets plain text
exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >> "$LOG")) 2>&1

# Modules that must be in the initramfs to boot from disk.
# virtio_net intentionally excluded: it is loaded from the root FS after boot.
# virtio / virtio_ring are pulled in automatically as dependencies.
BOOT_MODS="virtio_pci virtio_blk virtio_scsi"

WARN=0; ERR=0; KWARN=0; NWARN=0
NEED=""; NOPERSIST=""; ADD_MODS=""; FORCE_REGEN=0
SCSI_OK=0; BLK_OK=0; NET_OK=0
NICS=""; FW=bios; SB=0; QGA=0; IRT=unknown; KERNELS=""; PLAT=unknown; CONT=""

ok()   { echo "  ${C_OK}[OK]${C_RST}   $*"; }
info() { echo "  ${C_INFO}[INFO]${C_RST} $*"; }
warn() { echo "  ${C_WARN}[WARN]${C_RST} $*"; WARN=$((WARN+1)); }
err()  { echo "  ${C_FAIL}[FAIL]${C_RST} $*"; ERR=$((ERR+1)); }
hdr()  { echo; echo "${C_HDR}== $* ==${C_RST}"; }
have() { command -v "$1" >/dev/null 2>&1; }

result_line() {
  local col=$C_OK
  [ "$WARN" -gt 0 ] && col=$C_WARN
  [ "$ERR" -gt 0 ] && col=$C_FAIL
  echo
  echo "  ${col}Result: $WARN warning(s), $ERR error(s)${C_RST} – log: $LOG"
}
finish() { result_line; exit 2; }

# Abort unless --force is given
guard() {
  if [ "$FORCE" -eq 1 ]; then warn "$1 – continuing because of --force"
  else err "$1 – aborting (override with --force)"; finish; fi
}
# Warning in check mode, guard in apply mode
notice() { if [ "$MODE" = apply ]; then guard "$1"; else warn "$1"; fi; }

# --------------------------------------------------------------- Helpers ----
pkg_installed() {
  if have dpkg-query; then
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "ok installed"
  elif have rpm; then
    rpm -q "$1" >/dev/null 2>&1
  else
    return 1
  fi
}

pkg_install() {
  if   have dnf;     then dnf -y install "$@"
  elif have yum;     then yum -y install "$@"
  elif have zypper;  then zypper -n install "$@"
  elif have apt-get; then apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get -y install "$@"
  else return 1; fi
}

pkg_remove() {
  if   have dnf;     then dnf -y remove "$@"
  elif have yum;     then yum -y remove "$@"
  elif have zypper;  then zypper -n rm "$@"
  elif have apt-get; then DEBIAN_FRONTEND=noninteractive apt-get -y purge "$@"
  else return 1; fi
}

enable_svc() {
  if have systemctl; then
    systemctl enable "$1" >/dev/null 2>&1 || true   # unit is sometimes "static" (started via udev) – fine
  elif have chkconfig; then
    chkconfig qemu-ga on 2>/dev/null || chkconfig "$1" on 2>/dev/null || true   # RHEL 6: qemu-ga
  fi
}

# Path of the initramfs for a kernel version (RHEL/SUSE/Debian/legacy)
initrd_for() {
  local f
  for f in "/boot/initramfs-$1.img" "/boot/initrd.img-$1" "/boot/initrd-$1" "/boot/initrd-$1.img"; do
    [ -f "$f" ] && { echo "$f"; return; }
  done
}

# Prints the .link file that pins NIC name $1 to MAC $2 (any file in /etc/systemd/network)
pinned_by() {
  local f
  for f in /etc/systemd/network/*.link; do
    [ -f "$f" ] || continue
    grep -qiE "^[[:space:]]*MACAddress=[[:space:]]*$2[[:space:]]*\$" "$f" && \
      grep -qE "^[[:space:]]*Name=[[:space:]]*$1[[:space:]]*\$" "$f" && { echo "$f"; return 0; }
  done
  return 1
}

# builtin | module | missing
mod_state() {
  if grep -qE "/$1\.ko\$" "/lib/modules/$2/modules.builtin" 2>/dev/null; then echo builtin
  elif modinfo -k "$2" "$1" >/dev/null 2>&1; then echo module
  else echo missing; fi
}

# Prints where module $1 is made persistent for future initramfs builds; rc 1 if not.
# Approximates the tool's config logic (does not evaluate omit_drivers or exotic overrides).
persist_src() {
  local pat=${1//_/[_-]} files hl mm f
  case $IRT in
    dracut)
      files=$(ls /usr/lib/dracut/dracut.conf.d/*.conf /etc/dracut.conf /etc/dracut.conf.d/*.conf 2>/dev/null)
      [ -n "$files" ] || return 1
      hl=$(grep -hE '^[[:space:]]*hostonly=' $files 2>/dev/null | tail -n1)
      if grep -qE "=[\"']?no" <<<"$hl"; then echo "hostonly=no"; return 0; fi
      for f in $files; do
        grep -qE "^[[:space:]]*(add|force)_drivers\+?=.*[\"' ]$pat([\"' ]|\$)" "$f" && { echo "$f"; return 0; }
      done ;;
    initramfs-tools)
      mm=$(grep -hE '^MODULES=' /etc/initramfs-tools/initramfs.conf /etc/initramfs-tools/conf.d/* 2>/dev/null | tail -n1)
      case "${mm:-MODULES=most}" in *most*) echo "MODULES=most"; return 0 ;; esac
      for f in /etc/initramfs-tools/modules /usr/share/initramfs-tools/modules.d/*; do
        grep -qE "^[[:space:]]*$pat([[:space:]]|\$)" "$f" 2>/dev/null && { echo "$f"; return 0; }
      done ;;
  esac
  return 1
}

list_initrd() {
  case $IRT in
    dracut)          lsinitrd "$1" 2>/dev/null ;;
    initramfs-tools) lsinitramfs "$1" 2>/dev/null ;;
    *)               zcat "$1" 2>/dev/null | cpio -t 2>/dev/null ;;
  esac
}

# -------------------------------------------------------------- Platform ----
detect_platform() {
  local v="" c="" vendor product
  vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)
  product=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
  if have systemd-detect-virt; then
    c=$(systemd-detect-virt -c 2>/dev/null)
    v=$(systemd-detect-virt -v 2>/dev/null)
  fi
  [ "$c" = none ] && c=""
  [ -z "$c" ] && [ -f /.dockerenv ] && c=docker
  [ -z "$c" ] && [ -f /run/.containerenv ] && c=podman
  if [ -z "$v" ]; then                    # fallback without systemd: DMI / CPU flag
    case "$vendor $product" in
      *VMware*)               v=vmware ;;
      *QEMU*|*KVM*)           v=kvm ;;
      *Microsoft*Virtual*)    v=microsoft ;;
      *Xen*)                  v=xen ;;
      *innotek*|*VirtualBox*) v=oracle ;;
      *) if grep -qw hypervisor /proc/cpuinfo 2>/dev/null; then v=unknown; else v=none; fi ;;
    esac
  fi
  [ "$v" = qemu ] && v=kvm
  PLAT=$v; CONT=$c
  info "Platform: $PLAT${vendor:+ ($vendor${product:+ / $product})}"
}

check_platform() {
  if [ -n "$CONT" ]; then
    err "Running inside a container ($CONT) – no own kernel/initramfs, nothing to prepare"
    finish
  fi
  if [ "$MODE" = post ]; then
    if [ "$PLAT" = kvm ]; then ok "Running on KVM/QEMU (Proxmox)"
    else guard "Not running on KVM/QEMU (detected: $PLAT) – --post is meant for the first boot on Proxmox"; fi
    return
  fi
  case $PLAT in
    vmware) ok "Running on VMware (expected source platform)" ;;
    kvm)    notice "Running on KVM/QEMU – VM seems to be migrated already, use --post" ;;
    none)   notice "No hypervisor detected – this looks like bare metal" ;;
    *)      notice "Untested source platform: $PLAT" ;;
  esac
}

# ---------------------------------------------------------------- Checks ----
detect_system() {
  hdr "System"
  [ -r /etc/os-release ] && . /etc/os-release
  local os=${PRETTY_NAME:-$(cat /etc/redhat-release /etc/SuSE-release 2>/dev/null | head -n1)}
  KREL=$(uname -r)
  info "OS:     ${os:-unknown}"
  info "Kernel: $KREL"
  detect_platform
  check_platform

  # Decide by tool, not by distribution
  if have dpkg-query && dpkg-query -W -f='${Status}' initramfs-tools 2>/dev/null | grep -q "ok installed"; then
    IRT=initramfs-tools
  elif have dracut;           then IRT=dracut
  elif have update-initramfs; then IRT=initramfs-tools
  elif have mkinitcpio;       then IRT=mkinitcpio
  elif have mkinitrd;         then IRT=mkinitrd
  fi
  info "initramfs tool: $IRT"
  if [ "$IRT" = initramfs-tools ]; then
    local mm
    mm=$(grep -hE '^MODULES=' /etc/initramfs-tools/initramfs.conf /etc/initramfs-tools/conf.d/* 2>/dev/null | tail -n1)
    info "initramfs-tools: ${mm:-MODULES=most}"
  fi

  if [ -d /sys/firmware/efi ]; then
    FW=uefi; info "Firmware: UEFI"
    if have mokutil && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
      SB=1; info "Secure Boot: enabled"
    else
      info "Secure Boot: disabled"
    fi
  else
    info "Firmware: BIOS"
  fi

  local d k
  for d in /lib/modules/*/; do
    k=$(basename "$d")
    [ -n "$(initrd_for "$k")" ] && KERNELS="$KERNELS $k"
  done
  [ -n "$KERNELS" ] || err "No initramfs found for any installed kernel"
}

check_kernels() {
  hdr "virtio drivers"
  NEED=""; NOPERSIST=""; ADD_MODS=""
  local k img content m s src
  for k in $KERNELS; do
    img=$(initrd_for "$k")
    content=$(list_initrd "$img")
    echo "  -- Kernel $k ($img)"
    for m in $BOOT_MODS; do
      s=$(mod_state "$m" "$k")
      case $s in
        builtin) ok "$m: built into kernel" ;;
        missing) warn "$m: not available in this kernel" ;;
        module)
          if [ -z "$content" ]; then
            warn "$m: module available, but initramfs not readable"
          elif grep -qE "/$m\.ko(\.(xz|zst|gz))?\$" <<<"$content"; then
            ok "$m: in initramfs"
          else
            warn "$m: module available, but NOT in initramfs"
            case " $NEED " in *" $m "*) ;; *) NEED="$NEED $m" ;; esac
          fi ;;
      esac
      if [ "$k" = "$KREL" ]; then
        [ "$s" = module ] && ADD_MODS="$ADD_MODS $m"
        [ "$s" != missing ] && [ "$m" = virtio_scsi ] && SCSI_OK=1
        [ "$s" != missing ] && [ "$m" = virtio_blk ]  && BLK_OK=1
      fi
    done
  done

  if [ -n "$ADD_MODS" ]; then
    echo "  -- Persistence (future initramfs builds, e.g. kernel updates)"
    for m in $ADD_MODS; do
      if src=$(persist_src "$m"); then
        ok "$m: persistent ($src)"
      else
        warn "$m: not persistent – a future initramfs rebuild may drop it"
        NOPERSIST="$NOPERSIST $m"
      fi
    done
  fi

  [ "$(mod_state virtio_net "$KREL")" != missing ] && NET_OK=1
  [ "$NET_OK" -eq 1 ] && ok "virtio_net available" || warn "virtio_net missing -> use NIC model vmxnet3"
  have grubby && info "GRUB default kernel: $(grubby --default-kernel 2>/dev/null)"
}

check_disks() {
  hdr "Disks / Boot"
  local bad
  bad=$(awk '!/^[[:space:]]*#/ && $1 ~ /^\/dev\/(sd|hd|vd|xvd)[a-z]+[0-9]*$/ {printf "%s (%s) ", $1, $2}' /etc/fstab)
  if [ -n "$bad" ]; then warn "fstab uses device names: $bad-> switch to UUID="
  else ok "fstab uses UUID/LABEL/LVM"; fi
  if grep -qE '(root|resume)=/dev/(sd|hd|vd)[a-z]' /proc/cmdline; then
    warn "Kernel cmdline uses device names: $(cat /proc/cmdline)"
  else
    ok "Kernel cmdline has no fixed device names"
  fi
  info "Root FS: $(df -P / | awk 'NR==2{print $1}')"
}

check_network() {
  hdr "Network"
  NICS=""
  local p n drv mac ips refs pin
  for p in /sys/class/net/*; do
    n=${p##*/}
    [ "$n" = lo ] && continue
    [ -e "$p/device" ] || continue          # real NICs only, no bridges/bonds/VLANs
    drv=$(basename "$(readlink -f "$p/device/driver" 2>/dev/null)")
    mac=$(cat "$p/address")
    ips=$(ip -o -4 addr show dev "$n" 2>/dev/null | awk '{printf "%s ", $4}')
    info "$n: MAC $mac, driver $drv, IPv4 ${ips:--}"
    NICS="$NICS $n=$mac"
    [ "$MODE" = post ] && continue
    refs=$(grep -rlsw -- "$n" /etc/sysconfig/network-scripts /etc/sysconfig/network \
             /etc/NetworkManager/system-connections /etc/netplan /etc/network/interfaces \
             /etc/network/interfaces.d /etc/systemd/network 2>/dev/null | grep -v '\.link$' | tr '\n' ' ')
    pin=$(pinned_by "$n" "$mac")
    if [ -n "$pin" ]; then
      ok "$n is pinned by MAC in $pin (keep MAC $mac in Proxmox)"
    elif [ -n "$refs" ]; then
      warn "$n is referenced by name in: $refs-> name will change on Proxmox (e.g. ens18), see --pin-nic-names"
    fi
  done
  [ -f /etc/udev/rules.d/70-persistent-net.rules ] && \
    warn "70-persistent-net.rules present: keep the MAC in Proxmox, otherwise eth0 becomes eth1"
}

check_tools() {
  hdr "VMware Tools / QEMU Guest Agent"
  [ -x /usr/bin/vmware-uninstall-tools.pl ] && \
    warn "Legacy VMware Tools (tar install) found -> remove with vmware-uninstall-tools.pl before migration"
  pkg_installed open-vm-tools && info "open-vm-tools installed -> remove only with --post on Proxmox"
  if pkg_installed qemu-guest-agent; then
    QGA=1; ok "qemu-guest-agent installed"
  elif [ "$MODE" = check ]; then
    warn "qemu-guest-agent not installed (--apply will install it)"
  fi
}

# --------------------------------------------------------------- Actions ----
pin_nics() {
  hdr "Pin NIC names by MAC"
  if [ ! -d /run/systemd/system ]; then
    warn "No systemd/udev with .link support – adjust network config after migration"
    return
  fi
  mkdir -p /etc/systemd/network
  local e n mac f pin
  for e in $NICS; do
    n=${e%%=*}; mac=${e#*=}
    pin=$(pinned_by "$n" "$mac")
    if [ -n "$pin" ]; then
      ok "$n already pinned in $pin"
      continue
    fi
    if [[ $n =~ ^eth[0-9]+$ ]]; then
      warn "$n: kernel name, cannot be pinned reliably – adjust config after migration"
      continue
    fi
    f=/etc/systemd/network/10-pvemigration-$n.link
    printf '# created by PVEMigration.sh (%s)\n[Match]\nMACAddress=%s\n\n[Link]\nName=%s\n' "$STAMP" "$mac" "$n" > "$f"
    ok "$f created (keep MAC $mac in Proxmox!)"
    FORCE_REGEN=1    # .link files must also go into the initramfs
  done
}

apply_initrd() {
  hdr "Update initramfs"
  if [ -z "$NEED" ] && [ -z "$NOPERSIST" ] && [ "$FORCE_REGEN" -eq 0 ]; then ok "nothing to do"; return; fi

  # 1. Make drivers (and pinned .link files) persistent for future builds
  case $IRT in
    dracut)
      {
        echo "# created by PVEMigration.sh ($STAMP)"
        [ -n "$ADD_MODS" ] && echo "add_drivers+=\" ${ADD_MODS# } \""
        ls /etc/systemd/network/10-pvemigration-*.link >/dev/null 2>&1 && \
          echo "install_items+=\" $(echo /etc/systemd/network/10-pvemigration-*.link) \""
      } > /etc/dracut.conf.d/90-pvemigration.conf
      info "/etc/dracut.conf.d/90-pvemigration.conf written" ;;
    initramfs-tools)
      local f=/etc/initramfs-tools/modules m
      for m in $ADD_MODS; do
        grep -qE "^[[:space:]]*$m([[:space:]]|\$)" "$f" 2>/dev/null || { echo "$m" >> "$f"; info "$m -> $f"; }
      done ;;
    *)
      err "initramfs tool '$IRT' is not supported automatically – add manually:$ADD_MODS"
      return ;;
  esac

  # 2. Rebuild only if something is missing in the image or .link files must be added
  if [ -z "$NEED" ] && [ "$FORCE_REGEN" -eq 0 ]; then
    ok "Drivers already in initramfs – configuration persisted, no rebuild needed"
  else
    local k img max=0 sz avail
    mkdir -p "$BACKUP"
    for k in $KERNELS; do
      img=$(initrd_for "$k")
      cp -a "$img" "$BACKUP/" || { err "Backup of $img failed – aborting"; return; }
      sz=$(du -k "$img" | cut -f1); [ "$sz" -gt "$max" ] && max=$sz
    done
    info "initramfs images backed up to: $BACKUP"
    avail=$(df -Pk /boot | awk 'NR==2{print $4}')
    if [ "$avail" -lt $((max * 2)) ]; then
      err "/boot has only ${avail} KB free (approx. $((max * 2)) KB required) – aborting"
      return
    fi
    case $IRT in
      dracut)
        for k in $KERNELS; do
          img=$(initrd_for "$k")
          info "dracut -f $img $k"
          dracut -f "$img" "$k" || err "dracut failed for $k (backup: $BACKUP)"
        done ;;
      initramfs-tools)
        update-initramfs -u -k all || err "update-initramfs failed (backup: $BACKUP)" ;;
    esac
  fi

  WARN=$((WARN - KWARN))     # replace warnings from the first check with the re-check results
  check_kernels
  [ -n "$NEED" ] && err "Still missing from initramfs after rebuild:$NEED"
  [ -n "$NOPERSIST" ] && err "Still not persistent:$NOPERSIST"
}

apply_tools() {
  hdr "Install QEMU Guest Agent"
  [ "$QGA" -eq 1 ] && { ok "already installed"; return; }
  if pkg_install qemu-guest-agent; then
    ok "qemu-guest-agent installed (starts only on Proxmox with the agent enabled)"
    enable_svc qemu-guest-agent
  else
    warn "Installation failed (repository reachable?) – install after migration"
  fi
}

do_post() {
  hdr "Post-migration"
  local mods p
  mods=$(lsmod)
  for p in virtio_scsi virtio_blk virtio_net; do
    grep -q "^$p " <<<"$mods" && ok "$p loaded"
  done
  for p in open-vm-tools-desktop open-vm-tools; do
    if pkg_installed "$p"; then
      pkg_remove "$p" && ok "$p removed" || warn "$p could not be removed"
    fi
  done
  pkg_installed qemu-guest-agent || pkg_install qemu-guest-agent || warn "qemu-guest-agent could not be installed"
  if have systemctl; then
    enable_svc qemu-guest-agent
    systemctl start qemu-guest-agent >/dev/null 2>&1
    systemctl is-active -q qemu-guest-agent && ok "qemu-guest-agent running" || \
      warn "qemu-guest-agent not running – agent enabled in Proxmox? (Options -> QEMU Guest Agent, then power off/on)"
  fi
  check_network
  ip route 2>/dev/null | grep -q '^default' && ok "default route present" || \
    warn "no default route – check network config (NIC name changed?)"
}

summary() {
  if [ "$MODE" != post ]; then
    hdr "Checklist for the Proxmox VM (verify after ESXi import)"
    local e n mac model=vmxnet3 note
    if [ "$SCSI_OK" -eq 1 ]; then
      echo "  [ ] SCSI controller: VirtIO SCSI single, disks on scsiX (names stay /dev/sdX)"
    elif [ "$BLK_OK" -eq 1 ]; then
      echo "  [ ] Disk bus: VirtIO Block (virtioX) – disks will be named /dev/vdX"
    else
      echo "  [ ] Disk bus: SATA (no virtio available)"
    fi
    [ "$NET_OK" -eq 1 ] && model=virtio
    for e in $NICS; do
      n=${e%%=*}; mac=${e#*=}
      note=""; [ -n "$(pinned_by "$n" "$mac")" ] && note=" (required – name is pinned to this MAC)"
      echo "  [ ] NIC $n: model $model, MAC $mac$note"
    done
    if [ "$FW" = uefi ]; then
      echo "  [ ] Firmware: OVMF (UEFI)"
      if [ "$SB" -eq 1 ]; then
        echo "  [ ] EFI disk: present, pre-enrolled keys: yes (Secure Boot enabled in guest)"
      else
        echo "  [ ] EFI disk: present, pre-enrolled keys: no (Secure Boot disabled in guest)"
      fi
    else
      echo "  [ ] Firmware: SeaBIOS"
    fi
    echo "  [ ] QEMU Guest Agent: enabled (Options -> QEMU Guest Agent)"
  fi
  result_line
}

# ------------------------------------------------------------------ Main ----
echo "${C_HDR}PVEMigration.sh${C_RST} – mode: $MODE – $(hostname) – $STAMP"
detect_system
if [ "$MODE" = post ]; then
  do_post
else
  w0=$WARN; check_kernels; KWARN=$((WARN - w0))
  check_disks
  w0=$WARN; check_network; NWARN=$((WARN - w0))
  check_tools
  if [ "$MODE" = apply ]; then
    if [ "$PIN_NIC" -eq 1 ]; then
      pin_nics
      WARN=$((WARN - NWARN))   # replace warnings from the first network check with the re-check results
      check_network
    fi
    apply_initrd
    apply_tools
  fi
fi
summary

[ "$ERR" -gt 0 ] && exit 2
[ "$WARN" -gt 0 ] && exit 1
exit 0