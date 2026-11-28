#!/usr/bin/env bash
# Báo cáo nhanh tình trạng hạ tầng (nền tảng cho mail báo cáo hằng ngày ở giai đoạn sau).
source "$(dirname "$0")/lib.sh"

echo "=== Infra status — $(date '+%Y-%m-%d %H:%M:%S') — $(hostname) ==="
echo
echo "## Containers"
dc ps --format 'table {{.Name}}\t{{.Status}}'
echo
echo "## Tài nguyên container"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(dc ps -q)
echo
echo "## Ổ đĩa"
df -h / | tail -1 | awk '{printf "Dùng %s / %s (%s), còn trống %s\n", $3, $2, $5, $4}'
docker system df --format 'table {{.Type}}\t{{.Size}}\t{{.Reclaimable}}'
echo
echo "## Postgres — dung lượng database"
psql_admin -F $'\t' -c "SELECT datname, pg_size_pretty(pg_database_size(datname)) FROM pg_database WHERE NOT datistemplate ORDER BY pg_database_size(datname) DESC" | column -t -s $'\t'
echo
for svc in redis redis-cache; do
  echo "## $svc"
  dc exec -T "$svc" redis-cli --no-auth-warning INFO memory | tr -d '\r' | grep -E '^(used_memory_human|maxmemory_human|maxmemory_policy)' || true
  dc exec -T "$svc" redis-cli --no-auth-warning INFO keyspace | tr -d '\r' | grep -E '^db' || echo "(trống)"
done
echo
echo "## RabbitMQ — queues"
for vh in $(dc exec -T rabbitmq rabbitmqctl -q list_vhosts name | tr -d '\r' | tail -n +2); do
  dc exec -T rabbitmq rabbitmqctl -q list_queues -p "$vh" name messages consumers | tr -d '\r' | tail -n +2 | sed "s|^|$vh  |"
done
echo
echo "## Projects"
ls "$PROJECTS_DIR"/*.env 2>/dev/null | xargs -rn1 basename | sed 's/\.env$//' || echo "(chưa có)"
echo
echo "## Backup gần nhất"
if [[ -f "$INFRA_DIR/logs/backup-last.json" ]]; then
  python3 -I - "$INFRA_DIR/logs/backup-last.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(f"{d['started']}  status={d['status']}  {d['total']-d['failed']}/{d['total']} OK  "
      f"upload={'Drive ' + d['remote'] if d['upload'] else 'local only'}  ({d['seconds']}s)")
for i in d["items"]:
    print(f"  {'✔' if i['status']=='ok' else '✘'} {i['item']:<28} {i['bytes']/1024:>9.1f} KB  {i['note']}")
PY
else
  echo "(chưa có)"
fi
echo
echo "## Domain (Caddy)"
"$INFRA_DIR/scripts/site.sh" list
