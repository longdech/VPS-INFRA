#!/usr/bin/env bash
# Backup có mã hoá cho cấu hình bí mật (.env + projects/*.env), để dựng lại server mà không cần lưu tay.
#
# Cơ chế (không cần giữ mật khẩu trên server):
#   - config/recovery.pub      khoá công khai RSA-4096, nằm trên server + trong git, chỉ dùng để MÃ HOÁ
#   - <drive>/<host>/config/recovery.key.enc
#                              khoá bí mật, được khoá bằng MẬT KHẨU KHÔI PHỤC (scrypt) — chỉ lưu trên Drive
#   - mỗi đêm: nén .env + projects/ -> mã hoá AES-256 bằng khoá ngẫu nhiên -> khoá ngẫu nhiên mã hoá bằng recovery.pub
#   - khôi phục: tải về + nhập mật khẩu khôi phục -> giải mã khoá bí mật (chỉ trong RAM) -> giải mã cấu hình
#
#   recovery.sh setup                     tạo cặp khoá (hỏi mật khẩu khôi phục), upload khoá bí mật lên Drive
#   recovery.sh pack <file.tar>           tạo bản backup mã hoá (backup.sh gọi)
#   recovery.sh unpack <file.tar> <recovery.key.enc> <thư mục đích>   giải mã (hỏi mật khẩu)
#   recovery.sh verify                    thử giải mã bản mới nhất trên Drive (hỏi mật khẩu) — không ghi gì
#
# Không source lib.sh: unpack phải chạy được trên server mới chưa có .env.
# Mật khẩu đọc từ terminal; tự động hoá/test có thể dùng RECOVERY_PASSFILE=<file chứa mật khẩu>.
set -euo pipefail
INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUB="$INFRA_DIR/config/recovery.pub"
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
OAEP=(-pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256)
ENC=(-aes-256-cbc -pbkdf2 -iter 100000 -salt)

ok()   { printf '\033[1;32m ✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✘\033[0m %s\n' "$*" >&2; exit 1; }

env_val() { [[ -f "$INFRA_DIR/.env" ]] && grep -m1 "^$1=" "$INFRA_DIR/.env" | cut -d= -f2- | sed 's/[[:space:]]*#.*$//; s/^"//; s/"$//' || true; }
remote_dir() {  # <drive>/<host>/config
  local r h; r="${RECOVERY_REMOTE:-$(env_val BACKUP_RCLONE_REMOTE)}"; h="${RECOVERY_HOST:-$(env_val BACKUP_HOST_LABEL)}"
  echo "${r:-gdrive:infra_backups}/${h:-$(hostname -s)}/config"
}

read_pass() {  # read_pass <lời nhắc> -> in mật khẩu ra stdout
  if [[ -n "${RECOVERY_PASSFILE:-}" ]]; then head -1 "$RECOVERY_PASSFILE"; return; fi
  local p; read -rsp "$1" p </dev/tty; echo >/dev/tty; printf '%s' "$p"
}

cmd_setup() {
  local rdir; rdir="$(remote_dir)"
  rclone lsd "${rdir%%:*}:" >/dev/null 2>&1 || die "Chưa kết nối Google Drive (rclone config)"
  if [[ -f "$PUB" ]] && [[ "${1:-}" != "--force" ]]; then
    die "Đã có config/recovery.pub. Tạo lại (đổi mật khẩu) thì: make recovery-setup force=1 — các bản backup cấu hình CŨ vẫn cần mật khẩu CŨ"
  fi
  echo "Đặt MẬT KHẨU KHÔI PHỤC. Lưu nó vào password manager — mất mật khẩu thì không giải mã được bản backup cấu hình."
  local p1 p2; p1="$(read_pass "Mật khẩu khôi phục (≥ 12 ký tự): ")"; p2="$(read_pass "Nhập lại: ")"
  [[ "$p1" == "$p2" ]] || die "Hai lần nhập không khớp"
  [[ ${#p1} -ge 12 ]] || die "Mật khẩu quá ngắn (cần ≥ 12 ký tự)"

  local tmp; tmp="$(mktemp -d)"; trap "rm -rf '$tmp'" EXIT; chmod 700 "$tmp"
  # khoá bí mật không bao giờ ghi ra đĩa ở dạng chưa mã hoá
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 2>/dev/null \
    | openssl pkcs8 -topk8 -scrypt -passout fd:3 -out "$tmp/recovery.key.enc" 3<<<"$p1"
  openssl pkey -in "$tmp/recovery.key.enc" -passin fd:3 -pubout -out "$tmp/recovery.pub" 3<<<"$p1"

  # thử mã hoá/giải mã một vòng trước khi dùng
  echo roundtrip > "$tmp/t"
  openssl pkeyutl -encrypt -pubin -inkey "$tmp/recovery.pub" "${OAEP[@]}" -in "$tmp/t" -out "$tmp/t.enc"
  [[ "$(openssl pkeyutl -decrypt -inkey <(openssl pkey -in "$tmp/recovery.key.enc" -passin fd:3 3<<<"$p1") "${OAEP[@]}" -in "$tmp/t.enc")" == roundtrip ]] \
    || die "Kiểm tra mã hoá/giải mã thất bại"

  rclone copyto "$tmp/recovery.key.enc" "$rdir/recovery.key.enc" || die "Không upload được khoá lên Drive"
  [[ "$(rclone lsf --format s "$rdir/recovery.key.enc")" == "$(stat -c %s "$tmp/recovery.key.enc")" ]] || die "Khoá trên Drive không khớp"
  install -m 644 "$tmp/recovery.pub" "$PUB"
  ok "Đã tạo khoá. Khoá bí mật (đã khoá bằng mật khẩu) ở: $rdir/recovery.key.enc"
  ok "Khoá công khai: config/recovery.pub — nhớ commit vào git"
  echo "   Backup cấu hình sẽ chạy cùng backup đêm (hoặc chạy ngay: make backup)."
}

cmd_pack() {
  local out="${1:?thiếu file đích}"
  [[ -f "$PUB" ]] || die "Chưa có config/recovery.pub — chạy: make recovery-setup"
  local tmp k; tmp="$(mktemp -d)"; trap "rm -rf '$tmp'" EXIT; chmod 700 "$tmp"
  k="$(openssl rand -hex 32)"
  ( cd "$INFRA_DIR" && tar -czf - .env $(ls projects/*.env 2>/dev/null) ) \
    | openssl enc "${ENC[@]}" -pass fd:3 -out "$tmp/data.tar.gz.enc" 3<<<"$k"
  printf '%s' "$k" | openssl pkeyutl -encrypt -pubin -inkey "$PUB" "${OAEP[@]}" -out "$tmp/key.bin"
  cp "$PUB" "$tmp/recovery.pub"   # để biết bản này mã hoá bằng khoá nào
  tar -C "$tmp" -cf "$out" key.bin data.tar.gz.enc recovery.pub
  tar -tf "$out" | grep -qx data.tar.gz.enc || die "Tạo bản backup cấu hình thất bại"
}

decrypt_to() {  # decrypt_to <bundle.tar> <recovery.key.enc> <thư mục đích> <mật khẩu>
  local bundle="$1" keyenc="$2" dest="$3" pass="$4" tmp k
  tmp="$(mktemp -d)"; chmod 700 "$tmp"
  tar -C "$tmp" -xf "$bundle" key.bin data.tar.gz.enc || { rm -rf "$tmp"; die "File backup cấu hình hỏng"; }
  if ! k="$(openssl pkeyutl -decrypt -inkey <(openssl pkey -in "$keyenc" -passin fd:3 3<<<"$pass" 2>/dev/null) "${OAEP[@]}" -in "$tmp/key.bin" 2>/dev/null)" || [[ -z "$k" ]]; then
    rm -rf "$tmp"; die "Sai mật khẩu khôi phục (hoặc bản backup không thuộc khoá này)"
  fi
  mkdir -p "$dest"
  ( umask 077; openssl enc -d "${ENC[@]}" -pass fd:3 -in "$tmp/data.tar.gz.enc" 3<<<"$k" | tar -C "$dest" -xzf - ) \
    || { rm -rf "$tmp"; die "Giải mã dữ liệu thất bại"; }
  rm -rf "$tmp"
}

cmd_unpack() {
  local bundle="${1:?thiếu file backup}" keyenc="${2:?thiếu recovery.key.enc}" dest="${3:?thiếu thư mục đích}" pass
  pass="$(read_pass "Mật khẩu khôi phục: ")"
  decrypt_to "$bundle" "$keyenc" "$dest" "$pass"
}

cmd_verify() {
  local rdir latest tmp pass; rdir="$(remote_dir)"
  latest="$(rclone lsf --files-only --include 'config_backup_*' "$rdir" 2>/dev/null | sort | tail -1)"
  [[ -n "$latest" ]] || die "Chưa có bản backup cấu hình nào trên $rdir"
  tmp="$(mktemp -d)"; trap "rm -rf '$tmp'" EXIT; chmod 700 "$tmp"
  rclone copyto "$rdir/$latest" "$tmp/b.tar" && rclone copyto "$rdir/recovery.key.enc" "$tmp/k.enc" || die "Không tải được từ Drive"
  pass="$(read_pass "Mật khẩu khôi phục: ")"
  decrypt_to "$tmp/b.tar" "$tmp/k.enc" "$tmp/out" "$pass"
  ok "Giải mã được $latest: $(cd "$tmp/out" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')"
}

case "${1:-}" in
  setup)  shift; cmd_setup "$@" ;;
  pack)   shift; cmd_pack "$@" ;;
  unpack) shift; cmd_unpack "$@" ;;
  verify) cmd_verify ;;
  *) die "Dùng: recovery.sh setup [--force] | pack <file> | unpack <file> <key.enc> <dir> | verify" ;;
esac
