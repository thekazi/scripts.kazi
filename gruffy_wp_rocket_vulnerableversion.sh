#!/usr/bin/env bash
# wp-rocket-audit.sh - READ-ONLY. Lists apps running WP Rocket 3.15 - 3.24.1.
# Usage:
#   sudo ./wp-rocket-audit.sh                    # one row per app, URLs joined by |
#   PER_URL=1 sudo -E ./wp-rocket-audit.sh       # one row per URL
#   SHOW_ALL=1 sudo -E ./wp-rocket-audit.sh      # include unaffected versions

APPS_ROOT="/home/master/applications"
MIN_VER="3.15"; MAX_VER="3.24.1"
SHOW_ALL="${SHOW_ALL:-0}"; PER_URL="${PER_URL:-0}"

ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
ver_le() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }

# Prints one domain per line from every server_name directive (multi-line safe)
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

echo "url,app,wp_rocket_version,plugin_status,affected_version,lazyload_css_bg,self_host_fonts"

for appdir in "$APPS_ROOT"/*/; do
  appdir="${appdir%/}"; app="$(basename "$appdir")"; webroot="$appdir/public_html"
  [ -d "$webroot" ] || continue

  line="$(cd "$webroot" && sudo -u "$app" wp plugin list --fields=name,version,status \
          --format=csv --skip-plugins --skip-themes 2>/dev/null | grep -E '^wp-rocket,')" || continue
  [ -n "$line" ] || continue

  version="$(echo "$line" | cut -d, -f2)"; status="$(echo "$line" | cut -d, -f3)"

  if ver_ge "$version" "$MIN_VER" && ver_le "$version" "$MAX_VER"; then affected=YES
  else affected=NO; [ "$SHOW_ALL" = 1 ] || continue; fi

  settings="$(cd "$webroot" && sudo -u "$app" wp option get wp_rocket_settings \
              --format=json --skip-plugins --skip-themes 2>/dev/null)"
  if [ -n "$settings" ]; then
    echo "$settings" | grep -Eq '"lazyload_css_bg_img":(1|"1"|true)' && lazy=enabled || lazy=disabled
    echo "$settings" | grep -Eq '"host_fonts_locally":(1|"1"|true)'  && fonts=enabled || fonts=disabled
  else
    lazy="unknown"; fonts="unknown"
  fi

  if [ "$PER_URL" = 1 ]; then
    get_urls "$appdir" | while read -r u; do
      echo "$u,$app,$version,$status,$affected,$lazy,$fonts"
    done
  else
    echo "\"$(get_urls "$appdir" | paste -sd'|' -)\",$app,$version,$status,$affected,$lazy,$fonts"
  fi
done
