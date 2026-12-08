#!/usr/bin/env bash
# Hàm dùng chung cho các script trong infra/
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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

dc() { docker compose --project-directory "$INFRA_DIR" "$@"; }

sed_i() { sed -i '' "$@"; }   # macOS (BSD sed): -i bắt buộc có đuôi file sao lưu, '' = không tạo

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

# Trạng thái 1 container service: healthy | starting | unhealthy | exited | ... | "không chạy"
svc_state() {
  local id; id="$(dc ps -q "$1" 2>/dev/null)"
  [[ -n "$id" ]] || { echo "không chạy"; return 0; }
  docker inspect -f '{{if ne .State.Status "running"}}{{.State.Status}}{{else if .State.Health}}{{.State.Health.Status}}{{else}}healthy{{end}}' \
    "$id" 2>/dev/null || echo "không rõ"
}

# require_ready <service compose...> — dừng nếu container chưa healthy; đang "starting" thì đợi tối đa 60s.
require_ready() {
  docker info >/dev/null 2>&1 || die "Docker chưa chạy — mở Docker Desktop rồi thử lại"
  local c i st bad=() waiting
  for ((i = 0; i < 30; i++)); do
    bad=(); waiting=false
    for c in "$@"; do
      st="$(svc_state "$c")"
      [[ "$st" == healthy ]] && continue
      bad+=("$c ($st)"); [[ "$st" == starting ]] && waiting=true
    done
    ((${#bad[@]})) || return 0
    $waiting || break
    ((i == 0)) && log "Đợi container sẵn sàng: ${bad[*]} ..."
    sleep 2
  done
  die "Container chưa sẵn sàng: ${bad[*]} — chạy 'make up', xem 'make ps' / 'make logs <service>' rồi thử lại"
}
