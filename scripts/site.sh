#!/usr/bin/env bash
# Quản lý domain trên Caddy: mỗi site là một file config/caddy/sites/<domain>.caddy
#   site.sh add <domain[,domain2]> <upstream:port>   (upstream = tên container/alias trong network infra, hoặc "host")
#   site.sh rm <domain>
#   site.sh list
#   site.sh reload                                      (validate rồi reload sau khi sửa tay)
#   site.sh names                                       (kiểm tra tên trùng trong network infra)
source "$(dirname "$0")/lib.sh"

SITES_DIR="$INFRA_DIR/config/caddy/sites"
CADDY=infra-caddy
RESERVED="postgres redis rabbitmq minio caddy pgadmin redisinsight"

caddy_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$CADDY" 2>/dev/null)" == "true" ]]; }
caddy_exec() { docker exec "$CADDY" caddy "$@" --config /etc/caddy/Caddyfile --adapter caddyfile; }

# In "tên_dns<TAB>container" cho mọi container trong network infra (tên, alias, tên service)
dns_names() {
  local ids
  ids="$(docker network inspect infra -f '{{range $id, $c := .Containers}}{{$id}} {{end}}' 2>/dev/null)" || return 0
  [[ -n "${ids// /}" ]] || return 0
  # shellcheck disable=SC2086
  docker inspect -f '{{$n := slice .Name 1}}{{range .NetworkSettings.Networks.infra.DNSNames}}{{.}}{{"\t"}}{{$n}}{{"\n"}}{{end}}' $ids \
    | awk -F'\t' 'NF==2 && $1 !~ /^[0-9a-f]{12}$/' | sort -u
}

# Validate + reload; nếu lỗi thì chạy hàm khôi phục ($1) và báo lỗi
apply() {
  local rollback="$1" out
  if ! caddy_running; then
    warn "Caddy chưa chạy — file đã lưu, sẽ có hiệu lực khi chạy: make up"
    return 0
  fi
  if ! out="$(caddy_exec validate 2>&1)"; then
    $rollback
    echo "$out" | grep -E '"level":"error"|Error' | sed -E 's/.*"msg":"([^"]*)".*/\1/' | tail -3 >&2
    die "Cấu hình không hợp lệ — đã hoàn tác, các site đang chạy không bị ảnh hưởng"
  fi
  caddy_exec reload >/dev/null 2>&1 || { $rollback; die "Reload Caddy thất bại — đã hoàn tác"; }
  ok "Đã nạp lại Caddy (không gián đoạn)"
}

file_for() { local d="${1%%,*}"; d="${d#http://}"; d="${d#https://}"; echo "$SITES_DIR/${d%%:*}.caddy"; }

cmd_add() {
  local domains="${1:-}" upstream="${2:-}"
  [[ -n "$domains" && -n "$upstream" ]] || die "Dùng: make site <domain[,domain2]> <container>:<port>   (vd: make site shop.example.com shop-app:3000)"
  local d addrs=()
  IFS=',' read -ra list <<<"$domains"
  for d in "${list[@]}"; do
    [[ "$d" =~ ^(https?://)?[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?$ ]] || die "Domain không hợp lệ: '$d'"
    addrs+=("$d")
  done
  [[ "$upstream" =~ ^([a-z0-9][a-z0-9_.-]*):([0-9]{1,5})$ ]] || die "Upstream phải có dạng <tên>:<port>, vd shop-app:3000"
  local host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[2]}" target
  if [[ "$host" == "host" ]]; then
    target="host.docker.internal:$port"
    warn "Trỏ tới app chạy thẳng trên host: app phải bind 172.17.0.1:$port (hoặc 0.0.0.0 + chặn bằng ufw), xem README"
  else
    for r in $RESERVED; do [[ "$host" == "$r" ]] && die "'$host' là tên service của infra, không phải app"; done
    local owners
    owners="$(dns_names | awk -F'\t' -v h="$host" '$1==h {print $2}')"
    case "$(grep -c . <<<"$owners" || true)" in
      0) warn "Chưa có container nào tên '$host' trong network infra — site sẽ trả 502 cho tới khi app chạy" ;;
      1) ok "Upstream '$host' → container $owners" ;;
      *) die "Tên '$host' đang trỏ tới nhiều container: $(echo $owners) — đặt container_name riêng cho app (vd shop-app)" ;;
    esac
    target="$host:$port"
  fi

  mkdir -p "$SITES_DIR"
  local f bak=""; f="$(file_for "${addrs[0]}")"
  if [[ -f "$f" ]]; then bak="$(mktemp)"; cp "$f" "$bak"; fi
  local joined; joined="$(IFS=', '; echo "${addrs[*]}")"
  cat > "$f" <<EOF
# make site $domains $upstream   ($(date '+%Y-%m-%d %H:%M'))
$joined {
	import common
	reverse_proxy $target
}
EOF
  restore() { if [[ -n "$bak" ]]; then mv "$bak" "$f"; else rm -f "$f"; fi; }
  apply restore
  local action="Thêm"; [[ -n "$bak" ]] && { action="Cập nhật"; rm -f "$bak"; }
  ok "$action site: $joined → $target   ($(basename "$f"))"
  [[ "${addrs[0]}" == http://* ]] || echo "   HTTPS: domain phải trỏ DNS (bản ghi A) về IP VPS và mở cổng 80/443; Caddy tự xin chứng chỉ ở request đầu."
}

cmd_rm() {
  local d="${1:-}"; [[ -n "$d" ]] || die "Dùng: make unsite <domain>"
  local f; f="$(file_for "$d")"
  [[ -f "$f" ]] || die "Không có site '$d' (xem: make sites)"
  local bak; bak="$(mktemp)"; mv "$f" "$bak"
  restore() { mv "$bak" "$f"; }
  apply restore
  rm -f "$bak"
  ok "Đã gỡ site $d"
}

cmd_list() {
  shopt -s nullglob
  local files=("$SITES_DIR"/*.caddy)
  if ((${#files[@]} == 0)); then echo "(chưa có site nào — thêm bằng: make site <domain> <container>:<port>)"; return; fi
  local names; names="$(dns_names)"
  printf '%-40s %-30s %s\n' "DOMAIN" "UPSTREAM" "TRẠNG THÁI"
  local f doms up h n st
  for f in "${files[@]}"; do
    doms="$(grep -m1 -E '\{\s*$' "$f" | sed -E 's/\s*\{\s*$//')"
    up="$(awk '$1=="reverse_proxy"{print $2; exit}' "$f")"
    h="${up%:*}"
    if [[ "$h" == "host.docker.internal" ]]; then st="host"
    else
      n="$(awk -F'\t' -v h="$h" '$1==h' <<<"$names" | grep -c . || true)"
      case "$n" in 0) st="✘ không thấy container";; 1) st="✔ đang chạy";; *) st="⚠ trùng tên ($n container)";; esac
    fi
    printf '%-40s %-30s %s\n' "$doms" "$up" "$st"
  done
}

cmd_reload() {
  caddy_running || die "Caddy chưa chạy — make up"
  local out
  out="$(caddy_exec validate 2>&1)" || { echo "$out" | tail -3 >&2; die "Cấu hình lỗi — chưa reload, site đang chạy không bị ảnh hưởng"; }
  caddy_exec reload >/dev/null 2>&1 && ok "Đã nạp lại Caddy"
}

# Tên DNS trùng trong network infra: một tên trỏ tới >1 container, hoặc container lạ chiếm tên của infra
cmd_names() {
  local names bad=0; names="$(dns_names)"
  while IFS=$'\t' read -r name cnt; do
    [[ -z "$name" ]] && continue
    warn "Tên '$name' trỏ tới $cnt container: $(awk -F'\t' -v h="$name" '$1==h{printf "%s ", $2}' <<<"$names")"; bad=1
  done < <(awk -F'\t' '{c[$1]++} END {for (k in c) if (c[k]>1) print k "\t" c[k]}' <<<"$names")
  for r in $RESERVED; do
    awk -F'\t' -v h="$r" '$1==h && $2!="infra-"h {print $2}' <<<"$names" | while read -r c; do
      warn "Container '$c' dùng tên '$r' — trùng với service của infra"; done
  done
  if awk -F'\t' -v r="$RESERVED" 'BEGIN{split(r,a," "); for(i in a) R[a[i]]=1} R[$1] && $2!="infra-"$1 {f=1} END{exit !f}' <<<"$names"; then bad=1; fi
  ((bad)) && exit 1
  ok "Không có tên trùng trong network infra"
}

case "${1:-}" in
  add) shift; cmd_add "$@" ;;
  rm) shift; cmd_rm "$@" ;;
  list) cmd_list ;;
  reload) cmd_reload ;;
  names) cmd_names ;;
  *) die "Dùng: site.sh add|rm|list|reload|names" ;;
esac
