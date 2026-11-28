#!/bin/sh
# Khởi động Redis với ACL file trong /data (được persist). Dùng chung cho 2 instance:
#   redis        (REDIS_CONF=redis.conf, noeviction)  — hàng đợi, dữ liệu cần giữ
#   redis-cache  (REDIS_CONF=cache.conf, allkeys-lru) — cache, session
# User "default" (admin) luôn được đồng bộ mật khẩu từ biến REDIS_PASSWORD.
# User của từng project được thêm bằng scripts/project.sh (ACL SETUSER + ACL SAVE) trên cả 2 instance.
# Giới hạn bộ nhớ lấy từ REDIS_MAXMEMORY (.env: REDIS_MAXMEMORY / REDIS_CACHE_MAXMEMORY).
set -e
ACL=/data/users.acl
DEFAULT_LINE="user default on >${REDIS_PASSWORD} ~* &* +@all"

if [ ! -f "$ACL" ]; then
  echo "$DEFAULT_LINE" > "$ACL"
else
  grep -v '^user default ' "$ACL" > "$ACL.tmp" || true
  { echo "$DEFAULT_LINE"; cat "$ACL.tmp"; } > "$ACL"
  rm -f "$ACL.tmp"
fi
chown redis:redis "$ACL" 2>/dev/null || true

exec docker-entrypoint.sh redis-server "/usr/local/etc/redis/${REDIS_CONF:-redis.conf}" --maxmemory "${REDIS_MAXMEMORY:-2gb}"
