# Snuzzle Kernel (ginkgo / Redmi Note 8 & 8T, Android 10, 4.14)

KSU-free kernel tree based on an open-source ginkgo 4.14 A10 base.
Status: boots on ginkgo (Redmi Note 8), Android 10 (4.14.203-Snuzzle, no root manager). Treat every build as a test build.

## What differs from the base
- `vendor/ginkgo-snuzzle_defconfig`: copy of the base's `ginkgo-perf_defconfig` with
  LTO off, `LLVM_POLLY` off, `COMPAT_VDSO` off, default governor `schedutil`,
  localversion `-Snuzzle`. Everything else (HZ, I/O scheduler, TCP, zram...) is unchanged from the base.
- `patches/0001-arm64-lib-weak-alias-clang.patch`: `memcpy/memmove/memset` weak aliases rewritten with `WEAK()` so
  clang's integrated assembler accepts them (applied in the tree already).
- `build.sh`: checks the toolchain, generates the config, builds, optionally packs a zip.

## Build (Termux, aarch64)
    pkg install -y git python make bc bison flex zip clang lld llvm openssl
    ./build.sh check        # verify tools and space first
    ./build.sh build        # JOBS=2 ./build.sh build  if the phone runs out of RAM
Output: `out/arch/arm64/boot/Image.gz-dtb`, log: `out/build.log`.

## Flashable zip
Unzip a known-good A10 AnyKernel3 zip (the one you already flash) into a folder,
delete its `Image.gz-dtb`, then:

    AK3_DIR=$HOME/ak3 ./build.sh zip

The `dtbo.img` in that folder is reused as is; it is not built from this tree.

## GitHub login in Termux
    gh auth login          # GitHub.com -> HTTPS -> paste a token (repo scope)
    gh auth setup-git
Never paste the token anywhere except that prompt.

## Upstream
Base: https://github.com/trinket-devs/kernel_xiaomi_ginkgo.git (branch 10.0)
Base commit: ca4ad2c26f9174518e08dd16d9cf13555a07a0ff
Base subject: ginkgo: defconfig: Enable auditing (Mrinal Ghosh, Wed Jul 29 17:54:20 2020 +0530)
Upstream history is not carried over; see the upstream repository for original authorship.
The kernel is licensed GPL-2.0 (see COPYING).
