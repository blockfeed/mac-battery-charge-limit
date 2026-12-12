#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# mac-battery-charge-limit: set the SMC battery charge ceiling (key BCLM) on an
# Intel MacBook running Linux. https://github.com/blockfeed/mac-battery-charge-limit
# Usage: mac-battery-charge-limit.sh <percent>
# Prints "set: ..." when it wrote a new value, "unchanged: ..." when the value
# already held. Exits 0 only when the value reads back as requested.
#
# The SMC keeps BCLM across reboots and power cycles; an SMC reset puts it
# back to 100. The unit runs this every boot so a reset can't go unnoticed.

limit=$1
if [[ ! $limit =~ ^[0-9]+$ ]] || (( limit < 10 || limit > 100 )); then
    echo "mac-battery-charge-limit: usage: $0 <10-100>" >&2
    exit 2
fi

# applesmc-next puts the standard attribute on the battery; applesmc-t2 puts
# its own on the SMC device. Either appears when the driver probes, which can
# be after this unit starts, so wait up to 60 s.
attr=""
for _ in $(seq 1 60); do
    for f in /sys/class/power_supply/BAT0/charge_control_end_threshold \
             /sys/bus/acpi/drivers/applesmc/*/battery_charge_limit; do
        if [[ -e $f ]]; then
            attr=$f
            break 2
        fi
    done
    sleep 1
done
if [[ -z $attr ]]; then
    echo "mac-battery-charge-limit: no charge-limit attribute found (is applesmc loaded?)" >&2
    exit 1
fi

if ! cur=$(cat "$attr"); then
    echo "mac-battery-charge-limit: cannot read $attr" >&2
    exit 1
fi
if [[ $cur == "$limit" ]]; then
    echo "unchanged: $attr=$cur"
    exit 0
fi

if ! echo "$limit" > "$attr"; then
    echo "mac-battery-charge-limit: writing $limit to $attr failed" >&2
    exit 1
fi
if ! new=$(cat "$attr") || [[ $new != "$limit" ]]; then
    echo "mac-battery-charge-limit: $attr reads '$new' after writing $limit" >&2
    exit 1
fi
echo "set: $attr $cur -> $new"
exit 0
