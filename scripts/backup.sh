#!/usr/bin/env bash
#
# Backup toàn bộ hạ tầng infra, upload lên Google Drive qua rclone.
#   - Postgres : roles (globals) + từng database -> .sql.gz (SQL thuần, kiểm tra toàn vẹn)
#   - Redis    : dump.rdb + users.acl -> .tar.gz
#   - RabbitMQ : definitions (vhost, user, queue, exchange...) -> .json.gz
#   - MinIO    : từng bucket -> .tar.gz (BACKUP_MINIO=auto|false)
# Chỉ backup service đang được ít nhất một project dùng (INFRA_SERVICES trong projects/*.env).
# Có lỗi -> gửi mail cảnh báo ngay (nếu đã cấu hình REPORT_* trong .env).
#
# Có rclone + remote đã cấu hình:
#   upload -> so kích thước -> xoá file trên VPS -> giữ BACKUP_DRIVE_KEEP bản mới nhất / mỗi mục trên Drive.
#   File upload lỗi được giữ lại local, tự dọn sau BACKUP_FAILED_KEEP_DAYS ngày.
# Chưa có rclone: giữ file local BACKUP_LOCAL_KEEP_DAYS ngày.
# Bản dump trước khi xoá DB (backups/dropped/): upload nếu chưa có trên Drive (giữ vĩnh viễn ở <host>/dropped/),
#   xoá trên VPS khi đã có trên Drive và cũ hơn BACKUP_DROPPED_LOCAL_DAYS ngày — xem scripts/dropped.sh.
#
# Một mục lỗi không làm dừng các mục khác; exit code = 1 nếu có mục lỗi.
# Kết quả lần chạy gần nhất: logs/backup-last.json (dùng cho mail báo cáo).
#
# Dùng: ./infra backup

source "$(dirname "$0")/lib.sh"
set +e                       # tự kiểm soát lỗi từng bước, không dừng cả loạt
set -o pipefail
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"   # cron có PATH tối giản

LOG_DIR="$INFRA_DIR/logs"
LOG_FILE="$LOG_DIR/backup.log"
RESULT_FILE="$LOG_DIR/backup-last.json"
HOST_LABEL="${BACKUP_HOST_LABEL:-$(hostname -s)}"
RCLONE_REMOTE="${BACKUP_RCLONE_REMOTE:-gdrive:infra_backups}"
REMOTE_BASE="$RCLONE_REMOTE/$HOST_LABEL"
DRIVE_KEEP="${BACKUP_DRIVE_KEEP:-5}"
LOCAL_KEEP_DAYS="${BACKUP_LOCAL_KEEP_DAYS:-7}"
FAILED_KEEP_DAYS="${BACKUP_FAILED_KEEP_DAYS:-2}"
DATE="$(date +%Y%m%d_%H%M%S)"
RUN_START=$SECONDS

mkdir -p "$BACKUP_DIR" "$LOG_DIR"
umask 077

CUR="infra"
blog() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$CUR] $1" | tee -a "$LOG_FILE"; }

# ---------- Khoá chống chạy trùng ----------
exec 9>"$LOG_DIR/.backup.lock"
if ! flock -n 9; then
  blog "ERROR: đang có tiến trình backup khác chạy"
  exit 1
fi

# ---------- Kiểm tra môi trường ----------
for dep in docker gzip zcat flock stat find tar; do
  command -v "$dep" >/dev/null 2>&1 || { blog "ERROR: thiếu lệnh $dep"; exit 1; }
done

UPLOAD=false
if command -v rclone >/dev/null 2>&1; then
  if rclone listremotes 2>/dev/null | grep -qx "${RCLONE_REMOTE%%:*}:"; then
    UPLOAD=true
  else
    blog "WARN: rclone chưa có remote '${RCLONE_REMOTE%%:*}:' — chỉ lưu local (${LOCAL_KEEP_DAYS} ngày)"
  fi
else
  blog "WARN: chưa cài rclone — chỉ lưu local (${LOCAL_KEEP_DAYS} ngày)"
fi

for c in infra-postgres infra-redis infra-rabbitmq; do
  docker ps --format '{{.Names}}' | grep -qx "$c" || { blog "ERROR: container $c không chạy"; exit 1; }
done

# ---------- Ghi nhận kết quả ----------
RESULTS=()
FAILED=0
record() {  # record <mục> <ok|failed> <bytes> <giây> <ghi chú>
  local note="${5//\"/\'}"
  [[ "$2" == "ok" ]] || FAILED=$((FAILED + 1))
  RESULTS+=("{\"item\":\"$1\",\"status\":\"$2\",\"bytes\":${3:-0},\"seconds\":$4,\"note\":\"$note\"}")
}

# ---------- Upload + retention ----------
# ship <file> <thư mục con trên Drive> <prefix file>  -> 0 nếu OK (hoặc chế độ local)
SHIP_NOTE=""
ship() {
  local file="$1" sub="$2" prefix="$3" dest="$REMOTE_BASE/$2" start=$SECONDS
  SHIP_NOTE=""
  if ! $UPLOAD; then
    SHIP_NOTE="local only"
    return 0
  fi

  if ! rclone copy "$file" "$dest" --retries 3 --low-level-retries 10 2>>"$LOG_FILE"; then
    blog "ERROR: upload thất bại, giữ lại file: $file"
    SHIP_NOTE="upload failed"; return 1
  fi

  local local_size remote_size
  local_size=$(stat -c %s "$file")
  remote_size=$(rclone size --json "$dest/$(basename "$file")" 2>/dev/null | grep -o '"bytes":[0-9]*' | cut -d: -f2)
  if [[ -z "$remote_size" || "$local_size" != "$remote_size" ]]; then
    blog "ERROR: kích thước trên Drive ($remote_size) khác local ($local_size), giữ lại file"
    SHIP_NOTE="size mismatch"; return 1
  fi
  blog "OK: upload Drive trong $((SECONDS - start))s -> $dest/"

  rm -f "$file"

  rclone lsf "$dest" --files-only --include "${prefix}_backup_[0-9]*_[0-9]*.*" 2>/dev/null \
    | sort -r | tail -n +$((DRIVE_KEEP + 1)) \
    | while IFS= read -r old; do
        [[ -n "$old" ]] || continue
        if rclone deletefile "$dest/$old" 2>>"$LOG_FILE"; then
          blog "Đã xoá bản cũ trên Drive: $old"
        else
          blog "WARN: không xoá được bản cũ: $old"
        fi
      done
  SHIP_NOTE="uploaded"
  return 0
}

# finish <mục> <file> <thư mục Drive> <prefix> <start>: log size, upload, ghi kết quả
finish() {
  local item="$1" file="$2" sub="$3" prefix="$4" start="$5" sz
  sz=$(stat -c %s "$file")
  blog "OK: $(du -h "$file" | cut -f1) trong $((SECONDS - start))s"
  if ship "$file" "$sub" "$prefix"; then
    record "$item" ok "$sz" $((SECONDS - start)) "$SHIP_NOTE"
  else
    record "$item" failed "$sz" $((SECONDS - start)) "$SHIP_NOTE"
  fi
}

# ---------- Postgres ----------
pg_check_dump() {  # gzip hợp lệ + có dòng kết thúc của pg_dump/pg_dumpall
  gzip -t "$1" 2>/dev/null || { blog "ERROR: file nén hỏng"; return 1; }
  zcat "$1" | tail -n 5 | grep -q "dump complete" || { blog "ERROR: dump không đầy đủ (thiếu dòng kết thúc)"; return 1; }
}

backup_pg_globals() {
  CUR="pg:_globals"
  local dir="$BACKUP_DIR/postgres/_globals" file start=$SECONDS
  mkdir -p "$dir"; file="$dir/globals_backup_${DATE}.sql.gz"
  blog "Bắt đầu dump roles -> $file"
  if ! dc exec -T postgres pg_dumpall -U "$POSTGRES_USER" --globals-only | gzip > "$file" || ! pg_check_dump "$file"; then
    blog "ERROR: dump globals thất bại"; rm -f "$file"; record "postgres/_globals" failed 0 $((SECONDS - start)) "dump failed"; return
  fi
  finish "postgres/_globals" "$file" "postgres/_globals" "globals" "$start"
}

backup_pg_db() {
  local db="$1"; CUR="pg:$db"
  local dir="$BACKUP_DIR/postgres/$db" file start=$SECONDS
  if ! [[ "$db" =~ ^[A-Za-z0-9_]+$ ]]; then
    blog "WARN: bỏ qua database tên không an toàn: $db"; record "postgres/$db" failed 0 0 "unsafe name"; return
  fi
  mkdir -p "$dir"; file="$dir/${db}_backup_${DATE}.sql.gz"
  blog "Bắt đầu dump -> $file"
  if ! dc exec -T postgres pg_dump -U "$POSTGRES_USER" -d "$db" | gzip > "$file"; then
    blog "ERROR: dump thất bại"; rm -f "$file"; record "postgres/$db" failed 0 $((SECONDS - start)) "dump failed"; return
  fi
  if ! pg_check_dump "$file"; then
    rm -f "$file"; record "postgres/$db" failed 0 $((SECONDS - start)) "integrity check failed"; return
  fi
  finish "postgres/$db" "$file" "postgres/$db" "$db" "$start"
}

# ---------- Redis ----------
backup_redis() {
  CUR="redis"
  local dir="$BACKUP_DIR/redis" file start=$SECONDS tmp
  mkdir -p "$dir"; file="$dir/redis_backup_${DATE}.tar.gz"
  blog "Bắt đầu snapshot -> $file"
  local before; before=$(redis_admin LASTSAVE | tr -d '\r')
  redis_admin BGSAVE >/dev/null 2>&1
  for _ in $(seq 1 120); do
    [[ "$(redis_admin LASTSAVE | tr -d '\r')" != "$before" ]] && break
    sleep 1
  done
  tmp=$(mktemp -d)
  if ! docker cp infra-redis:/data/users.acl "$tmp/users.acl" >/dev/null 2>&1; then
    blog "ERROR: không lấy được users.acl"; rm -rf "$tmp"; record redis failed 0 $((SECONDS - start)) "copy failed"; return
  fi
  docker cp infra-redis:/data/dump.rdb "$tmp/dump.rdb" >/dev/null 2>&1 || blog "WARN: chưa có dump.rdb (Redis trống)"
  if ! tar -C "$tmp" -czf "$file" . || ! gzip -t "$file"; then
    blog "ERROR: nén thất bại"; rm -rf "$tmp" "$file"; record redis failed 0 $((SECONDS - start)) "archive failed"; return
  fi
  rm -rf "$tmp"
  finish redis "$file" "redis" "redis" "$start"
}

# ---------- RabbitMQ ----------
backup_rabbitmq() {
  CUR="rabbitmq"
  local dir="$BACKUP_DIR/rabbitmq" file start=$SECONDS
  mkdir -p "$dir"; file="$dir/rabbitmq_backup_${DATE}.json.gz"
  blog "Bắt đầu export definitions -> $file"
  if ! dc exec -T rabbitmq rabbitmqctl -q export_definitions - | gzip > "$file" \
     || ! gzip -t "$file" || ! zcat "$file" | grep -q '"rabbit_version"'; then
    blog "ERROR: export thất bại"; rm -f "$file"; record rabbitmq failed 0 $((SECONDS - start)) "export failed"; return
  fi
  finish rabbitmq "$file" "rabbitmq" "rabbitmq" "$start"
}

# ---------- MinIO (từng bucket) ----------
backup_minio_bucket() {
  local bucket="$1"; CUR="minio:$bucket"
  local dir="$BACKUP_DIR/minio/$bucket" file start=$SECONDS tmpd="/tmp/mirror-$bucket"
  mkdir -p "$dir"; file="$dir/${bucket}_backup_${DATE}.tar.gz"
  blog "Bắt đầu mirror bucket -> $file"
  if ! dc exec -T minio sh -c "rm -rf $tmpd && mkdir -p $tmpd" \
     || ! mc_admin mirror --quiet --overwrite "local/$bucket" "$tmpd" >/dev/null 2>>"$LOG_FILE" \
     || ! docker cp "infra-minio:$tmpd/." - | gzip > "$file" || ! gzip -t "$file"; then   # image minio không có tar
    blog "ERROR: backup bucket thất bại"; rm -f "$file"; dc exec -T minio rm -rf "$tmpd"
    record "minio/$bucket" failed 0 $((SECONDS - start)) "mirror failed"; return
  fi
  dc exec -T minio rm -rf "$tmpd"
  finish "minio/$bucket" "$file" "minio/$bucket" "$bucket" "$start"
}

# ---------- Dọn file local ----------
cleanup_local() {
  CUR="cleanup"
  local days; $UPLOAD && days="$FAILED_KEEP_DAYS" || days="$LOCAL_KEEP_DAYS"
  find "$BACKUP_DIR" -mindepth 2 -type f -name '*_backup_[0-9]*_[0-9]*.*' -mtime +"$days" -print -delete 2>/dev/null \
    | while read -r f; do blog "Đã xoá file local cũ: ${f#$BACKUP_DIR/}"; done
  find "$BACKUP_DIR" -mindepth 1 -type d -empty -delete 2>/dev/null
}

# ================= Chạy =================
USED=" $("$INFRA_DIR/scripts/project.sh" used | tr '\n' ' ') "
uses() { [[ "$USED" == *" $1 "* ]]; }
blog "===== Bắt đầu backup (upload=$UPLOAD, đích=$REMOTE_BASE, services đang dùng:${USED% }) ====="

if uses postgres; then
  backup_pg_globals
  for db in $(psql_admin -c "SELECT datname FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY 1"); do
    backup_pg_db "$db"
  done
fi
uses redis && backup_redis
uses rabbitmq && backup_rabbitmq
if uses minio && [[ "${BACKUP_MINIO:-auto}" != "false" ]]; then
  for f in "$PROJECTS_DIR"/*.env; do
    grep -q '^INFRA_SERVICES=.*minio' "$f" 2>/dev/null || continue
    b="$(grep -m1 '^S3_BUCKET=' "$f" | cut -d= -f2)"
    [[ -n "$b" ]] && backup_minio_bucket "$b"
  done
fi
[[ "$USED" == "  " ]] && blog "Chưa có project nào dùng service — không có gì để backup"
cleanup_local

if $UPLOAD && compgen -G "$BACKUP_DIR/dropped/*.sql.gz" >/dev/null; then
  CUR="dropped"; t0=$SECONDS
  out="$("$INFRA_DIR/scripts/dropped.sh" sync 2>&1)"; rc=$?
  while IFS= read -r l; do [[ -n "$l" ]] && blog "$l"; done <<<"$out"
  record "dropped" "$([[ $rc -eq 0 ]] && echo ok || echo failed)" 0 $((SECONDS - t0)) "$(tail -1 <<<"$out")"
fi

CUR="infra"
TOTAL=${#RESULTS[@]}
STATUS=$([[ $FAILED -eq 0 ]] && echo ok || echo failed)
{
  printf '{"host":"%s","started":"%s","finished":"%s","seconds":%d,"upload":%s,"remote":"%s","status":"%s","total":%d,"failed":%d,"items":[' \
    "$HOST_LABEL" "$DATE" "$(date +%Y%m%d_%H%M%S)" $((SECONDS - RUN_START)) "$UPLOAD" "$REMOTE_BASE" "$STATUS" "$TOTAL" "$FAILED"
  (IFS=,; printf '%s' "${RESULTS[*]}")
  printf ']}\n'
} > "$RESULT_FILE"

if [[ $FAILED -eq 0 ]]; then
  blog "===== Xong: $TOTAL/$TOTAL mục OK trong $((SECONDS - RUN_START))s ====="
  exit 0
else
  blog "===== FAILED: $FAILED/$TOTAL mục lỗi — xem $LOG_FILE ====="
  if [[ -n "${REPORT_TO:-}" && -n "${REPORT_SMTP_PASSWORD:-}" ]]; then
    # report.py: 0/1 = đã gửi (1 = hạ tầng có cảnh báo, luôn đúng khi backup lỗi), 2 = gửi thất bại
    python3 -I "$INFRA_DIR/scripts/report.py" --alert "Backup thất bại $FAILED/$TOTAL mục" >>"$LOG_FILE" 2>&1
    [[ $? -le 1 ]] && blog "Đã gửi mail cảnh báo" || blog "WARN: không gửi được mail cảnh báo"
  fi
  exit 1
fi
