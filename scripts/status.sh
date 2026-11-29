#!/usr/bin/env bash
# Tình trạng hạ tầng dạng text: ./infra status
source "$(dirname "$0")/lib.sh"

echo "=== Infra status — $(date '+%Y-%m-%d %H:%M:%S') — $(hostname) ==="
echo
echo "## Containers"
dc ps --format 'table {{.Name}}\t{{.Status}}'
echo
echo "## Tài nguyên container"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(dc ps -q)
echo
echo "## Ổ đĩa (ổ chứa infra; dữ liệu Docker nằm trong ổ đĩa ảo của Docker Desktop)"
df -h "$INFRA_DIR" | tail -1 | awk '{printf "Dùng %s / %s (%s), còn trống %s\n", $3, $2, $5, $4}'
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
