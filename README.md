# mac-battery-charge-limit

Cap the battery charge on an Intel MacBook running Linux, so a laptop that sits
on its charger 24/7 (a home server, a build box, a desk machine that never
moves) doesn't keep its pack at 100% until it swells.

The MacBook's SMC already has a charge ceiling, the `BCLM` key: the SMC stops
charging at that percentage and runs the Mac from the adapter. macOS tools
such as AlDente use it on Intel Macs. On Linux you need a driver that can write
it, a way to re-apply it after an SMC reset, and ideally an alert for when it
stops holding. This repository has all three:

| Piece | What it does |
|---|---|
| `mac-battery-charge-limit.sh` | Writes the limit through whichever driver attribute exists, reads it back, and exits non-zero if it didn't stick |
| `systemd/mac-battery-charge-limit.service` | Runs the script at every boot. An SMC reset puts BCLM back to 100 |
| `install-applesmc-next.sh` | For pre-T2 Macs: builds [applesmc-next](https://github.com/c---/applesmc-next) with DKMS (plus the patch below) and swaps it in for the stock `applesmc`, which can't write SMC keys |
| `patches/applesmc-next-bfcl.patch` | Fixes applesmc-next on Macs without the `BFCL` SMC key, where it otherwise breaks node-exporter's battery metrics |
| `ansible/` | An Ansible role and playbook that does all of the above, idempotently, with read-back checks, and makes upower power off (not sleep) at critical battery |
| `prometheus/mac-batteries.rules.yml` | Alerts: charging past the cap, battery hot, running on battery, battery metrics missing |

Why 60%: lithium cells held at about 3.8 V per cell age slowest. 60% is close
to that, and still leaves enough charge to ride through a short power cut.

## Which driver your Mac needs

| Mac | Driver | Attribute the script writes |
|---|---|---|
| T2 Macs (2018-2020) on the [t2linux](https://t2linux.org) kernel modules | `applesmc-t2` (already installed for T2 support) | `/sys/bus/acpi/drivers/applesmc/APP0001:00/battery_charge_limit` |
| Pre-T2 Macs (2017 and earlier) on a stock kernel | [applesmc-next](https://github.com/c---/applesmc-next), via `install-applesmc-next.sh` | `/sys/class/power_supply/BAT0/charge_control_end_threshold` |

Tested on:

- **MacBookPro14,3** (15", 2017), Ubuntu 24.04, kernels 6.8.0-149 and 6.8.0-155,
  applesmc-next 0.1.6 plus the patch
- **MacBookPro16,1** (16", 2019, T2), Ubuntu 26.04, kernel 7.0.0-48, applesmc-t2 0.1

Other Intel MacBooks with an SMC should work the same way; reports welcome.

## Quick start, by hand

T2 Mac (t2linux modules already installed):

```bash
sudo install -m 0755 mac-battery-charge-limit.sh /usr/local/sbin/
sudo install -m 0644 systemd/mac-battery-charge-limit.service /etc/systemd/system/
echo CHARGE_LIMIT=60 | sudo tee /etc/default/mac-battery-charge-limit
sudo systemctl daemon-reload
sudo systemctl enable --now mac-battery-charge-limit
```

Pre-T2 Mac: install applesmc-next first, then do the same:

```bash
sudo apt install dkms git patch          # plus headers for your kernel(s)
./install-applesmc-next.sh --dry-run     # see what it would do
sudo ./install-applesmc-next.sh
```

`install-applesmc-next.sh` clones applesmc-next at a pinned commit, applies the
patch, registers it with DKMS as version `0.1.6.1`, and builds it for every
installed kernel that has headers (DKMS `AUTOINSTALL` covers later kernels).
Then it swaps the running `applesmc` and `sbs` modules for the new build,
stopping any fan daemon (`mac-fan-control`, `mbpfan`, `macfanctld`) for those
few seconds. The SMC runs its own fan curve meanwhile. A second run changes
nothing.

## Quick start, with Ansible

```bash
cd ansible
cp inventory.example.ini inventory.ini   # fill in your hosts and drivers
ansible-playbook -i inventory.ini site.yml --check   # dry run
ansible-playbook -i inventory.ini site.yml
```

Variables (`roles/mac_battery_charge_limit/defaults/main.yml`):

| Variable | Default | Meaning |
|---|---|---|
| `mac_battery_charge_limit` | `60` | The cap, 10-100 |
| `mac_battery_charge_limit_driver` | `applesmc_t2` | `applesmc_t2` or `applesmc_next` (pre-T2) |
| `mac_battery_critical_power_action` | `PowerOff` | upower's `CriticalPowerAction`, see below |
| `mac_battery_applesmc_next_commit` | tag 0.1.6 | applesmc-next commit to build |
| `mac_battery_applesmc_next_dkms_version` | `0.1.6.1` | DKMS version: the tag plus a patch revision. Bump the last digit when the patch changes; the role removes other versions first |

The role applies the limit immediately and asserts the SMC reads it back. It
also sets upower's critical-battery action, below.

### Critical battery: power off, don't sleep

When the adapter is gone long enough to drain the capped pack, upower acts at
`PercentageAction` (2%) with `CriticalPowerAction`, which defaults to
`HybridSleep` on Ubuntu. On a server that's wrong both ways: a Mac that sleeps
stays down until someone wakes it, and one whose sleep targets are masked
refuses the request and runs flat into a hard power-off. The role sets
`PowerOff` for a clean shutdown:

| upower | Where the role writes it |
|---|---|
| 1.91 (Ubuntu 26.04) | drop-in `/etc/UPower/UPower.conf.d/50-critical-power-action.conf` |
| 1.90.x (Ubuntu 24.04), no drop-in support | `CriticalPowerAction=` edited in `/etc/UPower/UPower.conf` (a conffile; apt keeps the edit) |

upower only acts if `upowerd` is running. Its unit is D-Bus activated and
ships disabled, so on a headless install nothing may start it. The role links
it into `multi-user.target.wants` (the unit's own `WantedBy=graphical.target`
isn't reached on a server that boots to `multi-user.target`) and starts it.
By hand: set `CriticalPowerAction=PowerOff` in the file above, then
`sudo ln -s /usr/lib/systemd/system/upower.service /etc/systemd/system/multi-user.target.wants/`
and `sudo systemctl restart upower`.

## Draining a full pack (once)

The SMC stops charging at the cap, but **it never discharges a pack that's
already above it**. A pack at 97% stays at 97% for months. Bring it down once:

1. Check the charge, as a share of full charge (what the SMC uses):
   ```bash
   cd /sys/class/power_supply/BAT0
   echo "$(( $(cat charge_now) * 100 / $(cat charge_full) ))% $(cat status)"
   ```
2. Unplug the adapter until it reaches the cap, then plug it back in.

For scale: a 15" 2017 under light server load drains about 30 points an hour
(about 17 W), and a 16" 2019 about 23 (about 21 W).

The kernel's own `capacity` attribute can disagree with that number: with
applesmc-next's `sbs`, it's charge as a share of the pack's *design* capacity,
so a worn pack at 90% of full can read 65.

## Verify

```bash
systemctl is-active mac-battery-charge-limit                      # active
cat /sys/class/power_supply/BAT0/charge_control_end_threshold      # pre-T2: 60
cat /sys/bus/acpi/drivers/applesmc/*/battery_charge_limit          # T2: 60
dkms status applesmc-next          # pre-T2: 0.1.6.1, installed, for each kernel
cat /etc/UPower/UPower.conf /etc/UPower/UPower.conf.d/*.conf 2>/dev/null \
  | grep ^CriticalPowerAction= | tail -n 1   # CriticalPowerAction=PowerOff (last match wins)
systemctl is-active upower                                         # active
```

At or near the cap the battery reports `Full` with 0 A and the Mac runs from
the adapter. To test the boot service, simulate an SMC reset: write 100 to the
attribute, run `systemctl restart mac-battery-charge-limit`, and read 60 again.

## The BFCL patch

Upstream applesmc-next always creates a second attribute,
`charge_control_full_threshold`, backed by the SMC key `BFCL` (the charge level
at which the charge LED shows full). Some Macs don't have that key: the
MacBookPro14,3 is one, and upstream issues
[#3](https://github.com/c---/applesmc-next/issues/3) and
[#18](https://github.com/c---/applesmc-next/issues/18) look like the same
thing on MacBook Airs. On those Macs every read of the file fails with EIO.

That breaks more than one file. node-exporter's `powersupplyclass` collector
fails as a whole on any read error, so the host loses **every**
`node_power_supply_*` metric (battery, adapter, charge), and any battery
alerting goes quiet. The patch creates the attribute only when the SMC has
`BFCL`. On Macs that do have the key it changes nothing.

`prometheus/mac-batteries.rules.yml` includes an alert for exactly this failure
(`MacPowerSupplyCollectorFailing`), since a broken collector otherwise looks
like a healthy, silent battery.

## Alerts

`prometheus/mac-batteries.rules.yml` (validated with `promtool check rules`):

- **MacBatteryChargeLimitNotHeld:** charging above 68% of full for 30 minutes.
  The cap was lost and not restored.
- **MacBatteryHot:** pack above 45 °C for 15 minutes.
- **MacOnBatteryPower:** adapter offline for 5 minutes. Expected while
  draining.
- **MacPowerSupplyCollectorFailing:** node-exporter can't read power supplies,
  so the alerts above can't fire.

The selectors match any host that reports `BAT0`/`ADP1`; narrow them to your
Macs if other laptops report batteries too.

## Undo

```bash
echo 100 | sudo tee <the attribute above>
sudo systemctl disable --now mac-battery-charge-limit
sudo rm /etc/systemd/system/mac-battery-charge-limit.service /usr/local/sbin/mac-battery-charge-limit.sh
# upower back to its default action and D-Bus activation:
sudo rm -f /etc/UPower/UPower.conf.d/50-critical-power-action.conf /etc/systemd/system/multi-user.target.wants/upower.service
sudo sed -i 's/^CriticalPowerAction=.*/CriticalPowerAction=HybridSleep/' /etc/UPower/UPower.conf   # Ubuntu 24.04 only
# pre-T2 only, then reboot to get the stock applesmc and sbs back:
sudo dkms remove applesmc-next/0.1.6.1 --all
```

## Related: running a MacBook without its battery

If the pack has already swollen and must come out: the 2013-2015 15" Retina
MacBook Pros run from the adapter alone, but the SMC then asserts PROCHOT and
pins the CPU at 800 MHz. Clearing BD PROCHOT (bit 0 of MSR `0x1FC`) at boot
fixes that. The 2016-2020 15"/16" models don't power on without a battery at
all, which is why this repository caps the charge instead.

## License

**GPL-2.0-only** (`LICENSE`), the same license as applesmc-next and the Linux
kernel's applesmc driver it derives from, which the patch modifies.

applesmc-next itself isn't vendored here. The installer and the Ansible role
fetch it from upstream at a pinned commit.

No warranty. This writes SMC keys and swaps kernel modules on a running
machine; read the scripts first.
