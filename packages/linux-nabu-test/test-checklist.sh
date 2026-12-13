#!/usr/bin/env bash
#
# test-checklist.sh - collect hardware evidence for a nabu test kernel.
#
#   ./test-checklist.sh                     # quick snapshot, no suspend
#   ./test-checklist.sh --suspend 10        # + 10 s2idle cycles
#   ./test-checklist.sh --expect 7.4.0-rc6-krjy-nabutest.6d144dc3
#
# Everything is read-only except the opt-in suspend loop.  The report is a
# directory of small text files plus a .tar.gz next to it.

set -uo pipefail

SUSPEND_CYCLES=0
EXPECT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --suspend) SUSPEND_CYCLES="${2:-5}"; shift 2 ;;
        --expect)  EXPECT="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    exec sudo -E -- "$0" "$@"
fi

STAMP=$(date +%Y%m%d-%H%M%S)
OUT="${OUT:-/root/nabu-test-$STAMP}"
mkdir -p "$OUT"

KREL=$(uname -r)
say() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# cap <file> <cmd...> : capture stdout+stderr, note exit code
cap() {
    local f="$OUT/$1.txt"; shift
    {
        echo "\$ $*"
        echo "---"
    } > "$f"
    "$@" >> "$f" 2>&1
    local rc=$?
    echo "--- exit: $rc" >> "$f"
    return 0
}

# ------------------------------------------------------------------ identity ---
say "identity"
{
    echo "kernel    : $KREL"
    echo "uname     : $(uname -a)"
    echo "date      : $(date -Is)"
    echo "cmdline   : $(cat /proc/cmdline)"
    echo "expect    : ${EXPECT:-<not given>}"
    if [[ -n $EXPECT ]]; then
        if [[ "$KREL" == "$EXPECT" ]]; then echo "match     : YES"; else echo "match     : NO"; fi
    fi
    echo "uptime    : $(uptime -p)"
    echo "boot id   : $(cat /proc/sys/kernel/random/boot_id)"
} > "$OUT/identity.txt"
cat "$OUT/identity.txt"

# -------------------------------------------------------------------- config ---
say "config"
if [[ -r /proc/config.gz ]]; then
    mkdir -p "$OUT/config"
    zcat /proc/config.gz > "$OUT/config/all.txt"
    for sym in ZRAM QCOM_BMS VIDEO_QCOM_IRIS TOUCHSCREEN_NT36523_SPI \
               CHARGER_IDTP9418 SND_SOC_WCD934X DRM_MSM ATH10K QCOM_Q6V5_PAS \
               VIDEO_QCOM_CAMSS VIDEO_OV13B10 EROFS_FS FS_VERITY UNICODE \
               SECURITY_LANDLOCK; do
        v=$(grep -E "^CONFIG_${sym}=(y|m)" "$OUT/config/all.txt" | head -1 || true)
        printf '%-34s %s\n' "$sym" "${v:-not set}"
    done > "$OUT/config/key.txt"
    cat "$OUT/config/key.txt"
    echo "(full config: $OUT/config/all.txt)"
else
    echo "/proc/config.gz unavailable (CONFIG_IKCONFIG_PROC=n)" > "$OUT/config.txt"
    cat "$OUT/config.txt"
fi

# ----------------------------------------------------------------- bootstrap ---
say "boot log"
cap dmesg        dmesg
cap journal_err  journalctl -b -p err --no-pager
cap boot_warn    dmesg --level=err,warn

if [[ -s $OUT/dmesg.txt ]]; then
    grep -iE 'error|fail|timeout|not found|unsupported' "$OUT/dmesg.txt" \
        | grep -v '^\$' > "$OUT/dmesg-filtered.txt" 2>/dev/null
    echo "dmesg error-ish lines: $(wc -l < "$OUT/dmesg-filtered.txt")"
fi
echo "journal errors       : $(grep -c . "$OUT/journal_err.txt" 2>/dev/null || echo 0)"

cap suspend_stats_before cat /sys/power/suspend_stats/success

# ------------------------------------------------------------------- devices ---
say "devices"
cap input_devices cat /proc/bus/input/devices
cap video_devices sh -c 'ls -l /dev/video* /dev/media* 2>/dev/null'
cap block_devices lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS
cap usb_devices   lsusb
cap pci_devices   lspci -nn
cap thermal       sh -c 'for z in /sys/class/thermal/thermal_zone*; do printf "%s %s %s\n" "$z" "$(cat $z/type)" "$(cat $z/temp)"; done'
cap power_supply  sh -c 'for p in /sys/class/power_supply/*; do echo "== $p"; for f in type status capacity voltage_now current_now online present health; do [ -r "$p/$f" ] && echo "  $f: $(cat "$p/$f")"; done; done'
cap zram          sh -c 'zramctl; echo; cat /proc/swaps'
cap pstore        sh -c 'ls -lR /sys/fs/pstore 2>/dev/null; echo; systemctl status systemd-pstore --no-pager 2>&1 | head -5'

say "graphics"
cap drm_modes sh -c 'for c in /sys/class/drm/card*/status; do d=${c%/status}; echo "== $d $(cat $c)"; cat "$d/modes" 2>/dev/null | head -12; done'
grep -iE 'drm|msm|dsi|adreno' "$OUT/dmesg.txt" 2>/dev/null | tail -25 > "$OUT/drm-lines.txt"

say "audio"
cap asound   sh -c 'cat /proc/asound/cards /proc/asound/pcm 2>/dev/null'
cap aplay    aplay -l
cap audio_dmesg sh -c "dmesg | grep -iE 'wcd934|q6asm|q6afe|apr|slimbus|sound' | tail -40"

say "wireless"
cap bt  sh -c 'rfkill list; echo; bluetoothctl list 2>&1 | head -5; echo; hciconfig -a 2>&1 | head -20'
cap wifi sh -c 'rfkill list; echo; iw dev 2>&1 | head -20'
cap wireless_dmesg sh -c "dmesg | grep -iE 'qca|btqca|ath10|bluetooth|hci' | tail -40"

say "camera / video decode"
cap media_ctl media-ctl -p
cap vainfo    vainfo
cap iris_dmesg sh -c "dmesg | grep -iE 'iris|venus|vpu|camss|ov13b10|ov8856' | tail -40"

say "modules"
cap lsmod lsmod
{
    find "/usr/lib/modules/$KREL" -name '*.ko*' -printf '%f\n' 2>/dev/null | sort
} > "$OUT/modules-list.txt"
echo "module files: $(wc -l < "$OUT/modules-list.txt")"

# -------------------------------------------------------------------- suspend ---
if [[ "$SUSPEND_CYCLES" -gt 0 ]]; then
    say "s2idle x$SUSPEND_CYCLES"
    : > "$OUT/suspend.log"
    echo "mem_sleep: $(cat /sys/power/mem_sleep)" | tee -a "$OUT/suspend.log"
    if ! have rtcwake; then
        echo "rtcwake missing (pacman -S util-linux) - cannot automate resume" | tee -a "$OUT/suspend.log"
    else
        for i in $(seq 1 "$SUSPEND_CYCLES"); do
            t0=$(date +%s)
            rtcwake -m mem -s 6 >> "$OUT/suspend.log" 2>&1
            rc=$?
            t1=$(date +%s)
            printf 'cycle %2d  rc=%d  wall=%ss  success=%s  fail=%s\n' \
                "$i" "$rc" "$((t1 - t0))" \
                "$(cat /sys/power/suspend_stats/success)" \
                "$(cat /sys/power/suspend_stats/fail)" | tee -a "$OUT/suspend.log"
        done
    fi
    cap suspend_stats_after cat /sys/power/suspend_stats/success
    dmesg | tail -80 > "$OUT/dmesg-after-suspend.txt"
else
    echo "mem_sleep: $(cat /sys/power/mem_sleep)" > "$OUT/suspend.log"
    echo "(suspend loop skipped - rerun with --suspend 10)" >> "$OUT/suspend.log"
fi

# -------------------------------------------------------------------- summary ---
say "summary"
{
    echo "kernel        : $KREL"
    echo "mem_sleep     : $(cat /sys/power/mem_sleep)"
    echo "suspend ok    : $(cat /sys/power/suspend_stats/success)  fail: $(cat /sys/power/suspend_stats/fail)"
    echo "dmesg err/warn: $(grep -c '^\[\|^[0-9]' "$OUT/boot_warn.txt" 2>/dev/null || echo 0) lines"
    echo "journal err   : $(grep -c . "$OUT/journal_err.txt" 2>/dev/null || echo 0) lines"
    echo "video nodes   : $(ls /dev/video* 2>/dev/null | wc -l)"
    echo "pstore entries: $(ls /sys/fs/pstore 2>/dev/null | wc -l)"
    echo "zram devices  : $(zramctl --noheadings 2>/dev/null | wc -l)"
} | tee "$OUT/summary.txt"

say "manual checks (not automatable)"
cat <<'EOF'
  display   switch 60 <-> 120 Hz, check flicker/tearing
  touch     tap, drag, multi-touch, palm reject
  pen       hover, pressure, buttons, wireless charging dock
  audio     speakers, headphones, mic record, volume keys
  usb-c     charger in, OTG out, host mode, PD voltage
  bt        pair, play, suspend, resume, reconnect
  camera    rear + front capture
  video     vaapi decode via vainfo/vlc
  keyboard  attach, type, lid close/open, suspend by lid
EOF

REPORT="$OUT.tar.gz"
tar -C "$(dirname "$OUT")" -czf "$REPORT" "$(basename "$OUT")"
say "report"
echo "  $OUT"
echo "  $REPORT"
echo
echo "Copy the .tar.gz back to the PC and hand it over for analysis."
