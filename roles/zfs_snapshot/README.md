# zfs_snapshot

Source side of the ZFS backup: daily snapshots, retention and the ZFS
delegation + SSH key used by the pull side (`roles/zfs_pull`).

Variables: [defaults/main.yml](defaults/main.yml)

## Snapshot jobs

Each job declares a dataset and how many `<prefix>YYYYMMDD` snapshots to keep:

```yaml
zfs_snapshot_jobs:
  - dataset: source/photos/family
    keep: 14
  - dataset: source/photos/raw
    keep: 14
zfs_snapshot_schedule: "*-*-* 13:45:00"
```

The timer runs before the backup appliance wakes at 14:00. `Persistent=true` catches a
missed run after a reboot. Retention skips snapshots that have any hold, so
the base held by the backup target is never pruned.

## Pull access

`zfsbackup` is a no-sudo account with `/bin/bash` and an SSH key restricted to
`from="192.168.27.7"` by default (the backup target's WireGuard address). The inventory
adds `192.168.2.*` temporarily for the initial LAN seed; narrow it back to the
WireGuard address afterwards. The key also forces
`/usr/local/sbin/zfs-backup-ssh-wrapper`, which accepts only `zfs list`,
`zfs get creation`, `zfs send` (full, `-I`, `-t`) on the configured datasets,
and `/usr/local/sbin/zfs-hold`; no shell is available. The role delegates
`send,hold,release` on each dataset:

```bash
zfs allow -u zfsbackup send,hold,release source/photos/family
```

No `sudo` is needed on the source; the backup target pulls with:

```bash
zfs send -I dataset@base dataset@latest | ssh ... zfs receive -s -F target
```

The `zfsbackup` user must be in `ssh_users` on the source host so `AllowUsers`
includes it. The role creates the user after `sshd` has written the config;
sshd accepts the name at login time.

## Stay-booted flag

The restricted key also accepts the exact command `stay-booted`: it returns
`0` when `/var/lib/zfs-backup/stay-booted` exists and `1` otherwise. No file
content is exposed and no other command is accepted.

```bash
# on the source
sudo touch /var/lib/zfs-backup/stay-booted   # stay on after the backup cycle
sudo rm -f /var/lib/zfs-backup/stay-booted   # resume normal poweroff
```

## Hold helper

`/usr/local/sbin/zfs-hold` is executed by `zfsbackup` over SSH after a
successful receive. It releases older `zfs-pull` holds on the dataset and holds
the newest snapshot. This keeps the incremental base alive even if the backup target is
off for a while.

## Deploy

```bash
ansible-playbook playbooks/<source>.yml --tags sshd,zfs_snapshot --ask-become-pass
```

The dataset must already exist (it does; `roles/zfs` creates it). The public
key comes from `vault_zfs_pull_ssh_public_key`.
