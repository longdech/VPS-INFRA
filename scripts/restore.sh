#!/usr/bin/env bash
# Dựng lại toàn bộ infra từ Google Drive trên một server (mới).
#
#   restore.sh [--from <host>] [--remote gdrive:infra_backups] [--force]
#
# Các bước:
#   1. Cấu hình: chưa có .env -> tải bản cấu hình mã hoá mới nhất + giải mã (hỏi MẬT KHẨU KHÔI PHỤC)
#   2. make up, chờ các service healthy
#   3. An toàn: đã có database/bucket của project -> DỪNG (tránh ghi đè server đang chạy), trừ khi --force
#   4. Postgres roles (bản mới nhất) -> make reprovision -> từng database của project (bản mới nhất)
#   5. Từng bucket MinIO của project
#   6. Bảng kết quả
#
# Cần trước: Docker, rclone đã có remote (rclone config). Xem README → Chuyển sang server mới.
set -uo pipefail
INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$INFRA_DIR"
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

FROM="" REMOTE="" FORCE=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) FROM="${2:-}"; shift 2 ;;
    --remote) REMOTE="${2:-}"; shift 2 ;;
    --force) FORCE=true; shift ;;
    *) echo "Tham số không hợp lệ: $1" >&2; exit 1 ;;
  esac
done

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✘\033[0m %s\n' "$*" >&2; exit 1; }

RESULTS=()
result() { RESULTS+=("$1|$2|$3"); [[ "$2" == ok ]] && ok "$1: $3" || warn "$1: $3"; }   # mục|ok/failed/skip|ghi chú

env_val() { [[ -f .env ]] && grep -m1 "^$1=" .env | cut -d= -f2- | sed 's/[[:space:]]*#.*$//; s/^"//; s/"$//' || true; }
REMOTE="${REMOTE:-$(env_val BACKUP_RCLONE_REMOTE)}"; REMOTE="${REMOTE:-gdrive:infra_backups}"
FROM="${FROM:-$(env_val BACKUP_HOST_LABEL)}"
[[ -n "$FROM" ]] || die "Thiếu tên server cũ: make restore-all from=<host>   (thư mục trên Drive: $REMOTE/<host>)"
BASE="$REMOTE/$FROM"

command -v rclone >/dev/null || die "Chưa cài rclone (REQUIREMENTS mục 3.2)"
rclone listremotes 2>/dev/null | grep -qx "${REMOTE%%:*}:" || die "rclone chưa có remote '${REMOTE%%:*}:' — chạy: rclone config"
rclone lsf --max-depth 1 "$BASE" >/dev/null 2>&1 || die "Không thấy $BASE trên Drive"
latest() { rclone lsf --files-only --include "$2" "$1" 2>/dev/null | sort | tail -1; }   # latest <thư mục> <mẫu tên>

TMP="$(mktemp -d)"; chmod 700 "$TMP"; trap 'rm -rf "$TMP"' EXIT
echo "Khôi phục từ: $BASE"

# ---------------------------------------------------------------- 1. Cấu hình
log "1/5 Cấu hình (.env, projects/*.env)"
if [[ -f .env ]]; then
  result "config" skip "đã có .env trên máy — dùng .env hiện tại, không giải mã"
else
  f="$(latest "$BASE/config" 'config_backup_*')"
  [[ -n "$f" ]] || die "Không có bản cấu hình trên $BASE/config — copy .env và projects/*.env thủ công rồi chạy lại"
  rclone copyto "$BASE/config/$f" "$TMP/config.tar" && rclone copyto "$BASE/config/recovery.key.enc" "$TMP/key.enc" \
    || die "Không tải được bản cấu hình từ Drive"
  "$INFRA_DIR/scripts/recovery.sh" unpack "$TMP/config.tar" "$TMP/key.enc" "$INFRA_DIR" || die "Giải mã cấu hình thất bại"
  chmod 600 .env projects/*.env 2>/dev/null
  result "config" ok "giải mã $f → .env + $(ls projects/*.env 2>/dev/null | wc -l) project"
fi

# Từ đây đã có .env
source "$INFRA_DIR/scripts/lib.sh"
set +e
PROJECTS=(); for f in "$PROJECTS_DIR"/*.env; do [[ -f "$f" ]] && PROJECTS+=("$(basename "$f" .env)"); done
svc_of() { grep -m1 '^INFRA_SERVICES=' "$PROJECTS_DIR/$1.env" | cut -d= -f2; }
uses() { [[ ",$(svc_of "$1")," == *",$2,"* ]]; }
envv() { grep -m1 "^$2=" "$PROJECTS_DIR/$1.env" | cut -d= -f2-; }

# ---------------------------------------------------------------- 2. Khởi động
log "2/5 Khởi động hạ tầng"
dc up -d >/dev/null 2>&1 || die "docker compose up thất bại — chạy: make up để xem lỗi"
for c in infra-postgres infra-redis infra-redis-cache infra-rabbitmq infra-minio; do
  for _ in $(seq 1 90); do
    [[ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" == healthy ]] && break; sleep 2
  done
  [[ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" == healthy ]] || die "$c chưa healthy sau 3 phút — xem: make logs"
done
ok "Các service đã healthy"

# ---------------------------------------------------------------- 3. An toàn
log "3/5 Kiểm tra an toàn"
busy=()
for p in "${PROJECTS[@]}"; do
  if uses "$p" postgres && [[ -n "$(psql_admin -c "SELECT 1 FROM pg_database WHERE datname='$p'")" ]] \
     && [[ "$(dc exec -T postgres psql -U "$POSTGRES_USER" -d "$p" -tAc "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema')" 2>/dev/null)" != "0" ]]; then
    busy+=("postgres:$p")
  fi
  if uses "$p" minio; then
    b="$(envv "$p" S3_BUCKET)"
    [[ -n "$(mc_admin ls "local/$b" 2>/dev/null | head -1)" ]] && busy+=("minio:$b")
  fi
done
if ((${#busy[@]})); then
  $FORCE || die "Đã có dữ liệu: ${busy[*]} — server này có vẻ đang chạy thật. Dừng để không ghi đè. Chắc chắn thì thêm force=1"
  warn "force: sẽ khôi phục chồng lên ${busy[*]}"
fi
ok "${#PROJECTS[@]} project: ${PROJECTS[*]:-(không có)}"

# ---------------------------------------------------------------- 4. Postgres + tài khoản
log "4/5 Postgres và tài khoản"
any_pg=false; for p in "${PROJECTS[@]}"; do uses "$p" postgres && any_pg=true; done
if $any_pg; then
  f="$(latest "$BASE/postgres/_globals" 'globals_backup_*')"
  if [[ -n "$f" ]] && rclone copyto "$BASE/postgres/_globals/$f" "$TMP/g.sql.gz"; then
    # role admin đã có sẵn -> vài lỗi "already exists" là bình thường; reprovision bên dưới đặt lại mật khẩu
    zcat "$TMP/g.sql.gz" | dc exec -T postgres psql -q -U "$POSTGRES_USER" -d postgres >/dev/null 2>&1
    result "postgres/roles" ok "$f"
  else
    result "postgres/roles" skip "không có bản roles trên Drive — reprovision sẽ tạo lại user"
  fi
fi

if ((${#PROJECTS[@]})); then
  if "$INFRA_DIR/scripts/project.sh" reprovision >"$TMP/reprov.log" 2>&1; then result "reprovision" ok "reprovision ${#PROJECTS[@]} project"
  else cat "$TMP/reprov.log" >&2; result "reprovision" failed "reprovision lỗi (xem ở trên)"; fi
fi

for p in "${PROJECTS[@]}"; do
  uses "$p" postgres || continue
  f="$(latest "$BASE/postgres/$p" "${p}_backup_*")"
  if [[ -z "$f" ]]; then result "postgres/$p" skip "không có bản backup trên Drive — database trống"; continue; fi
  if ! rclone copyto "$BASE/postgres/$p/$f" "$TMP/db.sql.gz" || ! gzip -t "$TMP/db.sql.gz"; then
    result "postgres/$p" failed "tải $f lỗi"; continue
  fi
  if zcat "$TMP/db.sql.gz" | dc exec -T postgres psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$p" >"$TMP/db.log" 2>&1; then
    n="$(dc exec -T postgres psql -U "$POSTGRES_USER" -d "$p" -tAc "SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema')")"
    result "postgres/$p" ok "$f ($n bảng)"
  else
    tail -3 "$TMP/db.log" >&2; result "postgres/$p" failed "khôi phục $f lỗi"
  fi
  rm -f "$TMP/db.sql.gz"
done

# ---------------------------------------------------------------- 5. MinIO
log "5/5 MinIO"
for p in "${PROJECTS[@]}"; do
  uses "$p" minio || continue
  b="$(envv "$p" S3_BUCKET)"
  if ! rclone lsf --max-depth 1 "$BASE/minio/$b" 2>/dev/null | grep -q .; then
    result "minio/$b" skip "không có bản sao trên Drive — bucket trống"; continue
  fi
  if "$INFRA_DIR/scripts/minio-sync.sh" restore "$b" "$BASE/minio/$b" >"$TMP/m.log" 2>&1; then
    n="$(mc_admin ls -r "local/$b" 2>/dev/null | wc -l)"
    result "minio/$b" ok "$n file"
  else
    tail -3 "$TMP/m.log" >&2; result "minio/$b" failed "khôi phục lỗi"
  fi
done

# ---------------------------------------------------------------- Kết quả
log "Kết quả"
fail=0
for r in "${RESULTS[@]}"; do
  IFS='|' read -r item st note <<<"$r"
  case "$st" in ok) icon="✔";; skip) icon="–";; *) icon="✘"; fail=$((fail + 1));; esac
  printf '  %s %-22s %s\n' "$icon" "$item" "$note"
done
cat <<EOF

Việc còn lại:
  - make cron                      cài lịch backup + mail báo cáo
  - BACKUP_HOST_LABEL trong .env đang là '$(env_val BACKUP_HOST_LABEL)'. Nếu server cũ VẪN còn chạy, đổi tên khác
    (vd vps3) để hai server không backup chồng lên nhau.
  - Trỏ DNS các domain (make sites) về IP mới — Caddy tự xin lại chứng chỉ.
  - Clone các repo app, copy projects/<tên>.env sang .env của app, docker compose up -d.
EOF
((fail == 0)) || { echo; die "$fail mục lỗi — xem ở trên"; }
