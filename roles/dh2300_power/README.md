# dh2300_power

Power-cycle and backup-cycle units for the UGREEN DH2300 offsite appliance.

Variables: [defaults/main.yml](defaults/main.yml)

## Hardware model

The RK3576 has no BIOS. An HC32F005 MCU owns the power button, the RTC wake,
the watchdog and the AC-restore policy.

| Interface | Value | Meaning |
| --- | --- | --- |
| `/proc/it86/startup` | `power on` | boot as soon as AC is applied |
| | `power off` | wait for the power button |
| `/sys/class/rtc/rtc0/wakealarm` | epoch seconds | one-shot RTC alarm |
| `/dev/rtc0` | `rtc-hym8563` | RTC; wakeup source |

`dh2300-poweron.service` re-asserts `power on` at boot. It is the AC-restore
path: an AC loss also cuts the MCU, so the RTC cannot fire and the MCU boots the
board when power returns.

The UGREEN hardware modules must be loaded for the SATA bay and fan to work.
The one-time ZFS bootstrap writes `/etc/modules-load.d/ugreen.conf`
(`ug_sataio`, `ug_fan`, ...). Without `ug_sataio` the 8 TB disk is invisible.

## Cycle

```
13:45 source host: daily ZFS snapshot (roles/zfs_snapshot)
14:00 appliance: RTC wake (or AC restore)
  -> dh2300-wakealarm.service        arms the next 14:00
  -> wg-quick@wg0
  -> zpool import backup (the disk appears ~25 s after ug_sataio)
  -> zfs-pull.service
       source snapshots older than 36 h? -> fail
       resume token? -> zfs send -t / zfs receive -s
       otherwise zfs send -I / zfs receive -s
       source hold, target retention
  -> SMART before/after
  -> re-arm tomorrow, poweroff
```

| Unit | Role |
| --- | --- |
| `dh2300-wakealarm.sh` | compute the next 14:00 (`--tomorrow` forces the next day) and write the alarm |
| `dh2300-wakealarm.service` | arm at boot |
| `dh2300-wakealarm.timer` | re-arm at 14:05 for a host left on |
| `system-shutdown/dh2300-wakealarm.sh` | arm tomorrow on every clean shutdown |
| `dh2300-poweron.service` | re-assert MCU `power on` at boot |
| `dh2300-backup.service` | boot-time cycle; enabled, never started by Ansible (`Type=exec`) |
| `dh2300-backup.timer` | `Persistent=true` 14:05 cycle for a host left on |
| `zfs-pull.service` | oneshot ZFS pull, started by the cycle with `systemctl start --wait` |

The 20 h last-success guard (`/var/lib/dh2300-power/last-success`) makes the
boot trigger and the 14:05 timer safe to race: a morning resume after
yesterday's run skips, a resume after a missed day runs the sync it missed.

The cycle service is `Type=exec`, not `oneshot`: a boot-bound oneshot would
hold `multi-user.target` for the whole sync. `exec` keeps exactly one instance
and no restart without that ordering.

## Failure policy

The host is unattended, so a failure must not loop and must not leave the box
powered on forever.

1. NTFY failure with the sync unit's exit status.
2. Uptime Kuma push `status=down` for an immediate alert.
3. Re-arm tomorrow's 14:00 **before** waiting, so debugging cannot lose the
   next wake.
4. Stay on for `dh2300_power_failure_grace_minutes` (default 30), then power
   off. `0` powers off immediately.
5. Next attempt is tomorrow's wake. No retry loop.

The ZFS sync uses `zfs receive -s`, so an interrupted receive leaves a resume
token; the next run resumes instead of re-sending the snapshot. The source
holds the newest received snapshot so the source's retention cannot prune the
incremental base.

Escape hatch during the grace window:

```bash
ssh <user>@<appliance>
# Cancels the pending poweroff and holds the host on. Stop the timer too if the
# failure happened off-schedule (AC restore), or it will retry at 14:05.
sudo systemctl stop dh2300-backup.service dh2300-backup.timer
```

If the RTC cannot be re-armed the host stays on and sends an urgent NTFY:
powering off without an alarm is unrecoverable without physical access. The
14:05 timer keeps a left-on host alive and re-arms it daily.

An unexpected script crash (the `ERR` trap) also re-arms tomorrow and sends an
urgent NTFY, but does **not** power off: an unknown state is not worth risking
the next wake.

## Remote stay-on flag

To keep the appliance powered on after a cycle for remote intervention, set
the flag on the backup source before it wakes:

```bash
ssh -t <source> 'sudo touch /var/lib/zfs-backup/stay-booted'
```

Every poweroff also waits `dh2300_power_shutdown_grace_seconds` (default 30)
after re-arming; stop `dh2300-backup.service` during that window to cancel the
poweroff.

Before every poweroff the cycle checks the flag over the restricted backup SSH
key (`stay-booted` wrapper command). When present it re-arms tomorrow's alarm
and leaves the host on instead of powering off, covering the successful,
recent-success-skip and failure paths. Remove the flag to restore normal
poweroff:

```bash
ssh -t <source> 'sudo rm -f /var/lib/zfs-backup/stay-booted'
```

Then power off the appliance manually (`sudo systemctl poweroff`) or leave it
for the next daily cycle. If the flag check itself fails over SSH, the cycle
logs a warning, sends an NTFY warning on success/skip, and follows the normal
poweroff or failure-grace policy. Example check from the appliance (replace
`wren` with its hostname):

```bash
ssh -t wren 'sudo journalctl -u dh2300-backup.service -n 40 --no-pager'
```

## Monitoring

- **NTFY** — cycle success/failure and SMART warnings. The sync unit's journal
  has the dataset-level error.
- **Uptime Kuma push** — create a Push monitor with a **25 h period** and a
  generous grace, and put its **bare** push URL (no `?status=…` query) in
  `dh2300_power_uptime_kuma_push_url` via the vault. The cycle pushes `up` on
  success/skip, `down` on failure.
- **SMART** — `smartctl -H -A /dev/sda` before and after the run. NTFY if the
  overall health is not `PASSED`, temperature > 55 °C, or any
  reallocated/pending sector. Pull-based monitoring is a poor fit for a host
  that is off 23 h/day; this is the reliable temperature path.

Optional graphs: deploy `node_exporter` and `disks` with
`smartctl_exporter_enabled: true`, bind both to `192.168.27.7`, open 9100/9633
from `192.168.27.1/32` in the host firewall, and scrape them from the source host
over WireGuard. Expect gaps.

## Prerequisites

On the appliance:

```bash
# One-time, outside Ansible: builds OpenZFS against the UGREEN 6.1.115+ kernel,
# creates the pool/datasets and installs the UGREEN modules-load config.
sudo ./scripts/ugreen-dh2300-zfs-bootstrap.sh
# After the file-vdev test:
sudo ./scripts/ugreen-dh2300-zfs-bootstrap.sh --create-pool
```

The ZFS pool is `backup` on the 8 TB disk; the prepared kernel build tree is on
`backup/system/kernel-6.1.115` for future DKMS rebuilds.

Vault: generate the dedicated ZFS SSH key pair and store both halves:

```bash
# Debian 12 OpenSSH 9.2 has no ML-DSA: P-384 stopgap until both ends run 10.6+
# (then switch to: ssh-keygen -t mldsa44-ed25519 ...)
ssh-keygen -t ecdsa -b 384 -C zfs-pull -f /tmp/zfs_pull -N ''
ansible-vault encrypt_string --name vault_zfs_pull_ssh_private_key < /tmp/zfs_pull
ansible-vault encrypt_string --name vault_zfs_pull_ssh_public_key  < /tmp/zfs_pull.pub
```

The private key is deployed by `roles/zfs_pull`; the public key is
installed for `zfsbackup` by `roles/zfs_snapshot` on the source host.

Deploy the source host first so the snapshots, delegation and SSH key exist:

```bash
ansible-playbook playbooks/<source>.yml --tags sshd,zfs_snapshot --ask-become-pass
```

Then deploy the appliance:

```bash
ansible-playbook playbooks/<appliance>.yml --ask-become-pass --ask-vault-pass
```

## Operator runbook

1. **Seed the first full send over the LAN** before shipping. The first
   `zfs send` copies the whole dataset and can take hours over the tunnel. You
   can run the sync manually while on the LAN, then let the daily pull take
   over:

   ```bash
   sudo systemctl start zfs-pull.service
   sudo journalctl -u zfs-pull.service -f
   ```

   If the full send exceeds `dh2300_power_sync_timeout` (6 h), raise it for the
   seed or run the sync service with a temporary override.

2. **Test the RTC soft-off**: arm the alarm a few minutes ahead, power off, and
   confirm `uptime -s` / `last reboot` show the wake. No button.

3. **Test the power-resume cycle**: with the host on, cut the breaker. On AC
   restore it must boot, import the pool, sync and power off.

4. **Test pool import after a cold boot**: the disk appears after `ug_sataio`;
   `wait_for_pool` in the cycle should import `backup` without intervention.

5. **Test the ZFS resume path**: interrupt a large receive (power cut or stop
   the service), then run again and confirm it resumes via
   `receive_resume_token` rather than starting over.

6. **Check ventilation**. Idle is ~51 °C; a long sync raises it. The
   electrical box needs a vent and a thermostat fan.

## Caveats

- The alarm is one-shot. A forced power-off between 14:00 and 14:05 runs no
  shutdown hook; the boot service re-arms on the next boot. The MCU `power on`
  mode covers AC restore.
- No UPS: `receive -s`, source holds and pool import retries are the mitigation.
- Daily power cycles stress the HDD.
- The ZFS module is built against the UGREEN `6.1.115+` vendor kernel. A kernel
  update requires rebuilding ZFS first; see the mainline-kernel project.
