#!/usr/bin/env bash
# Quản lý project trên hạ tầng dùng chung — mỗi project chỉ bật những service cần dùng.
#
#   ./infra new     <name> [--services postgres,redis,...] [--redis-full]
#   ./infra enable  <name> [service...] [--redis-full]     # không truyền service -> hiện menu chọn
#   ./infra grant-createrole  <name>   # cho user postgres của project tạo role con (repo tự quyết role gì)
#   ./infra revoke-createrole <name>   # thu lại quyền đó (role con đã tạo vẫn giữ)
#   ./infra disable <name> <service...> [--yes]
#   ./infra drop    <name> [--yes]
#   ./infra info    <name>
#   ./infra list
#
# Credentials: projects/<name>.env — mỗi service một khối "# >>> svc ... # <<< svc".
# Dòng INFRA_SERVICES=... trong file là nguồn sự thật về service project đang dùng.
source "$(dirname "$0")/lib.sh"

ALL_SERVICES=(postgres redis rabbitmq minio)
declare -A SVC_DESC=(
  [postgres]="PostgreSQL — database"
  [redis]="Redis — cache, queue, session"
  [rabbitmq]="RabbitMQ — message queue"
  [minio]="MinIO — lưu file (S3)"
)
DEFAULT_SERVICES="postgres,redis"

env_file() { echo "$PROJECTS_DIR/$1.env"; }
bucket_of() { echo "${1//_/-}"; }

is_service() { [[ " ${ALL_SERVICES[*]} " == *" $1 "* ]]; }

containers_of() {  # service của project -> các container compose cần chạy
  local s; for s in "$@"; do echo "$s"; [[ "$s" == redis ]] && echo redis-cache; done
}

# ======================================================= Dọn dẹp khi tạo service lỗi giữa chừng
# create_<svc> đặt _ROLLBACK (lệnh xoá phần vừa tạo) ngay sau khi kiểm tra xong, trước khi tạo gì.
# Nếu script thoát khi đang tạo (lỗi, Ctrl-C) -> chạy _ROLLBACK, và với `new`: xoá file .env nếu chưa bật được service nào.
_ENABLING="" _ENABLE_PROJECT="" _ROLLBACK="" _ENABLE_TMP="" _NEW_PROJECT=""
_on_exit() {
  local rc=$?
  [[ -n "$_ENABLE_TMP" ]] && rm -f "$_ENABLE_TMP"
  if [[ -n "$_ENABLING" ]]; then
    warn "Tạo $_ENABLING cho '$_ENABLE_PROJECT' thất bại (xem lỗi ở trên)."
    if [[ -n "$_ROLLBACK" ]]; then
      (set +e; eval "$_ROLLBACK") >/dev/null 2>&1 </dev/null   # từng bước có thể lỗi vì chưa kịp tạo — bỏ qua
      warn "Đã dọn phần $_ENABLING tạo dở."
    fi
    if [[ -n "$_NEW_PROJECT" && -z "$(project_services "$_NEW_PROJECT")" ]]; then
      rm -f "$(env_file "$_NEW_PROJECT")"
      warn "Đã huỷ project '$_NEW_PROJECT' (chưa bật được service nào). Sửa lỗi rồi chạy lại: make new $_NEW_PROJECT"
    else
      warn "Service đã bật vẫn giữ ($(project_services "$_ENABLE_PROJECT")). Bật tiếp: make enable $_ENABLE_PROJECT"
    fi
  fi
  exit "$rc"
}
trap _on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

project_services() {  # in danh sách service (cách nhau bằng dấu cách)
  local f; f="$(env_file "$1")"
  [[ -f "$f" ]] || return 0
  grep -m1 '^INFRA_SERVICES=' "$f" | cut -d= -f2 | tr ',' ' '
}

has_service() { [[ " $(project_services "$1") " == *" $2 "* ]]; }

set_project_services() {  # set_project_services <name> <svc...>  (giữ thứ tự chuẩn)
  local name="$1"; shift
  local out=() s
  for s in "${ALL_SERVICES[@]}"; do [[ " $* " == *" $s "* ]] && out+=("$s"); done
  local csv; csv="$(IFS=,; echo "${out[*]}")"
  sed_i "s/^INFRA_SERVICES=.*/INFRA_SERVICES=$csv/" "$(env_file "$name")"
}

append_block() {  # append_block <name> <svc> <nội dung>
  printf '\n# >>> %s\n%s\n# <<< %s\n' "$2" "$3" "$2" >> "$(env_file "$1")"
}

remove_block() {   # xoá khối service rồi gộp các dòng trống liên tiếp (cat -s; BSD sed không chạy được N/D như GNU)
  local f; f="$(env_file "$1")"
  sed_i "/^# >>> $2\$/,/^# <<< $2\$/d" "$f"
  local t; t="$(cat -s "$f")"; printf '%s\n' "$t" > "$f"
}

# ======================================================= Menu tick chọn
# choose_services <mặc định chọn csv> <đã bật csv (khoá)>  -> in ra service mới được chọn
choose_services() {
  local defaults="$1" locked_csv="${2:-}"
  local n=${#ALL_SERVICES[@]} cur=0 i key rest
  local -a sel locked
  for i in "${!ALL_SERVICES[@]}"; do
    local s="${ALL_SERVICES[i]}"
    locked[i]=0; sel[i]=0
    [[ ",$defaults," == *",$s,"* ]] && sel[i]=1
    [[ ",$locked_csv," == *",$s,"* ]] && { locked[i]=1; sel[i]=1; }
  done

  exec 3>/dev/tty
  printf '\n  \033[2m↑/↓ di chuyển · Space chọn/bỏ · a chọn hết · Enter xác nhận · q huỷ\033[0m\n\n' >&3
  _draw() {
    local j mark ptr
    for j in "${!ALL_SERVICES[@]}"; do
      [[ $j -eq $cur ]] && ptr=$'\033[1;36m❯\033[0m' || ptr=' '
      if (( locked[j] )); then mark=$'\033[2m[✔]\033[0m'
      elif (( sel[j] )); then mark=$'\033[1;32m[✔]\033[0m'
      else mark='[ ]'; fi
      printf '\r\033[K  %s %s %-9s \033[2m%s\033[0m%s\n' "$ptr" "$mark" "${ALL_SERVICES[j]}" "${SVC_DESC[${ALL_SERVICES[j]}]}" \
        "$( (( locked[j] )) && printf ' \033[2m(đã bật)\033[0m')" >&3
    done
    return 0
  }
  printf '\033[?25l' >&3   # ẩn con trỏ
  trap 'printf "\033[?25h" >&3' RETURN
  _draw
  while true; do
    IFS= read -rsn1 key </dev/tty
    case "$key" in
      $'\x1b')
        IFS= read -rsn2 -t 0.05 rest </dev/tty || true
        case "$rest" in '[A') cur=$(( (cur - 1 + n) % n ));; '[B') cur=$(( (cur + 1) % n ));; esac ;;
      k) cur=$(( (cur - 1 + n) % n )) ;;
      j) cur=$(( (cur + 1) % n )) ;;
      ' ') (( locked[cur] )) || sel[cur]=$(( 1 - sel[cur] )) ;;
      a) local all=1; for i in "${!ALL_SERVICES[@]}"; do (( locked[i] || sel[i] )) || all=0; done
         for i in "${!ALL_SERVICES[@]}"; do (( locked[i] )) || sel[i]=$(( 1 - all )); done ;;
      q|Q) printf '\n' >&3; return 1 ;;
      '') break ;;
    esac
    printf '\033[%dA' "$n" >&3
    _draw
  done
  printf '\n' >&3
  local out=()
  for i in "${!ALL_SERVICES[@]}"; do (( sel[i] && !locked[i] )) && out+=("${ALL_SERVICES[i]}"); done
  echo "${out[*]}"
}

# ======================================================= Tạo / xoá từng service
# Mỗi hàm create in ra khối biến môi trường (stdout), log ra stderr.

create_postgres() {
  local name="$1" pass exists; pass="$(gen_secret)"
  exists="$(psql_admin -c "SELECT 'role' FROM pg_roles WHERE rolname='$name' UNION ALL SELECT 'database' FROM pg_database WHERE datname='$name'")"
  [[ -z "$exists" ]] || die "Postgres đã có $(echo $exists | sed 's/ / + /') tên '$name' (sót từ lần tạo trước?) — kiểm tra rồi xoá tay nếu không dùng"
  _ROLLBACK="psql_admin -c 'DROP DATABASE IF EXISTS \"$name\" WITH (FORCE);' -c 'DROP ROLE IF EXISTS \"$name\";'"
  psql_admin >/dev/null <<SQL
CREATE ROLE "$name" LOGIN PASSWORD '$pass';
CREATE DATABASE "$name" OWNER "$name";
REVOKE ALL ON DATABASE "$name" FROM PUBLIC;
SQL
  dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$name" -q \
    -c "ALTER SCHEMA public OWNER TO \"$name\"; REVOKE ALL ON SCHEMA public FROM PUBLIC;" >/dev/null
  ok "postgres: database + user '$name'" >&2
  cat <<EOF
DATABASE_URL=postgresql://$name:$pass@postgres:5432/$name
DB_HOST=postgres
DB_PORT=5432
DB_DATABASE=$name
DB_USERNAME=$name
DB_PASSWORD=$pass
EOF
}

# Role con do user của project tạo ra (Postgres >= 16 tự cấp ADMIN OPTION cho người tạo).
# Bỏ qua role trùng tên một project khác — không bao giờ đụng tới tài khoản của project khác.
pg_subroles() {
  local name="$1" r
  psql_admin -c "SELECT r.rolname FROM pg_auth_members m
                   JOIN pg_roles r ON r.oid = m.roleid JOIN pg_roles p ON p.oid = m.member
                  WHERE p.rolname = '$name' AND m.admin_option AND NOT r.rolsuper ORDER BY 1" |
  while read -r r; do [[ -n "$r" && ! -f "$(env_file "$r")" ]] && echo "$r"; done
  return 0
}

drop_postgres() {
  local name="$1"
  mkdir -p "$BACKUP_DIR/dropped"
  local f="$BACKUP_DIR/dropped/${name}_$(date +%Y%m%d_%H%M%S).sql.gz"
  ( umask 077; : > "$f" )                                  # dump chứa dữ liệu thật -> chỉ owner đọc được
  if dc exec -T postgres pg_dump -U "$POSTGRES_USER" -d "$name" 2>/dev/null | gzip > "$f" && gzip -dc "$f" | tail -n 5 | grep -q "dump complete"; then
    ok "postgres: đã dump trước khi xoá -> backups/dropped/$(basename "$f")"
  else
    rm -f "$f"; warn "postgres: không dump được (DB có thể không tồn tại)"
  fi
  local subs r; subs="$(pg_subroles "$name")"
  psql_admin -c "DROP DATABASE IF EXISTS \"$name\" WITH (FORCE);" >/dev/null
  for r in $subs; do   # role con chỉ có quyền trong database vừa xoá -> xoá được ngay
    psql_admin -c "DROP ROLE IF EXISTS \"$r\";" >/dev/null 2>&1 && ok "postgres: đã xoá role con '$r'" \
      || warn "postgres: không xoá được role con '$r' (còn quyền/đối tượng ở database khác?) — xoá tay"
  done
  psql_admin -c "DROP ROLE IF EXISTS \"$name\";" >/dev/null
  ok "postgres: đã xoá"
}

create_redis() {
  local name="$1" full="${2:-false}" pass keys chans; pass="$(gen_secret)"
  if [[ "$full" == true ]]; then keys="~*"; chans="&*"; else keys="~$name:*"; chans="&$name:*"; fi
  _ROLLBACK="redis_admin ACL DELUSER $name; redis_cache_admin ACL DELUSER $name; redis_admin ACL SAVE; redis_cache_admin ACL SAVE"
  redis_both ACL SETUSER "$name" reset on ">$pass" "$keys" "$chans" +@all -@admin -@dangerous +info >/dev/null
  redis_both ACL SAVE >/dev/null
  ok "redis: ACL user '$name' trên redis + redis-cache (keys $keys)" >&2
  cat <<EOF
$([[ "$full" == true ]] || echo "# BẮT BUỘC dùng key prefix \"$name:\"")
# Hàng đợi + dữ liệu cần giữ (đầy thì từ chối ghi, không mất dữ liệu)
REDIS_URL=redis://$name:$pass@redis:6379/0
REDIS_HOST=redis
REDIS_PORT=6379
REDIS_USERNAME=$name
REDIS_PASSWORD=$pass
REDIS_PREFIX=$([[ "$full" == true ]] || echo "$name:")
# Cache + session (đầy thì tự xoá key ít dùng nhất) — cùng user/mật khẩu
REDIS_CACHE_URL=redis://$name:$pass@redis-cache:6379/0
REDIS_CACHE_HOST=redis-cache
REDIS_CACHE_PORT=6379
EOF
}

drop_redis() {
  local name="$1" n=0 svc c
  for svc in redis redis-cache; do
    if ! dc exec -T "$svc" redis-cli --no-auth-warning ACL GETUSER "$name" 2>/dev/null | grep -q '~\*'; then   # chỉ xoá key khi user bị giới hạn prefix
      # xoá hàng loạt ngay trong container (SCAN -> UNLINK từng lô 500 key)
      c="$(dc exec -T "$svc" sh -c 'redis-cli --no-auth-warning --scan --count 1000 --pattern "$0" | tr "\n" "\0" \
            | xargs -0 -r -n 500 redis-cli --no-auth-warning UNLINK | awk "{s+=\$1} END {print s+0}"' "$name:*" </dev/null)"
      n=$((n + ${c:-0}))
    fi
    dc exec -T "$svc" redis-cli --no-auth-warning ACL DELUSER "$name" >/dev/null </dev/null
    dc exec -T "$svc" redis-cli --no-auth-warning ACL SAVE >/dev/null </dev/null
  done
  ok "redis: đã xoá user trên redis + redis-cache (và $n key '$name:*')"
}

create_rabbitmq() {
  local name="$1" pass vhosts users; pass="$(gen_secret)"
  vhosts="$(rmq list_vhosts --no-table-headers name)"; users="$(rmq list_users --no-table-headers)"
  grep -qx "$name" <<<"$vhosts" && die "RabbitMQ đã có vhost '$name' (sót từ lần tạo trước?) — kiểm tra rồi xoá tay nếu không dùng"
  awk '{print $1}' <<<"$users" | grep -qx "$name" && die "RabbitMQ đã có user '$name' (sót từ lần tạo trước?) — kiểm tra rồi xoá tay nếu không dùng"
  _ROLLBACK="rmq delete_vhost $name; rmq delete_user $name"
  rmq add_vhost "$name" >/dev/null
  rmq add_user "$name" "$pass" >/dev/null
  rmq set_permissions -p "$name" "$name" ".*" ".*" ".*" >/dev/null
  ok "rabbitmq: vhost + user '$name'" >&2
  cat <<EOF
AMQP_URL=amqp://$name:$pass@rabbitmq:5672/$name
RABBITMQ_HOST=rabbitmq
RABBITMQ_PORT=5672
RABBITMQ_VHOST=$name
RABBITMQ_USER=$name
RABBITMQ_PASSWORD=$pass
EOF
}

drop_rabbitmq() {
  rmq delete_vhost "$1" 2>/dev/null || true
  rmq delete_user "$1" 2>/dev/null || true
  ok "rabbitmq: đã xoá vhost + user"
}

create_minio() {
  local name="$1" bucket secret; bucket="$(bucket_of "$1")"; secret="$(gen_secret)"
  _ROLLBACK="mc_admin admin user remove local $name; mc_admin admin policy remove local $name-rw; dc exec -T minio rm -f /tmp/policy-$name.json"
  mc_admin ls "local/$bucket" >/dev/null 2>&1 \
    || _ROLLBACK="$_ROLLBACK; mc_admin rb local/$bucket"   # bucket mới tạo -> xoá (rb không --force: chỉ xoá khi rỗng)
  printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*"],"Resource":["arn:aws:s3:::%s","arn:aws:s3:::%s/*"]}]}' \
    "$bucket" "$bucket" | dc exec -T minio sh -c "cat > /tmp/policy-$name.json"
  mc_admin mb --ignore-existing "local/$bucket" >/dev/null
  mc_admin admin user add local "$name" "$secret" >/dev/null
  mc_admin admin policy create local "$name-rw" "/tmp/policy-$name.json" >/dev/null
  mc_admin admin policy attach local "$name-rw" --user "$name" >/dev/null
  dc exec -T minio rm -f "/tmp/policy-$name.json"
  ok "minio: bucket '$bucket' + access key" >&2
  cat <<EOF
S3_ENDPOINT=http://minio:9000
S3_REGION=us-east-1
S3_BUCKET=$bucket
S3_ACCESS_KEY=$name
S3_SECRET_KEY=$secret
S3_FORCE_PATH_STYLE=true
EOF
}

# Chụp bucket trước khi xoá: nén ra backups/dropped/<bucket>_minio_<ngày>.tar.gz. Chụp lỗi -> KHÔNG xoá.
# Image minio không có tar -> mirror ra thư mục trong container rồi docker cp | gzip.
snapshot_minio() {
  local bucket="$1" tmpd="/tmp/mirror-$bucket" f
  mkdir -p "$BACKUP_DIR/dropped"; f="$BACKUP_DIR/dropped/${bucket}_minio_$(date +%Y%m%d_%H%M%S).tar.gz"
  ( umask 077; : > "$f" )
  if dc exec -T minio sh -c "rm -rf $tmpd && mkdir -p $tmpd" \
     && mc_admin mirror --quiet --overwrite "local/$bucket" "$tmpd" >/dev/null \
     && docker cp "infra-minio:$tmpd/." - | gzip > "$f" && gzip -t "$f"; then
    dc exec -T minio rm -rf "$tmpd"
    ok "minio: đã nén bucket -> backups/dropped/$(basename "$f")"
    return 0
  fi
  dc exec -T minio rm -rf "$tmpd"; rm -f "$f"; return 1
}

drop_minio() {
  local name="$1" bucket; bucket="$(bucket_of "$1")"
  if mc_admin ls "local/$bucket" >/dev/null 2>&1; then
    snapshot_minio "$bucket" || die "minio: không nén được bucket '$bucket' — CHƯA xoá."
  fi
  mc_admin rb --force "local/$bucket" >/dev/null 2>&1 || true
  mc_admin admin user remove local "$name" >/dev/null 2>&1 || true
  mc_admin admin policy remove local "$name-rw" >/dev/null 2>&1 || true
  ok "minio: đã xoá bucket '$bucket' + access key"
}

# ======================================================= Reprovision
# Dựng lại tài khoản (user, quyền, vhost, bucket) của project từ projects/<tên>.env, GIỮ NGUYÊN mật khẩu cũ.
# Dùng khi dựng lại server hoặc lỡ mất volume: app không phải sửa .env. Chạy lại nhiều lần không sao.
env_get() { grep -m1 "^$2=" "$(env_file "$1")" | cut -d= -f2-; }

reprov_postgres() {
  local name="$1" pass attr=NOCREATEROLE; pass="$(env_get "$name" DB_PASSWORD)"; [[ -n "$pass" ]] || { warn "postgres: thiếu DB_PASSWORD"; return 1; }
  [[ "$(env_get "$name" DB_CREATEROLE)" == true ]] && attr=CREATEROLE
  if [[ -n "$(psql_admin -c "SELECT 1 FROM pg_roles WHERE rolname='$name'")" ]]; then
    psql_admin -c "ALTER ROLE \"$name\" LOGIN $attr PASSWORD '$pass';" >/dev/null
  else
    psql_admin -c "CREATE ROLE \"$name\" LOGIN $attr PASSWORD '$pass';" >/dev/null
  fi
  [[ "$attr" == CREATEROLE ]] && psql_admin -c "ALTER ROLE \"$name\" SET createrole_self_grant = 'set, inherit';" >/dev/null
  # Role con (migrator, app, readonly...) không có mật khẩu trong projects/*.env -> repo tự tạo lại
  [[ "$attr" == CREATEROLE ]] && ok "postgres: '$name' có CREATEROLE — role con: $(pg_subroles "$name" | xargs | sed 's/^$/(chưa có)/')"
  if [[ -z "$(psql_admin -c "SELECT 1 FROM pg_database WHERE datname='$name'")" ]]; then
    psql_admin -c "CREATE DATABASE \"$name\" OWNER \"$name\";" -c "REVOKE ALL ON DATABASE \"$name\" FROM PUBLIC;" >/dev/null
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$name" -q \
      -c "ALTER SCHEMA public OWNER TO \"$name\"; REVOKE ALL ON SCHEMA public FROM PUBLIC;" >/dev/null
    ok "postgres: user + database '$name' (database TRỐNG)"
  else
    ok "postgres: user '$name' (database đã có)"
  fi
}

reprov_redis() {
  local name="$1" pass prefix keys chans
  pass="$(env_get "$name" REDIS_PASSWORD)"; [[ -n "$pass" ]] || { warn "redis: thiếu REDIS_PASSWORD"; return 1; }
  prefix="$(env_get "$name" REDIS_PREFIX)"
  if [[ -z "$prefix" ]]; then keys="~*"; chans="&*"; else keys="~$name:*"; chans="&$name:*"; fi
  redis_both ACL SETUSER "$name" reset on ">$pass" "$keys" "$chans" +@all -@admin -@dangerous +info >/dev/null
  redis_both ACL SAVE >/dev/null
  ok "redis: user '$name' trên redis + redis-cache (keys $keys)"
}

reprov_rabbitmq() {
  local name="$1" pass; pass="$(env_get "$name" RABBITMQ_PASSWORD)"; [[ -n "$pass" ]] || { warn "rabbitmq: thiếu RABBITMQ_PASSWORD"; return 1; }
  rmq add_vhost "$name" >/dev/null 2>&1 || true
  if rmq list_users | awk '{print $1}' | grep -qx "$name"; then
    printf '%s' "$pass" | rmq change_password "$name" --stdin >/dev/null 2>&1 || rmq change_password "$name" "$pass" >/dev/null
  else
    rmq add_user "$name" "$pass" >/dev/null
  fi
  rmq set_permissions -p "$name" "$name" ".*" ".*" ".*" >/dev/null
  ok "rabbitmq: vhost + user '$name'"
}

reprov_minio() {
  local name="$1" bucket secret
  bucket="$(env_get "$name" S3_BUCKET)"; secret="$(env_get "$name" S3_SECRET_KEY)"
  [[ -n "$bucket" && -n "$secret" ]] || { warn "minio: thiếu S3_BUCKET/S3_SECRET_KEY"; return 1; }
  printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*"],"Resource":["arn:aws:s3:::%s","arn:aws:s3:::%s/*"]}]}' \
    "$bucket" "$bucket" | dc exec -T minio sh -c "cat > /tmp/policy-$name.json"
  mc_admin mb --ignore-existing "local/$bucket" >/dev/null
  mc_admin admin user add local "$name" "$secret" >/dev/null
  mc_admin admin policy create local "$name-rw" "/tmp/policy-$name.json" >/dev/null
  mc_admin admin policy attach local "$name-rw" --user "$name" >/dev/null 2>&1 || true   # đã gắn rồi thì báo lỗi, bỏ qua
  dc exec -T minio rm -f "/tmp/policy-$name.json"
  ok "minio: bucket '$bucket' + access key '$name'"
}

cmd_reprovision() {
  local names=("$@") f n s fail=0
  if ((${#names[@]} == 0)); then
    for f in "$PROJECTS_DIR"/*.env; do [[ -f "$f" ]] && names+=("$(basename "$f" .env)"); done
  fi
  ((${#names[@]})) || { echo "(chưa có project nào trong projects/)"; return 0; }
  for n in "${names[@]}"; do
    require_project "$n"
    log "$n: $(project_services "$n")"
    for s in $(project_services "$n"); do "reprov_$s" "$n" || fail=1; done
  done
  ((fail == 0)) || die "Có service dựng lại lỗi — xem cảnh báo ở trên"
}

# ======================================================= Lệnh
parse_services_arg() {  # "a,b c" -> kiểm tra hợp lệ, in ra "a b c"
  local s out=()
  for s in $(echo "$1" | tr ',' ' '); do
    is_service "$s" || die "Service không hợp lệ: '$s' (có: ${ALL_SERVICES[*]})"
    out+=("$s")
  done
  echo "${out[*]}"
}

enable_services() {  # enable_services <name> <redis_full> <svc...>
  local name="$1" full="$2"; shift 2
  local s current; current="$(project_services "$name")"
  require_ready $(containers_of "$@")         # container chưa healthy -> dừng trước khi tạo gì
  _ENABLE_TMP="$(mktemp)"; _ENABLE_PROJECT="$name"
  for s in "$@"; do
    if [[ " $current " == *" $s "* ]]; then warn "$s đã bật — bỏ qua"; continue; fi
    _ENABLING="$s"; _ROLLBACK=""             # lỗi từ đây -> _on_exit dọn phần tạo dở
    "create_$s" "$name" "$full" > "$_ENABLE_TMP"   # lệnh đơn -> set -e dừng ngay nếu lỗi
    append_block "$name" "$s" "$(cat "$_ENABLE_TMP")"
    current="$current $s"
    set_project_services "$name" $current
    _ENABLING=""; _ROLLBACK=""
  done
  rm -f "$_ENABLE_TMP"; _ENABLE_TMP=""
}

cmd_new() {
  local name="${1:-}"; shift || true
  local services="" full=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --services) services="$(parse_services_arg "${2:-}")"; shift ;;
      --services=*) services="$(parse_services_arg "${1#*=}")" ;;
      --redis-full) full=true ;;
      *) die "Tham số không hợp lệ: $1" ;;
    esac
    shift
  done
  validate_name "$name"
  [[ -f "$(env_file "$name")" ]] && die "Project '$name' đã tồn tại — dùng: ./infra enable $name"

  if [[ -z "$services" ]]; then
    [[ -t 0 ]] || die "Không có terminal để hiện menu — dùng: ./infra new $name --services postgres,redis"
    printf '\033[1mChọn service cho project \033[36m%s\033[0m' "$name"
    services="$(choose_services "$DEFAULT_SERVICES")" || die "Huỷ."
  fi
  [[ -n "$services" ]] || die "Chưa chọn service nào."
  require_ready $(containers_of $services)   # kiểm tra trước khi ghi file -> không để lại project rỗng

  log "Tạo project '$name': $services"
  umask 077
  cat > "$(env_file "$name")" <<EOF
# ===== Infra credentials cho project: $name =====
# Tạo lúc $(date '+%Y-%m-%d %H:%M:%S'). Copy các dòng cần thiết vào .env của repo.
# Host bên dưới là tên service trong Docker network "infra".
# App chạy thẳng trên macOS (không trong Docker): host = localhost; riêng redis-cache dùng port 6380.
# Bật thêm service: ./infra enable $name   ·   Tắt: ./infra disable $name <service>
INFRA_PROJECT=$name
INFRA_SERVICES=
EOF
  _NEW_PROJECT="$name"                       # lỗi khi tạo service -> _on_exit xoá file nếu chưa bật được gì
  enable_services "$name" "$full" $services
  echo; ok "Xong. Credentials: $(env_file "$name")"; echo
  cat "$(env_file "$name")"
}

require_project() {
  validate_name "${1:-}"
  [[ -f "$(env_file "$1")" ]] || die "Không có project '$1' (./infra list)"
}

cmd_enable() {
  local name="${1:-}"; shift || true
  require_project "$name"
  local services=() full=false current
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --redis-full) full=true ;;
      *) services+=($(parse_services_arg "$1")) ;;
    esac
    shift
  done
  current="$(project_services "$name")"
  if [[ ${#services[@]} -eq 0 ]]; then
    [[ -t 0 ]] || die "Không có terminal — dùng: ./infra enable $name <service...>"
    printf '\033[1mBật thêm service cho \033[36m%s\033[0m' "$name"
    local picked; picked="$(choose_services "" "$(echo "$current" | tr ' ' ',')")" || die "Huỷ."
    services=($picked)
  fi
  local s new=()
  for s in "${services[@]}"; do
    if [[ " $current " == *" $s "* ]]; then warn "$s đã bật — bỏ qua"; else new+=("$s"); fi
  done
  services=("${new[@]}")
  [[ ${#services[@]} -gt 0 ]] || { warn "Không có service mới nào để bật."; exit 0; }

  log "Bật cho '$name': ${services[*]}"
  enable_services "$name" "$full" "${services[@]}"
  echo; ok "Đã cập nhật $(env_file "$name") — copy các biến mới vào .env của repo rồi restart app:"; echo
  for s in "${services[@]}"; do sed -n "/^# >>> $s\$/,/^# <<< $s\$/p" "$(env_file "$name")"; done
}

cmd_disable() {
  local name="${1:-}"; shift || true
  require_project "$name"
  local services=() yes=false s current
  for s in "$@"; do
    [[ "$s" == "--yes" ]] && { yes=true; continue; }
    services+=($(parse_services_arg "$s"))
  done
  [[ ${#services[@]} -gt 0 ]] || die "Dùng: ./infra disable $name <service...>"
  current="$(project_services "$name")"
  for s in "${services[@]}"; do [[ " $current " == *" $s "* ]] || die "Project '$name' chưa bật $s"; done
  if ! $yes; then
    warn "Sẽ XOÁ dữ liệu của '$name' trên: ${services[*]} (postgres và minio được nén vào backups/dropped/ trước khi xoá; redis/rabbitmq thì không)."
    read -rp "Gõ lại tên project để xác nhận: " c; [[ "$c" == "$name" ]] || die "Huỷ."
  fi
  for s in "${services[@]}"; do
    log "Tắt $s"
    "drop_$s" "$name"
    remove_block "$name" "$s"
    current="$(echo " $current " | sed "s/ $s / /")"
    set_project_services "$name" $current
  done
  ok "Đã tắt: ${services[*]} — nhớ xoá các biến tương ứng trong .env của repo."
}

cmd_drop() {
  local name="${1:-}"; require_project "$name"
  local services; services="$(project_services "$name")"
  if [[ "${2:-}" != "--yes" ]]; then
    warn "Sẽ XOÁ VĨNH VIỄN project '$name' và dữ liệu trên: ${services:-(không có service)}"
    read -rp "Gõ lại tên project để xác nhận: " c; [[ "$c" == "$name" ]] || die "Huỷ."
  fi
  local s; for s in $services; do log "$s"; "drop_$s" "$name"; done
  rm -f "$(env_file "$name")"
  ok "Đã xoá project '$name'"
}

# Cấp / thu quyền CREATEROLE cho user postgres của project. Repo tự tạo role con nó cần (migrator, app, readonly...).
# Postgres >= 16: user chỉ sửa/xoá/grant được role do chính nó tạo, không tạo được superuser, không cấp được pg_* .
# createrole_self_grant: người tạo tự là thành viên (SET, INHERIT) của role con -> ALTER DEFAULT PRIVILEGES FOR ROLE ... chạy được.
cmd_createrole() {
  local action="$1" name="${2:-}" f subs
  require_project "$name"
  has_service "$name" postgres || die "Project '$name' chưa bật postgres"
  f="$(env_file "$name")"
  if [[ "$action" == grant ]]; then
    psql_admin -c "ALTER ROLE \"$name\" CREATEROLE;" -c "ALTER ROLE \"$name\" SET createrole_self_grant = 'set, inherit';" >/dev/null
  else
    psql_admin -c "ALTER ROLE \"$name\" NOCREATEROLE;" -c "ALTER ROLE \"$name\" RESET createrole_self_grant;" >/dev/null
  fi
  local val; [[ "$action" == grant ]] && val=true || val=false
  if grep -q '^DB_CREATEROLE=' "$f"; then sed_i "s/^DB_CREATEROLE=.*/DB_CREATEROLE=$val/" "$f"
  else sed_i "/^DB_PASSWORD=/a\\
DB_CREATEROLE=$val
" "$f"; fi   # reprovision đọc dòng này (BSD sed không hiểu \n trong phần thay thế)
  subs="$(pg_subroles "$name" | xargs)"
  if [[ "$action" == grant ]]; then
    ok "postgres: '$name' được tạo role con${subs:+ (đang có: $subs)}"
    echo "   Đặt tên role con bắt đầu bằng '${name}_' để không trùng tên project khác."
    echo "   Mật khẩu role con không lưu trong projects/$name.env — giữ trong .env của repo."
  else
    ok "postgres: đã thu CREATEROLE của '$name'${subs:+ — role con vẫn giữ, vẫn đăng nhập được: $subs}"
  fi
}

cmd_list() {
  local f found=false
  printf '%-24s' "PROJECT"; for s in "${ALL_SERVICES[@]}"; do printf '%-10s' "$s"; done; echo
  for f in "$PROJECTS_DIR"/*.env; do
    [[ -f "$f" ]] || continue; found=true
    local name; name="$(basename "$f" .env)"
    printf '%-24s' "$name"
    for s in "${ALL_SERVICES[@]}"; do has_service "$name" "$s" && printf '✔         ' || printf '·         '; done; echo
  done
  $found || echo "(chưa có project)"
}

cmd_info() {
  require_project "${1:-}"
  echo "Project: $1"; echo "Services: $(project_services "$1")"; echo
  cat "$(env_file "$1")"
}

sub="${1:-}"; shift || true
case "$sub" in
  new) cmd_new "$@" ;;
  enable) cmd_enable "$@" ;;
  disable) cmd_disable "$@" ;;
  drop) cmd_drop "$@" ;;
  list) cmd_list ;;
  info) cmd_info "$@" ;;
  reprovision) cmd_reprovision "$@" ;;
  grant-createrole)  cmd_createrole grant "$@" ;;
  revoke-createrole) cmd_createrole revoke "$@" ;;
  *) die "Lệnh không hợp lệ: $sub" ;;
esac
