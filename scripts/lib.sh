#!/usr/bin/env bash
# Hàm dùng chung cho các script trong infra/
set -euo pipefail

# Chạy trong Git Bash trên Windows:
# - INFRA_DIR dạng D:/... (pwd -W) để docker.exe hiểu được
# - MSYS_NO_PATHCONV: không để Git Bash đổi đường dẫn trong container (/tmp/..., /data...) thành C:/Program Files/Git/...
export MSYS_NO_PATHCONV=1
INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && { pwd -W 2>/dev/null || pwd; })"
PROJECTS_DIR="$INFRA_DIR/projects"
BACKUP_DIR="$INFRA_DIR/backups"
cd "$INFRA_DIR"

if [[ ! -f "$INFRA_DIR/.env" ]]; then
  echo "Chưa có .env — chạy: ./infra init" >&2
  exit 1
fi
if ! err="$(set -a; source "$INFRA_DIR/.env" 2>&1 >/dev/null)" || [[ -n "$err" ]]; then
  echo "File .env có dòng sai cú pháp — giá trị có dấu cách phải đặt trong ngoặc kép:" >&2
  echo "$err" | sed "s|$INFRA_DIR/||" >&2
  exit 1
fi
set -a; source "$INFRA_DIR/.env"; set +a
unset TZ   # Git Bash không có dữ liệu múi giờ IANA (Asia/Ho_Chi_Minh) -> giờ sai thành UTC; compose vẫn đọc TZ từ .env

dc() { docker compose --project-directory "$INFRA_DIR" "$@"; }

gen_secret() { openssl rand -hex "${1:-24}"; }

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✘\033[0m %s\n' "$*" >&2; exit 1; }

validate_name() {
  [[ "${1:-}" =~ ^[a-z][a-z0-9_]{1,30}$ ]] \
    || die "Tên project không hợp lệ: '${1:-}' (chữ thường, số, _, bắt đầu bằng chữ, 2–31 ký tự)"
  case "$1" in postgres|template0|template1|admin|default|root) die "Tên '$1' bị cấm";; esac
}

psql_admin() { dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres -tAq "$@"; }
redis_admin() { dc exec -T redis redis-cli --no-auth-warning "$@"; }
redis_cache_admin() { dc exec -T redis-cache redis-cli --no-auth-warning "$@"; }
redis_both() { redis_admin "$@" && redis_cache_admin "$@"; }   # user project phải có trên cả 2 instance
rmq() { dc exec -T rabbitmq rabbitmqctl -q "$@"; }
mc_admin() {
  dc exec -T minio sh -c 'mc alias set local http://localhost:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null && mc "$@"' mc "$@"
}
