#!/usr/bin/env bash
set -euo pipefail

VHOST_FILE="$1"   # e.g. dhis2.moh.gov.zm.conf
INCLUDE_LINE='include /etc/nginx/locations/*.conf;'

VHOST_PATH="/etc/nginx/sites-available/${VHOST_FILE}"
if [[ ! -f "$VHOST_PATH" ]]; then
  echo "[ERR] vhost not found: $VHOST_PATH" >&2
  exit 1
fi

# Idempotent: if include already present, exit
if grep -qE 'include\s+/etc/nginx/locations/\*\.conf;' "$VHOST_PATH"; then
  echo "[OK] Include already present in $VHOST_PATH"
  exit 0
fi

# Insert include line inside the first server { } block
# (common pattern: inject after the first 'server {' line)
tmp="$(mktemp)"
awk -v inc="$INCLUDE_LINE" '
  BEGIN{done=0}
  {
    print $0
    if (!done && $0 ~ /^[[:space:]]*server[[:space:]]*\{[[:space:]]*$/) {
      print "  " inc
      done=1
    }
  }
' "$VHOST_PATH" > "$tmp"

mv "$tmp" "$VHOST_PATH"
echo "[OK] Injected include into $VHOST_PATH"
