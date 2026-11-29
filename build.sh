#!/usr/bin/env bash
# Snuzzle kernel build script (Redmi Note 8/8T "ginkgo", Android 10, 4.14).
# Usage: ./build.sh [check|config|build|one|zip|all|clean]
#   check  - verify tools, source tree and free space (changes nothing)
#   config - generate .config from vendor/ginkgo-snuzzle_defconfig
#   build  - compile Image.gz-dtb
#   zip    - pack a flashable zip (needs AK3_DIR, see README-SNUZZLE.md)
#   all    - check + config + build (+ zip when AK3_DIR is set)
# Env overrides: OUT, JOBS, RETRIES, KEEP_GOING, AK3_DIR, EXTRA_KCFLAGS
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$ROOT/out}"
NPROC="$(nproc 2>/dev/null || echo 2)"
MEM_KB="$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
# default: 1 job per ~1.5 GB of free RAM, capped at nproc, minimum 1 (clang SIGBUS/OOM on phones)
if [ -z "${JOBS:-}" ]; then
  JOBS=$(( ${MEM_KB:-0} / 1500000 )); [ "$JOBS" -ge 1 ] || JOBS=1; [ "$JOBS" -le "$NPROC" ] || JOBS="$NPROC"
fi
RETRIES="${RETRIES:-3}"          # auto-resume this many times on a compiler crash (SIGBUS/SIGSEGV/Killed)
KEEP_GOING="${KEEP_GOING:-0}"    # KEEP_GOING=1 -> make -k, collect ALL errors in one pass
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
  for c in git make bc zip perl openssl which; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  # bison/flex: the tree ships pre-generated parsers, so these are only recommended.
  for c in bison flex; do
    command -v "$c" >/dev/null 2>&1 || warn "$c not found (using the tree's pre-generated files)"
  done
  command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || missing+=("python3")
  if ((${#missing[@]})); then
    die "missing commands: ${missing[*]}  (Termux: pkg install ${missing[*]//openssl/openssl-tool})"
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
  if [ -n "$avail_kb" ] && [ "$avail_kb" -lt 2000000 ]; then
    die "less than ~2 GB free in $ROOT (have $((avail_kb/1024)) MB)"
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
    # Termux has no /bin/bash, so the kernel Makefile would fall back to dash (sh) and
    # scripts/link-vmlinux.sh dies with "[[: not found". Force bash.
    "CONFIG_SHELL=$(command -v bash)"
    "HOSTCC=$(find_tool clang)"
    "HOSTCXX=$(find_tool clang++ || find_tool clang)"
    # Newer clang than the kernel was written for turns old code into -Werror failures
    # (the tree also hard-codes -Werror=strict-prototypes etc., which -Wno-error alone does not undo).
    "KCFLAGS=-Wno-error -Wno-error=strict-prototypes -Wno-error=implicit-int -Wno-error=incompatible-pointer-types -Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-function-pointer-types -Wno-error=return-type -Wno-unknown-warning-option ${EXTRA_KCFLAGS:-}"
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

decode_status() {
  case "$1" in
    135) echo "SIGBUS (compiler crashed: full disk, 2 builds at once, or RAM/storage fault)" ;;
    139) echo "SIGSEGV (compiler crashed)" ;;
    137) echo "SIGKILL (Android/OOM killed it)" ;;
    134) echo "SIGABRT" ;;
    *)   echo "exit $1" ;;
  esac
}

# crashed OFFSET: look only at the log written since byte OFFSET (this attempt)
crashed() { tail -c +"$(( ${1:-0} + 1 ))" "$LOG" | grep -qE 'Bus error|Segmentation fault|Killed|PLEASE submit a bug report|Stack dump:|Error (134|135|137|139)\b'; }

explain_failure() {
  warn "build failed. First real error (with context):"
  local n code tgt
  n="$(grep -n -m1 -E 'error:|undefined reference|No such file|Bus error|Segmentation fault|Killed|Stack dump:|PLEASE submit' "$LOG" | cut -d: -f1 || true)"
  if [ -n "$n" ]; then
    sed -n "$((n>6?n-6:1)),$((n+10))p" "$LOG" >&2
  else
    tail -n 25 "$LOG" >&2
  fi
  code="$(grep -oE 'Error [0-9]+' "$LOG" | head -n1 | awk '{print $2}' || true)"
  [ -z "$code" ] || warn "first failure: $(decode_status "$code")"
  tgt="$(grep -oE '\*\*\* \[[^]]*: [^]]+\] Error' "$LOG" | head -n1 | sed -E 's/.*: ([^]]+)\].*/\1/' || true)"
  if [ -n "$tgt" ]; then
    warn "reproduce just that file verbosely:  JOBS=1 ./build.sh one $tgt"
  fi
  cat >&2 <<'EOF'
[snuzzle] Common causes:
  - SIGBUS/135 : only ONE build may run (pkill make; pkill clang), keep >6 GB free, termux-wake-lock
  - "unknown argument/option" : clang too new/old; EXTRA_KCFLAGS="-Wno-unknown-warning-option"
  - "Killed" / OOM            : JOBS=1
  - "CROSS_COMPILE_ARM32 ... empty": COMPAT_VDSO got enabled; keep it off in the defconfig
  - "-fstack-protector-strong not supported": delete .toolshim and rerun
Rerun ./build.sh build to continue (make resumes). Full log: out/build.log
EOF
}

lock_build() {
  mkdir -p "$OUT"
  local pidf="$OUT/.build.pid" old
  if [ -f "$pidf" ]; then
    old="$(cat "$pidf" 2>/dev/null || true)"
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
      die "another build is already running (pid $old). Concurrent builds corrupt objects and cause SIGBUS. Wait, or: kill $old; pkill make; pkill clang"
    fi
  fi
  echo $$ >"$pidf"
  trap "rm -f '$pidf'" EXIT
  if command -v termux-wake-lock >/dev/null 2>&1; then termux-wake-lock || true; fi
}

do_build() {
  do_config
  lock_build
  local t0 t1 try=0 rc off kg=()
  [ "$KEEP_GOING" = 1 ] && kg=(-k)
  t0=$(date +%s)
  [ ! -f "$LOG" ] || mv -f "$LOG" "$LOG.prev"
  : >"$LOG"
  while :; do
    log "building Image.gz-dtb with -j$JOBS (try $((try+1))/$((RETRIES+1)), log: $LOG)"
    rc=0; off="$(wc -c <"$LOG" 2>/dev/null || echo 0)"
    ( cd "$ROOT" && make -j"$JOBS" "${kg[@]}" "${MAKE_ARGS[@]}" Image.gz-dtb ) >>"$LOG" 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || break
    if crashed "$off" && [ "$try" -lt "$RETRIES" ]; then
      try=$((try+1)); JOBS=1
      warn "compiler crash detected, resuming with -j1 in 5s (retry $try/$RETRIES)"
      sleep 5; continue
    fi
    explain_failure
    exit 1
  done
  t1=$(date +%s)
  [ -s "$OUT/arch/arm64/boot/Image.gz-dtb" ] || die "build reported success but Image.gz-dtb is missing"
  log "build OK in $((t1-t0))s: $OUT/arch/arm64/boot/Image.gz-dtb"
}

# build one object verbosely (V=1) to see the exact failing command
do_one() {
  [ -n "${1:-}" ] || die "usage: $0 one <target e.g. kernel/irq/manage.o>"
  do_config
  ( cd "$ROOT" && make -j1 V=1 "${MAKE_ARGS[@]}" "$1" ) 2>&1 | tee "$OUT/one.log"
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
  one)    shift; do_one "${1:-}" ;;
  zip)    setup_make; do_zip ;;
  all)    do_build; [ -n "${AK3_DIR:-}" ] && do_zip || true ;;
  clean)  rm -rf "$OUT" "$SHIM"; log "cleaned" ;;
  *) die "usage: $0 [check|config|build|one|zip|all|clean]" ;;
esac
