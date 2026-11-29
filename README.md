# Infra — hạ tầng dùng chung

Bộ **PostgreSQL · Redis · RabbitMQ · MinIO** chạy bằng Docker trên một server, dùng chung cho nhiều repo.
Mỗi repo chỉ cần **gắn vào Docker network `infra`** và **đọc URL kết nối từ `.env`** — không tự dựng database.
**Caddy** (cũng trong Docker) là cửa ngõ duy nhất ra internet: đưa app ra domain với HTTPS tự động bằng một lệnh.

Kèm theo: tạo/xoá tài nguyên riêng cho từng project, backup hằng ngày lên Google Drive,
mail báo cáo tình trạng lúc 8h và 16h mỗi ngày, cảnh báo ngay khi có sự cố.

```
                     Internet :80 / :443
                              │
┌────────────────────────── server ──────────────────────────────┐
│                         ┌───▼───┐                              │
│                         │ caddy │  (HTTPS tự động)             │
│                         └───┬───┘                              │
│  shop-app (container) ──┐   │             ┌─ postgres    :5432 │
│  api-app  (container) ──┼───┴ network     ├─ redis       :6379 │
│  blog-app (container) ──┘     infra       ├─ redis-cache :6380 │
│                                           ├─ rabbitmq    :5672 │
│                                           └─ minio       :9000 │
│                                                                │
│  cron 02:00  backup ──────────────► Google Drive (5 bản)       │
│  cron 08:00, 16:00  mail báo cáo ─► Gmail                      │
│                                                                │
│  port DB/UI chỉ mở 127.0.0.1 ◄──── SSH tunnel ◄──── máy local  │
└────────────────────────────────────────────────────────────────┘
```

---

## Mục lục

1. [Cài đặt lần đầu](#1-cài-đặt-lần-đầu)
2. [Lệnh](#2-lệnh)
3. [Tạo project và đưa repo lên chạy](#3-tạo-project-và-đưa-repo-lên-chạy)
4. [Domain & HTTPS (Caddy)](#4-domain--https-caddy)
5. [Kết nối từ máy local](#5-kết-nối-từ-máy-local)
6. [Backup](#6-backup)
7. [Mail báo cáo](#7-mail-báo-cáo)
8. [Cấu hình (.env)](#8-cấu-hình-env)
9. [Cấu trúc thư mục](#9-cấu-trúc-thư-mục)
10. [Xử lý sự cố](#10-xử-lý-sự-cố)
11. [Bảo mật](#11-bảo-mật)

---

## 1. Cài đặt lần đầu

Yêu cầu: Docker + Docker Compose v2, `openssl`, `python3`, `flock` (có sẵn trên Ubuntu), `make`.
Dựng trên VPS mới từ đầu (phần cứng, gói cần cài, từng bước, checklist): xem **[REQUIREMENTS.md](REQUIREMENTS.md)**.

```bash
sudo apt install -y make
cd ~/workspace/infra
make init                                      # sinh .env với mật khẩu ngẫu nhiên
make up                                        # khởi động hạ tầng
ln -sfn "$PWD/infra" ~/.local/bin/infra        # (tuỳ chọn) gõ `infra ...` ở bất kỳ đâu
```

Sau đó cấu hình [Google Drive](#cấu-hình-google-drive-một-lần), [Gmail](#cấu-hình-gmail-một-lần), rồi:

```bash
make recovery-setup     # đặt MẬT KHẨU KHÔI PHỤC cho backup cấu hình mã hoá (xem mục 6)
make cron               # backup 2h, mail báo cáo 8h + 16h
```

**Chuyển sang server mới / server cũ hỏng:** xem [Chuyển sang server mới](#chuyển-sang-server-mới).

| Service | Image | Port | Giao diện quản trị |
|---------|-------|------|--------------------|
| PostgreSQL 17 | `postgres:17-alpine` | 5432 | app local (DBeaver, TablePlus…) |
| Redis 8 (hàng đợi) | `redis:8-alpine` | 6379 | app local (Redis Insight desktop…) |
| Redis 8 (cache) | `redis:8-alpine` | 6380 | app local |
| RabbitMQ 4 | `rabbitmq:4-management-alpine` | 5672 | có sẵn — 15672 |
| MinIO | `pgsty/minio` ¹ | 9000 | có sẵn — 9001 |
| Caddy 2 | `caddy:2.11.9-alpine` | 80, 443 (public) | — |

¹ Image chính thức `minio/minio` đã bị gỡ khỏi Docker Hub; `pgsty/minio` là bản fork cộng đồng, tương thích S3, còn console và `mc`.

---

## 2. Lệnh

Chạy trong thư mục repo bằng `make <lệnh>`, hoặc ở bất kỳ đâu bằng `infra <lệnh>` (sau khi tạo symlink).

| Make | infra | Mô tả |
|------|-------|-------|
| `make up` / `down` / `ps` | `infra up` / `down` / `ps` | Bật / tắt (giữ dữ liệu) / trạng thái |
| `make logs postgres` | `infra logs postgres` | Xem log một service |
| `make restart redis` | `infra restart redis` | Khởi động lại |
| `make pull` | `infra pull` | Cập nhật image rồi chạy lại |
| **`make new shop`** | **`infra new shop`** | **Tạo project — menu tick chọn service** |
| `make new shop services=postgres,redis` | `infra new shop --services postgres,redis` | Tạo project không cần menu |
| `make enable shop` | `infra enable shop` | Bật thêm service (menu) |
| `make enable shop minio` | `infra enable shop minio` | Bật service chỉ định |
| `make disable shop minio` | `infra disable shop minio` | Tắt service, xoá dữ liệu service đó |
| `make drop shop` | `infra drop shop` | Xoá project |
| `make list` | `infra list` | Bảng project × service |
| `make info shop` | `infra info shop` | Service + credentials của project |
| `make grant-createrole shop` | `infra grant-createrole shop` | Cho user postgres của project tạo role con (migrator, app, readonly…) |
| `make revoke-createrole shop` | `infra revoke-createrole shop` | Thu quyền tạo role (role con đã tạo vẫn giữ) |
| `make restore-all from=vps2` | `infra restore-all --from vps2` | Dựng lại toàn bộ từ Drive (server mới) |
| `make recovery-setup` | `infra recovery-setup` | Đặt mật khẩu khôi phục cho backup cấu hình (một lần) |
| `make recovery-verify` | `infra recovery-verify` | Thử giải mã bản cấu hình mới nhất (hỏi mật khẩu) |
| `make cron` | `infra cron` | Cài lịch backup + mail báo cáo |
| `make reprovision` | `infra reprovision` | Dựng lại tài khoản các service từ `projects/*.env`, giữ mật khẩu |
| `make minio-restore shop` | `infra minio-restore shop` | Khôi phục bucket từ Drive |
| `make site shop.example.com shop-app:3000` | `infra site …` | Đưa app ra domain (HTTPS tự động) |
| `make unsite shop.example.com` | `infra unsite …` | Gỡ domain |
| `make sites` | `infra sites` | Danh sách domain + app có đang chạy không |
| `make reload` | `infra reload` | Kiểm tra rồi nạp lại Caddy sau khi sửa tay |
| `make names` | `infra names` | Kiểm tra tên container trùng trong network `infra` |
| `make backup` | `infra backup` | Backup ngay |
| `make report` | `infra report` | Gửi mail báo cáo ngay |
| `make report-preview` | `infra report --html f.html` | Lưu báo cáo HTML, không gửi |
| `make status` | `infra status` | Tình trạng hạ tầng dạng text |
| `make tunnel` | `infra tunnel` | In lệnh SSH tunnel cho máy local |
| `make ui` | `infra ui` | Link + tài khoản các trang quản trị |

`make help` / `infra help` để xem đầy đủ.

---

## 3. Tạo project và đưa repo lên chạy

### Tạo project

```bash
make new shop
```

```
Chọn service cho project shop
  ↑/↓ di chuyển · Space chọn/bỏ · a chọn hết · Enter xác nhận · q huỷ

  ❯ [✔] postgres  PostgreSQL — database
    [✔] redis     Redis — cache, queue, session
    [ ] rabbitmq  RabbitMQ — message queue
    [ ] minio     MinIO — lưu file (S3)
```

Kết quả là file **`projects/shop.env`** chứa credentials của các service đã chọn:

```bash
INFRA_PROJECT=shop
INFRA_SERVICES=postgres,redis          # service project đang dùng

# >>> postgres
DATABASE_URL=postgresql://shop:***@postgres:5432/shop
DB_HOST=postgres
DB_PORT=5432
...
# <<< postgres

# >>> redis
REDIS_URL=redis://shop:***@redis:6379/0               # hàng đợi
REDIS_PREFIX=shop:
REDIS_CACHE_URL=redis://shop:***@redis-cache:6379/0   # cache, session
...
# <<< redis
```

Mỗi service tạo tài nguyên **riêng và cách ly**:

| Service | Tài nguyên | Cách ly |
|---------|-----------|---------|
| postgres | database `shop`, user `shop` | không kết nối được database khác |
| redis | ACL user `shop` trên `redis` và `redis-cache` | chỉ đọc/ghi key `shop:*`, không có lệnh admin (`FLUSHALL`, `CONFIG`…) |
| rabbitmq | vhost `shop`, user `shop` | chỉ thấy vhost của mình |
| minio | bucket `shop` (dấu `_` thành `-`), access key `shop` | chỉ truy cập bucket của mình |

> **Redis key prefix:** app phải đặt prefix `shop:` — Laravel `REDIS_PREFIX`, BullMQ `prefix`,
> ioredis `keyPrefix`, Spring `spring.cache.redis.key-prefix`… App không đặt được prefix:
> `make new shop redis_full=1` (cấp quyền toàn bộ key).

### Redis: hàng đợi và cache tách riêng

Redis không giới hạn bộ nhớ được theo từng user, nên một app dùng quá nhiều có thể làm đầy Redis của mọi app.
Vì vậy có **2 instance dùng chung**, cùng user và mật khẩu, khác cách xử lý khi đầy:

| | `REDIS_URL` → `redis` | `REDIS_CACHE_URL` → `redis-cache` |
|---|---|---|
| Dùng cho | Hàng đợi (BullMQ, Sidekiq, Laravel queue…), lock, dữ liệu cần giữ | Cache, session |
| Khi đầy | **Từ chối ghi** (`OOM`), không mất dữ liệu | **Tự xoá key ít dùng nhất**, không bao giờ lỗi ghi |
| Giới hạn | `REDIS_MAXMEMORY` (2gb) | `REDIS_CACHE_MAXMEMORY` (2gb) |
| Ghi xuống đĩa | AOF + snapshot | Snapshot (restart vẫn giữ session) |

Cấu hình app: cache và session trỏ vào `REDIS_CACHE_URL`, hàng đợi trỏ vào `REDIS_URL`. Ví dụ Laravel:
`CACHE_STORE`/`SESSION_DRIVER=redis` với connection `cache` dùng `REDIS_CACHE_*`, `QUEUE_CONNECTION=redis`
dùng connection `default`. App chỉ dùng `REDIS_URL` vẫn chạy, nhưng cache của nó có thể làm đầy instance hàng đợi.

Mail báo cáo có bảng **dung lượng Redis theo từng project** (ước lượng theo prefix key) và cảnh báo khi instance
hàng đợi dùng quá `REPORT_REDIS_WARN` (70%), báo lỗi khi quá 90%. Như vậy biết trước app nào đang làm đầy.

### Bật / tắt service sau này

```bash
make enable shop            # menu — service đã bật hiện "(đã bật)" và bị khoá
make enable shop rabbitmq   # hoặc chỉ định luôn
make disable shop rabbitmq  # hỏi xác nhận; postgres được dump vào backups/dropped/ (và lên Drive) trước khi xoá
```

`enable` chỉ tạo tài nguyên cho service mới, **giữ nguyên credentials cũ**, và in ra các biến mới để
copy sang `.env` của repo. Backup và mail báo cáo tự động theo `INFRA_SERVICES` — service không có
project nào dùng thì không backup, không báo cáo chi tiết.

### Postgres: cho repo tự tạo role (migrator, app, readonly…)

Mặc định user `shop` là owner của database `shop`, dùng cho mọi việc. Repo cần tách role (migrator chạy migration,
app chỉ đọc/ghi dữ liệu, readonly chỉ SELECT cho agent hoặc báo cáo…) thì cấp quyền tạo role cho user `shop`:

```bash
make grant-createrole shop     # ALTER ROLE shop CREATEROLE, ghi DB_CREATEROLE=true vào projects/shop.env
make revoke-createrole shop    # thu lại quyền; role con đã tạo vẫn đăng nhập được
```

Infra không can thiệp role con: repo tạo role nào, quyền gì là việc của repo. Postgres 17 giới hạn quyền này:
user `shop` chỉ sửa/xoá/grant được role do chính nó tạo, không tạo được superuser, không cấp được `pg_read_all_data`…,
không đụng được role của project khác. Role con không kết nối được database khác (đã `REVOKE CONNECT … FROM PUBLIC`).

- **Đặt tên role con bắt đầu bằng `shop_`**, để không chiếm mất tên của một project tạo sau này.
- **Mật khẩu role con** không nằm trong `projects/shop.env`: repo tự giữ. Bản dump roles hằng đêm lên Drive có lưu,
  nên `make restore-all` khôi phục được role con.
- `make drop shop` / `make disable shop postgres` xoá luôn các role con do `shop` tạo.

Ví dụ (chạy bằng user `shop`, trong database `shop`). Đã test trên server này:

```sql
CREATE ROLE shop_migrator LOGIN PASSWORD '...';
CREATE ROLE shop_app      LOGIN PASSWORD '...';
CREATE ROLE shop_readonly LOGIN PASSWORD '...';
GRANT CONNECT ON DATABASE shop TO shop_migrator, shop_app, shop_readonly;

CREATE SCHEMA billing AUTHORIZATION shop_migrator;         -- schema do migrator sở hữu
GRANT USAGE ON SCHEMA billing TO shop_app, shop_readonly;
-- bảng migrator tạo sau này tự có quyền cho app / readonly
ALTER DEFAULT PRIVILEGES FOR ROLE shop_migrator IN SCHEMA billing
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO shop_app;
ALTER DEFAULT PRIVILEGES FOR ROLE shop_migrator IN SCHEMA billing
  GRANT USAGE, SELECT ON SEQUENCES TO shop_app;
ALTER DEFAULT PRIVILEGES FOR ROLE shop_migrator IN SCHEMA billing
  GRANT SELECT ON TABLES TO shop_readonly;
ALTER ROLE shop_readonly SET default_transaction_read_only = on;   -- chặn ghi kể cả khi lỡ grant thừa
```

`ALTER DEFAULT PRIVILEGES FOR ROLE shop_migrator` chạy được vì `grant-createrole` đặt
`createrole_self_grant = 'set, inherit'` cho `shop`, nên `shop` tự là thành viên của role do nó tạo.

### Đưa repo lên chạy

```bash
make new shop
cd ~/workspace && git clone <repo-url> shop && cd shop
cp ~/workspace/infra/projects/shop.env .env       # bổ sung biến riêng của app nếu cần
docker compose up -d --build
```

`docker-compose.yml` trong repo app (mẫu đầy đủ: [`examples/docker-compose.app.yml`](examples/docker-compose.app.yml)):

```yaml
services:
  app:
    build: .
    container_name: shop-app     # tên riêng, có tiền tố project
    restart: unless-stopped
    env_file: .env
    networks: [infra]
    # KHÔNG có "ports:" — ra internet đi qua Caddy (mục 4)

networks:
  infra:
    external: true      # network do repo infra tạo
```

App kết nối bằng **tên service** (`postgres`, `redis`, `rabbitmq`, `minio`), không cần IP.

### Quy ước tên container

Mọi repo nằm chung network `infra`, nên **tên trùng sẽ làm kết nối nhầm chỗ**: hai repo cùng có service
`app` thì tên `app` trỏ tới cả hai container; một repo tự có service `redis` thì app khác có thể nối nhầm
vào đó thay vì Redis của infra.

- Mỗi container đặt `container_name` riêng có tiền tố project: `shop-app`, `shop-worker`, `blog-app`.
- **Cấm** dùng các tên: `postgres`, `redis`, `redis-cache`, `rabbitmq`, `minio`, `caddy`.
  Repo cần Redis riêng thì đặt tên khác và không gắn nó vào network `infra`.
- Kiểm tra bằng `make names`. `make site` từ chối upstream bị trùng tên; mail báo cáo hằng ngày cũng cảnh báo.

---

## 4. Domain & HTTPS (Caddy)

Caddy chạy trong Docker cùng infra, là container **duy nhất** mở cổng `80` và `443` (cả `443/udp` cho HTTP/3)
ra internet. App không publish port; Caddy gọi tới app bằng tên container qua network `infra`.

```bash
make site shop.example.com shop-app:3000                     # một domain
make site shop.example.com,www.shop.example.com shop-app:3000 # nhiều domain cho một app
make site http://shop.example.com shop-app:3000              # chỉ HTTP (test khi chưa trỏ DNS)
make sites                                                   # domain → app, app có đang chạy không
make unsite shop.example.com
```

`make site` làm các việc sau:

1. Kiểm tra app: có đúng **một** container mang tên đó trong network `infra` (chưa chạy thì cảnh báo,
   trùng tên thì từ chối).
2. Ghi `config/caddy/sites/<domain>.caddy`, mỗi domain một file, có trong git.
3. `caddy validate` → nếu lỗi thì **hoàn tác**, site khác không bị ảnh hưởng → `caddy reload` (không gián đoạn).

**Trước khi bật HTTPS:** bản ghi A của domain trỏ về IP VPS, và firewall của nhà cung cấp VPS mở cổng
80 và 443. Caddy tự xin chứng chỉ Let's Encrypt ở request đầu tiên và tự gia hạn. Chứng chỉ nằm trong
volume `infra_caddy_data` — **không xoá volume này**: mất nó Caddy phải xin lại, dễ dính giới hạn 5 chứng
chỉ trùng mỗi tuần của Let's Encrypt và HTTPS sẽ chết vài ngày. Nên điền `ACME_EMAIL` trong `.env` để
nhận thông báo từ Let's Encrypt.

Mọi site dùng chung snippet `common`: nén `zstd`/`gzip` và access log ra stdout (Docker giới hạn 10 MB × 3,
xem bằng `make logs caddy`). WebSocket chạy sẵn, không cần cấu hình.

### Sửa tay cấu hình

Thêm header, giới hạn IP, basic auth… → sửa trực tiếp `config/caddy/sites/<domain>.caddy`, rồi:

```bash
make reload      # validate trước; cấu hình lỗi thì KHÔNG nạp, site đang chạy vẫn giữ nguyên
```

### IP thật của client

Caddy gửi kèm `X-Forwarded-For` và `X-Forwarded-Proto`. App phải tin các header này (Express:
`app.set('trust proxy', true)`; Django: `SECURE_PROXY_SSL_HEADER`; Laravel: `TrustProxies`).
Chỉ an toàn khi app **không** publish port, vì khi đó mọi request đều đi qua Caddy.
VPS hiện chỉ có IPv4 nên IP thật được giữ nguyên. Nếu sau này bật IPv6, cần thử lại vì docker-proxy có thể làm mất IP thật.

### App không chạy bằng Docker (pm2, systemd…)

```bash
make site api.example.com host:3000      # Caddy gọi host.docker.internal:3000
```

`host.docker.internal` là địa chỉ bridge `docker0` (`172.17.0.1`), **không phải** `127.0.0.1`. Container
không gọi được app chỉ bind `127.0.0.1`. Chọn một trong hai:

- **Khuyến nghị:** app bind `172.17.0.1:3000`. Địa chỉ này là nội bộ, internet không vào được.
- Hoặc bind `0.0.0.0:3000` rồi chặn cổng 3000 chiều vào bằng ufw. Port mở thẳng trên host thì ufw
  có hiệu lực, khác với port do Docker publish.

Nếu ufw đang bật với `default deny incoming`, phải cho phép network `infra` gọi vào:
`sudo ufw allow from $(docker network inspect infra -f '{{(index .IPAM.Config 0).Subnet}}') to any port 3000 proto tcp`.

### Lưu ý khi vận hành

- `make down` / `make pull` dừng cả Caddy → **mọi website tạm chết** trong lúc đó.
  Chỉ thao tác một service thì dùng `make restart caddy` hoặc `make restart postgres`;
  `make up` chỉ tạo lại container nào có thay đổi.
- Nâng cấp Caddy: sửa tag image (đang ghim `caddy:2.11.9-alpine`) trong `docker-compose.yml` → `make up`.

---

## 5. Kết nối từ máy local

Mọi port chỉ mở trên `127.0.0.1` của server — từ ngoài internet không truy cập được.
Từ máy local dùng SSH tunnel (`make tunnel` in đủ lệnh):

```bash
ssh -N -L 5432:127.0.0.1:5432 -L 6379:127.0.0.1:6379 -L 6380:127.0.0.1:6380 -L 5672:127.0.0.1:5672 \
       -L 15672:127.0.0.1:15672 -L 9000:127.0.0.1:9000 -L 9001:127.0.0.1:9001 devops@<server-ip>
```

Giữ cửa sổ đó mở, rồi trên máy local:

- **Postgres** (DBeaver / TablePlus / DataGrip): `localhost:5432`
- **Redis** (Redis Insight desktop / Another Redis Desktop Manager): `localhost:6379` (hàng đợi), `localhost:6380` (cache)
- Credentials: của project trong `projects/<tên>.env` (đổi host thành `localhost`); tài khoản admin: `make ui`
- **Giao diện web** có sẵn trong service:

| Giao diện | URL |
|-----------|-----|
| RabbitMQ | http://localhost:15672 |
| MinIO Console | http://localhost:9001 |

> Muốn mở port ra internet: đổi `BIND_IP=0.0.0.0` trong `.env` rồi `make up`.
> ⚠️ Docker tự thêm rule iptables và **vượt qua ufw** — phải tự giới hạn IP (chain `DOCKER-USER`).

---

## 6. Backup

Cron chạy **2h sáng** hằng ngày (`make backup` để chạy tay). Chỉ backup service **đang có project dùng**.
Đích: `gdrive:infra_backups/<BACKUP_HOST_LABEL>/…`

| Service | Cách backup | Trên Drive |
|---------|-------------|-----------|
| Postgres roles | Dump, giữ 5 bản | `postgres/_globals/globals_backup_<ngày>.sql.gz` |
| Mỗi database | Dump SQL thuần, giữ 5 bản | `postgres/<db>/<db>_backup_<ngày>.sql.gz` |
| Mỗi bucket MinIO | **Đồng bộ tăng dần**: chỉ upload file mới/đã sửa | `minio/<bucket>/` (bản sao 1:1) + `minio/_history/<bucket>/<thời điểm>/` |
| Redis, RabbitMQ | **Không backup dữ liệu** | — |
| Cấu hình: `.env`, `projects/*.env` | **Mã hoá**, giữ 5 bản | `config/config_backup_<ngày>.tar` + `config/recovery.key.enc` |

**Postgres:** dump → kiểm tra gzip và dòng kết thúc dump → upload → so kích thước Drive/local → **xoá trên VPS**
→ giữ **5 bản mới nhất** của mục đó trên Drive.

**MinIO:** rclone đọc thẳng từ MinIO, đồng bộ sang Drive. Không cần chỗ trống trên VPS, lần đầu upload cả bucket,
các đêm sau chỉ upload phần thay đổi. File bị xoá hoặc ghi đè trong bucket được chuyển vào `minio/_history/`
và giữ `BACKUP_MINIO_HISTORY_DAYS` (30) ngày. Sau mỗi lần đồng bộ, script so danh sách file và kích thước
giữa bucket và Drive.

**Redis, RabbitMQ:** dữ liệu là cache, session, hàng đợi tạm, và đã được ghi xuống volume nên restart hay reboot
không mất. Thứ cần giữ là **tài khoản** của từng project. Tài khoản dựng lại được từ `projects/*.env` bằng
`make reprovision`, đúng mật khẩu cũ. Vì vậy `projects/*.env` là file **bắt buộc phải giữ**, và nó đã được
backup mã hoá (bên dưới).

**Cấu hình mã hoá:** `.env` (mật khẩu admin, Gmail) và `projects/*.env` (credentials của app) được backup mỗi đêm,
mã hoá theo kiểu cặp khoá, để server **không phải giữ mật khẩu**:

- `config/recovery.pub`: khoá công khai, nằm trên server và trong git, chỉ dùng để *mã hoá*.
- `config/recovery.key.enc` trên Drive: khoá bí mật, được khoá bằng **mật khẩu khôi phục** của bạn (scrypt).
- Muốn giải mã phải có cả file trên Drive **và** mật khẩu. Lộ Drive mà không có mật khẩu thì không đọc được.

```bash
make recovery-setup      # một lần: đặt mật khẩu (≥ 12 ký tự) → lưu ngay vào password manager
make backup              # tạo bản cấu hình đầu tiên
make recovery-verify     # thử giải mã bằng mật khẩu (nên làm định kỳ, ví dụ mỗi quý)
```

**Quên mật khẩu khôi phục:** khi server vẫn chạy, chạy `make recovery-setup force=1` để đặt mật khẩu mới.
Các bản cũ trên Drive không mở được nữa, nhưng các bản từ đêm đó trở đi dùng mật khẩu mới.
Chạy lệnh này trong phiên SSH bình thường, vì lệnh cần terminal để nhập mật khẩu.

- Một mục lỗi không dừng các mục khác; có lỗi → **mail 🚨 gửi ngay**.
- Upload lỗi → file giữ lại ở `backups/`, tự dọn sau 2 ngày. Chưa cấu hình rclone → chỉ lưu local 7 ngày.
- **Bản chụp trước khi xoá** (`make drop`, `make disable`), giữ **vĩnh viễn** trên Drive ở `…/<host>/dropped/`:
  - Postgres: dump ra `backups/dropped/<tên>_<ngày>.sql.gz` rồi upload ngay. Upload lỗi thì backup đêm thử lại.
    Bản trên VPS bị xoá sau `BACKUP_DROPPED_LOCAL_DAYS` (30) ngày, **chỉ khi đã có trên Drive**.
  - MinIO: đồng bộ lần cuối rồi **chuyển** bản sao và lịch sử sang `dropped/minio/<bucket>_<ngày>/` (chuyển trên Drive,
    không upload lại). Chưa kết nối Drive thì nén ra `backups/dropped/<bucket>_minio_<ngày>.tar.gz`.
    **Chụp lỗi thì không xoá bucket**.
  - Redis, RabbitMQ: xoá luôn, không chụp.
- `flock` chống hai lần backup chạy chồng nhau.
- Log: `logs/backup.log` · kết quả lần gần nhất: `logs/backup-last.json`.

### Cấu hình Google Drive (một lần)

rclone cài ở `~/.local/bin/rclone`. Cần **client ID riêng** (client dùng chung của rclone đang bị ngừng):

1. https://console.cloud.google.com → tạo project → bật **Google Drive API**.
2. **Google Auth Platform** → Get started → Audience: **Internal** (Workspace) hoặc **External**
   → nếu External: **Audience → Publish app** (chế độ Testing làm token hết hạn sau 7 ngày).
3. **Clients → Create client → Desktop app** → lấy Client ID + Secret.
4. Từ máy local, SSH kèm tunnel cho bước đăng nhập:
   ```bash
   ssh -L 53682:127.0.0.1:53682 devops@<server-ip>
   rclone config    # n → gdrive → drive → dán client_id, secret → scope 1 → … → auto config: y
   ```
   Mở link `http://127.0.0.1:53682/auth?...` trên trình duyệt máy local → đăng nhập → Allow.
5. Kiểm tra: `rclone lsd gdrive:` rồi `make backup`.

### Khôi phục

```bash
# Tải bản backup về
rclone copy gdrive:infra_backups/vps2/postgres/shop/shop_backup_20261128_020000.sql.gz /tmp/

# Postgres — khôi phục vào database rỗng
zcat /tmp/shop_backup_*.sql.gz | docker compose exec -T postgres psql -U admin -d shop -v ON_ERROR_STOP=1

# Roles (khi dựng lại server mới, chạy trước khi khôi phục database)
zcat globals_backup_*.sql.gz | docker compose exec -T postgres psql -U admin -d postgres

# Tài khoản Redis, RabbitMQ, MinIO (và user Postgres) của mọi project, đúng mật khẩu trong projects/*.env
make reprovision                 # hoặc: make reprovision shop

# MinIO: Drive → bucket (chỉ thêm/ghi đè, không xoá file đang có)
make minio-restore shop
# Lấy bản của bucket đã drop
make minio-restore shop gdrive:infra_backups/vps2/dropped/minio/shop_20261128_153000/files
# Lấy lại một file bị xoá/ghi đè: tìm trong minio/_history/<bucket>/<thời điểm>/
rclone lsf -R gdrive:infra_backups/vps2/minio/_history/shop/
```

### Chuyển sang server mới

Server cũ hỏng, hoặc chuyển sang VPS khác. Cần có: tài khoản Google Drive và **mật khẩu khôi phục**.

```bash
# 1. Cài Docker, make, rclone (REQUIREMENTS mục 3)
# 2. Lấy repo (SSH key cho GitHub: ~/.ssh/README.md)
git clone git@github.com-longdech:longdech/VPS-INFRA.git ~/workspace/infra && cd ~/workspace/infra
# 3. Đăng nhập Drive (như lần đầu, mục "Cấu hình Google Drive")
rclone config
# 4. Dựng lại toàn bộ — hỏi mật khẩu khôi phục
make restore-all from=vps2
# 5. Lịch backup + mail
make cron
```

`make restore-all` tự làm theo thứ tự:
1. Giải mã `.env` và `projects/*.env` từ bản mới nhất.
2. `make up`, chờ các service healthy.
3. Khôi phục roles Postgres, rồi `make reprovision`.
4. Khôi phục bản mới nhất của từng database.
5. Khôi phục từng bucket MinIO.
6. In bảng kết quả từng mục.

Mật khẩu và credentials **giữ nguyên như cũ**, nên các repo app chỉ cần clone về, copy `projects/<tên>.env`
sang `.env` của app rồi `docker compose up -d`. Cuối cùng trỏ DNS các domain về IP mới; Caddy tự xin lại chứng chỉ.

- **An toàn:** nếu server đã có database hoặc bucket có dữ liệu, lệnh **dừng lại** để không ghi đè server đang chạy
  (muốn chạy chồng thì thêm `force=1`). Nếu máy đã có `.env`, lệnh dùng `.env` đó và bỏ qua bước giải mã.
- Đã test thật bằng cách giả lập mất `.env`, `projects/`, database, bucket và tài khoản của một project.
  Toàn bộ quay về đúng: `.env` khớp từng byte, 5000 dòng dữ liệu, file trong bucket, app đăng nhập bằng mật khẩu cũ.
  Mất khoảng 1 phút với dữ liệu nhỏ.
- Server cũ vẫn còn chạy: đổi `BACKUP_HOST_LABEL` trong `.env` của server mới (ví dụ `vps3`) để hai server
  không backup chồng lên nhau.

---

## 7. Mail báo cáo

Cron **8h và 16h** mỗi ngày gửi tới `REPORT_TO`. Tiêu đề cho biết ngay tình trạng:

- `[Infra vps2] ✅ OK — 28/11/2026 08:00`
- `[Infra vps2] ⚠️ 2 vấn đề — …` / `❌ 1 vấn đề — …`
- `[Infra vps2] 🚨 Backup thất bại 1/8 mục` — gửi ngay khi backup 2h lỗi

**Nội dung:** máy chủ (đĩa, RAM, load) · containers (trạng thái, CPU, RAM, số lần restart) ·
bảng project × service · kết quả backup từng mục · Google Drive · chi tiết Postgres / Redis /
RabbitMQ / MinIO (chỉ service đang dùng).

**Tự cảnh báo khi:** container dừng / unhealthy / tự restart · đĩa ≥ 80% · RAM ≥ 90% ·
backup lỗi, quá 26 giờ chưa chạy hoặc chưa lên Drive · token Drive hết hạn · Redis gần đầy hoặc
lỗi ghi đĩa · queue tồn ≥ 1000 message hoặc có message mà không có consumer.

### Cấu hình Gmail (một lần)

1. Tài khoản Gmail gửi bật **Xác minh 2 bước**.
2. Tạo App Password: https://myaccount.google.com/apppasswords → copy mã 16 ký tự.
3. Sửa `.env` — **giá trị có dấu cách phải đặt trong ngoặc kép**:
   ```bash
   REPORT_SMTP_USER=email-gui@gmail.com
   REPORT_SMTP_PASSWORD="abcd efgh ijkl mnop"
   REPORT_TO=nguoi-nhan-1@example.com,nguoi-nhan-2@example.com
   ```
4. Thử: `make report` (hoặc `make report-preview` để xem trước mà không gửi).

---

## 8. Cấu hình (.env)

Sinh bằng `make init` từ `.env.example`. File có quyền `600` và nằm trong `.gitignore`.

| Biến | Mặc định | Ý nghĩa |
|------|----------|---------|
| `BIND_IP` | `127.0.0.1` | IP bind các port DB/UI (`0.0.0.0` = mở public) |
| `TZ` | `Asia/Ho_Chi_Minh` | Múi giờ container |
| `PUBLIC_IP` | `0.0.0.0` | IP mà Caddy lắng nghe 80/443 |
| `ACME_EMAIL` | — | Email nhận thông báo Let's Encrypt (để trống được) |
| `POSTGRES_USER` / `_PASSWORD` | `admin` / random | Tài khoản admin Postgres |
| `REDIS_PASSWORD` | random | Mật khẩu user `default` (admin) của cả 2 Redis |
| `REDIS_MAXMEMORY` | `2gb` | Giới hạn Redis hàng đợi (đầy → từ chối ghi) |
| `REDIS_CACHE_MAXMEMORY` | `2gb` | Giới hạn Redis cache (đầy → tự xoá key cũ) |
| `RABBITMQ_USER` / `_PASSWORD` | `admin` / random | Admin RabbitMQ |
| `MINIO_ROOT_USER` / `_PASSWORD` | `admin` / random | Root MinIO |
| `BACKUP_RCLONE_REMOTE` | `gdrive:infra_backups` | Thư mục gốc trên Drive |
| `BACKUP_HOST_LABEL` | `vps2` | Thư mục con theo server |
| `BACKUP_DRIVE_KEEP` | `5` | Số bản giữ trên Drive cho mỗi mục |
| `BACKUP_LOCAL_KEEP_DAYS` | `7` | Ngày giữ file local khi chưa có rclone |
| `BACKUP_FAILED_KEEP_DAYS` | `2` | Ngày giữ file upload lỗi |
| `BACKUP_DROPPED_LOCAL_DAYS` | `30` | Số ngày giữ bản dump trước khi xoá DB trên VPS (sau khi đã lên Drive) |
| `BACKUP_MINIO` | `auto` | `auto` = đồng bộ bucket của project dùng minio · `false` = bỏ qua |
| `BACKUP_MINIO_HISTORY_DAYS` | `30` | Số ngày giữ file bị xoá/ghi đè trong bucket (`minio/_history/`) |
| `REPORT_SMTP_HOST` / `_PORT` | `smtp.gmail.com` / `587` | SMTP gửi báo cáo |
| `REPORT_SMTP_USER` / `_PASSWORD` | — | Gmail gửi + App Password |
| `REPORT_FROM_NAME` | `"Infra Monitor"` | Tên người gửi |
| `REPORT_TO` | — | Người nhận, cách nhau dấu phẩy |
| `REPORT_DISK_WARN` / `REPORT_MEM_WARN` | `80` / `90` | Ngưỡng cảnh báo % đĩa / RAM |
| `REPORT_QUEUE_WARN` | `1000` | Ngưỡng message tồn trong queue |
| `REPORT_REDIS_WARN` | `70` | % bộ nhớ Redis hàng đợi → cảnh báo (≥ 90% → lỗi) |
| `REPORT_BACKUP_MAX_AGE_HOURS` | `26` | Backup cũ hơn mức này → cảnh báo |
| `REPORT_CERT_WARN_DAYS` | `14` | Chứng chỉ HTTPS còn ít hơn N ngày → cảnh báo |

Đổi biến của container (`BIND_IP`…) → `make up` để áp dụng. Lưu ý: mật khẩu admin Postgres /
RabbitMQ / MinIO chỉ được đặt **khi khởi tạo volume lần đầu** — đổi sau đó phải đổi cả bên trong service.

---

## 9. Cấu trúc thư mục

```
infra/
├── infra                     # CLI chính (bash)
├── Makefile                  # lối tắt: make <lệnh>
├── docker-compose.yml        # các service + network "infra"
├── .env.example              # mẫu cấu hình (.env thật không commit)
├── config/
│   ├── postgres/init.sql     # chặn user thường vào DB hệ thống
│   ├── redis/redis.conf      # instance hàng đợi: noeviction, AOF
│   ├── redis/cache.conf      # instance cache: allkeys-lru
│   ├── redis/start.sh        # đồng bộ mật khẩu admin vào ACL + maxmemory từ .env (dùng cho cả 2)
│   ├── recovery.pub          # khoá công khai mã hoá backup cấu hình (make recovery-setup)
│   ├── caddy/Caddyfile       # cấu hình chung (nén, log, 404 mặc định) — không thêm site vào đây
│   ├── caddy/start.sh        # sinh dòng email ACME rồi chạy Caddy
│   └── caddy/sites/*.caddy   # mỗi domain một file (make site)
├── scripts/
│   ├── lib.sh                # hàm dùng chung
│   ├── project.sh            # new / enable / disable / drop / list / info / grant-createrole + menu chọn
│   ├── site.sh               # site / unsite / sites / reload / names
│   ├── backup.sh             # backup → Google Drive
│   ├── dropped.sh            # đưa bản dump trước khi xoá DB lên Drive
│   ├── minio-sync.sh         # đồng bộ / chụp / khôi phục bucket MinIO ↔ Drive
│   ├── recovery.sh           # backup cấu hình mã hoá (cặp khoá + mật khẩu khôi phục)
│   ├── restore.sh            # make restore-all: dựng lại toàn bộ từ Drive
│   ├── report.py             # mail báo cáo
│   └── status.sh             # tình trạng dạng text
├── examples/
│   └── docker-compose.app.yml
├── projects/                 # <tên>.env — credentials từng project (không commit)
├── backups/                  # file backup tạm / upload lỗi / dropped (không commit)
└── logs/                     # backup.log, backup-last.json, cron.log (không commit)
```

Dữ liệu nằm trong Docker volume `infra_postgres_data`, `infra_redis_data`, `infra_redis_cache_data`, `infra_rabbitmq_data`,
`infra_minio_data`, `infra_caddy_data` (chứng chỉ HTTPS).

---

## 10. Xử lý sự cố

| Triệu chứng | Cách xử lý |
|-------------|-----------|
| App báo không resolve được `postgres` | Container app chưa gắn network `infra` — kiểm tra `networks:` trong compose của app |
| `File .env có dòng sai cú pháp` | Giá trị có dấu cách phải đặt trong ngoặc kép |
| App lỗi `OOM command not allowed` | Redis hàng đợi đầy. Xem bảng "Redis theo project" trong `make report-preview` để biết app nào. Chuyển cache của app đó sang `REDIS_CACHE_URL`, dọn key thừa, hoặc tăng `REDIS_MAXMEMORY` rồi `make up` |
| Redis `NOPERM No permissions to access a key` | App chưa đặt key prefix `<tên>:` — đặt prefix, hoặc tạo lại với `redis_full=1` |
| Mail báo `Không kết nối được Google Drive` / log `invalid_grant` | Token Drive bị thu hồi → `rclone config reconnect gdrive:` (qua SSH tunnel port 53682) |
| `Gửi mail thất bại: sai REPORT_SMTP_USER / PASSWORD` | Phải dùng App Password, không phải mật khẩu Gmail |
| Mail báo backup quá 26 giờ | Cron không chạy — xem `crontab -l` và `logs/cron.log` |
| Container restart liên tục | `make logs <service>` |
| Domain trả **502** | App chưa chạy hoặc sai tên/port → `make sites`; kiểm tra `container_name` và port app lắng nghe |
| Không có HTTPS / lỗi chứng chỉ | DNS chưa trỏ về VPS hoặc cổng 80/443 bị chặn ở firewall nhà cung cấp → `make logs caddy` |
| App thấy IP client là `172.18.x.x` | App chưa tin `X-Forwarded-For` (xem mục 4), hoặc request đi qua `127.0.0.1` thay vì domain |
| App kết nối nhầm Redis/Postgres | Có container khác trùng tên → `make names` |

---

## 11. Bảo mật

- **Bí mật không commit:** `.env`, `projects/*.env` (quyền `600`, đã có trong `.gitignore`).
  Nên lưu bản sao vào password manager.
- **Mật khẩu khôi phục** chỉ nằm trong password manager của bạn, không có trên server hay Drive.
  Không có nó thì bản cấu hình trên Drive không giải mã được.
- `~/.config/rclone/rclone.conf` chứa token truy cập **toàn bộ Google Drive** của tài khoản — không copy đi nơi khác.
- Port DB/UI chỉ bind `127.0.0.1`; truy cập từ ngoài qua SSH tunnel.
- Chỉ **Caddy** mở `80`/`443` ra internet. App **không bao giờ** publish port ra `0.0.0.0`
  (`ports: "3000:3000"`): Docker vượt qua ufw nên app sẽ lộ ra internet dù firewall đã chặn.
  Cần thử từ chính VPS thì dùng `127.0.0.1:3000:3000`.
- Mỗi project có user riêng, quyền giới hạn trong tài nguyên của mình — không dùng tài khoản admin trong app.
- `make down` **không** mất dữ liệu. **Không** chạy `docker compose down -v` (xoá volume).
