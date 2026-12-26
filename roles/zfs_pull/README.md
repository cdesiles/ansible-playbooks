# zfs_pull

Target side of the ZFS backup: pull daily snapshots from the source host,
receive them into the local `backup` pool, hold the source base and keep target
retention.

Variables: [defaults/main.yml](defaults/main.yml)

## Prerequisites

The ZFS module and pool are **not** created by this role. They come from the
one-time bootstrap, because building OpenZFS against the UGREEN vendor kernel
is a manual step:

```bash
sudo ./scripts/ugreen-dh2300-zfs-bootstrap.sh
sudo ./scripts/ugreen-dh2300-zfs-bootstrap.sh --create-pool
```

That creates `backup/source/...`, the prepared kernel tree on
`backup/system/kernel-6.1.115`, and `/etc/modules-load.d/ugreen.conf`.

The role fails if the running kernel has no matching `zfs` module. It warns
when the pool is not imported yet; the sync imports it at run time because the
SATA disk appears ~25 s after `ug_sataio` powers the bay.

## SSH key

Generate a dedicated pair and store both halves in the vault:

```bash
# Debian 12 OpenSSH 9.2 has no ML-DSA: P-384 stopgap until both ends run 10.6+
# (then switch to: ssh-keygen -t mldsa44-ed25519 ...)
ssh-keygen -t ecdsa -b 384 -C zfs-pull -f /tmp/zfs_pull -N ''
ansible-vault encrypt_string --name vault_zfs_pull_ssh_private_key < /tmp/zfs_pull
ansible-vault encrypt_string --name vault_zfs_pull_ssh_public_key  < /tmp/zfs_pull.pub
```

The private key is deployed to `/root/.ssh/id_ecdsa_zfs_pull` (0600).
The public key is installed for the no-sudo `zfsbackup` user on the source host by
[roles/zfs_snapshot](../zfs_snapshot/README.md), restricted to
`from="192.168.27.7"` and forced to the `zfs-backup-ssh-wrapper` command
(only `zfs list/get/send` and the hold helper).

## Sync

`zfs-pull.service` is a oneshot started by the power cycle with
`systemctl start --wait`. For each `source -> target` mapping it:

1. imports the pool (bounded wait) and verifies it is healthy;
2. refuses to run if the newest source snapshot is older than
   `zfs_pull_max_snapshot_age_hours` (a broken source timer must not look
   like a successful backup);
3. resumes an interrupted receive via `receive_resume_token`, if any;
4. otherwise sends `zfs send -I` from the latest common snapshot, or a full
   send on the first run;
5. holds the newest source snapshot (`zfs-pull` tag) and releases older ones,
   so source retention cannot prune the incremental base;
6. prunes target snapshots beyond `zfs_pull_keep_target_snapshots`.

Receives use `zfs receive -u` so the source's `mountpoint` property
(`/mnt/source/...`) never auto-mounts on the target. After the receive the
script resets the local mountpoint to `/mnt/backup/<dataset>` and mounts it.

The source snapshots are created by [roles/zfs_snapshot](../zfs_snapshot/README.md)
at 13:45, before the 14:00 wake.

## No UPS

`zfs receive -s` is the important part: an AC cut during a receive leaves a
resume token, and the next run continues instead of re-sending the snapshot.
The source holds the last received snapshot; target retention never removes the
newest received base.

## Deploy

```bash
ansible-playbook playbooks/<appliance>.yml --ask-become-pass --ask-vault-pass
```

Deploy the source host first so the snapshots, delegation and authorized key exist:

```bash
ansible-playbook playbooks/<source>.yml --tags sshd,zfs_snapshot --ask-become-pass
```

For the initial full send, run it over the LAN if possible. The nightly sync
uses the source host's WireGuard address (`192.168.27.1`); for the seed, temporarily
deploy with the LAN address and a key that allows the LAN:

```bash
ansible-playbook playbooks/<appliance>.yml \
  -e zfs_pull_source_host=192.168.2.1 \
  --tags zfs_pull --ask-become-pass --ask-vault-pass
ssh <appliance> 'sudo systemctl start zfs-pull.service'
```

Then redeploy without `-e` to restore `192.168.27.1`. The source's
`zfs_backup_ssh_from` must include `192.168.2.*` during the seed; the inventory
does, with a note to narrow it afterwards.

The default `zfs_pull_sync_timeout` is 6 h; raise it for a very large first
send.

## ZFS version compatibility

The target uses Debian bookworm's OpenZFS **2.1.11**. A `zfs send` stream can
carry pool feature flags that the receiver must support. If the source pool is
newer (Arch's current ZFS may be 2.2/2.3), the first receive can fail with an
unsupported-feature error.

Check both sides before the first full send:

```bash
ssh <source> 'zfs --version; zpool upgrade -n source; zpool get all source | grep feature@'
zfs --version
zpool upgrade -n backup
```

If the source has features newer than 2.1.11, either:

- keep the source pool at a compatible feature set (do not `zpool upgrade` and
  avoid newer features), or
- build the matching OpenZFS on the appliance (bookworm-backports or source)
  against the UGREEN 6.1.115+ kernel, then recreate/upgrade the pool.

Do not run the first multi-hour send until this is checked.
