#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# install-applesmc-next: build applesmc-next (plus the BFCL patch) with DKMS for
# every installed kernel that has headers, then swap the running applesmc and
# sbs modules for it. For pre-T2 Intel MacBooks on a stock kernel, whose
# applesmc can read SMC keys but not write them.
# https://github.com/blockfeed/mac-battery-charge-limit
#
# Usage: sudo ./install-applesmc-next.sh [--dry-run]
#
# Idempotent: a second run builds nothing and swaps nothing. Exits non-zero on
# the first failure, with the reason on stderr.

REPO=https://github.com/c---/applesmc-next.git
COMMIT=0735046d5f982c45d696347d49ba454b4cbb323e   # tag 0.1.6
VERSION=0.1.6.1                                    # tag + local patch revision
HERE=$(cd "$(dirname "$0")" && pwd)
PATCH=$HERE/patches/applesmc-next-bfcl.patch
SRC=/usr/local/src/applesmc-next
TREE=/usr/src/applesmc-next-$VERSION

dry=no
[[ $1 == --dry-run ]] && dry=yes

die() { echo "install-applesmc-next: $*" >&2; exit 1; }
run() {
    if [[ $dry == yes ]]; then echo "would run: $*"; return 0; fi
    "$@" || die "failed: $*"
}

[[ $dry == yes || $EUID -eq 0 ]] || die "run as root (or with --dry-run)"
[[ -r $PATCH ]] || die "patch not found: $PATCH"
for cmd in git dkms patch modprobe modinfo; do
    command -v "$cmd" >/dev/null || die "missing command: $cmd (apt install dkms git patch)"
done

# 1. Source at the pinned commit.
if [[ ! -d $SRC/.git ]]; then
    run git clone --quiet "$REPO" "$SRC"
fi
if [[ $dry == no ]] && ! git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
    run git -C "$SRC" fetch --quiet origin
fi

# 2. Other registered versions go first: dkms refuses two versions of one
#    module for the same kernel.
for v in $(ls /var/lib/dkms/applesmc-next 2>/dev/null); do
    case $v in
        [0-9]*) [[ $v != "$VERSION" ]] || continue
                run dkms remove -m applesmc-next -v "$v" --all
                run rm -rf "/usr/src/applesmc-next-$v" ;;
    esac
done

# 3. Export, patch, and write a real dkms.conf (upstream's carries AUR
#    placeholders for the name and version).
if [[ ! -f $TREE/Makefile ]]; then
    if [[ $dry == yes ]]; then
        echo "would export $COMMIT to $TREE and apply $PATCH"
    else
        mkdir -p "$TREE" || die "cannot create $TREE"
        if ! git -C "$SRC" archive "$COMMIT" Makefile LICENSE applesmc sbs | tar -x -C "$TREE" \
            || ! patch -s -d "$TREE" -p1 < "$PATCH"; then
            rm -rf "$TREE"
            die "export or patch failed; removed $TREE"
        fi
    fi
fi
conf="PACKAGE_NAME=\"applesmc-next\"
PACKAGE_VERSION=\"$VERSION\"
MAKE[0]=\"make KVER=\$kernelver\"
CLEAN=\"make clean\"

BUILT_MODULE_NAME[0]=\"applesmc\"
BUILT_MODULE_LOCATION[0]=\"applesmc\"
DEST_MODULE_LOCATION[0]=\"/updates\"

BUILT_MODULE_NAME[1]=\"sbs\"
BUILT_MODULE_LOCATION[1]=\"sbs\"
DEST_MODULE_LOCATION[1]=\"/updates\"

AUTOINSTALL=\"yes\""
if [[ $dry == yes ]]; then
    echo "would write $TREE/dkms.conf"
else
    printf '%s\n' "$conf" > "$TREE/dkms.conf" || die "cannot write $TREE/dkms.conf"
fi

# 4. Register, then build for every kernel with headers, so the next kernel
#    update boots with it too (AUTOINSTALL covers kernels installed later).
if [[ ! -e /var/lib/dkms/applesmc-next/$VERSION/source ]]; then
    run dkms add -m applesmc-next -v "$VERSION"
fi
for build in /lib/modules/*/build; do
    [[ -e $build/Makefile ]] || continue
    kver=$(basename "$(dirname "$build")")
    if dkms status -m applesmc-next -v "$VERSION" -k "$kver" 2>/dev/null | grep -q ': installed'; then
        echo "present: applesmc-next $VERSION for $kver"
    else
        run dkms install -m applesmc-next -v "$VERSION" -k "$kver"
    fi
done

# 5. Swap the running modules only if they aren't the DKMS build.
swap=no
for m in applesmc sbs; do
    loaded=$(cat "/sys/module/$m/srcversion" 2>/dev/null)
    installed=$(modinfo -F srcversion "$m" 2>/dev/null)
    echo "$m: loaded=${loaded:-none} installed=${installed:-none}"
    [[ $loaded != "$installed" ]] && swap=yes
done
if [[ $swap == yes ]]; then
    # A fan daemon writing applesmc's fan files must stop while applesmc is
    # gone; the SMC runs its own fan curve meanwhile.
    fan_units=()
    for u in mac-fan-control mbpfan macfanctld; do
        systemctl is-active --quiet "$u" 2>/dev/null && fan_units+=("$u")
    done
    # Start them again however this section ends, including a failed modprobe.
    restart_fans() { for u in "${fan_units[@]}"; do run systemctl start "$u"; done; }
    trap restart_fans EXIT
    for u in "${fan_units[@]}"; do run systemctl stop "$u"; done
    # applesmc-next's applesmc needs its own sbs: unload applesmc, then sbs,
    # and load them back in reverse.
    if [[ -d /sys/module/applesmc ]]; then run modprobe -r applesmc; fi
    if [[ -d /sys/module/sbs ]]; then run modprobe -r sbs; fi
    run modprobe sbs
    run modprobe applesmc
    trap - EXIT
    restart_fans
fi

# 6. Verify.
[[ $dry == yes ]] && exit 0
for m in applesmc sbs; do
    [[ $(cat "/sys/module/$m/srcversion" 2>/dev/null) == "$(modinfo -F srcversion "$m")" ]] \
        || die "$m: the loaded module is not the DKMS build"
done
[[ -e /sys/class/power_supply/BAT0/charge_control_end_threshold ]] \
    || die "charge_control_end_threshold missing on BAT0"
echo "ok: applesmc-next $VERSION loaded; charge limit is $(cat /sys/class/power_supply/BAT0/charge_control_end_threshold)%"
exit 0
