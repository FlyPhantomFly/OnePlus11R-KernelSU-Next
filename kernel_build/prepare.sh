#!/usr/bin/env bash
# Prepare a patched kernel work tree from the synced sources.
#
# Reads the pristine trees under src/ and deps/, copies them to work/, and
# applies the WildKernels v2.4.0-r1 patch sequence plus the pinned
# Baseband-guard, SUSFS 2.4.0, NTSync and BBRv3 patches.
#
# Environment:
#   FEATURES_FILE  optional path(s) to config fragments appended to gki_defconfig
#   EXTRA_PATCHES  set to 1 to apply the extra kernel_patches changes
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$ROOT/src"
DEPS="$ROOT/deps"
WORK="$ROOT/work"
LOG="$ROOT/logs/prepare.log"
KP="$DEPS/kernel_patches"
SUSFS="$DEPS/susfs4ksu"
BBG_SRC="$DEPS/Baseband-guard"
WKOPS="$DEPS/OnePlus_KernelSU_SUSFS"
FEATURES_FILE="${FEATURES_FILE:-}"
# The extra changes from kernel_patches main (hide_adb_jdwp, USB-ADB gate,
# SDP 900 mA charging) are opt-in. Set EXTRA_PATCHES=1 to include them.
EXTRA_PATCHES="${EXTRA_PATCHES:-0}"

mkdir -p "$ROOT/logs"
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1

log() { printf '[prepare %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[[ -f "$ROOT/SYNCED.lock" ]] || die "run sync.sh first"
[[ -d "$SRC/kernel_platform/common" ]] || die "missing synced sources; run sync.sh"

rm -rf "$WORK"
mkdir -p "$WORK/kernel_platform"
log "copying work tree (reflink)"
cp -a --reflink=auto "$SRC/kernel_platform/common" "$WORK/kernel_platform/common"
cp -a --reflink=auto "$SRC/kernel_platform/KernelSU-Next" "$WORK/kernel_platform/KernelSU-Next"
ln -s "$SRC/kernel_platform/prebuilts" "$WORK/kernel_platform/prebuilts"
ln -s "$SRC/kernel_platform/prebuilts-master" "$WORK/kernel_platform/prebuilts-master"
# common/kernel/oplus_cpu -> ../../../vendor/oplus/kernel/cpu
[[ -d "$SRC/vendor" ]] && ln -s "$SRC/vendor" "$WORK/vendor"
for d in build oplus qcom; do
  [[ -d "$SRC/kernel_platform/$d" ]] && ln -s "$SRC/kernel_platform/$d" "$WORK/kernel_platform/$d"
done

COMMON="$WORK/kernel_platform/common"
KSUN="$WORK/kernel_platform/KernelSU-Next"
[[ -d "$COMMON" && -d "$KSUN" ]] || die "work tree copy failed"

KVER_MAJOR=$(awk '/^VERSION =/{print $3}' "$COMMON/Makefile")
KVER_PATCH=$(awk '/^PATCHLEVEL =/{print $3}' "$COMMON/Makefile")
KVER_SUB=$(awk '/^SUBLEVEL =/{print $3}' "$COMMON/Makefile")
KERNEL_VER="$KVER_MAJOR.$KVER_PATCH"
KERNEL_FULL="$KERNEL_VER.$KVER_SUB"
KMI="android12-${KVER_MAJOR}.${KVER_PATCH}"
log "kernel $KERNEL_FULL ($KMI)"

in_kdir() { ( cd "$COMMON" && "$@" ); }
in_ksu()  { ( cd "$KSUN" && "$@" ); }
apply_patch() { # file [extra patch args...]
  local f="$1"; shift
  log "patch $(basename "$f")"
  in_kdir patch -p1 --forward --no-backup-if-mismatch "$@" < "$f"
}

append_defconfig() {
  local target="$COMMON/arch/arm64/configs/gki_defconfig"
  cat >> "$target"
}

DRY_LOG="$ROOT/logs/susfs-dry.log"

# ---- 1. ABI protected exports cleanup (as in the WildKernels action) --------
rm -f "$COMMON"/android/abi_gki_protected_exports_* 2>/dev/null || true
if [[ -f "$COMMON/modules.bzl" ]]; then
  sed -i 's/protected_modules = \[.*\]/protected_modules = []/' "$COMMON/modules.bzl" || true
fi

# ---- 2. KernelSU-Next integration -------------------------------------------
log "integrating KernelSU-Next @ $(git -C "$KSUN" rev-parse --short HEAD)"
ln -sfn "$(realpath --relative-to="$COMMON/drivers" "$KSUN/kernel")" "$COMMON/drivers/kernelsu"
if ! grep -q 'kernelsu' "$COMMON/drivers/Makefile"; then
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$COMMON/drivers/Makefile"
fi
if ! grep -q 'drivers/kernelsu/Kconfig' "$COMMON/drivers/Kconfig"; then
  sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' "$COMMON/drivers/Kconfig"
fi
if [[ -f "$KSUN/kernel/ksu.c" ]]; then
  sed -i 's/#if defined(CONFIG_STACKPROTECTOR) && (defined(CONFIG_ARM64) && !defined(CONFIG_STACKPROTECTOR_PER_TASK))/#if 0/' "$KSUN/kernel/ksu.c"
fi
append_defconfig <<'EOF'
CONFIG_KSU=y
CONFIG_KSU_KPROBES_HOOK=n
EOF

# ---- 3. SUSFS patches (v2.4.0 gki-android12-5.10) ---------------------------
log "SUSFS source copy"
cp -a "$SUSFS/kernel_patches/fs/." "$COMMON/fs/"
cp -a "$SUSFS/kernel_patches/include/linux/." "$COMMON/include/linux/"
SUSFS_VER=$(grep '#define SUSFS_VERSION' "$COMMON/include/linux/susfs.h" | awk -F'"' '{print $2}')
[[ -n "$SUSFS_VER" ]] || die "could not read SUSFS_VERSION"
# The KSU-side SUSFS fix patches must match the pinned KernelSU-Next commit.
# kernel_patches c25b0bc targets KSUN 33764 / uapi 7 (8d5f83e6).
SUBFIX="$KP/next/susfs_fix_patches/$SUSFS_VER"
[[ -d "$SUBFIX" ]] || die "missing fix patches for $SUSFS_VER at $SUBFIX"
log "SUSFS $SUSFS_VER"

log "patching KernelSU-Next for SUSFS"
( cd "$KSUN" && patch -p1 --forward --no-backup-if-mismatch < "$SUSFS/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch" ) || true
while IFS= read -r rej; do
  [[ -z "$rej" ]] && continue
  base="$(basename "$rej" .rej)"
  fp="$SUBFIX/fix_$base.patch"
  [[ -f "$fp" ]] || die "unresolved reject $rej (no $fp)"
  log "  fixing $base"
  ( cd "$KSUN" && patch -p1 --forward --no-backup-if-mismatch < "$fp" )
  rm -f "$rej"
done < <(find "$KSUN" -name '*.rej')
if find "$KSUN" -name '*.rej' | grep -q .; then die "unresolved KSUN rejects"; fi
( cd "$KSUN" && patch -p1 --forward --no-backup-if-mismatch < "$SUBFIX/overwrite_hook_mode.patch" )
( cd "$KSUN" && patch -p1 --forward --no-backup-if-mismatch < "$SUBFIX/ksu_toolkit.patch" )

STATE="$ROOT/logs/susfs-compat-${KMI}.json"
rm -f "$STATE"
log "apply_kernel_compat stage 1"
python3 "$WKOPS/scripts/kernel_fix_patches/apply_kernel_compat.py" \
  --stage 1 --root "$COMMON" --kmi "$KMI" --sublevel "$KVER_SUB" --soc waipio --state "$STATE"

MAIN_PATCH="$SUSFS/kernel_patches/50_add_susfs_in_gki-${KMI}.patch"
FIX_PATCH="$SUBFIX/fix_50_add_susfs_in_gki-${KMI}.patch"
[[ -f "$MAIN_PATCH" ]] || die "missing $MAIN_PATCH"
log "applying SUSFS main patch $(basename "$MAIN_PATCH")"
if in_kdir patch --dry-run --forward --batch -p1 < "$MAIN_PATCH" >"$DRY_LOG" 2>&1; then
  apply_patch "$MAIN_PATCH" --batch
else
  [[ -f "$FIX_PATCH" ]] || { cat "$DRY_LOG" >&2; die "SUSFS main patch conflicts with no fix patch"; }
  log "SUSFS main patch conflicts; applying fix companion $(basename "$FIX_PATCH")"
  in_kdir patch -p1 --forward --batch --no-backup-if-mismatch < "$MAIN_PATCH" || true
  apply_patch "$FIX_PATCH" --batch
  fixed=$(grep -E '^\+\+\+ ' "$FIX_PATCH" | awk '{print $2}' | sed -E 's/^[ab]\///')
  while IFS= read -r rej; do
    [[ -z "$rej" ]] && continue
    tf="$(basename "${rej%.rej}")"
    if echo "$fixed" | grep -Fxq "$tf"; then
      rm -f "$rej"
    else
      cat "$rej" >&2
      die "unresolved reject after fix patch: $rej"
    fi
  done < <(find "$COMMON" -name '*.rej')
fi
find "$COMMON" -name '*.rej' -delete

log "apply_kernel_compat stage 2"
python3 "$WKOPS/scripts/kernel_fix_patches/apply_kernel_compat.py" \
  --stage 2 --root "$COMMON" --kmi "$KMI" --sublevel "$KVER_SUB" --soc waipio --state "$STATE"

if [[ "$EXTRA_PATCHES" == "1" ]]; then
  apply_patch "$KP/common/hide_adb_jdwp_sockets.patch"
else
  log "skipping hide_adb_jdwp_sockets.patch (EXTRA_PATCHES=0)"
fi

append_defconfig <<'EOF'
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_SUS_OVERLAYFS=n
CONFIG_KSU_SUSFS_TRY_UMOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT=y
CONFIG_KSU_SUSFS_SPOOF_UNAME=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_OPEN_REDIRECT=y
CONFIG_KSU_SUSFS_SUS_MAP=y
CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER=y
CONFIG_KSU_SUSFS_SUS_SU=n
EOF

# ---- 4. Baseband-guard LSM --------------------------------------------------
log "adding Baseband-guard LSM"
cp -a --reflink=auto "$BBG_SRC" "$COMMON/Baseband-guard"
ln -sfn ../Baseband-guard "$COMMON/security/baseband-guard"
if ! grep -q 'baseband-guard' "$COMMON/security/Makefile"; then
  printf '\nobj-$(CONFIG_BBG) += baseband-guard/\n' >> "$COMMON/security/Makefile"
fi
if ! grep -q 'security/baseband-guard/Kconfig' "$COMMON/security/Kconfig"; then
  awk '
    { a[NR]=$0 } END {
      last=0; for (i=1;i<=NR;i++) if (a[i] ~ /^endmenu[[:space:]]*$/) last=i;
      for (i=1;i<=NR;i++) { if (i==last) print "source \"security/baseband-guard/Kconfig\""; print a[i] }
    }' "$COMMON/security/Kconfig" > "$COMMON/security/Kconfig.tmp"
  mv "$COMMON/security/Kconfig.tmp" "$COMMON/security/Kconfig"
fi
if ! grep -q '#define DEFINE_LSM(lsm)' "$COMMON/include/linux/lsm_hooks.h"; then
  die "unexpected pre-LSM-framework kernel; Baseband-guard setup needs manual review"
fi
sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' "$COMMON/security/Kconfig"
printf 'CONFIG_BBG=y\n' | append_defconfig

# ---- 5. Other OnePlus / kernel patches --------------------------------------
apply_patch "$KP/gki_ptrace.patch" -F 3

log "module overlay mechanism patch"
apply_patch "$KP/oneplus/module_overlay/0001-module-Add-module-intercept-and-overlay-mechanism-${KMI}.patch"
if [[ -d "$COMMON/kernel/module/module_overlay" ]]; then
  chmod +x "$COMMON/kernel/module/module_overlay/convert_overlay.sh" || true
elif [[ -d "$COMMON/kernel/module_overlay" ]]; then
  chmod +x "$COMMON/kernel/module_overlay/convert_overlay.sh" || true
fi
# No sm8475/waipio payloads exist in the pinned module_overlay tree yet.
if find "$KP/oneplus/module_overlay/modules" -name '*sm8475*' -o -name '*waipio*' | grep -q .; then
  log "WARNING: matching module_overlay payloads found; copy step not implemented"
fi

if [[ "$EXTRA_PATCHES" == "1" ]]; then
  apply_patch "$KP/oneplus/0001-misc-oplus-sdp-900ma.patch"

  log "usbadb_gate patch"
  sh "$KP/common/usbadb-gate/patches/apply.sh" "$COMMON" "$KSUN"
  append_defconfig <<'EOF'
CONFIG_USBADB_GATE=y
CONFIG_USBADB_GATE_UDC_STATE="/sys/class/udc/a600000.dwc3/state"
EOF
else
  log "skipping sdp900ma and usbadb_gate (EXTRA_PATCHES=0)"
fi

# ---- 6. Optimisation patches (kernel 5.10 path from the WildKernels action) -
log "optimisation patches"
for p in \
  optimized_mem_operations.patch \
  file_struct_8bytes_align.patch \
  reduce_cache_pressure.patch \
  mem_opt_prefetch.patch \
  minimise_wakeup_time.patch \
  int_sqrt.patch \
  reduce_gc_thread_sleep_time.patch \
  add_timeout_wakelocks_globally.patch \
  f2fs_reduce_congestion.patch \
  reduce_freeze_timeout.patch \
  clear_page_16bytes_align.patch \
  add_limitation_scaling_min_freq.patch \
  re_write_limitation_scaling_min_freq.patch \
  adjust_cpu_scan_order.patch \
  avoid_extra_s2idle_wake_attempts.patch \
  disable_cache_hot_buddy.patch \
  f2fs_enlarge_min_fsync_blocks.patch \
  increase_ext4_default_commit_age.patch \
  increase_sk_mem_packets.patch \
  reduce_pci_pme_wakeups.patch \
  silence_irq_cpu_logspam.patch \
  silence_system_logspam.patch \
  use_unlikely_wrap_cpufreq.patch
do
  apply_patch "$KP/common/$p"
done
# optimise_memcmp is skipped for 5.10 by the WildKernels action logic.

# ---- 7. NTSync --------------------------------------------------------------
log "NTSync"
apply_patch "$KP/common/ntsync/ntsync_compat_${KMI}.patch"
apply_patch "$KP/common/ntsync/ntsync_base.patch"
printf 'CONFIG_NTSYNC=y\n' | append_defconfig

# ---- 8. Unicode bypass fix (5.10 path) --------------------------------------
apply_patch "$KP/common/unicode_bypass_fix_6.1-.patch"

# ---- 9. Config blocks -------------------------------------------------------
log "appending feature config blocks"
append_defconfig <<'EOF'
CONFIG_TMPFS_XATTR=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_TCP_CONG_ADVANCED=y
CONFIG_TCP_CONG_BBR=y
CONFIG_TCP_CONG_BBR3=y
EOF

# ---- 10. BBRv3 --------------------------------------------------------------
log "BBRv3"
apply_patch "$KP/common/bbrv3/0001-net-tcp-backport-BBRv3-to-${KMI}.patch"
if ! grep -qF 'int proc_dou8vec_minmax(' "$COMMON/include/linux/sysctl.h"; then
  apply_patch "$KP/common/bbrv3/sysctl_add_proc_dou8vec_minmax.patch"
  apply_patch "$KP/common/bbrv3/sysctl_fix_data-races_in_proc_dou8vec_minmax.patch"
fi

append_defconfig <<'EOF'
CONFIG_NET_SCH_FQ=y
CONFIG_NET_SCH_FQ_CODEL=y
CONFIG_NET_SCH_CAKE=y
CONFIG_NET_SCH_PIE=y
CONFIG_NET_SCH_FQ_PIE=y
CONFIG_IP_NF_TARGET_TTL=y
CONFIG_IP6_NF_TARGET_HL=y
CONFIG_IP6_NF_MATCH_HL=y
CONFIG_BPF_STREAM_PARSER=y
CONFIG_IP_SET=y
CONFIG_IP_SET_MAX=65534
CONFIG_IP_SET_BITMAP_IP=y
CONFIG_IP_SET_BITMAP_IPMAC=y
CONFIG_IP_SET_BITMAP_PORT=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_IPMARK=y
CONFIG_IP_SET_HASH_IPPORT=y
CONFIG_IP_SET_HASH_IPPORTIP=y
CONFIG_IP_SET_HASH_IPPORTNET=y
CONFIG_IP_SET_HASH_IPMAC=y
CONFIG_IP_SET_HASH_MAC=y
CONFIG_IP_SET_HASH_NETPORTNET=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_IP_SET_HASH_NETNET=y
CONFIG_IP_SET_HASH_NETPORT=y
CONFIG_IP_SET_HASH_NETIFACE=y
CONFIG_IP_SET_LIST_SET=y
CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y
CONFIG_NETFILTER_XT_SET=y
CONFIG_IP6_NF_NAT=y
CONFIG_IP6_NF_TARGET_MASQUERADE=y
EOF

# ---- 11. Droidspaces (sm8475 / android12 / 5.10 path) -----------------------
log "Droidspaces patches"
apply_patch "$KP/common/droidspaces/fix_sysvipc_kabi_bypass_a16-6.12_below.patch"
apply_patch "$KP/common/droidspaces/fix_abi_padding_for_posix_mqueue.patch"
apply_patch "$KP/common/droidspaces/0001-Return-ghost-task-if-task-is-null-and-is-requested-b.patch"
append_defconfig <<'EOF'
CONFIG_SYSVIPC=y
CONFIG_DEVTMPFS=y
CONFIG_PID_NS=y
CONFIG_POSIX_MQUEUE=y
CONFIG_IP_NF_TARGET_REJECT=y
CONFIG_IP6_NF_TARGET_REJECT=y
CONFIG_NETFILTER_XT_TARGET_LOG=y
CONFIG_NETFILTER_XT_MATCH_RECENT=y
CONFIG_USER_NS=y
CONFIG_MACVLAN=y
EOF

append_defconfig <<'EOF'
CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y
CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3=n
CONFIG_OPTIMIZE_INLINING=y
CONFIG_FRAME_WARN=0
CONFIG_TRACEPOINTS=y
EOF

# ---- 11b. BTF fixes for android12-5.10 (from the WildKernels GKI recipe) ----
# Force struct xdp_buff into BTF so resolve_btfids does not abort with
# "FAILED unresolved symbol xdp_buff" when BTF_ID_LIST_SINGLE references it.
if [[ -f "$ROOT/patches/0003-btf-emit-xdp-buff.patch" ]]; then
  if ! grep -q 'BTF_TYPE_EMIT(struct xdp_buff)' "$COMMON/net/core/xdp.c"; then
    apply_patch "$ROOT/patches/0003-btf-emit-xdp-buff.patch"
  fi
fi

# ---- 12. Fake /proc/config.gz + vendor module blacklist ---------------------
log "fake config.gz patch"
apply_patch "$KP/common/fake_config.patch"

BLACKLIST="kernelsu,oplus_security_guard,oplus_qr_scan,oplus_score,oplus_vip_task,oplus_dns_cache,oplus_network_linkpower_module,oplus_data_module,oplus_secure_harden,oplus_security_keventupload,oplus_secure_guard_new,oplus_secure_guard,coresight_tpda,coresight_tgu,coresight_trace_noc,coresight_cti,coresight_qmi,coresight_dummy,coresight_remote_etm,coresight_tpdm,coresight_uetm,coresight_stm,coresight_tmc_sec,f_fs_ipc_log,qcom_iommu_debug,qti_battery_debug,rdbg,stm_heartbeat,stm_p_ost,stm_core,stm_ftrace,stm_console,spmi_pmic_arb_debug,oplus_network_tuning,oplus_networks_tuning"
printf 'CONFIG_DEBLOAT_VENDOR_MODULES="%s"\n' "$BLACKLIST" | append_defconfig
apply_patch "$KP/common/vendor_modules/0001-Support-conditional-vendor-modules-blacklisting-5.15-and-below.patch"

# ---- 13. Optional feature fragment(s) --------------------------------------
# FEATURES_FILE may hold one path or whitespace-separated paths.
# Record option names so build.sh can hide them from /proc/config.gz via
# CONFIG_FAKE_DISABLE (along with the baseline diff).
: > "$WORK/.feature_cfgs"
if [[ "$EXTRA_PATCHES" == "1" ]]; then
  printf '%s\n' CONFIG_USBADB_GATE CONFIG_USBADB_GATE_UDC_STATE >> "$WORK/.feature_cfgs"
fi
if [[ -n "$FEATURES_FILE" ]]; then
  : > "$WORK/features.used"
  for ff in $FEATURES_FILE; do
    [[ -f "$ff" ]] || die "FEATURES_FILE not found: $ff"
    log "appending feature fragment $ff"
    grep -vE '^\s*(#|$)' "$ff" | append_defconfig
    grep -oE '^CONFIG_[A-Za-z0-9_]+' "$ff" >> "$WORK/.feature_cfgs" || true
    { echo "# ---- $ff ----"; cat "$ff"; echo; } >> "$WORK/features.used"
  done
fi

# ---- metadata for build.sh --------------------------------------------------
cat > "$WORK/.prepare_info" <<EOF
KERNEL_FULL=$KERNEL_FULL
KMI=$KMI
SUSFS_VERSION=$SUSFS_VER
KSUN_COMMIT=$(git -C "$KSUN" rev-parse HEAD)
KVER_SUB=$KVER_SUB
EOF

log "prepare complete: $COMMON"
