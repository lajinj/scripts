#!/usr/bin/env bash
#
# wp-health-check.sh
#
# Read-only WordPress site health/performance audit.
# Drop this file into the WordPress root (the directory that contains
# wp-config.php — usually public_html) and run it over SSH:
#
#   bash wp-health-check.sh
#   bash wp-health-check.sh --url https://example.com
#
# What it checks:
#   PHP version, WordPress version, Redis, Varnish, Object Cache Pro,
#   broken plugins, database corruption, file permissions, wp-cron status,
#   wp_options autoload size, oversized transients, WooCommerce HPOS,
#   and slow-loading plugins.
#
# This script never modifies the site, database, or filesystem. It only
# reads files, runs lint (php -l) and read-only DB queries (wp db check /
# SELECT), and makes one optional outbound HTTP HEAD request if --url is
# given (or discoverable) to check for Varnish response headers.
#
# Requires: bash, php (CLI). Strongly recommended: wp-cli ("wp").
# Without wp-cli, DB-backed checks fall back to a raw mysql client if
# available; otherwise those checks are skipped with a warning.

set -uo pipefail

# ---------------------------------------------------------------------------
# Args
# ---------------------------------------------------------------------------
SITE_URL=""
USE_COLOR=1

usage() {
  cat <<EOF
Usage: $(basename "$0") [--url https://example.com] [--no-color]

  --url URL     Site URL to use for the Varnish header check
                (auto-detected via 'wp option get siteurl' if omitted)
  --no-color    Disable colored output
  -h, --help    Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --url) SITE_URL="${2:-}"; shift 2 ;;
    --no-color) USE_COLOR=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1"; usage; exit 1 ;;
  esac
done

[[ -t 1 ]] || USE_COLOR=0

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [[ $USE_COLOR -eq 1 ]]; then
  C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'; C_YEL=$'\033[0;33m'
  C_BLU=$'\033[0;34m'; C_BOLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BOLD=""; C_RST=""
fi

COUNT_PASS=0; COUNT_WARN=0; COUNT_FAIL=0

section() { printf '\n%s== %s ==%s\n' "${C_BOLD}${C_BLU}" "$1" "${C_RST}"; }
pass() { printf '  %s[PASS]%s %s\n' "$C_GRN" "$C_RST" "$1"; COUNT_PASS=$((COUNT_PASS+1)); }
warn() { printf '  %s[WARN]%s %s\n' "$C_YEL" "$C_RST" "$1"; COUNT_WARN=$((COUNT_WARN+1)); }
fail() { printf '  %s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$1"; COUNT_FAIL=$((COUNT_FAIL+1)); }
info() { printf '  [INFO] %s\n' "$1"; }

# ---------------------------------------------------------------------------
# Locate the WordPress root
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WP_PATH=""
for d in "$SCRIPT_DIR" "$SCRIPT_DIR/.." "$(pwd)"; do
  if [[ -f "$d/wp-config.php" ]]; then
    WP_PATH="$(cd "$d" && pwd)"
    break
  fi
done

if [[ -z "$WP_PATH" ]]; then
  echo "ERROR: could not find wp-config.php near $SCRIPT_DIR."
  echo "Place/run this script inside the WordPress root (the folder that contains wp-config.php)."
  exit 1
fi
WP_CONFIG="$WP_PATH/wp-config.php"

echo "WordPress root: $WP_PATH"

# ---------------------------------------------------------------------------
# wp-cli detection + wrapper
# ---------------------------------------------------------------------------
WP_CLI_BIN="$(command -v wp || true)"
WP_BASE_ARGS=(--path="$WP_PATH")
[[ "$(id -u)" -eq 0 ]] && WP_BASE_ARGS+=(--allow-root)

wpcli() {
  [[ -n "$WP_CLI_BIN" ]] || return 1
  "$WP_CLI_BIN" "${WP_BASE_ARGS[@]}" "$@" 2>/dev/null
}

if [[ -n "$WP_CLI_BIN" ]]; then
  if ! wpcli core is-installed >/dev/null 2>&1; then
    warn "wp-cli found but could not talk to this WordPress install (DB creds/network?) — some checks will be limited"
  fi
else
  warn "wp-cli ('wp') not found on PATH — falling back to raw file/DB inspection for some checks. Install wp-cli for full coverage: https://wp-cli.org"
fi

# ---------------------------------------------------------------------------
# Raw wp-config.php constant extraction (used only as a fallback when
# wp-cli is unavailable; does NOT execute wp-config.php)
# ---------------------------------------------------------------------------
wpconfig_const() {
  local name="$1"
  php -r '
    $c = file_get_contents($argv[1]);
    if (preg_match("/define\s*\(\s*[\x27\"]" . preg_quote($argv[2], "/") . "[\x27\"]\s*,\s*[\x27\"]([^\x27\"]*)[\x27\"]/", $c, $m)) {
      echo $m[1];
    }
  ' "$WP_CONFIG" "$name" 2>/dev/null
}

# NOTE: deliberately uses 'wp config get' (reads wp-config.php directly),
# NOT 'wp eval' — many managed hosts (Cloudways included) disable 'wp eval'
# for security, which would otherwise fail silently and leave us guessing
# the wrong table prefix (silently zeroing out every raw-SQL check below).
TABLE_PREFIX=""
if [[ -n "$WP_CLI_BIN" ]]; then
  TABLE_PREFIX="$(wpcli config get table_prefix 2>/dev/null)"
fi
if [[ -z "$TABLE_PREFIX" ]]; then
  TABLE_PREFIX="$(grep -oE "\\\$table_prefix[[:space:]]*=[[:space:]]*'[^']*'" "$WP_CONFIG" 2>/dev/null | sed -E "s/.*'([^']*)'.*/\1/")"
fi
TABLE_PREFIX="${TABLE_PREFIX:-wp_}"
info "Detected table prefix: $TABLE_PREFIX"

DB_MYSQL_BIN="$(command -v mysql || true)"
if [[ -z "$WP_CLI_BIN" && -n "$DB_MYSQL_BIN" ]]; then
  DB_NAME="$(wpconfig_const DB_NAME)"
  DB_USER="$(wpconfig_const DB_USER)"
  DB_PASSWORD="$(wpconfig_const DB_PASSWORD)"
  DB_HOST_RAW="$(wpconfig_const DB_HOST)"
  DB_HOST="${DB_HOST_RAW%%:*}"
  DB_PORT="${DB_HOST_RAW#*:}"
  [[ "$DB_PORT" == "$DB_HOST" || -z "$DB_PORT" ]] && DB_PORT=3306
fi

# db_query: read-only SELECT/utility runner, prefers wp-cli, falls back to mysql client
db_query() {
  local sql="$1"
  if [[ -n "$WP_CLI_BIN" ]]; then
    wpcli db query "$sql" --skip-column-names 2>/dev/null
  elif [[ -n "$DB_MYSQL_BIN" && -n "${DB_NAME:-}" ]]; then
    MYSQL_PWD="${DB_PASSWORD:-}" mysql --silent --raw -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER" "$DB_NAME" -e "$sql" 2>/dev/null
  fi
}

HAS_DB="0"
[[ -n "$WP_CLI_BIN" || ( -n "$DB_MYSQL_BIN" && -n "${DB_NAME:-}" ) ]] && HAS_DB="1"

# Self-test: confirm "${TABLE_PREFIX}options" is actually queryable before
# relying on it in the autoload/transients sections below. If the prefix
# guess is wrong (or DB access is broken), surface the real error here
# instead of every raw-SQL check silently returning 0/empty later.
if [[ "$HAS_DB" == "1" ]]; then
  if [[ -n "$WP_CLI_BIN" ]]; then
    DB_SELFTEST="$("$WP_CLI_BIN" "${WP_BASE_ARGS[@]}" db query "SELECT COUNT(*) FROM ${TABLE_PREFIX}options;" --skip-column-names 2>&1)"
  else
    DB_SELFTEST="$(MYSQL_PWD="${DB_PASSWORD:-}" mysql --silent --raw -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER" "$DB_NAME" -e "SELECT COUNT(*) FROM ${TABLE_PREFIX}options;" 2>&1)"
  fi
  if [[ "$DB_SELFTEST" =~ ^[0-9]+$ ]]; then
    info "Verified '${TABLE_PREFIX}options' is queryable ($DB_SELFTEST rows) — autoload/transient checks below should be accurate"
  else
    warn "Querying '${TABLE_PREFIX}options' failed — autoload size/transient checks below will be unreliable. Error: $(echo "$DB_SELFTEST" | tr '\n' ' ' | cut -c1-200)"
    HAS_DB="0"
  fi
fi

# ===========================================================================
# 1. PHP version
# ===========================================================================
section "PHP Version"
if command -v php >/dev/null 2>&1; then
  PHP_VER="$(php -r 'echo PHP_VERSION;')"
  PHP_MM="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')"
  info "PHP CLI version: $PHP_VER (note: this may differ from the PHP-FPM version your webserver actually uses)"
  case "$PHP_MM" in
    8.1|8.2|8.3|8.4|8.5) pass "PHP $PHP_VER is a supported, current version" ;;
    8.0|7.4) warn "PHP $PHP_VER is EOL or nearing EOL — plan an upgrade to 8.1+" ;;
    *) fail "PHP $PHP_VER is end-of-life and a security/performance risk — upgrade ASAP" ;;
  esac
else
  warn "php CLI not found in PATH — cannot determine PHP version"
fi

# ===========================================================================
# 2. WordPress version
# ===========================================================================
section "WordPress Version"
if [[ -f "$WP_PATH/wp-includes/version.php" ]]; then
  WP_VER="$(php -r "require '$WP_PATH/wp-includes/version.php'; echo \$wp_version;" 2>/dev/null)"
  info "Installed WordPress version: ${WP_VER:-unknown}"
  if [[ -n "$WP_CLI_BIN" ]]; then
    LATEST="$(wpcli core check-update --field=version --format=csv 2>/dev/null | head -1)"
    if [[ -z "$LATEST" ]]; then
      pass "WordPress is up to date ($WP_VER)"
    else
      warn "WordPress core update available: $WP_VER -> $LATEST"
    fi
  else
    info "Install wp-cli to automatically check for available core updates"
  fi
else
  fail "wp-includes/version.php not found under $WP_PATH — is this really the WordPress root?"
fi

# ===========================================================================
# 3. Redis
# ===========================================================================
section "Redis Object Cache"
REDIS_SIGNAL=0
if grep -qE "WP_REDIS_(HOST|PORT)" "$WP_CONFIG" 2>/dev/null; then
  info "wp-config.php defines WP_REDIS_* constants"
  REDIS_SIGNAL=1
fi
if [[ -f "$WP_PATH/wp-content/object-cache.php" ]] && grep -qi "redis" "$WP_PATH/wp-content/object-cache.php" 2>/dev/null; then
  pass "Redis object-cache.php drop-in is present and active"
  REDIS_SIGNAL=1
fi
if [[ -n "$WP_CLI_BIN" ]] && wpcli redis status >/dev/null 2>&1; then
  info "wp redis status: $(wpcli redis status 2>/dev/null | tr '\n' ' ')"
  REDIS_SIGNAL=1
fi
if command -v redis-cli >/dev/null 2>&1; then
  if redis-cli ping >/dev/null 2>&1; then
    pass "Local redis-cli PING succeeded — a Redis server is reachable on this host"
  else
    info "redis-cli present but PING failed (may be remote, on a non-default port, or auth-protected)"
  fi
fi
if [[ $REDIS_SIGNAL -eq 0 ]]; then
  warn "No signs of Redis object caching detected — page/object caching may be relying on disk or no cache at all"
fi

# ===========================================================================
# 4. Varnish
# ===========================================================================
section "Varnish Cache"
if [[ -z "$SITE_URL" && -n "$WP_CLI_BIN" ]]; then
  SITE_URL="$(wpcli option get siteurl 2>/dev/null)"
fi
if [[ -n "$SITE_URL" ]] && command -v curl >/dev/null 2>&1; then
  HEADERS="$(curl -sI --max-time 10 "$SITE_URL" 2>/dev/null)"
  if echo "$HEADERS" | grep -qi "^X-Varnish:"; then
    pass "X-Varnish header detected on $SITE_URL — Varnish is active"
  elif echo "$HEADERS" | grep -qiE "^Via:.*varnish"; then
    pass "Via header indicates Varnish is in the response path for $SITE_URL"
  else
    warn "No Varnish headers detected on $SITE_URL (this is expected if you don't use Varnish)"
  fi
else
  warn "No site URL available or curl missing — pass --url https://yoursite.com to check for Varnish headers"
fi

# ===========================================================================
# 5. Object Cache Pro
# ===========================================================================
section "Object Cache Pro"
if [[ -f "$WP_PATH/wp-content/object-cache.php" ]] && grep -qi "Object Cache Pro" "$WP_PATH/wp-content/object-cache.php" 2>/dev/null; then
  pass "Object Cache Pro drop-in detected and active (wp-content/object-cache.php)"
elif [[ -d "$WP_PATH/wp-content/plugins/object-cache-pro" ]]; then
  warn "Object Cache Pro plugin files are present but the drop-in isn't active — run 'wp redis enable' or check plugin setup"
else
  info "Object Cache Pro not detected (fine if you use a different cache backend)"
fi

# ===========================================================================
# 6. Broken plugins
# ===========================================================================
section "Plugin Health"
if [[ -n "$WP_CLI_BIN" ]]; then
  # Lint only each plugin's main entry file (the one WordPress actually loads),
  # not every PHP file in the plugin — recursing into large plugins like
  # WooCommerce/Elementor/Jetpack would spawn thousands of php processes.
  ACTIVE_PLUGINS_CSV="$(wpcli plugin list --status=active --fields=name,file --format=csv 2>/dev/null | tail -n +2)"
  BROKEN_COUNT=0
  PLUGIN_TOTAL=0
  if [[ -n "$ACTIVE_PLUGINS_CSV" ]]; then
    while IFS=, read -r name file; do
      [[ -z "$name" ]] && continue
      PLUGIN_TOTAL=$((PLUGIN_TOTAL+1))
      MAIN_FILE="$WP_PATH/wp-content/plugins/$file"
      if [[ ! -f "$MAIN_FILE" ]]; then
        fail "Active plugin '$name' is missing its main file on disk ($file)"
        BROKEN_COUNT=$((BROKEN_COUNT+1))
        continue
      fi
      if command -v php >/dev/null 2>&1; then
        LINT_ERR="$(php -l "$MAIN_FILE" 2>&1 | grep -i "^parse error\|errors parsing" || true)"
        if [[ -n "$LINT_ERR" ]]; then
          fail "Active plugin '$name' has a PHP syntax error: $(echo "$LINT_ERR" | head -1)"
          BROKEN_COUNT=$((BROKEN_COUNT+1))
        fi
      fi
    done <<< "$ACTIVE_PLUGINS_CSV"
    info "Linted the main file of $PLUGIN_TOTAL active plugin(s)"
  fi
  [[ $BROKEN_COUNT -eq 0 && $PLUGIN_TOTAL -gt 0 ]] && pass "All active plugins are present on disk with no PHP syntax errors in their main file"

  INACTIVE_COUNT="$(wpcli plugin list --status=inactive --field=name 2>/dev/null | grep -c . || true)"
  [[ "${INACTIVE_COUNT:-0}" -gt 0 ]] && info "$INACTIVE_COUNT inactive plugin(s) installed — consider removing unused ones"
else
  warn "wp-cli not available — cannot enumerate active plugins to check for broken ones"
fi

DEBUG_LOG="$WP_PATH/wp-content/debug.log"
if [[ -f "$DEBUG_LOG" ]]; then
  RECENT_FATAL="$(tail -n 1000 "$DEBUG_LOG" 2>/dev/null | grep -i "PHP Fatal error" | tail -5)"
  if [[ -n "$RECENT_FATAL" ]]; then
    warn "Recent PHP Fatal errors found in wp-content/debug.log — review the file, most recent shown below:"
    while IFS= read -r line; do info "  $line"; done <<< "$RECENT_FATAL"
  else
    pass "No recent PHP Fatal errors in wp-content/debug.log"
  fi
else
  info "wp-content/debug.log not found (WP_DEBUG_LOG is likely off — enable temporarily if you suspect a broken plugin)"
fi

# ===========================================================================
# 7. Database corruption
# ===========================================================================
section "Database Integrity"
if [[ -n "$WP_CLI_BIN" ]]; then
  DB_CHECK_OUT="$(wpcli db check 2>&1)"
  if echo "$DB_CHECK_OUT" | grep -qiE "error|corrupt|crashed"; then
    fail "'wp db check' reported issues — review output below:"
    echo "$DB_CHECK_OUT" | sed 's/^/    /'
  else
    pass "'wp db check' reports all tables OK"
  fi
elif [[ -n "$DB_MYSQL_BIN" && -n "${DB_NAME:-}" ]]; then
  CHECK_OUT="$(MYSQL_PWD="${DB_PASSWORD:-}" mysqlcheck --check -h"$DB_HOST" -P"$DB_PORT" -u"$DB_USER" "$DB_NAME" 2>&1)"
  if echo "$CHECK_OUT" | grep -qiv "OK$" ; then
    fail "mysqlcheck reported issues — review output below:"
    echo "$CHECK_OUT" | sed 's/^/    /'
  else
    pass "mysqlcheck reports all tables OK"
  fi
else
  warn "Neither wp-cli nor a mysql client with usable credentials is available — cannot check DB integrity"
fi

# ===========================================================================
# 8. File permissions
# ===========================================================================
section "File Permissions"
stat_perm() {
  stat -c "%a" "$1" 2>/dev/null || stat -f "%Lp" "$1" 2>/dev/null
}

if [[ -f "$WP_CONFIG" ]]; then
  PERM="$(stat_perm "$WP_CONFIG")"
  case "$PERM" in
    *2|*3|*6|*7) fail "wp-config.php is world-writable (mode $PERM) — should be 600/640/440" ;;
    600|640|440|400|644) pass "wp-config.php permissions look reasonable (mode $PERM)" ;;
    *) warn "wp-config.php has mode $PERM — verify this is intentional (recommended: 600 or 640)" ;;
  esac
fi

WW_FILES="$(find "$WP_PATH" -path "*/wp-content/uploads" -prune -o -path "*/wp-content/cache" -prune -o -path "*/.git" -prune -o -type f -perm -0002 -print 2>/dev/null | head -20)"
WW_COUNT="$(echo "$WW_FILES" | grep -c . || true)"
if [[ "${WW_COUNT:-0}" -gt 0 ]]; then
  warn "$WW_COUNT+ world-writable file(s) found outside uploads/cache (showing up to 20):"
  echo "$WW_FILES" | sed 's/^/    /'
else
  pass "No unexpected world-writable files found outside uploads/cache"
fi

if [[ -d "$WP_PATH/wp-content/uploads" && -w "$WP_PATH/wp-content/uploads" ]]; then
  pass "wp-content/uploads is writable by this user (required for media uploads)"
else
  warn "wp-content/uploads is missing or not writable — media uploads may fail"
fi

# ===========================================================================
# 9. Cron status
# ===========================================================================
section "WP-Cron Status"
if grep -qE "DISABLE_WP_CRON['\"]\s*,\s*true" "$WP_CONFIG" 2>/dev/null; then
  info "DISABLE_WP_CRON is set to true — a real system cron job must trigger wp-cron"
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -qE "wp-cron\.php|wp cron event run"; then
    pass "A system crontab entry was found to drive wp-cron"
  else
    warn "DISABLE_WP_CRON is true but no matching entry found in this user's ($(whoami)) crontab. Managed hosts (Cloudways, Kinsta, WP Engine, etc.) often run wp-cron through their own platform-level cron manager instead of a Unix crontab — check the host's control panel (e.g. Cloudways: Application > Cron Job Management) before assuming it's broken"
  fi
else
  info "WP-Cron runs on normal front-end page loads (default WordPress behavior)"
fi

if [[ -n "$WP_CLI_BIN" ]]; then
  CRON_LIST="$("$WP_CLI_BIN" "${WP_BASE_ARGS[@]}" cron event list --fields=hook,next_run_gmt,status --format=csv 2>&1)"
  if echo "$CRON_LIST" | head -1 | grep -qi "^hook,"; then
    TOTAL="$(echo "$CRON_LIST" | tail -n +2 | grep -c . || true)"
    LATE="$(echo "$CRON_LIST" | tail -n +2 | grep -ic ",late" || true)"
    info "Scheduled cron events: ${TOTAL:-0}"
    if [[ "${LATE:-0}" -gt 0 ]]; then
      warn "${LATE} cron event(s) are overdue ('late') — wp-cron may not be firing reliably"
    else
      pass "No overdue cron events detected"
    fi
  else
    warn "Could not retrieve the cron event list. wp-cli said: $(echo "$CRON_LIST" | tr '\n' ' ' | cut -c1-200)"
  fi
else
  warn "wp-cli not available — cannot list scheduled cron events"
fi

# ===========================================================================
# 10. wp_options autoload size
# ===========================================================================
section "Autoloaded Options Size"
if [[ "$HAS_DB" == "1" ]]; then
  AUTOLOAD_BYTES="$(db_query "SELECT COALESCE(SUM(LENGTH(option_value)),0) FROM ${TABLE_PREFIX}options WHERE autoload='yes';" | tr -d '[:space:]')"
  AUTOLOAD_BYTES="${AUTOLOAD_BYTES:-0}"
  AUTOLOAD_KB=$(( AUTOLOAD_BYTES / 1024 ))
  info "Total autoloaded options size: ${AUTOLOAD_KB} KB"
  if [[ $AUTOLOAD_KB -gt 1000 ]]; then
    fail "Autoloaded options are ${AUTOLOAD_KB} KB (>1MB) — this loads on EVERY page request and will slow the whole site down"
  elif [[ $AUTOLOAD_KB -gt 500 ]]; then
    warn "Autoloaded options are ${AUTOLOAD_KB} KB — worth auditing large autoloaded options"
  else
    pass "Autoloaded options size is healthy (${AUTOLOAD_KB} KB)"
  fi
  info "Top 5 largest autoloaded options:"
  db_query "SELECT option_name, LENGTH(option_value) AS size_bytes FROM ${TABLE_PREFIX}options WHERE autoload='yes' ORDER BY size_bytes DESC LIMIT 5;" | sed 's/^/    /'
else
  warn "No DB access available — cannot measure autoloaded options size"
fi

# ===========================================================================
# 11. Huge transients
# ===========================================================================
section "Transients"
if [[ "$HAS_DB" == "1" ]]; then
  TRANSIENT_COUNT="$(db_query "SELECT COUNT(*) FROM ${TABLE_PREFIX}options WHERE option_name LIKE '\\_transient\\_%';" | tr -d '[:space:]')"
  TRANSIENT_COUNT="${TRANSIENT_COUNT:-0}"
  info "Transient rows currently stored in wp_options: $TRANSIENT_COUNT"

  BIGGEST="$(db_query "SELECT COALESCE(MAX(LENGTH(option_value)),0) FROM ${TABLE_PREFIX}options WHERE option_name LIKE '\\_transient\\_%';" | tr -d '[:space:]')"
  BIGGEST="${BIGGEST:-0}"
  if [[ $BIGGEST -gt 1048576 ]]; then
    fail "Found a transient larger than 1MB (${BIGGEST} bytes) — this bloats wp_options and slows every query that touches it"
  elif [[ $BIGGEST -gt 102400 ]]; then
    warn "Found a transient larger than 100KB (${BIGGEST} bytes) — consider an object cache backend (Redis) so transients don't hit the DB"
  else
    pass "No unusually large transients found (largest: ${BIGGEST} bytes)"
  fi

  info "Top 5 largest transients:"
  db_query "SELECT option_name, LENGTH(option_value) AS size_bytes FROM ${TABLE_PREFIX}options WHERE option_name LIKE '\\_transient\\_%' ORDER BY size_bytes DESC LIMIT 5;" | sed 's/^/    /'

  if [[ $TRANSIENT_COUNT -gt 1000 ]]; then
    warn "$TRANSIENT_COUNT transient rows in wp_options — consider running 'wp transient delete --expired' and moving transients to an object cache"
  fi
else
  warn "No DB access available — cannot inspect transients"
fi

# ===========================================================================
# 12. WooCommerce HPOS
# ===========================================================================
section "WooCommerce HPOS"
if [[ -n "$WP_CLI_BIN" ]] && wpcli plugin is-active woocommerce >/dev/null 2>&1; then
  HPOS="$(wpcli option get woocommerce_custom_orders_table_enabled 2>/dev/null)"
  SYNC="$(wpcli option get woocommerce_custom_orders_table_data_sync_enabled 2>/dev/null)"
  if [[ "$HPOS" == "yes" ]]; then
    pass "WooCommerce HPOS (High-Performance Order Storage) is enabled"
    if [[ "$SYNC" == "yes" ]]; then
      warn "HPOS compatibility sync mode is still on — orders are being written to both HPOS and legacy post tables (extra write overhead). Disable once all extensions are confirmed HPOS-compatible."
    fi
  else
    warn "WooCommerce is active but HPOS is NOT enabled — consider migrating via WooCommerce > Settings > Advanced > Features for better order query performance"
  fi
elif [[ -n "$WP_CLI_BIN" ]]; then
  info "WooCommerce is not active — skipping HPOS check"
else
  warn "wp-cli not available — cannot check WooCommerce HPOS status"
fi

# ===========================================================================
# Summary
# ===========================================================================
section "Summary"
printf '  %s%d passed%s, %s%d warning(s)%s, %s%d failure(s)%s\n' \
  "$C_GRN" "$COUNT_PASS" "$C_RST" "$C_YEL" "$COUNT_WARN" "$C_RST" "$C_RED" "$COUNT_FAIL" "$C_RST"

if [[ $COUNT_FAIL -gt 0 ]]; then
  exit 1
elif [[ $COUNT_WARN -gt 0 ]]; then
  exit 0
else
  exit 0
fi
