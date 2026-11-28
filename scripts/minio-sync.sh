#!/usr/bin/env bash
# Backup MinIO kiểu đồng bộ tăng dần: rclone đọc thẳng từ MinIO, chỉ upload file mới/đã sửa.
#
#   minio-sync.sh sync <bucket>      MinIO -> Drive <host>/minio/<bucket>/ (bản sao 1:1)
#                                    file bị xoá/ghi đè -> <host>/minio/_history/<bucket>/<thời điểm>/
#                                    giữ lịch sử BACKUP_MINIO_HISTORY_DAYS ngày
#   minio-sync.sh archive <bucket>   (trước khi xoá bucket) sync lần cuối rồi chuyển bản sao + lịch sử
#                                    sang <host>/dropped/minio/<bucket>_<thời điểm>/ — chuyển trên Drive, không upload lại
#   minio-sync.sh restore <bucket> [đường dẫn Drive]
#                                    Drive -> MinIO (mặc định từ <host>/minio/<bucket>), chỉ thêm/ghi đè, không xoá
#
# Exit: 0 OK · 1 lỗi · 3 chưa kết nối Drive
# Dòng cuối của sync: "RESULT bytes=<n> files=<n> copied=<n> moved=<n>" (backup.sh đọc dòng này)
source "$(dirname "$0")/lib.sh"
set -o pipefail
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

RCLONE_REMOTE="${BACKUP_RCLONE_REMOTE:-gdrive:infra_backups}"
REMOTE_BASE="$RCLONE_REMOTE/${BACKUP_HOST_LABEL:-$(hostname -s)}"
HIST_DAYS="${BACKUP_MINIO_HISTORY_DAYS:-30}"
STAMP="$(date +%Y%m%d_%H%M%S)"
RC=(--retries 3 --low-level-retries 10)

# Remote "inframinio" khai báo qua biến môi trường: không ghi file, không lộ secret trên dòng lệnh (ps)
export RCLONE_CONFIG_INFRAMINIO_TYPE=s3
export RCLONE_CONFIG_INFRAMINIO_PROVIDER=Minio
export RCLONE_CONFIG_INFRAMINIO_ENV_AUTH=false
export RCLONE_CONFIG_INFRAMINIO_ACCESS_KEY_ID="$MINIO_ROOT_USER"
export RCLONE_CONFIG_INFRAMINIO_SECRET_ACCESS_KEY="$MINIO_ROOT_PASSWORD"
export RCLONE_CONFIG_INFRAMINIO_ENDPOINT="http://127.0.0.1:9000"

have_remote() {
  command -v rclone >/dev/null 2>&1 && rclone listremotes 2>/dev/null | grep -qx "${RCLONE_REMOTE%%:*}:"
}

valid_bucket() { [[ "${1:-}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "Tên bucket không hợp lệ: '${1:-}'"; }

# Xoá thư mục lịch sử cũ hơn HIST_DAYS ngày (tên thư mục bắt đầu bằng YYYYMMDD)
prune_history() {
  local b="$1" cutoff d
  cutoff="$(date -d "-$HIST_DAYS days" +%Y%m%d)"
  { rclone lsf --dirs-only "$REMOTE_BASE/minio/_history/$b" 2>/dev/null || true; } | while IFS= read -r d; do   # chưa có lịch sử -> bỏ qua
    d="${d%/}"
    [[ "$d" =~ ^[0-9]{8}_ && "${d:0:8}" < "$cutoff" ]] || continue
    rclone purge "$REMOTE_BASE/minio/_history/$b/$d" 2>/dev/null && echo "Đã xoá lịch sử cũ: _history/$b/$d"
  done
}

cmd_sync() {
  local b="$1"; valid_bucket "$b"
  have_remote || { echo "Chưa kết nối Google Drive"; return 3; }
  local dest="$REMOTE_BASE/minio/$b" log
  log="$(mktemp)"; trap "rm -f '$log'" RETURN

  if ! rclone sync "inframinio:$b" "$dest" --backup-dir "$REMOTE_BASE/minio/_history/$b/$STAMP" \
         "${RC[@]}" --log-level INFO --stats 0 >"$log" 2>&1; then
    grep -E 'ERROR' "$log" | tail -3 || true
    echo "LỖI: sync bucket $b thất bại"
    return 1
  fi
  local copied moved
  copied="$(grep -c ': Copied' "$log" || true)"
  moved="$({ rclone lsf -R --files-only "$REMOTE_BASE/minio/_history/$b/$STAMP" 2>/dev/null || true; } | grep -c . || true)"

  # Kiểm tra: mọi file trong bucket đều có trên Drive, cùng kích thước (chỉ so danh sách, không tải file)
  if ! rclone check "inframinio:$b" "$dest" --size-only --one-way "${RC[@]}" >"$log" 2>&1; then
    grep -E 'ERROR|differ|not found' "$log" | tail -3 || true
    echo "LỖI: sau khi sync, Drive chưa khớp bucket $b"
    return 1
  fi
  prune_history "$b"

  local size bytes files
  size="$(rclone size --json "inframinio:$b" 2>/dev/null)"
  bytes="$(grep -o '"bytes":[0-9]*' <<<"$size" | cut -d: -f2)"
  files="$(grep -o '"count":[0-9]*' <<<"$size" | cut -d: -f2)"
  echo "Bucket $b: ${files:-0} file — chép mới/sửa $copied, chuyển vào lịch sử $moved"
  echo "RESULT bytes=${bytes:-0} files=${files:-0} copied=$copied moved=$moved"
}

cmd_archive() {
  local b="$1"; valid_bucket "$b"
  have_remote || return 3
  cmd_sync "$b" || return 1
  local to="$REMOTE_BASE/dropped/minio/${b}_$STAMP"
  rclone moveto "$REMOTE_BASE/minio/$b" "$to/files" "${RC[@]}" 2>/dev/null || { echo "LỖI: không chuyển được bản sao sang dropped/"; return 1; }
  if rclone lsf --max-depth 1 "$REMOTE_BASE/minio/_history/$b" 2>/dev/null | grep -q .; then
    rclone moveto "$REMOTE_BASE/minio/_history/$b" "$to/_history" "${RC[@]}" 2>/dev/null || echo "WARN: không chuyển được lịch sử của $b"
  fi
  rclone rmdirs "$REMOTE_BASE/minio" --leave-root 2>/dev/null || true
  echo "Đã lưu bucket $b trên Drive: $to"
}

cmd_restore() {
  local b="$1" from="${2:-}"; valid_bucket "$b"
  have_remote || die "Chưa kết nối Google Drive"
  from="${from:-$REMOTE_BASE/minio/$b}"
  rclone lsf --max-depth 1 "$from" >/dev/null 2>&1 || die "Không thấy $from trên Drive"
  mc_admin mb --ignore-existing "local/$b" >/dev/null
  log "Khôi phục $from -> MinIO bucket $b (chỉ thêm/ghi đè, không xoá file đang có)"
  rclone copy "$from" "inframinio:$b" "${RC[@]}" --progress
  ok "Xong. Nếu project chưa có quyền vào bucket: make reprovision"
}

case "${1:-}" in
  sync)    cmd_sync "${2:-}" ;;
  archive) cmd_archive "${2:-}" ;;
  restore) cmd_restore "${2:-}" "${3:-}" ;;
  *) die "Dùng: minio-sync.sh sync|archive|restore <bucket> [đường dẫn Drive]" ;;
esac
