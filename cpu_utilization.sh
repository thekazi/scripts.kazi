#!/usr/bin/env bash
#
# cw-server-load-diag.sh
#
# Generic Cloudways load / noisy-neighbor diagnostic for Joomla / WordPress stacks.
#
# Expects:
#   Apps:  /home/master/applications/<app>/public_html
#   Conf:  /home/master/applications/<app>/conf/server.nginx  (fallback: server.apache)
#   Logs:  /home/master/applications/<app>/logs/
#            nginx-app.status.log
#            php-app.access.log
#            php-app.slow.log
#            backend_*.access.log / error.log  (custom numbering OK)
#
# Usage:
#   bash cw-server-load-diag.sh                 # all apps + auto-focus heaviest PHP pools
#   bash cw-server-load-diag.sh xgcjspvews      # single app folder
#   TOP_N=20 LOG_LINES=5000 bash cw-server-load-diag.sh
#
# Safe: read-only diagnostics only (no restarts, no config writes).
# DB access: passwordless CLI only (sudo mysql / socket). Never reads or uses app DB passwords.

set -u

APPS_ROOT="${APPS_ROOT:-/home/master/applications}"
TOP_N="${TOP_N:-20}"
LOG_LINES="${LOG_LINES:-8000}"   # analyze last N lines of status log (fast on huge logs)
SLOW_LINES="${SLOW_LINES:-80}"
PROC_MIN_SEC="${PROC_MIN_SEC:-2}" # only show DB queries running >= N seconds
ONLY_APP="${1:-}"

hr() { printf '\n%s\n' "================================================================"; }
h2() { printf '\n--- %s ---\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

# Passwordless MySQL/MariaDB CLI only (unix_socket / sudo).
# Never reads wp-config/configuration.php, never uses -p / MYSQL_PWD / .my.cnf parsing.
MYSQL_CLI_BIN=""
MYSQL_CLI_PREFIX=()

detect_mysql_cli() {
  MYSQL_CLI_BIN=""
  MYSQL_CLI_PREFIX=()
  # Prefer non-interactive sudo socket as root (Cloudways-friendly)
  if have sudo && have mysql && sudo -n mysql --connect-timeout=2 -e "SELECT 1" </dev/null >/dev/null 2>&1; then
    MYSQL_CLI_BIN="mysql"
    MYSQL_CLI_PREFIX=(sudo -n)
    return 0
  fi
  if have sudo && have mariadb && sudo -n mariadb --connect-timeout=2 -e "SELECT 1" </dev/null >/dev/null 2>&1; then
    MYSQL_CLI_BIN="mariadb"
    MYSQL_CLI_PREFIX=(sudo -n)
    return 0
  fi
  # Already root / peer auth without password prompt
  if have mysql && mysql --connect-timeout=2 -e "SELECT 1" </dev/null >/dev/null 2>&1; then
    MYSQL_CLI_BIN="mysql"
    MYSQL_CLI_PREFIX=()
    return 0
  fi
  if have mariadb && mariadb --connect-timeout=2 -e "SELECT 1" </dev/null >/dev/null 2>&1; then
    MYSQL_CLI_BIN="mariadb"
    MYSQL_CLI_PREFIX=()
    return 0
  fi
  return 1
}

mysql_cli() {
  if [[ -z "$MYSQL_CLI_BIN" ]]; then
    detect_mysql_cli || return 127
  fi
  "${MYSQL_CLI_PREFIX[@]}" "$MYSQL_CLI_BIN" "$@"
}

section_header() {
  hr
  echo "Cloudways server load diagnostic"
  echo "Host: $(hostname 2>/dev/null || echo unknown)"
  echo "Time: $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null || date)"
  echo "Apps root: $APPS_ROOT"
  hr
}

###############################################################################
# 1) Baseline
###############################################################################
baseline() {
  h2 "1) Baseline"
  uptime 2>/dev/null || true
  echo
  free -h 2>/dev/null || true
  echo
  df -h 2>/dev/null | awk 'NR==1 || /\/$|\/mnt\/data|\/mnt\/db|\/home/'
  echo
  if have nproc; then
    echo "CPU cores: $(nproc)"
  elif have lscpu; then
    lscpu 2>/dev/null | awk -F: '/^CPU\(s\)/ {gsub(/ /,"",$2); print "CPU cores:" $2}'
  fi
  echo
  if have vmstat; then
    echo "vmstat 1 3:"
    vmstat 1 3 2>/dev/null || true
  fi
}

###############################################################################
# 2) Top processes + PHP-FPM pools
###############################################################################
top_processes() {
  h2 "2) Top CPU processes"
  ps aux --sort=-%cpu 2>/dev/null | head -n 25 || true

  h2 "2b) PHP-FPM workers by pool"
  ps -eo args= 2>/dev/null \
    | grep -F 'php-fpm: pool' \
    | grep -v grep \
    | sed 's/.*pool //' \
    | sort \
    | uniq -c \
    | sort -rn \
    || echo "(no php-fpm pool workers found)"
}

###############################################################################
# Helpers: apps / domains / logs / DB
###############################################################################
list_apps() {
  local d
  if [[ ! -d "$APPS_ROOT" ]]; then
    echo "ERROR: apps root not found: $APPS_ROOT" >&2
    return 1
  fi
  for d in "$APPS_ROOT"/*/; do
    [[ -d "$d" ]] || continue
    local folder
    folder="$(basename "$d")"
    case "$folder" in
      .*|*.backup*|backups) continue ;;
    esac
    [[ -d "${d}public_html" || -d "${d}conf" || -d "${d}logs" ]] || continue
    if [[ -n "$ONLY_APP" && "$folder" != "$ONLY_APP" ]]; then
      continue
    fi
    printf '%s\n' "$folder"
  done
}

get_domains() {
  local app="$1"
  local nginx conf
  nginx="$APPS_ROOT/$app/conf/server.nginx"
  conf="$APPS_ROOT/$app/conf/server.apache"

  if [[ -r "$nginx" ]]; then
    # server_name a b c;
    grep -E 'server_name' "$nginx" 2>/dev/null \
      | sed -E 's/.*server_name[[:space:]]+//; s/;.*//; s/#.*//' \
      | tr ' ' '\n' \
      | sed '/^$/d' \
      | grep -vE 'cloudwaysapps\.com|^_$' \
      | sort -u
  elif [[ -r "$conf" ]]; then
    awk '/ServerName|ServerAlias/ {
      for (i=2;i<=NF;i++) {
        gsub(/;/,"",$i)
        if ($i !~ /cloudwaysapps\.com/ && $i != "_") print $i
      }
    }' "$conf" 2>/dev/null | sort -u
  fi
}

pick_primary_domain() {
  local app="$1"
  local domains
  domains="$(get_domains "$app")"
  if [[ -z "$domains" ]]; then
    echo "(no custom domain found)"
    return
  fi
  # prefer non-www first custom domain
  echo "$domains" | grep -vE '^www\.' | head -n 1 \
    || echo "$domains" | head -n 1
}

find_log() {
  # find_log <app> <basename-prefix>
  # e.g. find_log app nginx-app.status.log
  local app="$1" name="$2"
  local logdir="$APPS_ROOT/$app/logs"
  if [[ -f "$logdir/$name" ]]; then
    echo "$logdir/$name"
    return
  fi
  # fallback: first match for prefix (handles odd naming)
  ls -1 "$logdir"/"$name"* 2>/dev/null | head -n 1 || true
}

###############################################################################
# 3) App inventory
###############################################################################
app_inventory() {
  h2 "3) Application inventory"
  printf '%-16s %-40s %s\n' "APP" "PRIMARY_DOMAIN" "OTHER_DOMAINS"
  printf '%.0s-' {1..90}; printf '\n'
  local app domains primary others
  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    primary="$(pick_primary_domain "$app")"
    domains="$(get_domains "$app" | tr '\n' ' ')"
    others="$(echo "$domains" | sed "s/$primary//" | xargs echo 2>/dev/null || true)"
    printf '%-16s %-40s %s\n' "$app" "$primary" "${others:-(none)}"
  done < <(list_apps)
}

###############################################################################
# 4) Per-app traffic analysis
###############################################################################
analyze_log_file() {
  local logfile="$1"
  [[ -f "$logfile" ]] || { echo "(missing: $logfile)"; return; }

  # Stream last N lines in-process (no temp files)
  local sample
  sample="$(tail -n "$LOG_LINES" "$logfile" 2>/dev/null || true)"
  [[ -n "$sample" ]] || { echo "(empty/unreadable: $logfile)"; return; }

  echo "Log: $logfile (last ~$LOG_LINES lines, in-memory)"
  echo "Sample window (first/last timestamps in sample):"
  printf '%s\n' "$sample" | awk '{print $4}' | head -n 1
  printf '%s\n' "$sample" | awk '{print $4}' | tail -n 1
  echo

  echo "Status codes:"
  printf '%s\n' "$sample" | awk '{print $9}' | sort | uniq -c | sort -rn | head -n 10
  echo

  echo "Top $TOP_N URIs:"
  printf '%s\n' "$sample" | awk '{print $7}' | sort | uniq -c | sort -rn | head -n "$TOP_N"
  echo

  echo "Top $TOP_N client IPs:"
  printf '%s\n' "$sample" | awk '{print $1}' | sort | uniq -c | sort -rn | head -n "$TOP_N"
  echo

  echo "Top $TOP_N User-Agents (bots / clients):"
  printf '%s\n' "$sample" | awk -F'"' '{print $6}' | sort | uniq -c | sort -rn | head -n "$TOP_N"
  echo

  echo "Deep pagination (start= with 4+ digits):"
  local deep
  deep="$(printf '%s\n' "$sample" | grep -cE 'start=[0-9]{4,}' 2>/dev/null || echo 0)"
  echo "  count: $deep"
  if [[ "${deep:-0}" -gt 0 ]]; then
    echo "  top paths with deep start=:"
    printf '%s\n' "$sample" | grep -aE 'start=[0-9]{4,}' \
      | grep -oE '"GET /[^?" ]+' \
      | sed 's/"GET //' \
      | sort | uniq -c | sort -rn | head -n 15
    echo "  sample lines:"
    printf '%s\n' "$sample" | grep -aE 'start=[0-9]{4,}' | tail -n 5
  fi
  echo

  echo "RSS / feed-like URLs:"
  local feeds
  feeds="$(printf '%s\n' "$sample" | grep -cE '/component/obrss/|/rss-news/|format=feed|/feed/?|/\?feed=' 2>/dev/null || echo 0)"
  echo "  count: $feeds"
  if [[ "${feeds:-0}" -gt 0 ]]; then
    printf '%s\n' "$sample" | grep -aE '/component/obrss/|/rss-news/|format=feed|/feed/?|/\?feed=' \
      | grep -oE '"GET [^ ]+' \
      | sed 's/"GET //' \
      | sed 's/[?&]start=[0-9]\+/?start=N/g' \
      | sort | uniq -c | sort -rn | head -n 15
  fi
}

analyze_app_traffic() {
  local app="$1"
  local status_log slow_log
  h2 "4) Traffic analysis — app=$app  domain=$(pick_primary_domain "$app")"

  status_log="$(find_log "$app" "nginx-app.status.log")"
  if [[ -n "$status_log" ]]; then
    analyze_log_file "$status_log"
  else
    echo "(no nginx-app.status.log found under $APPS_ROOT/$app/logs)"
  fi

  slow_log="$(find_log "$app" "php-app.slow.log")"
  if [[ -n "$slow_log" && -f "$slow_log" ]]; then
    echo
    echo "PHP slow log tail ($slow_log):"
    tail -n "$SLOW_LINES" "$slow_log" 2>/dev/null || true
  fi
}

###############################################################################
# 5) Database processlist (server-wide, passwordless CLI only)
###############################################################################
analyze_db() {
  h2 "5) Database (passwordless mysql/mariadb CLI — no app credentials)"

  if ! mysql_cli -e "SELECT 1" >/dev/null 2>&1; then
    echo "(cannot connect via passwordless mysql/mariadb CLI)"
    echo "  Need root/socket access, e.g.: sudo mysql   or   mysql as root"
    echo "  This script never reads wp-config/configuration.php and never uses -p."
    if have mysqladmin; then
      echo
      echo "Fallback: mysqladmin processlist (if permitted):"
      sudo -n mysqladmin processlist 2>/dev/null \
        || mysqladmin processlist 2>/dev/null \
        || echo "(mysqladmin also unavailable)"
    fi
    return
  fi

  echo "Connected via passwordless CLI (socket/sudo)."
  echo
  echo "Threads / slow counters:"
  mysql_cli -N -e \
    "SHOW GLOBAL STATUS WHERE Variable_name IN ('Threads_running','Threads_connected','Slow_queries','Questions');" \
    2>/dev/null || true

  echo
  echo "Queries running >= ${PROC_MIN_SEC}s (trimmed):"
  mysql_cli -e "
SELECT Id, User, db, Time, State,
       LEFT(REPLACE(REPLACE(IFNULL(Info,''),'\n',' '),'  ',' '), 180) AS Query
FROM information_schema.PROCESSLIST
WHERE Command = 'Query'
  AND Info IS NOT NULL
  AND Info NOT LIKE 'SHOW%'
  AND Info NOT LIKE 'SELECT Id, User%'
  AND Time >= ${PROC_MIN_SEC}
ORDER BY Time DESC;" 2>/dev/null || true

  echo
  echo "SQL_CALC_FOUND_ROWS / deep LIMIT offsets currently running:"
  mysql_cli -N -e '
SELECT CONCAT("id=",Id," user=",User," db=",IFNULL(db,"")," time=",Time,"s state=",IFNULL(State,"")," :: ", LEFT(Info,160))
FROM information_schema.PROCESSLIST
WHERE Info LIKE "%SQL_CALC_FOUND_ROWS%"
   OR Info REGEXP "LIMIT[[:space:]]+[0-9]{4,}[[:space:]]*,";' 2>/dev/null || true

  echo
  echo "Active DB users (query/sleep counts):"
  mysql_cli -e "
SELECT User, db, Command, COUNT(*) AS threads
FROM information_schema.PROCESSLIST
GROUP BY User, db, Command
ORDER BY threads DESC;" 2>/dev/null || true
}

###############################################################################
# 6) Focus: heaviest PHP pools (or only requested app)
###############################################################################
focus_apps() {
  local apps=()
  if [[ -n "$ONLY_APP" ]]; then
    apps=("$ONLY_APP")
  else
    # prefer pools with most workers
    local pools
    pools="$(ps -eo args= 2>/dev/null \
      | grep -F 'php-fpm: pool' \
      | grep -v grep \
      | sed 's/.*pool //' \
      | sort | uniq -c | sort -rn | awk '{print $2}')"
    local p
    for p in $pools; do
      if [[ -d "$APPS_ROOT/$p" ]]; then
        apps+=("$p")
      fi
    done
    # if nothing matched pools, fall back to all apps
    if [[ ${#apps[@]} -eq 0 ]]; then
      while IFS= read -r a; do
        [[ -n "$a" ]] && apps+=("$a")
      done < <(list_apps)
    fi
  fi

  # unique
  local seen="" a
  for a in "${apps[@]}"; do
    case " $seen " in
      *" $a "*) continue ;;
    esac
    seen="$seen $a"
    analyze_app_traffic "$a"
  done
}

###############################################################################
# Main
###############################################################################
section_header
baseline
top_processes
app_inventory
focus_apps
analyze_db

hr
echo "Done."
echo "Tips:"
echo "  - Re-run focused:  bash $0 <app_folder>"
echo "  - More log depth:  LOG_LINES=20000 TOP_N=30 bash $0"
echo "  - If deep start=/feed bots dominate: block UA + \\\$arg_start >= 1000 in nginx"
hr
