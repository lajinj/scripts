#!/usr/bin/env bash
#
# disk_usage_report.sh
# Reports overall disk usage and breaks down space used by common categories:
# databases, caches, website/app files, backups, and logs. Also lists the
# largest directories and files on the system.
#
# Usage:
#   sudo ./disk_usage_report.sh
#   sudo ./disk_usage_report.sh --top 30            # show more entries per section
#   sudo ./disk_usage_report.sh --path /custom/dir   # scan a custom path too
#
# Run as root (or with sudo) for the most accurate results — without it,
# directories you can't read will be skipped/underreported.

set -uo pipefail

TOP_N=15
EXTRA_PATHS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --top)
      TOP_N="$2"; shift 2 ;;
    --path)
      EXTRA_PATHS+=("$2"); shift 2 ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^#//'; exit 0 ;;
    *)
      echo "Unknown option: $1"; exit 1 ;;
  esac
done

BOLD=$(tput bold 2>/dev/null || true)
RESET=$(tput sgr0 2>/dev/null || true)
GREEN=$(tput setaf 2 2>/dev/null || true)
YELLOW=$(tput setaf 3 2>/dev/null || true)
RED=$(tput setaf 1 2>/dev/null || true)

section() {
  echo
  echo "${BOLD}== $1 ==${RESET}"
}

human_du() {
  # $1 = path
  du -sh "$1" 2>/dev/null | awk '{print $1}'
}

exists_and_size() {
  local path="$1" label="$2"
  if [[ -e "$path" ]]; then
    local size
    size=$(human_du "$path")
    [[ -n "$size" ]] && printf "  %-8s %-45s %s\n" "$size" "$path" "$label"
  fi
}

if [[ $EUID -ne 0 ]]; then
  echo "${YELLOW}Note: not running as root — some directories may be skipped due to permissions. Re-run with sudo for a complete report.${RESET}"
fi

echo "${BOLD}Disk Usage Report — $(date)${RESET}"
echo "Host: $(hostname)"

# ---------------------------------------------------------------------------
section "Filesystem overview (df -h)"
df -hT --total 2>/dev/null | grep -Ev 'tmpfs|udev|overlay' || df -h

# ---------------------------------------------------------------------------
section "Inode usage (in case disk is 'full' but has free bytes)"
df -iT 2>/dev/null | grep -Ev 'tmpfs|udev|overlay' || df -i

# ---------------------------------------------------------------------------
section "Database size"
exists_and_size "/var/lib/mysql" "MySQL/MariaDB data dir"
exists_and_size "/var/lib/postgresql" "PostgreSQL data dir"
exists_and_size "/var/lib/mongodb" "MongoDB data dir"
exists_and_size "/var/lib/redis" "Redis data dir"
exists_and_size "/var/lib/elasticsearch" "Elasticsearch data dir"
exists_and_size "/var/lib/docker/volumes" "Docker volumes (may include DB data)"

# ---------------------------------------------------------------------------
section "Cache size"
exists_and_size "/var/cache" "System cache"
exists_and_size "/root/.cache" "root user cache"
exists_and_size "/home/*/.cache" "user caches"
for d in /home/*/.cache; do exists_and_size "$d" "user cache"; done
exists_and_size "/var/cache/apt/archives" "APT package cache"
exists_and_size "/var/cache/nginx" "Nginx cache"
exists_and_size "/var/cache/php" "PHP cache"
exists_and_size "/tmp" "/tmp"

# ---------------------------------------------------------------------------
section "Website / application files size"
exists_and_size "/var/www" "Web root (var/www)"
exists_and_size "/srv" "srv (common web root)"
exists_and_size "/usr/share/nginx" "Nginx default root"
exists_and_size "/opt" "Installed apps (opt)"
exists_and_size "/home" "Home directories"
exists_and_size "/var/lib/docker/overlay2" "Docker container layers"

# ---------------------------------------------------------------------------
section "Backup size"
exists_and_size "/var/backups" "System backups"
exists_and_size "/backup" "Backup dir"
exists_and_size "/backups" "Backup dir"
exists_and_size "/root/backups" "root backups"
exists_and_size "/mnt/backup" "Mounted backup volume"

# ---------------------------------------------------------------------------
section "Logs size"
exists_and_size "/var/log" "System logs"
exists_and_size "/var/log/journal" "systemd journal"

# ---------------------------------------------------------------------------
if [[ ${#EXTRA_PATHS[@]} -gt 0 ]]; then
  section "Custom paths"
  for p in "${EXTRA_PATHS[@]}"; do
    exists_and_size "$p" "custom"
  done
fi

# ---------------------------------------------------------------------------
section "Top $TOP_N largest directories (depth-limited scan of /)"
du -x -h -d 4 / 2>/dev/null | sort -rh | head -n "$TOP_N" | awk '{printf "  %-8s %s\n", $1, $2}'

# ---------------------------------------------------------------------------
section "Top $TOP_N largest individual files"
find / -xdev -type f -size +50M 2>/dev/null -printf '%s %p\n' | sort -rn | head -n "$TOP_N" | \
  awk '{ size=$1/1024/1024; $1=""; printf "  %-8.1fM %s\n", size, $0 }'

echo
echo "${GREEN}Done. Tip: pass --top N to show more/fewer entries, or --path /some/dir to scan an extra directory.${RESET}"
