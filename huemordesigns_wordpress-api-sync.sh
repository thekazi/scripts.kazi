#!/usr/bin/env bash
# Remove malicious wordpress-api-sync plugin from all WordPress apps on a Cloudways server.
# Safe scope: only deletes wp-content/plugins/wordpress-api-sync (nothing else).
#
# Usage (as master on the server):
#   bash remove-wordpress-api-sync.sh
#   bash remove-wordpress-api-sync.sh --dry-run
#
# Notes:
# - Path is /home/master/applications/<app>/public_html (not .../application/...).
# - Do NOT run redis-cli FLUSHALL/FLUSHDB on shared servers — that wipes Redis for every app.
# - Prefer: wp cache flush (and wp redis flush if the command exists).

set -euo pipefail

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
fi

APPS_ROOT="/home/master/applications"
PLUGIN_SLUG="wordpress-api-sync"
PLUGIN_REL="wp-content/plugins/${PLUGIN_SLUG}"

is_wordpress() {
  local docroot="$1"
  [[ -f "${docroot}/wp-config.php" ]] || return 1
  [[ -d "${docroot}/wp-content" ]] || return 1
  [[ -f "${docroot}/wp-includes/version.php" ]] || return 1
  return 0
}

run_wp() {
  local docroot="$1"
  shift
  if command -v wp >/dev/null 2>&1; then
    wp --path="${docroot}" "$@"
  else
    return 127
  fi
}

flush_app_cache() {
  local docroot="$1"
  local app="$2"

  echo "  [cache] wp cache flush (${app})"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    return 0
  fi

  # App-scoped WordPress object/cache flush
  run_wp "${docroot}" cache flush || echo "  [warn] wp cache flush failed for ${app}"

  # Object Cache Pro / redis helper if present (still app-scoped when available)
  if run_wp "${docroot}" help redis >/dev/null 2>&1; then
    run_wp "${docroot}" redis flush || echo "  [warn] wp redis flush failed for ${app}"
  fi

  # Intentionally NOT running:
  #   redis-cli FLUSHALL
  #   redis-cli FLUSHDB
  # Those affect the whole Redis instance / selected DB globally and can break
  # every other application on the same Cloudways server.
}

removed=0
skipped=0
missing=0
failed=0

shopt -s nullglob
for docroot in "${APPS_ROOT}"/*/public_html; do
  app="$(basename "$(dirname "${docroot}")")"
  plugin_dir="${docroot}/${PLUGIN_REL}"

  if ! is_wordpress "${docroot}"; then
    echo "[skip] ${app}: not WordPress"
    skipped=$((skipped + 1))
    continue
  fi

  if [[ ! -e "${plugin_dir}" ]]; then
    echo "[ok]   ${app}: ${PLUGIN_SLUG} not present"
    missing=$((missing + 1))
    continue
  fi

  echo "[hit]  ${app}: removing ${plugin_dir}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "  [dry-run] would remove plugin + flush cache"
    removed=$((removed + 1))
    continue
  fi

  # Best-effort deactivate first (may fail if plugin is hidden/broken — fine)
  run_wp "${docroot}" plugin deactivate "${PLUGIN_SLUG}" --quiet 2>/dev/null || true

  # Prefer WP-CLI delete; fall back to filesystem remove (malware may break CLI delete)
  if run_wp "${docroot}" plugin delete "${PLUGIN_SLUG}" --quiet 2>/dev/null; then
    echo "  [ok] removed via wp plugin delete"
  else
    rm -rf -- "${plugin_dir}"
    if [[ -e "${plugin_dir}" ]]; then
      echo "  [fail] could not remove ${plugin_dir} (permissions?)"
      failed=$((failed + 1))
      continue
    fi
    echo "  [ok] removed via rm -rf"
  fi

  # If still referenced in active_plugins, strip that entry only
  run_wp "${docroot}" eval '
    $slug = "wordpress-api-sync/wordpress-api-sync.php";
    $active = get_option("active_plugins", array());
    if (!is_array($active)) { return; }
    $new = array_values(array_filter($active, function ($p) use ($slug) {
      return $p !== $slug;
    }));
    if ($new !== $active) {
      update_option("active_plugins", $new);
      echo "stripped active_plugins entry\n";
    }
  ' 2>/dev/null || true

  flush_app_cache "${docroot}" "${app}"
  removed=$((removed + 1))
done

echo
echo "Done. removed/hits=${removed} already_absent=${missing} non_wp=${skipped} failed=${failed} dry_run=${DRY_RUN}"
echo "Reminder: rotate the master SSH password on this server if not already done."
