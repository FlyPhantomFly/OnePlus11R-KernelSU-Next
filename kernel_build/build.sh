#!/usr/bin/env bash
# Build the prepared OnePlus 11R kernel Image with the pinned Codelinaro clang.
#
# Environment overrides:
#   LOCALVERSION        localversion suffix (default: -android12-OP-WILD)
#   KBUILD_BUILD_USER  build user string (default: OnePlus)
#   KBUILD_BUILD_HOST  build host string (default: ubuntu-build)
#   KBUILD_BUILD_TIMESTAMP  build timestamp (default: current UTC time)
#   CLANG_DIR           prebuilt clang directory
#   PAHOLE              pahole command (default: wrapper around pahole 1.31)
#   TAG                 artifact directory name (default: latest)
#   JOBS                parallel make jobs (default: nproc)
#   FEATURES_FILE       config fragment path(s), passed through to prepare.sh
#   EXTRA_PATCHES       1 to apply the optional patch set (default: 0)
#   BASELINE_CONFIG     stock config used for /proc/config.gz hides
#   COPY_VMLINUX        1 to copy vmlinux into the artifact directory (default: 1)
#   FAKE_DISABLE        extra space-separated CONFIG_* names to hide in config.gz
#   CLEAN=1             remove out/ before building (ccache is still used)
#   PREPARE=1           rerun prepare.sh before building
#   CONFIG_ONLY=1       stop after config generation
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work"
COMMON="$WORK/kernel_platform/common"
LOGS="$ROOT/logs"
mkdir -p "$LOGS" "$ROOT/artifacts"

EXTRA_PATCHES="${EXTRA_PATCHES:-0}"
FEATURES_FILE="${FEATURES_FILE:-}"
COPY_VMLINUX="${COPY_VMLINUX:-1}"
export EXTRA_PATCHES FEATURES_FILE

if [[ "${PREPARE:-0}" == "1" || ! -f "$WORK/.prepare_info" || ! -d "$COMMON" ]]; then
  "$ROOT/prepare.sh"
fi

source "$WORK/.prepare_info"
TAG="${TAG:-latest}"
LOG="$LOGS/build-${TAG}.log"

# Keep the suffix out of the exported LOCALVERSION env (Kbuild appends that too).
LOCALVERSION_SUFFIX="${LOCALVERSION:--android12-OP-WILD}"
unset LOCALVERSION
KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-OnePlus}"
KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-ubuntu-build}"
KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-$(date -u '+%a %b %d %H:%M:%S UTC %Y')}"
JOBS="${JOBS:-$(nproc)}"
CLANG_DIR="${CLANG_DIR:-$ROOT/src/kernel_platform/prebuilts-master/clang/host/linux-x86/clang-r416183b}"
BUILD_TOOLS_ROOT="$ROOT/src/kernel_platform/prebuilts/kernel-build-tools/linux-x86"
BUILD_TOOLS_BIN="$BUILD_TOOLS_ROOT/bin"
# BTF on android12-5.10 needs pahole >= 1.31. Older versions drop DWARF types
# and can leave BTF_ID symbols unresolved. Prefer the local v1.31 wrapper.
if [[ -z "${PAHOLE:-}" ]]; then
  if [[ -x "$ROOT/pahole-wrapper.sh" && -x "$ROOT/pahole-1.31/pahole" ]]; then
    PAHOLE="$ROOT/pahole-wrapper.sh"
  elif [[ -x /usr/bin/pahole ]]; then
    PAHOLE=/usr/bin/pahole
  else
    PAHOLE="$BUILD_TOOLS_BIN/pahole"
  fi
fi
CLANG_BIN="$CLANG_DIR/bin"
[[ -x "$CLANG_BIN/clang" ]] || { echo "missing clang at $CLANG_BIN"; exit 1; }

FAKE_DISABLE_USER="${FAKE_DISABLE:-}"

export PATH="$ROOT/bin:$CLANG_BIN:$BUILD_TOOLS_BIN:$PATH"
# BTF (resolve_btfids) needs libelf headers and libs. Use system libelf-dev
# when present; otherwise fall back to a small local sysroot built from the
# Codelinaro headers and the host libelf.so.1.
SYSROOT="$ROOT/sysroot"
if [[ ! -f /usr/include/libelf.h ]]; then
  if [[ ! -f "$SYSROOT/include/libelf.h" && -f "$BUILD_TOOLS_ROOT/include/libelf.h" ]]; then
    mkdir -p "$SYSROOT/include/elfutils" "$SYSROOT/lib"
    cp "$BUILD_TOOLS_ROOT/include/libelf.h" "$BUILD_TOOLS_ROOT/include/gelf.h" \
       "$BUILD_TOOLS_ROOT/include/nlist.h" "$SYSROOT/include/"
    cp "$BUILD_TOOLS_ROOT/include/elfutils/"* "$SYSROOT/include/elfutils/" 2>/dev/null || true
  fi
  if [[ ! -e "$SYSROOT/lib/libelf.so" && -e /usr/lib/x86_64-linux-gnu/libelf.so.1 ]]; then
    mkdir -p "$SYSROOT/lib"
    ln -sfn /usr/lib/x86_64-linux-gnu/libelf.so.1 "$SYSROOT/lib/libelf.so"
  fi
  if [[ -d "$SYSROOT/include" && -d "$SYSROOT/lib" ]]; then
    export CPATH="$SYSROOT/include${CPATH:+:$CPATH}"
    export LIBRARY_PATH="$SYSROOT/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
  fi
fi
export CCACHE_DIR="$ROOT/ccache"
export CCACHE_BASEDIR="$ROOT"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-20G}"
export CCACHE_NOHASHDIR=1
mkdir -p "$CCACHE_DIR"
ccache --version | head -1 >/dev/null
ccache -M "$CCACHE_MAXSIZE" >/dev/null 2>&1 || true

export ARCH=arm64 SUBARCH=arm64
export LLVM=1 LLVM_IAS=1
export CROSS_COMPILE=aarch64-linux-gnu-
export LD=ld.lld HOSTLD=ld.lld AR=llvm-ar NM=llvm-nm
export OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump STRIP=llvm-strip
export PAHOLE
# Kbuild's Makefile overwrites env CC/HOSTCC; pass them as command-line vars below.
export CC="ccache clang"
export CXX="ccache clang++"
export HOSTCC="ccache clang"
export HOSTCXX="ccache clang++"
MAKE_OVERRIDES=(CC="ccache clang" CXX="ccache clang++" HOSTCC="ccache clang" HOSTCXX="ccache clang++" PAHOLE="$PAHOLE")
export KBUILD_BUILD_USER KBUILD_BUILD_HOST KBUILD_BUILD_TIMESTAMP KBUILD_BUILD_VERSION=1
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1767225600}" # 2026-01-01T00:00:00Z
export PYTHONWARNINGS="ignore:invalid escape sequence"

cd "$COMMON"
printf '%s' "$LOCALVERSION_SUFFIX" > .scmversion
{
  echo "build_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "kernel=$KERNEL_FULL"
  echo "susfs=$SUSFS_VERSION"
  echo "ksun=$KSUN_COMMIT"
  echo "clang=$("$CLANG_BIN/clang" --version | head -1)"
  echo "localversion=$LOCALVERSION_SUFFIX"
  echo "build_user=$KBUILD_BUILD_USER"
  echo "build_host=$KBUILD_BUILD_HOST"
  echo "build_timestamp=$KBUILD_BUILD_TIMESTAMP"
  echo "extra_patches=$EXTRA_PATCHES"
  echo "features_file=${FEATURES_FILE:-none}"
  echo "ccache_dir=$CCACHE_DIR"
} | tee "$LOG"

if [[ "${CLEAN:-0}" == "1" ]]; then
  rm -rf out
fi
mkdir -p out

cat > ld-wrapper <<'EOF'
#!/bin/bash
ld.lld "$@" --thinlto-jobs=$(nproc --all)
EOF
chmod +x ld-wrapper

MAP="-fdebug-prefix-map=$ROOT=."
MPMAP="-fmacro-prefix-map=$ROOT=."
FPMAP="-ffile-prefix-map=$ROOT=."
KCFLAGS_EXTRA="-O2"
if [[ "${MLGO:-1}" == "1" ]]; then
  if printf 'int g(int a){return a+1;} int f(int a){return g(a)*2;}\n' | \
     "$CLANG_BIN/clang" --target=aarch64-linux-gnu -O2 -mllvm -regalloc-enable-advisor=release -x c - -c -o /dev/null 2>/dev/null; then
    KCFLAGS_EXTRA="-mllvm -regalloc-enable-advisor=release $KCFLAGS_EXTRA"
  fi
fi
export KCFLAGS="$MAP $MPMAP $FPMAP -no-canonical-prefixes -fdiagnostics-color=never -Qunused-arguments -Wno-unused-command-line-argument -D__ANDROID_COMMON_KERNEL__ -Wno-error -pipe $KCFLAGS_EXTRA"
export KCPPFLAGS="$MAP $MPMAP $FPMAP -DCONFIG_OPTIMIZE_INLINING"

if [[ ! -f out/.config || "${RECONFIG:-0}" == "1" ]]; then
  echo "== defconfig =="
  make LD="$COMMON/ld-wrapper" HOSTLD="$COMMON/ld-wrapper" O=out "${MAKE_OVERRIDES[@]}" gki_defconfig 2>&1 | tee -a "$LOG"

  # Keep the localversion in .scmversion rather than CONFIG_LOCALVERSION, and
  # use the thin LTO configuration expected by the prebuilt clang.
  scripts/config --file out/.config --set-str LOCALVERSION ""
  scripts/config --file out/.config -e LOCALVERSION_AUTO
  scripts/config --file out/.config -e CC_OPTIMIZE_FOR_PERFORMANCE -d CC_OPTIMIZE_FOR_PERFORMANCE_O3
  scripts/config --file out/.config -e LTO_CLANG -d LTO_CLANG_NONE -d LTO_CLANG_THIN -d LTO_CLANG_FULL -e LTO_CLANG_THIN

  echo "== olddefconfig =="
  make LD="$COMMON/ld-wrapper" HOSTLD="$COMMON/ld-wrapper" O=out "${MAKE_OVERRIDES[@]}" olddefconfig 2>&1 | tee -a "$LOG"
else
  echo "== reusing out/.config (RECONFIG=1 to regenerate) ==" | tee -a "$LOG"
fi
make LD="$COMMON/ld-wrapper" HOSTLD="$COMMON/ld-wrapper" O=out "${MAKE_OVERRIDES[@]}" kernelrelease 2>&1 | tee -a "$LOG"

# Derive /proc/config.gz hides from the config diff against the stock baseline:
# options that are absent/disabled in the baseline and enabled in this build.
FAKE_DISABLE_AUTO=""
BASELINE="${BASELINE_CONFIG:-$ROOT/../configs/baseline.config}"
if [[ -f "$BASELINE" ]]; then
  FAKE_DISABLE_AUTO=$(python3 - "$BASELINE" out/.config <<'PY'
import re, sys
def load(p):
    d = {}
    for line in open(p, errors="ignore"):
        line = line.strip()
        m = re.match(r'^(CONFIG_[A-Za-z0-9_]+)=(.*)$', line)
        if m:
            d[m.group(1)] = m.group(2)
        m = re.match(r'^# (CONFIG_[A-Za-z0-9_]+) is not set$', line)
        if m:
            d[m.group(1)] = 'n'
    return d
base = load(sys.argv[1])
new = load(sys.argv[2])
hide = []
for k, v in new.items():
    if k.startswith(("CONFIG_CC_", "CONFIG_CLANG_VERSION", "CONFIG_AS_VERSION",
                     "CONFIG_LLD_VERSION", "CONFIG_LOCALVERSION")):
        continue
    if v == 'n':
        continue
    b = base.get(k)
    if b is None or b == 'n':
        hide.append(k)
print(" ".join(sorted(set(hide))))
PY
)
fi
FAKE_DISABLE="$(echo "$FAKE_DISABLE_USER $FAKE_DISABLE_AUTO" | xargs)"
echo "fake_disable_count=$(echo "$FAKE_DISABLE" | wc -w)" | tee -a "$LOG"

echo "== config validation =="
for opt in CONFIG_KSU=y CONFIG_KSU_SUSFS=y CONFIG_BBG=y CONFIG_NTSYNC=y \
           CONFIG_TCP_CONG_BBR3=y CONFIG_IP_SET=y CONFIG_KVM=y CONFIG_MODVERSIONS=y; do
  grep -qx "$opt" out/.config || echo "WARNING: expected $opt in out/.config"
done
if [[ -n "${FEATURES_FILE:-}" ]]; then
  echo "feature fragment requested: $FEATURES_FILE"
  grep -c '^CONFIG_.*=y' out/.config || true
fi
cp out/.config "$ROOT/logs/config-${TAG}.txt"
if [[ "${CONFIG_ONLY:-0}" == "1" ]]; then
  echo "CONFIG_ONLY=1: stopping after config"
  exit 0
fi

echo "== build Image (-j$JOBS) =="
BUILD_START=$(date +%s)
set -o pipefail
make LD="$COMMON/ld-wrapper" HOSTLD="$COMMON/ld-wrapper" -j"$JOBS" O=out \
  "${MAKE_OVERRIDES[@]}" \
  KCFLAGS="$KCFLAGS" KCPPFLAGS="$KCPPFLAGS" CONFIG_FAKE_DISABLE="$FAKE_DISABLE" \
  Image 2>&1 | tee -a "$LOG"
BUILD_END=$(date +%s)

IMG="$COMMON/out/arch/arm64/boot/Image"
[[ -f "$IMG" ]] || { echo "ERROR: missing $IMG"; tail -50 "$LOG"; exit 1; }

ART="$ROOT/artifacts/$TAG"
mkdir -p "$ART"
cp "$IMG" "$ART/Image"
cp "$COMMON/out/.config" "$ART/config"
cp "$COMMON/out/System.map" "$ART/System.map" 2>/dev/null || true
# 5.10 emits vmlinux.symvers from the vmlinux modpost; expose it under both names.
if [[ -f "$COMMON/out/vmlinux.symvers" ]]; then
  cp "$COMMON/out/vmlinux.symvers" "$ART/vmlinux.symvers"
  cp "$COMMON/out/vmlinux.symvers" "$ART/Module.symvers"
elif [[ -f "$COMMON/out/Module.symvers" ]]; then
  cp "$COMMON/out/Module.symvers" "$ART/Module.symvers"
  cp "$COMMON/out/Module.symvers" "$ART/vmlinux.symvers"
fi
cp "$COMMON/out/include/config/kernel.release" "$ART/kernel.release" 2>/dev/null || true
cp "$LOG" "$ART/build.log"
if [[ "$COPY_VMLINUX" == "1" && -f "$COMMON/out/vmlinux" ]]; then
  cp -a --reflink=auto "$COMMON/out/vmlinux" "$ART/vmlinux"
fi
strings -a "$ART/Image" | grep -E '^Linux version [0-9]' | tail -1 > "$ART/linux_banner.txt" || true
SHA_FILES=(Image config kernel.release linux_banner.txt)
for f in System.map Module.symvers vmlinux.symvers vmlinux; do
  [[ -f "$ART/$f" ]] && SHA_FILES+=("$f")
done
( cd "$ART" && sha256sum "${SHA_FILES[@]}" > SHA256SUMS )

echo "== build summary =="
echo "duration=$((BUILD_END - BUILD_START))s"
stat -c 'Image: %n %s bytes' "$ART/Image"
head -1 "$ART/linux_banner.txt" || true
echo "artifacts: $ART"
