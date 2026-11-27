#!/usr/bin/env bash
#
# wp-rocket-audit.sh
# READ-ONLY audit of WP Rocket versions across Cloudways applications.
# Lists apps running WP Rocket 3.15 - 3.24.1 (inclusive).
#
# Only does:
#   - reads /home/master/applications/*/conf/server.nginx   (server_name lines)
#   - runs: sudo -u <appuser> wp plugin list ...            (read-only)
#   - runs: sudo -u <appuser> wp option get wp_rocket_settings (read-only, optional)
# Writes nothing to disk. Redirect stdout yourself if you want a file.
#
# Usage:
#   sudo ./wp-rocket-audit.sh              # affected apps only (CSV)
#   SHOW_ALL=1 sudo -E ./wp-rocket-audit.sh  # every app with WP Rocket, any version
#   CHECK_FEATURES=0 sudo -E ./wp-rocket-audit.sh  # skip the settings lookup

APPS_ROOT="/home/master/applications"
MIN_VER="3.15"
MAX_VER="3.24.1"
SHOW_ALL="${SHOW_ALL:-0}"
CHECK_FEATURES="${CHECK_FEATURES:-1}"

# true if $1 >= $2
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
# true if $1 <= $2
ver_le() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }

get_urls() {
  local conf="$1/conf/server.nginx"
  [ -r "$conf" ] || { echo "N/A"; return; }
  awk '/^[[:space:]]*server_name[[:space:]]/ {
         for (i = 2; i <= NF; i++) { gsub(/;/, "", $i); if ($i != "_" && $i != "") print $i }
       }' "$conf" | sort -u | paste -sd'|' -
}

echo "url,app,wp_rocket_version,plugin_status,affected_version,lazyload_css_bg,self_host_fonts"

for appdir in "$APPS_ROOT"/*/; do
  appdir="${appdir%/}"
  app="$(basename "$appdir")"
  webroot="$appdir/public_html"
  [ -d "$webroot" ] || continue

  # Skip --skip-plugins/--skip-themes removal: they stop plugin/theme code from
  # loading, which is safer on a possibly-compromised site and faster.
  line="$(cd "$webroot" && sudo -u "$app" wp plugin list \
            --fields=name,version,status --format=csv \
            --skip-plugins --skip-themes 2>/dev/null | grep -E '^wp-rocket,')" || continue
  [ -n "$line" ] || continue   # not WordPress, wp-cli error, or no WP Rocket

  version="$(echo "$line" | cut -d, -f2)"
  status="$(echo "$line"  | cut -d, -f3)"

  if ver_ge "$version" "$MIN_VER" && ver_le "$version" "$MAX_VER"; then
    affected="YES"
  else
    affected="NO"
    [ "$SHOW_ALL" = "1" ] || continue
  fi

  lazy="n/a"; fonts="n/a"
  if [ "$CHECK_FEATURES" = "1" ]; then
    settings="$(cd "$webroot" && sudo -u "$app" wp option get wp_rocket_settings \
                  --format=json --skip-plugins --skip-themes 2>/dev/null)"
    if [ -n "$settings" ]; then
      echo "$settings" | grep -Eq '"lazyload_css_bg_img":(1|"1"|true)' && lazy="enabled" || lazy="disabled"
      echo "$settings" | grep -Eq '"host_fonts_locally":(1|"1"|true)'  && fonts="enabled" || fonts="disabled"
    fi
  fi

  echo "\"$(get_urls "$appdir")\",$app,$version,$status,$affected,$lazy,$fonts"
done
