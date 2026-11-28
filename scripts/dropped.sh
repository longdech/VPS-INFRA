#!/usr/bin/env bash
# Bản chụp ngay trước khi xoá dữ liệu (make drop / make disable): backups/dropped/*.gz
#   (postgres: <tên>_<ngày>.sql.gz · minio khi chưa có Drive: <bucket>_minio_<ngày>.tar.gz)
#   dropped.sh upload <file>   upload một file lên Drive ngay sau khi dump (gọi từ project.sh)
#   dropped.sh sync            upload file nào chưa có trên Drive; xoá bản trên VPS khi đã có trên Drive
#                              và cũ hơn BACKUP_DROPPED_LOCAL_DAYS ngày (gọi từ backup.sh hằng đêm)
# Trên Drive: <remote>/<host>/dropped/ — giữ vĩnh viễn, không xoay vòng.
# File chưa lên được Drive thì KHÔNG bao giờ bị xoá trên VPS.
source "$(dirname "$0")/lib.sh"
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

DROP_DIR="$BACKUP_DIR/dropped"
RCLONE_REMOTE="${BACKUP_RCLONE_REMOTE:-gdrive:infra_backups}"
REMOTE="$RCLONE_REMOTE/${BACKUP_HOST_LABEL:-$(hostname -s)}/dropped"
KEEP_DAYS="${BACKUP_DROPPED_LOCAL_DAYS:-30}"

have_remote() {
  command -v rclone >/dev/null 2>&1 && rclone listremotes 2>/dev/null | grep -qx "${RCLONE_REMOTE%%:*}:"
}

# Kích thước file trên Drive (rỗng nếu chưa có)
remote_size() { rclone lsf --format s "$REMOTE/$1" 2>/dev/null | head -1; }

upload_one() {
  local f="$1" name; name="$(basename "$f")"
  rclone copyto "$f" "$REMOTE/$name" 2>/dev/null || return 1
  [[ "$(remote_size "$name")" == "$(stat -c %s "$f")" ]]
}

cmd_upload() {
  local f="${1:?thiếu file}"
  if ! have_remote; then
    warn "Chưa kết nối Google Drive — bản dump chỉ nằm trên VPS: ${f#$INFRA_DIR/}"
    return 0
  fi
  if upload_one "$f"; then
    ok "Đã upload lên Drive: $REMOTE/$(basename "$f")"
  else
    warn "Upload lên Drive lỗi — bản dump vẫn ở ${f#$INFRA_DIR/}, backup đêm nay sẽ thử lại"
    return 1
  fi
}

cmd_sync() {
  shopt -s nullglob
  local files=("$DROP_DIR"/*.gz)
  ((${#files[@]})) || return 0
  have_remote || { echo "Chưa kết nối Drive — giữ ${#files[@]} file dropped trên VPS"; return 0; }

  local listing f name size up=0 fail=0 del=0 kept=0
  listing="$(rclone lsf --format sp "$REMOTE" 2>/dev/null || true)"   # "size;name"; chưa có thư mục/lỗi -> rỗng
  for f in "${files[@]}"; do
    name="$(basename "$f")"; size="$(stat -c %s "$f")"
    if ! grep -qxF "$size;$name" <<<"$listing"; then
      if upload_one "$f"; then echo "Đã upload: dropped/$name"; up=$((up + 1))
      else echo "LỖI upload: dropped/$name (giữ lại trên VPS)"; fail=$((fail + 1)); continue; fi
    fi
    if [[ -n "$(find "$f" -mtime +"$KEEP_DAYS" 2>/dev/null)" ]]; then
      rm -f "$f"; echo "Đã xoá bản trên VPS (đã có trên Drive, cũ hơn $KEEP_DAYS ngày): $name"; del=$((del + 1))
    else
      kept=$((kept + 1))
    fi
  done
  echo "dropped: ${#files[@]} file, upload $up, lỗi $fail, xoá local $del, còn giữ local $kept"
  ((fail == 0))
}

case "${1:-}" in
  upload) shift; cmd_upload "$@" ;;
  sync) cmd_sync ;;
  *) die "Dùng: dropped.sh upload <file> | sync" ;;
esac
