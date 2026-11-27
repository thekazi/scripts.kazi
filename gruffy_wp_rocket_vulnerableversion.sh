#!/usr/bin/env bash
# wp-rocket-audit.sh - READ-ONLY
# Output: App Name, App URL, WP Rocket Version, Active Status (versions 3.15 - 3.24.1 only)
# Usage:
#   sudo ./wp-rocket-audit.sh > report.csv              # CSV for the client
#   sudo ./wp-rocket-audit.sh | column -t -s,           # aligned table on screen

APPS_ROOT="/home/master/applications"
MIN_VER="3.15"; MAX_VER="3.24.1"

ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
ver_le() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }

# One domain per line from every server_name directive (comments ignored)
get_urls() {
  local conf="$1/conf/server.nginx"
  [ -r "$conf" ] || { echo "N/A"; return; }
  awk '
    /^[[:space:]]*#/ { next }
    {
      line = $0
      if (!in_sn) {
        if (line !~ /^[[:space:]]*server_name[[:space:]]/) next
        sub(/^[[:space:]]*server_name[[:space:]]+/, "", line)
        in_sn = 1
      }
      if (index(line, ";")) { line = substr(line, 1, index(line, ";") - 1); in_sn = 0 }
      n = split(line, a, /[[:space:]]+/)
      for (i = 1; i <= n; i++)
        if (a[i] != "" && a[i] != "_" && a[i] !~ /^#/) print a[i]
    }' "$conf" | sort -u
}

echo "App Name,App URL,WP Rocket Version,Active Status"

for appdir in "$APPS_ROOT"/*/; do
  appdir="${appdir%/}"; app="$(basename "$appdir")"; webroot="$appdir/public_html"
  [ -d "$webroot" ] || continue

  out="$(cd "$webroot" && sudo -u "$app" wp plugin list --fields=name,version,status \
         --format=csv --skip-plugins --skip-themes 2>/dev/null)"
  if [ $? -ne 0 ]; then
    echo "WARN: wp-cli failed for $app (not WordPress, or WP error)" >&2
    continue
  fi

  line="$(echo "$out" | grep -E '^wp-rocket,')"
  [ -n "$line" ] || continue

  version="$(echo "$line" | cut -d, -f2)"
  status="$(echo "$line" | cut -d, -f3)"

  if ver_ge "$version" "$MIN_VER" && ver_le "$version" "$MAX_VER"; then
    get_urls "$appdir" | while read -r u; do
      echo "$app,$u,$version,$status"
    done
  fi
done
