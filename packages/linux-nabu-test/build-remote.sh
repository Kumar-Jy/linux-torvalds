#!/usr/bin/env bash
#
# build-remote.sh - cross-build this repo's kernel on an x86_64 host and
# produce a ready-to-install linux-nabu-test package.
#
# Run it from a clone of the nabu/7.4.y-test branch:
#
#   git clone -b nabu/7.4.y-test https://github.com/Kumar-Jy/linux.git
#   cd linux/packages/linux-nabu-test
#   ./build-remote.sh
#
# Options:
#   --jobs N        parallelism (default: nproc)
#   --suffix NAME   release tag (default: nabutest)
#   --defconfig F   config (default: nabu_defconfig)
#   --fresh         make clean first
#   --no-pkg        build only, do not create the .pkg.tar.zst
#   --dirty         allow tracked modifications in the tree
#
# Result: packages/linux-nabu-test/dist/
#   linux-nabu-test-<ver>-1-aarch64.pkg.tar.zst   <- copy this to the tablet
#   Image Image.gz sm8150-xiaomi-nabu.dtb modules.tar.zst kernel.release
#   buildinfo.txt config-delta.txt build.log SHA256SUMS

set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(git -C "$here" rev-parse --show-toplevel)

DIST_DIR="${DIST_DIR:-$here/dist}"
JOBS="${JOBS:-$(nproc)}"
SUFFIX="${SUFFIX:-nabutest}"
DEFCONFIG="${DEFCONFIG:-nabu_defconfig}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
FRESH=0
MAKE_PKG=1
ALLOW_DIRTY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --jobs)      JOBS="$2"; shift 2 ;;
        --suffix)    SUFFIX="$2"; shift 2 ;;
        --defconfig) DEFCONFIG="$2"; shift 2 ;;
        --fresh)     FRESH=1; shift ;;
        --no-pkg)    MAKE_PKG=0; shift ;;
        --dirty)     ALLOW_DIRTY=1; shift ;;
        -h|--help)   sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

say()  { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\n\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- preflight ---
say "Preflight"
[ "$(uname -m)" = "x86_64" ] || die "run this on x86_64, not on the tablet"
command -v "$CROSS_COMPILE"gcc >/dev/null \
    || die "missing ${CROSS_COMPILE}gcc -- sudo apt install gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu"
for t in make git bc bison flex tar zstd bsdtar; do
    command -v "$t" >/dev/null \
        || die "missing '$t' -- sudo apt install build-essential bc bison flex libssl-dev libelf-dev libarchive-tools zstd"
done
command -v pahole >/dev/null || info "pahole absent (fine: CONFIG_DEBUG_INFO_BTF is off)"

info "repo   : $REPO_ROOT"
info "dist   : $DIST_DIR"
info "jobs   : $JOBS"
info "cross  : $("$CROSS_COMPILE"gcc -dumpversion)"

# -------------------------------------------------------------------- source ---
say "Source"
cd "$REPO_ROOT"
KSHORT=$(git rev-parse --short=8 HEAD)
KSUBJ=$(git log -1 --format=%s)
DIRTY=$(git status -uno --porcelain)
if [ -n "$DIRTY" ] && [ "$ALLOW_DIRTY" != "1" ]; then
    printf '%s\n' "$DIRTY" | head -10
    die "tracked files are modified -- commit/stash them or pass --dirty"
fi
info "HEAD   : $KSHORT $KSUBJ"
info "branch : $(git rev-parse --abbrev-ref HEAD)"

[ "$FRESH" = "1" ] && { say "make clean"; make clean >/dev/null 2>&1 || true; }

# -------------------------------------------------------------------- config ---
say "Configuring $DEFCONFIG"
export ARCH=arm64
export CROSS_COMPILE
# An explicitly set (even empty) LOCALVERSION stops scripts/setlocalversion
# from appending '+' when the tree is not sitting on an annotated tag.
export LOCALVERSION=""
unset LDFLAGS

mkdir -p "$DIST_DIR"
LOG="$DIST_DIR/build.log"
: > "$LOG"

make "$DEFCONFIG" >/dev/null
cp .config "$DIST_DIR/.config.defconfig"
./scripts/config --set-str LOCALVERSION "-krjy-${SUFFIX}.${KSHORT}"
make olddefconfig >/dev/null

scripts/diffconfig "$DIST_DIR/.config.defconfig" .config \
    > "$DIST_DIR/config-delta.txt" 2>/dev/null || true
DELTA=$(grep -cE '^[+-]' "$DIST_DIR/config-delta.txt" 2>/dev/null || true)
info "CONFIG_LOCALVERSION: $(grep '^CONFIG_LOCALVERSION=' .config | cut -d'"' -f2)"
info "olddefconfig delta : ${DELTA:-0} lines"

say "Key config"
cfg() {
    local v
    v=$(grep -E "^CONFIG_$1=(y|m)" .config | head -1 || true)
    printf '    %-34s %s\n' "$1" "${v:-not set}"
}
for sym in ZRAM QCOM_BMS VIDEO_QCOM_IRIS TOUCHSCREEN_NT36523_SPI \
           CHARGER_IDTP9418 SND_SOC_WCD934X DRM_MSM QCOM_Q6V5_PAS; do
    cfg "$sym"
done
missing=""
for sym in QCOM_BMS VIDEO_QCOM_IRIS TOUCHSCREEN_NT36523_SPI CHARGER_IDTP9418; do
    grep -qE "^CONFIG_${sym}=(y|m)" .config || missing="$missing $sym"
done
[ -n "$missing" ] && info "WARN disabled in $DEFCONFIG:$missing"

# --------------------------------------------------------------------- build ---
KVER=$(make -s kernelrelease)
say "Building $KVER"
info "log: $LOG"

build() {
    if ! make -j"$JOBS" "$@" 2>&1 | tee -a "$LOG"; then
        printf '\n\033[1;31mBUILD FAILED\033[0m -- last errors:\n' >&2
        grep -E 'error:|Error [0-9]|undefined reference' "$LOG" | tail -25 >&2 \
            || tail -40 "$LOG" >&2
        die "build failed, log: $LOG"
    fi
}

build Image Image.gz modules
build DTC_FLAGS=-@ dtbs

DTB=$(find arch/arm64/boot/dts -name 'sm8150-xiaomi-nabu.dtb' -print -quit)
[ -n "$DTB" ] || die "sm8150-xiaomi-nabu.dtb was not produced"
info "dtb    : $DTB"

# ------------------------------------------------------------------- modules ---
say "Staging modules"
STAGE="$DIST_DIR/.modules-stage"
rm -rf "$STAGE"
make INSTALL_MOD_PATH="$STAGE" INSTALL_MOD_STRIP=1 DEPMOD=/bin/true modules_install \
    >> "$LOG" 2>&1
[ -d "$STAGE/lib/modules/$KVER" ] || die "modules_install produced no lib/modules/$KVER"
rm -f "$STAGE/lib/modules/$KVER/build" "$STAGE/lib/modules/$KVER/source"
KO=$(find "$STAGE/lib/modules/$KVER" -name '*.ko' | wc -l)
info "modules: $KO .ko files"

( cd "$STAGE" && tar -cf - lib/modules ) | zstd -T0 -19 -q -o "$DIST_DIR/modules.tar.zst"
rm -rf "$STAGE"

# ---------------------------------------------------------------------- dist ---
say "Collecting artifacts"
rm -f "$DIST_DIR/Image" "$DIST_DIR/Image.gz" "$DIST_DIR/System.map" \
      "$DIST_DIR/.config" "$DIST_DIR/sm8150-xiaomi-nabu.dtb" \
      "$DIST_DIR"/linux-nabu-test-*.pkg.tar.zst
install -m644 arch/arm64/boot/Image    "$DIST_DIR/Image"
install -m644 arch/arm64/boot/Image.gz "$DIST_DIR/Image.gz"
install -m644 "$DTB"                   "$DIST_DIR/sm8150-xiaomi-nabu.dtb"
install -m644 System.map               "$DIST_DIR/System.map"
install -m644 .config                  "$DIST_DIR/.config"
printf '%s\n' "$KVER" > "$DIST_DIR/kernel.release"

WARN=$(grep -c 'warning:' "$LOG" || true)
{
    echo "built:      $(date -Is)"
    echo "branch:     $(git rev-parse --abbrev-ref HEAD)"
    echo "commit:     $(git rev-parse HEAD)"
    echo "subject:    $KSUBJ"
    echo "kernel:     $KVER"
    echo "defconfig:  $DEFCONFIG"
    echo "modules:    $KO .ko"
    echo "warnings:   $WARN"
    echo "compiler:   $("$CROSS_COMPILE"gcc --version | head -1)"
    echo "host:       $(uname -sr)"
} > "$DIST_DIR/buildinfo.txt"

# --------------------------------------------------------------------- package ---
PKG=""
if [ "$MAKE_PKG" = "1" ]; then
    say "Building package"
    PKG=$("$here/mkpkg.sh")
    info "package: ${PKG##*/}"
fi

( cd "$DIST_DIR" && sha256sum Image Image.gz sm8150-xiaomi-nabu.dtb modules.tar.zst \
    kernel.release buildinfo.txt $( [ -n "$PKG" ] && echo "${PKG##*/}" ) \
    > SHA256SUMS )

say "Done"
info "kernel : $KVER"
info "warnings in log: $WARN"
info "dist   : $DIST_DIR ($(du -sh "$DIST_DIR" | cut -f1))"
ls -lh "$DIST_DIR" | sed 's/^/    /'

if [ -n "$PKG" ]; then
    cat <<EOF

Copy this single file to the tablet:

    ${PKG##*/}

size: $(du -h "$PKG" | cut -f1)   sha256: $(sha256sum "$PKG" | cut -d' ' -f1)

Windows path of the WSL folder:
    \\\\wsl.localhost\\<distro>${DIST_DIR}
EOF
fi
