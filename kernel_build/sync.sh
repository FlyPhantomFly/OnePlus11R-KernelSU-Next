#!/usr/bin/env bash
# Download and unpack the pinned kernel sources, toolchain and patch trees.
#
# Every archive is tied to a commit and checked against a known SHA-256 before
# extraction. Existing downloads and trees are reused, so reruns are cheap.
# Pass --force to download and unpack everything again.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$ROOT/src"
DEPS="$ROOT/deps"
CACHE="$ROOT/cache"
BIN="$ROOT/bin"
LOGS="$ROOT/logs"
FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

mkdir -p "$SRC" "$DEPS" "$CACHE" "$BIN" "$LOGS"

# ---- pinned revisions -------------------------------------------------------
COMMON_REV=5b5ead1ba41e4a0727a6b6a460deba5718c52cb6
MODULES_REV=46ba2a7ace39ba653f3f9cc92fdc5af16a771d7e
CLANG_REV=0fc3d01a780023469b7acc18c56a9cf5099a6d6c
BUILDTOOLS_REV=10ab783184f77d3ea15bf666426a7138b0f62bfc
AK3_REV=0b46673ae91aee8d60bd6ee257b4d56d3f6a0114
PATCHES_REV=c25b0bc52b1dd533db5152c194eba4b6ce262ce0
PATCHES_COMPAT_REV=b6690c6c66a05f873faf460daaaac1c84de9d720
# KernelSU-Next 33764 (uapi 7) and SUSFS 2.4.0 are the matched pair for the
# c25b0bc patch set.
SUSFS_REV=cfa08c385724de6a7c172a0e024b69ca3cd92953
KSUN_REV=8d5f83e6ec4edc1315d84340afe5c34d801cf0f6
BBG_REV=48d9fdea643bcb41d204541400e9d8656b97a54f
WKOPS_REV=349cc6a7c49aa7ddd8190d51d84145e700e749fd
CCACHE_URL="https://raw.githubusercontent.com/WildKernels/kernel_patches/$PATCHES_REV/ccache/ccache-x86-64"

# ---- expected archive hashes ------------------------------------------------
SHA_COMMON=ab165b9c8e058efb96351a33089da296b8adbcb0030e059bd33c29a15b74eb5a
SHA_MODULES=d2d80135dc191632b7e14e0941ed936d520435f544ba90b2dc79f590206aa6ee
SHA_CLANG=b4f6a8615c409604bf85c41dd3d9ebc8dcffeec4232485facb44b63c37bfc45e
SHA_BUILDTOOLS=5703ec8282e69aa1e46708533aba62872f09606ecf61b3c24249deb390b34e94
SHA_AK3=b8889b6391633ecbf873d560915c5c7f93a77ca6a3ce6743f4054e85f27bebd9
SHA_PATCHES=e08ef9df5a0fc3bb05818ffd1ab909ae4c73f4ec17e658d1cc98c323fd8d0906
SHA_PATCHES_COMPAT=222afe4278bb6482606d7f095733ca9dde0a69ed4ead291ad5d4ea939f937676
SHA_SUSFS=7664879cb3d0f5cd27a5fa780a9cdf883fe9f9d81d7c728fc4461a32d8cbf64b
SHA_BBG=7345d95042796c1ad6c5f3c26f5f87d607b87184d284b4207675f8c9130b7383
SHA_WKOPS=a77513fbe909ddb5a0c59b1380ad198bab5fe6ed2283f244b79bfd0821fe7fe8
SHA_CCACHE=a982760c65a46c54bbe57868fd869ae7ceeeea515a36f83d4dcce145727019c4

# ---- URLs (commit-pinned) ---------------------------------------------------
URL_COMMON="https://codeload.github.com/OnePlusOSS/android_kernel_common_oneplus_sm8475/tar.gz/$COMMON_REV"
URL_MODULES="https://codeload.github.com/OnePlusOSS/android_kernel_modules_and_devicetree_oneplus_sm8475/tar.gz/$MODULES_REV"
URL_CLANG="https://git.codelinaro.org/clo/la/kernelplatform/prebuilts-master/clang/host/linux-x86/-/archive/$CLANG_REV/linux-x86-$CLANG_REV.tar.gz"
URL_BUILDTOOLS="https://git.codelinaro.org/clo/la/kernel/prebuilts/build-tools/-/archive/$BUILDTOOLS_REV/build-tools-$BUILDTOOLS_REV.tar.gz"
URL_AK3="https://codeload.github.com/WildKernels/AnyKernel3/tar.gz/$AK3_REV"
URL_PATCHES="https://codeload.github.com/WildKernels/kernel_patches/tar.gz/$PATCHES_REV"
URL_PATCHES_COMPAT="https://codeload.github.com/WildKernels/kernel_patches/tar.gz/$PATCHES_COMPAT_REV"
URL_SUSFS="https://gitlab.com/api/v4/projects/simonpunk%2Fsusfs4ksu/repository/archive.tar.gz?sha=$SUSFS_REV"
URL_BBG="https://codeload.github.com/vc-teahouse/Baseband-guard/tar.gz/$BBG_REV"
URL_WKOPS="https://codeload.github.com/WildKernels/OnePlus_KernelSU_SUSFS/tar.gz/$WKOPS_REV"

# Cache names include the revision so a pin change never reuses a stale file.
A_COMMON="common-${COMMON_REV:0:12}"
A_MODULES="modules-${MODULES_REV:0:12}"
A_CLANG="clang-${CLANG_REV:0:12}"
A_BUILDTOOLS="build-tools-${BUILDTOOLS_REV:0:12}"
A_AK3="anykernel3-${AK3_REV:0:12}"
A_PATCHES="kernel_patches-${PATCHES_REV:0:12}"
A_PATCHES_COMPAT="kernel_patches-${PATCHES_COMPAT_REV:0:12}"
A_SUSFS="susfs4ksu-${SUSFS_REV:0:12}"
A_BBG="baseband-guard-${BBG_REV:0:12}"
A_WKOPS="wildkernels-ops-${WKOPS_REV:0:12}"
A_CCACHE="ccache-x86-64"

# ---- helpers ----------------------------------------------------------------
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

download() { # name url [extra curl args...]
  local name="$1" url="$2"; shift 2
  local out="$CACHE/$name"
  if [[ -s "$out" && $FORCE -eq 0 ]]; then
    log "cache hit: $name ($(du -h "$out" | cut -f1))"
    return 0
  fi
  log "downloading $name ..."
  curl --fail --location --retry 8 --retry-all-errors --retry-delay 5 \
    --connect-timeout 30 --silent --show-error "$@" -o "$out.tmp" "$url"
  mv "$out.tmp" "$out"
  log "downloaded $name ($(du -h "$out" | cut -f1))"
}

check_sha() { # cache-name expected-sha256
  local name="$1" want="$2" got
  got=$(sha256sum "$CACHE/$name" | awk '{print $1}')
  if [[ "$got" != "$want" ]]; then
    echo "ERROR: SHA-256 mismatch for $name" >&2
    echo "  expected: $want" >&2
    echo "  got:      $got" >&2
    exit 1
  fi
  log "checksum ok: $name"
}

extract() { # archive target rev [strip-components]
  local archive="$1" target="$2" rev="$3" strip="${4:-1}"
  if [[ -f "$target/.synced" && "$(cat "$target/.synced" 2>/dev/null || true)" == "$rev" && $FORCE -eq 0 ]]; then
    log "tree present @ ${rev:0:12}: ${target#$ROOT/}"
    return 0
  fi
  log "extracting $(basename "$archive") -> ${target#$ROOT/}"
  rm -rf "$target"
  mkdir -p "$target"
  tar -xzf "$archive" -C "$target" --strip-components="$strip" --no-same-owner
  printf '%s\n' "$rev" > "$target/.synced"
}

# ---- parallel downloads -----------------------------------------------------
log "starting pinned sync (force=$FORCE)"
pids=()
download "$A_COMMON"         "$URL_COMMON" & pids+=($!)
download "$A_MODULES"        "$URL_MODULES" & pids+=($!)
download "$A_CLANG"          "$URL_CLANG" -H "Referer: https://git.codelinaro.org/" & pids+=($!)
download "$A_BUILDTOOLS"     "$URL_BUILDTOOLS" -H "Referer: https://git.codelinaro.org/" & pids+=($!)
download "$A_AK3"            "$URL_AK3" & pids+=($!)
download "$A_PATCHES"        "$URL_PATCHES" & pids+=($!)
download "$A_PATCHES_COMPAT" "$URL_PATCHES_COMPAT" & pids+=($!)
download "$A_SUSFS"          "$URL_SUSFS" & pids+=($!)
download "$A_BBG"            "$URL_BBG" & pids+=($!)
download "$A_WKOPS"          "$URL_WKOPS" & pids+=($!)
download "$A_CCACHE"         "$CCACHE_URL" & pids+=($!)

fail=0
for pid in "${pids[@]}"; do wait "$pid" || fail=1; done
if [[ $fail -ne 0 ]]; then log "ERROR: a download failed"; exit 1; fi

# ---- checksums --------------------------------------------------------------
check_sha "$A_COMMON"         "$SHA_COMMON"
check_sha "$A_MODULES"        "$SHA_MODULES"
check_sha "$A_CLANG"          "$SHA_CLANG"
check_sha "$A_BUILDTOOLS"     "$SHA_BUILDTOOLS"
check_sha "$A_AK3"            "$SHA_AK3"
check_sha "$A_PATCHES"        "$SHA_PATCHES"
check_sha "$A_PATCHES_COMPAT" "$SHA_PATCHES_COMPAT"
check_sha "$A_SUSFS"          "$SHA_SUSFS"
check_sha "$A_BBG"            "$SHA_BBG"
check_sha "$A_WKOPS"          "$SHA_WKOPS"
check_sha "$A_CCACHE"         "$SHA_CCACHE"
( cd "$CACHE" && sha256sum "$A_COMMON" "$A_MODULES" "$A_CLANG" "$A_BUILDTOOLS" \
    "$A_AK3" "$A_PATCHES" "$A_PATCHES_COMPAT" "$A_SUSFS" "$A_BBG" "$A_WKOPS" \
    "$A_CCACHE" > SHA256SUMS )
log "wrote cache/SHA256SUMS"

# ---- extract source trees ---------------------------------------------------
# The modules/devicetree archive overlays the source root (kernel_platform/build,
# oplus, qcom, vendor). Extract it to a temp dir then merge so a revision change
# never wipes kernel_platform/common or the toolchain.
if [[ -f "$SRC/.modules_synced" && "$(cat "$SRC/.modules_synced" 2>/dev/null || true)" == "$MODULES_REV" && $FORCE -eq 0 ]]; then
  log "tree present @ ${MODULES_REV:0:12}: src (modules overlay)"
else
  log "extracting $(basename "$CACHE/$A_MODULES") -> src (merge)"
  TMP_MOD="$ROOT/.modules_tmp"
  rm -rf "$TMP_MOD" && mkdir -p "$TMP_MOD"
  tar -xzf "$CACHE/$A_MODULES" -C "$TMP_MOD" --strip-components=1 --no-same-owner
  cp -a "$TMP_MOD/." "$SRC/"
  rm -rf "$TMP_MOD"
  printf '%s\n' "$MODULES_REV" > "$SRC/.modules_synced"
fi
extract "$CACHE/$A_COMMON"      "$SRC/kernel_platform/common" "$COMMON_REV"
extract "$CACHE/$A_PATCHES"     "$DEPS/kernel_patches" "$PATCHES_REV"
extract "$CACHE/$A_PATCHES_COMPAT" "$DEPS/kernel_patches_compat" "$PATCHES_COMPAT_REV"
extract "$CACHE/$A_SUSFS"       "$DEPS/susfs4ksu" "$SUSFS_REV"
extract "$CACHE/$A_BBG"         "$DEPS/Baseband-guard" "$BBG_REV"
extract "$CACHE/$A_WKOPS"       "$DEPS/OnePlus_KernelSU_SUSFS" "$WKOPS_REV"
extract "$CACHE/$A_AK3"         "$SRC/AnyKernel3" "$AK3_REV"
extract "$CACHE/$A_BUILDTOOLS"  "$SRC/kernel_platform/prebuilts/kernel-build-tools" "$BUILDTOOLS_REV"
extract "$CACHE/$A_CLANG"       "$SRC/kernel_platform/prebuilts-master/clang/host/linux-x86" "$CLANG_REV"

# The Codelinaro archive carries several clang releases. The build uses only
# clang-r416183b, so drop the rest to keep the tree small.
CLANG_ROOT="$SRC/kernel_platform/prebuilts-master/clang/host/linux-x86"
for dir in "$CLANG_ROOT"/clang-*; do
  [[ -d "$dir" ]] || continue
  [[ "$(basename "$dir")" == "clang-r416183b" ]] && continue
  log "removing unused clang tree: $(basename "$dir")"
  rm -rf "$dir"
done
rm -rf "$CLANG_ROOT/llvm-binutils-stable"
install -m 0755 "$CACHE/$A_CCACHE" "$BIN/ccache"

# ---- KernelSU-Next (pinned checkout) ----------------------------------------
KSUN_DIR="$SRC/kernel_platform/KernelSU-Next"
if [[ ! -d "$KSUN_DIR/.git" ]]; then
  log "cloning KernelSU-Next"
  git clone https://github.com/KernelSU-Next/KernelSU-Next.git "$KSUN_DIR"
fi
if [[ "$(git -C "$KSUN_DIR" rev-parse HEAD 2>/dev/null || true)" != "$KSUN_REV" ]]; then
  log "checking out KernelSU-Next $KSUN_REV"
  git -C "$KSUN_DIR" fetch --all --tags
  git -C "$KSUN_DIR" checkout --detach "$KSUN_REV"
fi

# ---- lockfile with exact provenance ----------------------------------------
cat > "$ROOT/SYNCED.lock" <<EOF
# Generated by sync.sh - pinned source/toolchain provenance
date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
oneplus_common=$COMMON_REV
oneplus_modules_devicetree=$MODULES_REV
codelinaro_clang=$CLANG_REV
codelinaro_build_tools=$BUILDTOOLS_REV
anykernel3=$AK3_REV
kernel_patches=$PATCHES_REV
kernel_patches_compat=$PATCHES_COMPAT_REV
susfs4ksu=$SUSFS_REV
kernelsu_next=$KSUN_REV
baseband_guard=$BBG_REV
wildkernels_ops=$WKOPS_REV
ccache_url=$CCACHE_URL
EOF

log "sync complete"
du -sh "$SRC" "$DEPS" "$CACHE" 2>/dev/null || true
