#!/usr/bin/env bash
# Build crDroid 17.0 kernel (4.14.357) for Xiaomi Pad 5 (nabu).
# Default: SukiSU Nova builtin branch + manual hooks.
# CONTROL=1: unmodified kernel (debug control build, no SukiSU).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KERNEL_DIR="${KERNEL_DIR:-$REPO_ROOT/kernel}"
SUKISU_DIR="${SUKISU_DIR:-$REPO_ROOT/KernelSU}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/out}"
JOBS="${JOBS:-$(nproc)}"
CONTROL="${CONTROL:-0}"

# Exact crDroid 17.0 kernel commit that ships in crDroidAndroid-17.0-20261126-nabu-v13.1.zip
# (kernel release: 4.14.357-perf-gf3f07e3a4178)
KERNEL_REPO="https://github.com/crdroidandroid/android_kernel_xiaomi_sm8150.git"
KERNEL_COMMIT="f3f07e3a41785202e990bcd87e6087264fe31d96"

# SukiSU Nova builtin branch: manual hooks, compatible with 4.14 non-GKI (no CONFIG_KPROBES needed)
SUKISU_REPO="https://github.com/SukiSU-Nova/SukiSU-Nova.git"
SUKISU_BRANCH="builtin"

CLANG_DIR="${CLANG_DIR:-$HOME/toolchains/linux-x86/clang-r547379}"
GCC64_DIR="${GCC64_DIR:-$HOME/toolchains/aarch64-linux-android-4.9}"
GCC32_DIR="${GCC32_DIR:-$HOME/toolchains/arm-linux-androideabi-4.9}"

for tool in "$CLANG_DIR/bin/clang" "$CLANG_DIR/bin/ld.lld" \
            "$GCC64_DIR/bin/aarch64-linux-android-gcc" \
            "$GCC32_DIR/bin/arm-linux-androideabi-gcc"; do
  [ -e "$tool" ] || { echo "missing toolchain: $tool" >&2; exit 2; }
done

echo "==> Fetching kernel $KERNEL_COMMIT"
rm -rf "$KERNEL_DIR"
mkdir -p "$KERNEL_DIR"
git -C "$KERNEL_DIR" init -q
git -C "$KERNEL_DIR" remote add origin "$KERNEL_REPO"
git -C "$KERNEL_DIR" fetch --depth 1 origin "$KERNEL_COMMIT"
git -C "$KERNEL_DIR" checkout -q FETCH_HEAD

if [ "$CONTROL" = "1" ]; then
  echo "==> CONTROL BUILD: skipping SukiSU integration and patches"
else
  echo "==> Fetching SukiSU Nova ($SUKISU_BRANCH)"
  rm -rf "$SUKISU_DIR"
  git clone --depth 1 -b "$SUKISU_BRANCH" "$SUKISU_REPO" "$SUKISU_DIR"

  echo "==> Applying manual hook patches"
  git -C "$KERNEL_DIR" apply --verbose "$REPO_ROOT/patches/ksu-hooks.patch"

  # --- SukiSU builtin branch compatibility fixes for 4.14 ---
  # 4.14 has no linux/static_call.h (introduced in 5.10); the include is unused here
  sed -i '/#include <linux\/static_call.h>/d' "$SUKISU_DIR/kernel/kernel_includes.h"
  # Makefile passes -DKSU_NO_PREINIT; preinit.h defines it to an empty token too -> -Wmacro-redefined
  sed -i 's/^#define KSU_NO_PREINIT$/#define KSU_NO_PREINIT 1/' "$SUKISU_DIR/kernel/preinit/common/preinit.h"
  # KPM is not supported on 4.14 (builds against 5.10+ only) -> compile it out
  sed -i 's/^#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 4, 0)$/#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)/' "$SUKISU_DIR/kernel/kernel_compat.h"
  # pol/old_pol are only used on >= 5.10; avoid -Werror=unused-variable
  sed -i 's/struct selinux_policy \*pol, \*old_pol;/struct selinux_policy *pol __maybe_unused, *old_pol __maybe_unused;/g' "$SUKISU_DIR/kernel/selinux/rules.c"

  echo "==> Integrating SukiSU into drivers/kernelsu"
  ln -sfn "$SUKISU_DIR/kernel" "$KERNEL_DIR/drivers/kernelsu"
  if ! grep -q "kernelsu" "$KERNEL_DIR/drivers/Makefile"; then
    printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KERNEL_DIR/drivers/Makefile"
  fi
  if ! grep -q 'drivers/kernelsu/Kconfig' "$KERNEL_DIR/drivers/Kconfig"; then
    sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' "$KERNEL_DIR/drivers/Kconfig"
  fi
fi

echo "==> Preparing config"
mkdir -p "$OUT_DIR"
cp "$REPO_ROOT/config/nabu_cr17_defconfig" "$OUT_DIR/.config"
if [ "$CONTROL" != "1" ]; then
  KCONFIG_CONFIG="$OUT_DIR/.config" \
    "$KERNEL_DIR/scripts/kconfig/merge_config.sh" -m -O "$OUT_DIR" \
    "$OUT_DIR/.config" "$REPO_ROOT/config/sukisu.config"
fi

export PATH="$CLANG_DIR/bin:$GCC64_DIR/bin:$GCC32_DIR/bin:$PATH"
export ARCH=arm64
export SUBARCH=arm64
# NOTE: old kernels derive clang's --target from CROSS_COMPILE (notdir), so
# the prefix must be a valid triple: "aarch64-linux-androidkernel" is rejected
# by clang 20 ("version 'kernel' in target triple ... is invalid").
export CROSS_COMPILE=aarch64-linux-android-
export CROSS_COMPILE_ARM32=arm-linux-androideabi-
export CLANG_TRIPLE=aarch64-linux-gnu-
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-build}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-github-actions}"

CC_CMD="$CLANG_DIR/bin/clang"
if [ -n "${CCACHE:-}" ]; then
  CC_CMD="${CCACHE} $CC_CMD"
fi

# Toolchain variables must be passed on the make command line: the kernel
# Makefile assigns CC/LD/AR/... unconditionally, which overrides env vars.
make_kernel() {
  make -C "$KERNEL_DIR" O="$OUT_DIR" \
    ARCH="$ARCH" \
    CC="$CC_CMD" \
    LD="$CLANG_DIR/bin/ld.lld" \
    AR="$CLANG_DIR/bin/llvm-ar" \
    NM="$CLANG_DIR/bin/llvm-nm" \
    OBJCOPY="$CLANG_DIR/bin/llvm-objcopy" \
    OBJDUMP="$CLANG_DIR/bin/llvm-objdump" \
    STRIP="$CLANG_DIR/bin/llvm-strip" \
    READELF="$CLANG_DIR/bin/llvm-readelf" \
    HOSTCC=gcc HOSTCXX=g++ \
    CLANG_TRIPLE="$CLANG_TRIPLE" \
    CROSS_COMPILE="$CROSS_COMPILE" \
    CROSS_COMPILE_ARM32="$CROSS_COMPILE_ARM32" \
    "$@"
}

make_kernel olddefconfig

echo "==> Config check"
if [ "$CONTROL" != "1" ]; then
  grep -qx 'CONFIG_KSU=y' "$OUT_DIR/.config"
  if grep -qx 'CONFIG_KSU_SUSFS=y' "$OUT_DIR/.config"; then
    echo "ERROR: CONFIG_KSU_SUSFS must be disabled for manual hooks" >&2
    exit 1
  fi
fi
grep -qx 'CONFIG_KALLSYMS_ALL=y' "$OUT_DIR/.config"
grep -qx 'CONFIG_SECURITY_SELINUX=y' "$OUT_DIR/.config"

echo "==> Building Image.gz"
make_kernel -j"$JOBS" Image.gz

echo "==> Build result"
make_kernel -s kernelrelease > "$OUT_DIR/kernelrelease"
cat "$OUT_DIR/kernelrelease"
ls -l "$OUT_DIR/arch/arm64/boot/Image.gz"
mkdir -p "$OUT_DIR/artifacts"
cp "$OUT_DIR/arch/arm64/boot/Image.gz" "$OUT_DIR/artifacts/Image.gz"
cp "$OUT_DIR/.config" "$OUT_DIR/artifacts/config.built"
cp "$OUT_DIR/kernelrelease" "$OUT_DIR/artifacts/kernelrelease"
