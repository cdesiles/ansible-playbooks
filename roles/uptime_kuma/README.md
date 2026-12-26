# uptime-kuma - Self-Hosted Monitoring Tool

Deploys [Uptime Kuma](https://uptime.kuma.pet/) - a self-hosted monitoring and status page application.

Variables: [defaults/main.yml](defaults/main.yml)

## Features

- Website monitoring (HTTP/HTTPS)
- TCP port monitoring
- Ping monitoring
- DNS monitoring
- Status pages
- Notifications (Email, Discord, Slack, ntfy, etc.)
- Multi-language support
- Dark mode

## Storage Requirements

**CRITICAL:** Uptime Kuma uses SQLite and requires local storage with POSIX file lock support.

- ✅ **Supported:** Local filesystem, Docker volumes
- ❌ **NOT Supported:** NFS, network filesystems (will cause database corruption)

## First-Time Setup

1. Access the web UI: `https://uptime.nas.local` (if nginx enabled) or `http://localhost:{{ uptime_kuma_port }}`
2. Create the admin account on first visit (the role needs an active user to own monitors).
3. If ntfy notifications are enabled, create a dedicated ntfy user + access token once (see [ntfy](../ntfy/README.md)); the role only deploys it as a notification channel, it does not manage ntfy users:

```bash
podman exec ntfy ntfy user add uptime-kuma
podman exec ntfy ntfy access uptime-kuma sys-alerts write-only
podman exec ntfy ntfy token add uptime-kuma   # put the tk_… in the vault
```

## Configuration as Code

Monitors and the ntfy notification channel are declared in the inventory and applied by `roles/uptime_kuma/files/provision.py` into `kuma.db` (then the service restarts if anything changed). The desired state lives in `defaults/main.yml`: `uptime_kuma_monitors`, `uptime_kuma_ntfy_*`, `uptime_kuma_prune_monitors`.

- Every monitor gets the ntfy notification attached; undeclared monitors are deleted only when `uptime_kuma_prune_monitors: true`.
- Status pages, tags and maintenance windows are not provisioned.
- The provisioning script writes directly to the SQLite DB and matches the Kuma 2.5.8 schema; upgrade Kuma deliberately and re-run the role.
- `provision.py` and `provision.json` live in the data dir and are excluded from backups.

## File Locations

- Data directory: `{{ uptime_kuma_data_dir }}`
- SQLite database: `{{ uptime_kuma_data_dir }}/kuma.db`

## Dependencies

- podman
- nginx (if `uptime_kuma_nginx_enabled: true`)

## Sources

- [Install Uptime Kuma using Docker](https://uptimekuma.org/install-uptime-kuma-docker/)
- [Uptime Kuma GitHub Wiki](https://github.com/louislam/uptime-kuma/wiki)
