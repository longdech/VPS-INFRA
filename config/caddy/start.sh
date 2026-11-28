#!/bin/sh
# Sinh /config/acme.caddy (dòng "email ..." nếu ACME_EMAIL có giá trị) rồi chạy Caddy.
# Caddy không chấp nhận "email" rỗng nên không thể ghi thẳng {$ACME_EMAIL} vào Caddyfile.
set -e
if [ -n "$ACME_EMAIL" ]; then echo "email $ACME_EMAIL" > /config/acme.caddy; else : > /config/acme.caddy; fi
exec caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
