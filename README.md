# OnePlus 11R kernel build (KernelSU-Next + SUSFS)

Build scripts for a custom 5.10.236 kernel for the OnePlus 11R (CPH2487, SM8475) on OxygenOS 16 / Android 16. The base is OnePlus's 5.10 common kernel source for SM8475 (`android12-5.10`), with KernelSU-Next, SUSFS 2.4.0, Baseband Guard and the WildKernels `kernel_patches` set applied on top.

This repo builds the kernel `Image` only. It doesn't make or flash a boot image. Repack the Image with your own AnyKernel3 zip or ramdisk tools.

## What is in the build

The CI profile and the commands below use `EXTRA_PATCHES=1` and feature fragments `01` through `04`:

- KernelSU-Next `8d5f83e6` (version 33764, uapi 7) with the matching SUSFS v2.4.0 fix patches
- SUSFS `cfa08c38` on the `gki-android12-5.10` tree
- Baseband Guard `48d9fdea`
- WildKernels `kernel_patches` `c25b0bc`: NTSync, BBRv3, Droidspaces fixes, vendor module blacklist, fake `/proc/config.gz`, BTF fix for `xdp_buff`, memory/CPU/F2FS tuning patches, and the post-2.4.0 extras (ADB socket hiding, USB-ADB gate, 900 mA SDP charging)
- `01-net-capture.config`: tc flower/sample/psample, socket diagnostics, PPPoE
- `02-instrumentation.config`: BTF, BPF kprobe override, `/proc/kcore`
- `03-usb-storage-container.config`: USB serial and Ethernet adapters, raw gadget, squashfs/iso9660/udf, overlayfs options
- `04-wireless-bt-can.config`: USB Bluetooth, BNEP, virtual HCI, CAN drivers, ISO-TP and J1939
- `05-optional-misc.config`: USBIP, 9p/virtio and BPF LSM, left off by default

Every remote and toolchain revision is pinned in `kernel_build/SYNCED.lock` and downloaded by `kernel_build/sync.sh`. That includes:

- OnePlus common kernel source `5b5ead1b` and modules/devicetree `46ba2a7a`
- Codelinaro clang `r416183b` (clang 12.0.5) and kernel build-tools
- KernelSU-Next, SUSFS, Baseband Guard, WildKernels patch repos and AnyKernel3

`sync.sh` checks the SHA-256 of every downloaded archive before unpacking it, and only keeps the `clang-r416183b` tree out of the Codelinaro archive.

## Layout

```
.github/workflows/build.yml   GitHub Actions kernel build
configs/baseline.config       stock 5.10 config used for config.gz hides
kernel_build/
  sync.sh                     download and unpack pinned sources
  prepare.sh                  copy and patch the work tree
  build.sh                    defconfig and Image build
  pahole-wrapper.sh           run local pahole 1.31 with the right flags
  check_vendor_crcs.py        compare vendor module CRCs to Module.symvers
  features/                   optional config fragments
  patches/                    small local patches (BTF xdp_buff fix)
  SYNCED.lock                 pinned revisions
  .gitignore                  ignores downloaded and generated trees
```

Downloaded sources, work tree, ccache, logs and artifacts all stay inside `kernel_build/` and are ignored by git. Nothing large belongs in the repo.

## Building locally

Use Ubuntu 24.04 or a similar x86-64 Linux host. The prebuilt compiler and build tools are x86-64 ELF binaries.

Packages:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  bc bison build-essential ca-certificates cmake cpio curl flex git \
  libdw-dev libelf-dev libssl-dev python3 tar xz-utils zlib1g-dev
```

The kernel needs BTF encoded by pahole 1.31 or newer. Older pahole versions (including the 1.19 bundled with the Codelinaro tools) lose types on this tree and leave unresolved BTF IDs. Build v1.31 into the ignored `kernel_build/pahole-1.31/` directory:

```bash
git clone --depth 1 --branch v1.31 --recurse-submodules \
  https://github.com/acmel/dwarves.git /tmp/dwarves
cmake -S /tmp/dwarves -B /tmp/dwarves/build \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DGIT_SUBMODULE=OFF
cmake --build /tmp/dwarves/build --target pahole -j"$(nproc)"
mkdir -p kernel_build/pahole-1.31/lib
cp /tmp/dwarves/build/pahole kernel_build/pahole-1.31/pahole
cp -a /tmp/dwarves/build/libdwarves*.so* kernel_build/pahole-1.31/lib/
```

Then run the build from the repo root:

```bash
export EXTRA_PATCHES=1
export FEATURES_FILE="kernel_build/features/01-net-capture.config \
kernel_build/features/02-instrumentation.config \
kernel_build/features/03-usb-storage-container.config \
kernel_build/features/04-wireless-bt-can.config"
export TAG=u7-safe
export LOCALVERSION="-android12-9-o-g9861bc7feeca"
export COPY_VMLINUX=0

./kernel_build/sync.sh
./kernel_build/prepare.sh
./kernel_build/build.sh
```

`build.sh` runs `prepare.sh` itself if `work/.prepare_info` is missing, or when `PREPARE=1` is set. Some useful overrides:

- `CONFIG_ONLY=1 ./kernel_build/build.sh` stops after defconfig and the config checks.
- `TAG=my-test ./kernel_build/build.sh` writes to `kernel_build/artifacts/my-test/`.
- `JOBS=8` limits make parallelism.
- `COPY_VMLINUX=1` keeps the ~500 MB `vmlinux` in the artifact directory.
- `BASELINE_CONFIG=/path/to/config` replaces `configs/baseline.config` for the `/proc/config.gz` hide calculation.
- `LOCALVERSION`, `KBUILD_BUILD_USER`, `KBUILD_BUILD_HOST` and `KBUILD_BUILD_TIMESTAMP` set the version/banner strings.

Outputs in `kernel_build/artifacts/<tag>/`: `Image`, `config`, `System.map`, `Module.symvers`, `vmlinux.symvers`, `kernel.release`, `linux_banner.txt`, `build.log` and `SHA256SUMS`.

A fresh sync downloads about 2.1 GB and needs roughly 15 GB free for the source trees, work copy, build output and ccache. Compile time on 16 threads is around 11 minutes.

## GitHub Actions

`.github/workflows/build.yml` builds the same profile on pushes to `main`, pull requests touching the build files, and manual runs. Each run:

1. Installs the build packages and builds pahole 1.31.
2. Restores `kernel_build/ccache` from the Actions cache.
3. Runs `sync.sh`, then deletes the archive cache to save disk space.
4. Runs `prepare.sh` and `build.sh`.
5. Checks that the artifact has a valid checksum list, BTF section and the expected KSU/SUSFS config, then uploads `kernel-u7-safe-<run number>`.

The workflow needs no secrets, no self-hosted runner and no checked-in binaries. A standard 4-vCPU runner will take considerably longer than a desktop build; the job timeout is set to 180 minutes. The uploaded artifact does not include `vmlinux` (`COPY_VMLINUX=0`).

## Notes before flashing

- Keep `CONFIG_OVERLAY_FS_XINO_AUTO` off. It gives overlayfs 64-bit xino inode numbers on `/system/bin`, `/product/app`, etc. The 32-bit bionic `realpath()` fails on those, `libnativeloader.so` can't be loaded, and `zygote_secondary` crash-loops into recovery. The 64-bit `zygote` and normal apps work, which makes this easy to miss until a 32-bit process runs.
- Keep `CONFIG_SQUASHFS_XATTR=y`. SELinux refuses to mount squashfs without xattr support (`EOPNOTSUPP`).
- Vendor modules in `/vendor_dlkm` expect the stock 5.10 ABI. Options that change exported struct layouts (for example `NF_TABLES`, `VLAN_8021Q`, bridge netfilter, `CGROUP_DEVICE`/`CGROUP_PIDS`, built-in `CFG80211`/`MAC80211`) will shift MODVERSIONS CRCs and break module loading. The feature fragments leave those out.
- If you change config options, check module compatibility against the vendor `.ko` files before flashing:

```bash
python3 kernel_build/check_vendor_crcs.py \
  --symvers kernel_build/artifacts/u7-safe/Module.symvers \
  --modules-dir /path/to/extracted/vendor_modules
```

That script needs `pyelftools` (`python3-pyelftools`) and the vendor modules from your own firmware dump. The modules aren't included here.

- Always keep a stock boot image around before flashing a custom kernel.

`configs/baseline.config` is the stock 5.10.209 kernel config for this firmware. `build.sh` diffs it against the new config to populate `CONFIG_FAKE_DISABLE`, the list of newly enabled options that the fake config patch hides from `/proc/config.gz`. It doesn't select or change any build options itself.

## Credits

The build recipe follows the layout of WildKernels' OnePlus kernel action. KernelSU-Next, SUSFS, Baseband Guard, WildKernels `kernel_patches` and AnyKernel3 are separate projects maintained by their authors; this repo only pins revisions and wires them into a repeatable build.

## License

GPL-2.0. See `LICENSE`. Downloaded kernel sources and third-party projects keep their own licenses.
