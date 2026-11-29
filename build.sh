#!/usr/bin/env bash
# Snuzzle kernel build script (Redmi Note 8/8T "ginkgo", Android 10, 4.14).
# Usage: ./build.sh [check|config|build|zip|all|clean]
#   check  - verify tools, source tree and free space (changes nothing)
#   config - generate .config from vendor/ginkgo-snuzzle_defconfig
#   build  - compile Image.gz-dtb
#   zip    - pack a flashable zip (needs AK3_DIR, see README-SNUZZLE.md)
#   all    - check + config + build (+ zip when AK3_DIR is set)
# Env overrides: OUT, JOBS, AK3_DIR, EXTRA_KCFLAGS
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$ROOT/out}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
DEFCONFIG="vendor/ginkgo-snuzzle_defconfig"
SHIM="${SHIM:-$ROOT/.toolshim}"
LOG="$OUT/build.log"

log()  { printf '[snuzzle] %s\n' "$*"; }
warn() { printf '[snuzzle][WARN] %s\n' "$*" >&2; }
die()  { printf '[snuzzle][ERROR] %s\n' "$*" >&2; exit 1; }

# find_tool NAME -> prints path of NAME or NAME-<ver> (versioned LLVM names)
find_tool() {
  local n="$1" c
  for c in "$n" "$n"-{25..11}; do
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

need_cmds() {
  local missing=() c
  for c in git make bc zip; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  # bison/flex: the tree ships pre-generated parsers, so these are only recommended.
  for c in bison flex; do
    command -v "$c" >/dev/null 2>&1 || warn "$c not found (using the tree's pre-generated files)"
  done
  command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || missing+=("python3")
  if ((${#missing[@]})); then
    die "missing commands: ${missing[*]}  (Termux: pkg install ${missing[*]})"
  fi
}

need_llvm() {
  local t miss=()
  for t in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-strip; do
    find_tool "$t" >/dev/null || miss+=("$t")
  done
  if ((${#miss[@]})); then
    die "missing LLVM tools: ${miss[*]}  (Termux: pkg install clang lld llvm)"
  fi
}

check_tree() {
  [ -f "$ROOT/Makefile" ] || die "run from the kernel source root (Makefile not found)"
  grep -q '^VERSION = 4'     "$ROOT/Makefile" || die "unexpected kernel VERSION"
  grep -q '^PATCHLEVEL = 14' "$ROOT/Makefile" || die "unexpected kernel PATCHLEVEL (expected 4.14)"
  [ -f "$ROOT/arch/arm64/configs/$DEFCONFIG" ] || die "defconfig missing: arch/arm64/configs/$DEFCONFIG"
  [ ! -d "$ROOT/drivers/kernelsu" ] || die "drivers/kernelsu present - this tree must stay KSU-free"
  if grep -q 'CONFIG_KSU' "$ROOT/arch/arm64/configs/$DEFCONFIG"; then
    die "KSU option found in defconfig"
  fi
}

check_space() {
  local avail_kb mem_kb
  avail_kb="$(df -Pk "$ROOT" | awk 'NR==2{print $4}')"
  if [ -n "$avail_kb" ] && [ "$avail_kb" -lt 6000000 ]; then
    die "less than ~6 GB free in $ROOT (have $((avail_kb/1024)) MB)"
  fi
  mem_kb="$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
  if [ "${mem_kb:-0}" -gt 0 ] && [ "$mem_kb" -lt 2500000 ]; then
    warn "low available RAM ($((mem_kb/1024)) MB); use JOBS=2 or JOBS=1 if the build gets killed"
  fi
}

make_shim() {
  # The tree's Makefile wants <prefix>ld/ar/nm/... next to CROSS_COMPILE.
  # Point those names at the LLVM tools so no GNU cross toolchain is needed.
  mkdir -p "$SHIM"
  local pair name tool path pfx
  for pair in ld:ld.lld ar:llvm-ar nm:llvm-nm objcopy:llvm-objcopy objdump:llvm-objdump \
              strip:llvm-strip readelf:llvm-readelf ranlib:llvm-ranlib as:llvm-mc; do
    name="${pair%%:*}"; tool="${pair##*:}"
    path="$(find_tool "$tool" || true)"
    [ -n "$path" ] || continue
    for pfx in aarch64-linux-gnu- arm-linux-gnueabi-; do
      ln -sf "$path" "$SHIM/${pfx}${name}"
    done
  done
  export PATH="$SHIM:$PATH"
}

setup_make() {
  need_llvm
  make_shim
  MAKE_ARGS=(
    "O=$OUT" ARCH=arm64
    "CC=$(find_tool clang)"
    "LD=$(find_tool ld.lld)"
    "AR=$(find_tool llvm-ar)"
    "NM=$(find_tool llvm-nm)"
    "OBJCOPY=$(find_tool llvm-objcopy)"
    "OBJDUMP=$(find_tool llvm-objdump)"
    "STRIP=$(find_tool llvm-strip)"
    CROSS_COMPILE=aarch64-linux-gnu-
    CLANG_TRIPLE=aarch64-linux-gnu-
    CROSS_COMPILE_ARM32=arm-linux-gnueabi-
    # Newer clang than the kernel was written for turns old code into -Werror failures
    # (the tree also hard-codes -Werror=strict-prototypes etc., which -Wno-error alone does not undo).
    "KCFLAGS=-Wno-error -Wno-error=strict-prototypes -Wno-error=implicit-int -Wno-error=incompatible-pointer-types ${EXTRA_KCFLAGS:-}"
  )
}

do_check() {
  need_cmds
  check_tree
  check_space
  setup_make
  log "clang: $("$(find_tool clang)" --version | head -n1)"
  log "check OK"
}

do_config() {
  do_check
  mkdir -p "$OUT"
  ( cd "$ROOT" && make -s "${MAKE_ARGS[@]}" "$DEFCONFIG" )
  # Non-interactive: any new symbol would prompt and abort the real build later.
  local sil="$OUT/silentoldconfig.log"
  if ! ( cd "$ROOT" && make -s "${MAKE_ARGS[@]}" silentoldconfig </dev/null >"$sil" 2>&1 ); then
    tail -n 20 "$sil" >&2
    die "config has unresolved (NEW) symbols; add them to $DEFCONFIG"
  fi
  grep -q 'CONFIG_KSU' "$OUT/.config" && die "KSU enabled in generated .config" || true
  log "config OK -> $OUT/.config"
}

explain_failure() {
  warn "build failed. First errors:"
  grep -n -E 'error:|Error [0-9]+|undefined reference|No such file' "$LOG" | head -n 15 >&2 || true
  cat >&2 <<'EOF'
[snuzzle] Common causes:
  - "unknown argument/option" in clang flags : clang too new/old; set EXTRA_KCFLAGS="-Wno-unknown-warning-option"
  - "Killed" / OOM                           : rerun with JOBS=1 or JOBS=2
  - "CROSS_COMPILE_ARM32 ... empty"          : COMPAT_VDSO got enabled; keep it off in the defconfig
  - "-fstack-protector-strong not supported" : toolchain shim missing; delete .toolshim and rerun
Rerun ./build.sh build to continue (make resumes). Full log: out/build.log
EOF
}

do_build() {
  do_config
  log "building Image.gz-dtb with -j$JOBS (log: $LOG)"
  local t0 t1
  t0=$(date +%s)
  if ! ( cd "$ROOT" && make -j"$JOBS" "${MAKE_ARGS[@]}" Image.gz-dtb ) >"$LOG" 2>&1; then
    explain_failure
    exit 1
  fi
  t1=$(date +%s)
  [ -s "$OUT/arch/arm64/boot/Image.gz-dtb" ] || die "build reported success but Image.gz-dtb is missing"
  log "build OK in $((t1-t0))s: $OUT/arch/arm64/boot/Image.gz-dtb"
}

do_zip() {
  local img="$OUT/arch/arm64/boot/Image.gz-dtb"
  [ -s "$img" ] || die "no Image.gz-dtb; run ./build.sh build first"
  [ -n "${AK3_DIR:-}" ] || die "set AK3_DIR to an AnyKernel3 folder (see README-SNUZZLE.md)"
  [ -f "$AK3_DIR/anykernel.sh" ] || die "AK3_DIR has no anykernel.sh"
  [ -f "$AK3_DIR/META-INF/com/google/android/update-binary" ] || die "AK3_DIR lacks META-INF update-binary"
  local stage="$OUT/zip-stage" ver name
  rm -rf "$stage"; mkdir -p "$stage"
  cp -a "$AK3_DIR"/. "$stage"/
  rm -f "$stage"/*.zip "$stage"/Image*
  cp "$img" "$stage/Image.gz-dtb"
  ver="$(awk -F' *= *' '/^(VERSION|PATCHLEVEL|SUBLEVEL)/{v=v (v?".":"") $2} END{print v}' "$ROOT/Makefile" | head -n1)"
  name="Snuzzle-ginkgo-A10-${ver}-$(date +%Y%m%d-%H%M).zip"
  ( cd "$stage" && zip -r9q "$OUT/$name" . -x '*.git*' )
  log "zip OK: $OUT/$name"
  [ -f "$stage/dtbo.img" ] && warn "dtbo.img inside the zip comes from AK3_DIR, not from this build"
}

case "${1:-all}" in
  check)  do_check ;;
  config) do_config ;;
  build)  do_build ;;
  zip)    setup_make; do_zip ;;
  all)    do_build; [ -n "${AK3_DIR:-}" ] && do_zip || true ;;
  clean)  rm -rf "$OUT" "$SHIM"; log "cleaned" ;;
  *) die "usage: $0 [check|config|build|zip|all|clean]" ;;
esac
