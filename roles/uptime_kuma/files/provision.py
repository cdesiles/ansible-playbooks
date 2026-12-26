#!/usr/bin/env python3
"""Apply the desired monitors and ntfy notification to Uptime Kuma's SQLite DB.

Idempotent: compares rows before writing and prints a JSON summary. Kuma keeps
monitors in memory, so the role restarts the service when this reports changes.
"""

import argparse
import json
import sqlite3
import sys

MONITOR_DEFAULTS = {
    "type": "http",
    "interval": 60,
    "retry_interval": 60,
    "resend_interval": 0,
    "maxretries": 0,
    "active": True,
    "ignore_tls": False,
    "upside_down": False,
    "expiry_notification": False,
    "accepted_statuscodes": ["200-299"],
    "method": "GET",
    "description": "",
}

MONITOR_FIELDS = [
    "name",
    "url",
    "type",
    "interval",
    "retry_interval",
    "resend_interval",
    "maxretries",
    "active",
    "ignore_tls",
    "upside_down",
    "expiry_notification",
    "accepted_statuscodes_json",
    "method",
    "description",
    "timeout",
]

BOOL_FIELDS = ("active", "ignore_tls", "upside_down", "expiry_notification")


def normalize_monitor(raw):
    monitor = dict(MONITOR_DEFAULTS)
    monitor.update(raw)

    if not monitor.get("name"):
        raise ValueError("monitor entry is missing 'name'")
    if not monitor.get("url"):
        raise ValueError("monitor %r is missing 'url'" % monitor["name"])

    statuscodes = monitor.pop("accepted_statuscodes")
    monitor["accepted_statuscodes_json"] = json.dumps(statuscodes, separators=(",", ":"))
    if "timeout" not in raw:
        monitor["timeout"] = round(float(monitor["interval"]) * 0.8, 1)
    else:
        monitor["timeout"] = float(monitor["timeout"])

    for field in BOOL_FIELDS:
        monitor[field] = bool(monitor[field])
    monitor["description"] = monitor.get("description") or ""
    return monitor


def current_monitor(row):
    result = {}
    for field in MONITOR_FIELDS:
        value = row[field]
        if field in BOOL_FIELDS:
            value = bool(value)
        elif field == "description":
            value = value or ""
        elif field == "timeout":
            value = float(value or 0)
        elif field == "accepted_statuscodes_json":
            try:
                value = json.dumps(json.loads(value), separators=(",", ":"))
            except (TypeError, ValueError):
                pass
        result[field] = value
    return result


def desired_ntfy_notification(raw):
    return {
        "type": "ntfy",
        "name": raw["name"],
        "active": True,
        "isDefault": True,
        "ntfyserverurl": raw["server"],
        "ntfytopic": raw["topic"],
        "ntfyPriority": int(raw["priority"]),
        "ntfyPriorityDown": int(raw["priority_down"]),
        "ntfyAuthenticationMethod": "accessToken",
        "ntfyaccesstoken": raw["token"],
        "ntfyusername": "",
        "ntfypassword": "",
        "ntfyIcon": "",
        "ntfyCall": "",
        "ntfyUseTemplate": False,
        "ntfyCustomTitle": "",
        "ntfyCustomMessage": "",
    }


def ensure_notification(conn, user_id, raw, summary):
    desired = desired_ntfy_notification(raw)
    row = conn.execute(
        "SELECT id, active, is_default, config FROM notification "
        "WHERE name = ? AND user_id = ? ORDER BY id LIMIT 1",
        (raw["name"], user_id),
    ).fetchone()

    if row is None:
        cursor = conn.execute(
            "INSERT INTO notification (name, active, user_id, is_default, config) "
            "VALUES (?, 1, ?, 1, ?)",
            (raw["name"], user_id, json.dumps(desired, separators=(",", ":"))),
        )
        summary["notification"] = "created"
        summary["changed"] = True
        return cursor.lastrowid

    current = {}
    if row["config"]:
        try:
            current = json.loads(row["config"])
        except ValueError:
            current = {}

    if current != desired or not row["active"] or not row["is_default"]:
        conn.execute(
            "UPDATE notification SET active = 1, is_default = 1, config = ? WHERE id = ?",
            (json.dumps(desired, separators=(",", ":")), row["id"]),
        )
        summary["notification"] = "updated"
        summary["changed"] = True
    else:
        summary["notification"] = "unchanged"
    return row["id"]


def ensure_link(conn, monitor_id, notification_id, summary):
    exists = conn.execute(
        "SELECT 1 FROM monitor_notification WHERE monitor_id = ? AND notification_id = ?",
        (monitor_id, notification_id),
    ).fetchone()
    if exists is None:
        conn.execute(
            "INSERT INTO monitor_notification (monitor_id, notification_id) VALUES (?, ?)",
            (monitor_id, notification_id),
        )
        summary["links_added"] += 1
        summary["changed"] = True


def apply(db_path, config):
    summary = {
        "changed": False,
        "created": [],
        "updated": [],
        "deleted": [],
        "links_added": 0,
        "notification": "disabled",
    }

    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON")
    conn.execute("PRAGMA busy_timeout = 10000")

    with conn:
        owner = conn.execute(
            "SELECT id FROM user WHERE active = 1 ORDER BY id LIMIT 1"
        ).fetchone()
        if owner is None:
            raise RuntimeError("no active Uptime Kuma user found")

        user_id = owner["id"]
        desired_monitors = [normalize_monitor(m) for m in config.get("monitors", [])]
        desired_names = {m["name"] for m in desired_monitors}
        if len(desired_names) != len(desired_monitors):
            raise ValueError("duplicate monitor names in desired state")

        existing_rows = conn.execute(
            "SELECT * FROM monitor WHERE user_id = ? ORDER BY id", (user_id,)
        ).fetchall()
        existing_by_name = {row["name"]: row for row in existing_rows}

        for monitor in desired_monitors:
            row = existing_by_name.get(monitor["name"])
            if row is None:
                cursor = conn.execute(
                    "INSERT INTO monitor ("
                    "name, active, user_id, interval, url, type, weight, "
                    "maxretries, ignore_tls, upside_down, maxredirects, "
                    "accepted_statuscodes_json, retry_interval, resend_interval, "
                    "method, expiry_notification, timeout, http_body_encoding, "
                    "description, kafka_producer_brokers, kafka_producer_sasl_options, "
                    "conditions, rabbitmq_nodes"
                    ") VALUES (?, ?, ?, ?, ?, ?, 2000, ?, ?, ?, 10, ?, ?, ?, ?, ?, ?, "
                    "'json', ?, '[]', '{\"mechanism\":\"None\"}', '[]', '[]')",
                    (
                        monitor["name"],
                        int(monitor["active"]),
                        user_id,
                        int(monitor["interval"]),
                        monitor["url"],
                        monitor["type"],
                        int(monitor["maxretries"]),
                        int(monitor["ignore_tls"]),
                        int(monitor["upside_down"]),
                        monitor["accepted_statuscodes_json"],
                        int(monitor["retry_interval"]),
                        int(monitor["resend_interval"]),
                        monitor["method"],
                        int(monitor["expiry_notification"]),
                        float(monitor["timeout"]),
                        monitor["description"],
                    ),
                )
                summary["created"].append(monitor["name"])
                summary["changed"] = True
                continue

            if current_monitor(row) != {f: monitor[f] for f in MONITOR_FIELDS}:
                conn.execute(
                    "UPDATE monitor SET active = ?, interval = ?, url = ?, type = ?, "
                    "maxretries = ?, ignore_tls = ?, upside_down = ?, "
                    "accepted_statuscodes_json = ?, retry_interval = ?, "
                    "resend_interval = ?, method = ?, expiry_notification = ?, "
                    "timeout = ?, description = ? WHERE id = ?",
                    (
                        int(monitor["active"]),
                        int(monitor["interval"]),
                        monitor["url"],
                        monitor["type"],
                        int(monitor["maxretries"]),
                        int(monitor["ignore_tls"]),
                        int(monitor["upside_down"]),
                        monitor["accepted_statuscodes_json"],
                        int(monitor["retry_interval"]),
                        int(monitor["resend_interval"]),
                        monitor["method"],
                        int(monitor["expiry_notification"]),
                        float(monitor["timeout"]),
                        monitor["description"],
                        row["id"],
                    ),
                )
                summary["updated"].append(monitor["name"])
                summary["changed"] = True

        if config.get("prune"):
            for row in existing_rows:
                if row["name"] not in desired_names:
                    conn.execute("DELETE FROM monitor WHERE id = ?", (row["id"],))
                    summary["deleted"].append(row["name"])
                    summary["changed"] = True

        notification = config.get("notification")
        if notification:
            notification_id = ensure_notification(conn, user_id, notification, summary)
            # Every monitor Kuma keeps (including any not declared above) gets the channel.
            monitor_ids = conn.execute(
                "SELECT id FROM monitor WHERE user_id = ?", (user_id,)
            ).fetchall()
            for row in monitor_ids:
                ensure_link(conn, row["id"], notification_id, summary)

    conn.close()
    return summary


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--db", required=True)
    parser.add_argument("--config", required=True)
    args = parser.parse_args()

    with open(args.config, encoding="utf-8") as handle:
        config = json.load(handle)

    print(json.dumps(apply(args.db, config), separators=(",", ":")))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001 - report cleanly to Ansible
        print("error: %s" % exc, file=sys.stderr)
        sys.exit(1)
