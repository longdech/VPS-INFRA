#!/usr/bin/env bash
# Kiểm tra tên DNS trùng trong network infra: một tên trỏ tới >1 container,
# hoặc container lạ chiếm tên service của infra (postgres, redis...) -> app kết nối nhầm chỗ.
source "$(dirname "$0")/lib.sh"

RESERVED="postgres redis redis-cache rabbitmq minio"

# In "tên_dns<TAB>container" cho mọi container trong network infra (tên, alias, tên service)
dns_names() {
  local ids
  ids="$(docker network inspect infra -f '{{range $id, $c := .Containers}}{{$id}} {{end}}' 2>/dev/null)" || return 0
  [[ -n "${ids// /}" ]] || return 0
  # shellcheck disable=SC2086
  docker inspect -f '{{$n := slice .Name 1}}{{range .NetworkSettings.Networks.infra.DNSNames}}{{.}}{{"\t"}}{{$n}}{{"\n"}}{{end}}' $ids \
    | awk -F'\t' 'NF==2 && $1 !~ /^[0-9a-f]{12}$/' | sort -u
}

names="$(dns_names)"; bad=0
while IFS=$'\t' read -r name cnt; do
  [[ -z "$name" ]] && continue
  warn "Tên '$name' trỏ tới $cnt container: $(awk -F'\t' -v h="$name" '$1==h{printf "%s ", $2}' <<<"$names")"; bad=1
done < <(awk -F'\t' '{c[$1]++} END {for (k in c) if (c[k]>1) print k "\t" c[k]}' <<<"$names")
for r in $RESERVED; do
  while read -r c; do
    [[ -n "$c" ]] || continue
    warn "Container '$c' dùng tên '$r' — trùng với service của infra"; bad=1
  done < <(awk -F'\t' -v h="$r" '$1==h && $2!="infra-"h {print $2}' <<<"$names")
done
((bad)) && exit 1
ok "Không có tên trùng trong network infra"
