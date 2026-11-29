# Infra dev — hạ tầng dùng chung chạy trên MacBook (nhánh `macbook-dev`)

Bộ **PostgreSQL · Redis · RabbitMQ · MinIO** chạy bằng Docker Desktop, dùng chung cho nhiều repo app khi dev.
Mỗi repo chỉ cần **gắn vào Docker network `infra`** và **đọc URL kết nối từ `.env`**, không tự dựng database.
Chỉ dùng để dev: không reverse proxy, không backup định kỳ. `drop` / `disable` nén dữ liệu vào `backups/dropped/` trước khi xoá.

```
┌──────────────────────── MacBook (Docker Desktop) ───────────────────────┐
│                                                                         │
│  shop-app (container) ──┐                 ┌─ postgres    127.0.0.1:5432 │
│  api-app  (container) ──┼──── network ────┼─ redis       127.0.0.1:6379 │
│                         │      infra      ├─ redis-cache 127.0.0.1:6380 │
│                         │                 ├─ rabbitmq    127.0.0.1:5672 │
│                         │                 └─ minio       127.0.0.1:9000 │
│                                                                         │
│  DBeaver / TablePlus / Redis Insight ──► localhost:<port> (không tunnel) │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 1. Cài đặt lần đầu

Cần: **Docker Desktop** (Settings → Resources → Memory ≥ 6 GB), **bash ≥ 4**, `make`, `openssl` (macOS có sẵn hai cái sau).

```bash
brew install bash          # macOS chỉ có bash 3.2; script cần bash 4+ (mở terminal mới sau khi cài)
cd ~/Developer/VPS-INFRA
git switch macbook-dev
make init                  # sinh .env với mật khẩu ngẫu nhiên
make up                    # khởi động hạ tầng
ln -sfn "$PWD/infra" /opt/homebrew/bin/infra   # (tuỳ chọn) gõ `infra ...` ở bất kỳ đâu
```

| Service | Image | Port | Giao diện quản trị |
|---------|-------------------|---------------|--------------------|
| PostgreSQL 17 | `postgres:17-alpine` | 5432 | app desktop (DBeaver, TablePlus…) |
| Redis 8 (hàng đợi) | `redis:8-alpine` | 6379 | app desktop (Redis Insight…) |
| Redis 8 (cache) | `redis:8-alpine` | 6380 | app desktop |
| RabbitMQ 4 | `rabbitmq:4-management-alpine` | 5672 | http://localhost:15672 |
| MinIO | `pgsty/minio` | 9000 | http://localhost:9001 |

Mọi port chỉ mở trên `127.0.0.1`, máy khác trong cùng wifi không vào được.

---

## 2. Lệnh

Chạy trong thư mục repo bằng `make <lệnh>`, hoặc ở bất kỳ đâu bằng `infra <lệnh>` (sau khi tạo symlink).

| Make | Mô tả |
|------|-------|
| `make up` / `down` / `ps` | Bật / tắt (giữ dữ liệu) / trạng thái |
| `make logs postgres` | Xem log một service |
| `make restart redis` | Khởi động lại |
| `make pull` | Cập nhật image rồi chạy lại |
| **`make new shop`** | **Tạo project — menu tick chọn service** |
| `make new shop services=postgres,redis` | Tạo project không cần menu |
| `make enable shop` / `make enable shop minio` | Bật thêm service (menu / chỉ định) |
| `make disable shop minio` | Tắt service, xoá dữ liệu service đó (nén vào `backups/dropped/` trước) |
| `make drop shop` | Xoá project (nén dữ liệu vào `backups/dropped/` trước) |
| `make list` | Bảng project × service |
| `make info shop` | Service + credentials của project |
| `make grant-createrole shop` / `revoke-createrole shop` | Cho / thu quyền tạo role con của user postgres |
| `make reprovision` | Dựng lại tài khoản các service từ `projects/*.env`, giữ mật khẩu (sau khi lỡ xoá volume) |
| `make names` | Kiểm tra tên container trùng trong network `infra` |
| `make status` | Tình trạng hạ tầng dạng text |
| `make ui` | Địa chỉ + tài khoản admin |

`make help` để xem đầy đủ.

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
| Giới hạn | `REDIS_MAXMEMORY` (512mb trên Mac) | `REDIS_CACHE_MAXMEMORY` (512mb trên Mac) |
| Ghi xuống đĩa | AOF + snapshot | Snapshot (restart vẫn giữ session) |

Cấu hình app: cache và session trỏ vào `REDIS_CACHE_URL`, hàng đợi trỏ vào `REDIS_URL`. Ví dụ Laravel:
`CACHE_STORE`/`SESSION_DRIVER=redis` với connection `cache` dùng `REDIS_CACHE_*`, `QUEUE_CONNECTION=redis`
dùng connection `default`. App chỉ dùng `REDIS_URL` vẫn chạy, nhưng cache của nó có thể làm đầy instance hàng đợi.

### Bật / tắt service sau này

```bash
make enable shop            # menu — service đã bật hiện "(đã bật)" và bị khoá
make enable shop rabbitmq   # hoặc chỉ định luôn
make disable shop rabbitmq  # hỏi xác nhận; postgres/minio được nén vào backups/dropped/ trước khi xoá
```

`enable` chỉ tạo tài nguyên cho service mới, **giữ nguyên credentials cũ**, và in ra các biến mới để
copy sang `.env` của repo. `drop` / `disable` nén dữ liệu Postgres và MinIO vào `backups/dropped/` trước khi xoá (Redis, RabbitMQ xoá luôn).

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
- **Mật khẩu role con** không nằm trong `projects/shop.env`: repo tự giữ.
- `make drop shop` / `make disable shop postgres` xoá luôn các role con do `shop` tạo.

Ví dụ (chạy bằng user `shop`, trong database `shop`):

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
cd ~/Developer && git clone <repo-url> shop && cd shop
cp ~/Developer/VPS-INFRA/projects/shop.env .env    # bổ sung biến riêng của app nếu cần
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
    ports: ["127.0.0.1:3000:3000"]   # mở http://localhost:3000 (chỉ máy này)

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
- **Cấm** dùng các tên: `postgres`, `redis`, `redis-cache`, `rabbitmq`, `minio`.
  Repo cần Redis riêng thì đặt tên khác và không gắn nó vào network `infra`.
- Kiểm tra bằng `make names`.

---

## 4. Kết nối từ app desktop

Không cần SSH tunnel, kết nối thẳng:

- **Postgres** (DBeaver / TablePlus / DataGrip): `localhost:5432`
- **Redis** (Redis Insight / Another Redis Desktop Manager): `localhost:6379` (hàng đợi), `localhost:6380` (cache)
- **RabbitMQ**: http://localhost:15672 · **MinIO Console**: http://localhost:9001
- Credentials: của project trong `projects/<tên>.env` (đổi host thành `localhost`); tài khoản admin: `make ui`

App chạy thẳng trên macOS (không Docker, vd `npm run dev`) dùng `localhost:<port>` thay cho tên service
(`postgres`, `redis`…) trong URL.

---

## 5. Cấu hình (.env)

Sinh bằng `make init` từ `.env.example`. File có quyền `600` và nằm trong `.gitignore`.

| Biến | Mặc định | Ý nghĩa |
|------|----------|---------|
| `BIND_IP` | `127.0.0.1` | IP bind các port |
| `TZ` | `Asia/Ho_Chi_Minh` | Múi giờ container |
| `POSTGRES_USER` / `_PASSWORD` | `admin` / random | Tài khoản admin Postgres |
| `REDIS_PASSWORD` | random | Mật khẩu user `default` (admin) của cả 2 Redis |
| `REDIS_MAXMEMORY` | `512mb` | Giới hạn Redis hàng đợi (đầy → từ chối ghi) |
| `REDIS_CACHE_MAXMEMORY` | `512mb` | Giới hạn Redis cache (đầy → tự xoá key cũ) |
| `RABBITMQ_USER` / `_PASSWORD` | `admin` / random | Admin RabbitMQ |
| `MINIO_ROOT_USER` / `_PASSWORD` | `admin` / random | Root MinIO |

Mật khẩu admin Postgres / RabbitMQ chỉ được đặt **khi khởi tạo volume lần đầu**. Tạo lại `.env` sau khi đã có
volume thì phải xoá volume (mất dữ liệu): `docker compose down -v` rồi `make up`, sau đó `make reprovision` để tạo lại
tài khoản các project với mật khẩu cũ trong `projects/*.env`.

---

## 6. Cấu trúc thư mục

```
VPS-INFRA/
├── infra                     # CLI chính (bash ≥ 4)
├── Makefile                  # lối tắt: make <lệnh>
├── docker-compose.yml        # các service + network "infra"
├── .env.example              # mẫu cấu hình (.env thật không commit)
├── config/
│   ├── postgres/init.sql     # chặn user thường vào DB hệ thống
│   ├── redis/redis.conf      # instance hàng đợi: noeviction, AOF
│   ├── redis/cache.conf      # instance cache: allkeys-lru
│   └── redis/start.sh        # đồng bộ mật khẩu admin vào ACL + maxmemory từ .env
├── scripts/
│   ├── lib.sh                # hàm dùng chung
│   ├── project.sh            # new / enable / disable / drop / list / info / grant-createrole + menu chọn
│   ├── names.sh              # kiểm tra tên container trùng
│   └── status.sh             # tình trạng dạng text
├── examples/
│   └── docker-compose.app.yml
├── projects/                 # <tên>.env — credentials từng project (không commit)
└── backups/dropped/          # bản nén dữ liệu trước khi drop/disable (không commit)
```

Dữ liệu nằm trong Docker volume `infra_postgres_data`, `infra_redis_data`, `infra_redis_cache_data`,
`infra_rabbitmq_data`, `infra_minio_data`.

---

## 7. Xử lý sự cố

| Triệu chứng | Cách xử lý |
|-------------|-----------|
| `Cần bash ≥ 4` | `brew install bash`, mở terminal mới (`which bash` phải ra `/opt/homebrew/bin/bash`) |
| `make up` lỗi `port is already allocated` | Có Postgres/Redis khác đang chạy trên Mac (Homebrew, Postgres.app) → tắt nó, vd `brew services stop postgresql` |
| `make up` lỗi `unexpected EOF` / timeout khi pull | Mạng chập chờn khi tải image → chạy lại `make pull` |
| `password authentication failed for user "admin"` | `.env` được tạo lại sau khi volume đã có → xem mục 5 |
| App báo không resolve được `postgres` | Container app chưa gắn network `infra` — kiểm tra `networks:` trong compose của app |
| App lỗi `OOM command not allowed` | Redis hàng đợi đầy → chuyển cache sang `REDIS_CACHE_URL`, hoặc tăng `REDIS_MAXMEMORY` rồi `make up` |
| Redis `NOPERM No permissions to access a key` | App chưa đặt key prefix `<tên>:` — đặt prefix, hoặc tạo lại với `redis_full=1` |
| App kết nối nhầm Redis/Postgres | Có container khác trùng tên → `make names` |
| Container chậm / bị kill | Docker Desktop thiếu RAM → tăng Memory trong Settings → Resources |
