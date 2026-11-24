#!/bin/sh
# Check that the kernel's pa1q board constants match the measured board.
#
#   board/check-kernel.sh DEVICE_DIR
#
# DEVICE_DIR is the kernel device repository (`package/PaganiPeripherals.h` and
# `modules/Pagani/drivers/PaganiPanel/PanelBrightness.h`). The numbers are the same ones
# board/check.sh asserts against the firmware-derived overlay here, so a drift between
# the two copies of the board facts fails in one second, on the host, before a build.
#
# Nothing here touches a phone.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
dev=${1:-${PA1Q_DEVICE:-}}
[ -n "$dev" ] || {
    echo "usage: $0 DEVICE_DIR (the kernel device repository)" >&2
    exit 2
}
hdr=$dev/package/PaganiPeripherals.h
panel=$dev/modules/Pagani/drivers/PaganiPanel/PanelBrightness.h
overlay=$here/pa1q-overlay.dts
for file in "$hdr" "$panel" "$overlay"; do
    [ -f "$file" ] || { echo "FAIL: missing $file" >&2; exit 1; }
done

fail=0
# need FILE PATTERN WHAT
need() {
    n=$(grep -c -F -- "$2" "$1" || true)
    if [ "$n" -eq 0 ]; then
        echo "FAIL: $3: '$2' not in $1"
        fail=1
    fi
}

# The header's board numbers, as the SM-S931B firmware reports them.
need "$hdr" '#define PAGANI_TLMM_GPIO(n) (0xf000000ULL+0x1000ULL*(n))' "TLMM at f000000"
need "$hdr" '#define PAGANI_TOUCH_SE 0xa90000ULL' "touch on QUPv3 SE4"
need "$hdr" '#define PAGANI_TOUCH_WRAPPER 0xac0000ULL' "QUPv3_1 wrapper"
need "$hdr" '#define PAGANI_TOUCH_RESET 161' "touch reset 161"
need "$hdr" '#define PAGANI_TOUCH_ATTN 162' "touch irq 162"
need "$hdr" '#define PAGANI_TOUCH_PINS {48,49,50,51,PAGANI_TOUCH_RESET,PAGANI_TOUCH_ATTN}' "touch pins"
need "$hdr" '#define PAGANI_TOUCH_SMMU_SID 0xb8' "touch SMMU stream 0xb8"
need "$hdr" '#define PAGANI_DSI_BASE 0xae94000ULL' "DSI controller at ae94000"
need "$hdr" '#define PAGANI_BRIGHTNESS_MAX 0xfff' "backlight max 0xfff"
need "$hdr" '#define PAGANI_BRIGHTNESS_DEFAULT 0x9f6' "backlight default 0x9f6"
need "$panel" 'PAGANI_PANEL_DBV_MAX = 0xfff' "panel dbv max 0xfff"
need "$panel" 'PAGANI_PANEL_DBV_NORMAL = 0xfff' "panel normal range 0xfff"

# The same facts in the overlay: if the two disagree, one of them is stale.
need "$overlay" 'gpio_spi_cs = <0x07 0x33 0x00>;' "overlay touch CS 51"
need "$overlay" 'gpio_irq = <0x07 0xa2 0x2001>;' "overlay touch irq 162"
need "$overlay" 'qcom,mdss-dsi-bl-max-level = <0xfff>;' "overlay backlight max"
need "$overlay" 'qcom,mdss-brightness-default-level = <0x9f6>;' "overlay backlight default"

# 51, 161 and 162 must agree between the header's encoded forms and the overlay's.
[ "$(sed -n 's/^#define PAGANI_TOUCH_RESET \([0-9]*\)$/\1/p' "$hdr")" = 161 ] || {
    echo "FAIL: touch reset is not 161"; fail=1; }
[ "$(sed -n 's/^#define PAGANI_TOUCH_ATTN \([0-9]*\)$/\1/p' "$hdr")" = 162 ] || {
    echo "FAIL: touch attn is not 162"; fail=1; }

if [ "$fail" -ne 0 ]; then
    echo "board: kernel constants FAIL" >&2
    exit 1
fi
echo "board: kernel constants pass (TLMM f000000, SE4 a90000, reset 161, irq 162, SID b8, DSI ae94000, backlight fff/9f6)"
