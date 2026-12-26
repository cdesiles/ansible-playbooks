#!/usr/bin/env bash
# Greps staged files against a personal denylist kept OUTSIDE the repo
# (committing the patterns themselves would be the leak).
# One extended regex per line; blank lines and #-comments ignored.
set -euo pipefail

denylist="${PRIVATE_PATTERNS_FILE:-$HOME/.config/ansible-playbooks/forbidden-patterns.txt}"

if [[ ! -f "$denylist" ]]; then
    echo "WARNING: $denylist not found - private pattern check skipped" >&2
    echo "Create it with one regex per line (email, hostnames, IPs, ...)" >&2
    exit 0
fi

status=0
while IFS= read -r pattern; do
    [[ -z "$pattern" || "$pattern" == \#* ]] && continue
    if matches=$(grep -HinE -- "$pattern" "$@" 2>/dev/null); then
        echo "Private pattern match: $pattern" >&2
        echo "$matches" >&2
        status=1
    fi
done < "$denylist"

exit $status
