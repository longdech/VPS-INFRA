# Infra — hạ tầng dùng chung

Bộ **PostgreSQL · Redis · RabbitMQ · MinIO** chạy bằng Docker trên một server, dùng chung cho nhiều repo.
Mỗi repo chỉ cần **gắn vào Docker network `infra`** và **đọc URL kết nối từ `.env`** — không tự dựng database.

Kèm theo: tạo/xoá tài nguyên riêng cho từng project, backup hằng ngày lên Google Drive,
mail báo cáo tình trạng mỗi sáng và cảnh báo khi có sự cố.

```
┌────────────────────────── server ──────────────────────────────┐
│                                                                │
│  repo shop (container) ──┐                  ┌─ postgres :5432  │
│  repo api  (container) ──┼─ network "infra" ┼─ redis    :6379  │
│  repo blog (container) ──┘                  ├─ rabbitmq :5672  │
│                                             └─ minio    :9000  │
│                                                                │
│  cron 02:00  backup ──────────────► Google Drive (5 bản)       │
│  cron 07:00  mail báo cáo ────────► Gmail                      │
│                                                                │
│  mọi port chỉ mở trên 127.0.0.1 ◄─── SSH tunnel ◄─── máy local │
└────────────────────────────────────────────────────────────────┘
```

---

## Mục lục

1. [Cài đặt lần đầu](#1-cài-đặt-lần-đầu)
2. [Lệnh](#2-lệnh)
3. [Tạo project và đưa repo lên chạy](#3-tạo-project-và-đưa-repo-lên-chạy)
4. [Kết nối từ máy local](#4-kết-nối-từ-máy-local)
5. [Backup](#5-backup)
6. [Mail báo cáo](#6-mail-báo-cáo)
7. [Cấu hình (.env)](#7-cấu-hình-env)
8. [Cấu trúc thư mục](#8-cấu-trúc-thư-mục)
9. [Xử lý sự cố](#9-xử-lý-sự-cố)
10. [Bảo mật](#10-bảo-mật)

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

Sau đó cấu hình [Google Drive](#cấu-hình-google-drive-một-lần), [Gmail](#cấu-hình-gmail-một-lần) và cron (`crontab -e`):

```
0 2 * * * /home/devops/workspace/infra/infra backup >> /home/devops/workspace/infra/logs/cron.log 2>&1
0 7 * * * /home/devops/workspace/infra/infra report >> /home/devops/workspace/infra/logs/cron.log 2>&1
```

| Service | Image | Port | Giao diện quản trị |
|---------|-------|------|--------------------|
| PostgreSQL 17 | `postgres:17-alpine` | 5432 | pgAdmin — 5050 |
| Redis 8 | `redis:8-alpine` | 6379 | RedisInsight — 5540 |
| RabbitMQ 4 | `rabbitmq:4-management-alpine` | 5672 | có sẵn — 15672 |
| MinIO | `pgsty/minio` ¹ | 9000 | có sẵn — 9001 |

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
REDIS_URL=redis://shop:***@redis:6379/0
REDIS_PREFIX=shop:
...
# <<< redis
```

Mỗi service tạo tài nguyên **riêng và cách ly**:

| Service | Tài nguyên | Cách ly |
|---------|-----------|---------|
| postgres | database `shop`, user `shop` | không kết nối được database khác |
| redis | ACL user `shop` | chỉ đọc/ghi key `shop:*`, không có lệnh admin (`FLUSHALL`, `CONFIG`…) |
| rabbitmq | vhost `shop`, user `shop` | chỉ thấy vhost của mình |
| minio | bucket `shop` (dấu `_` thành `-`), access key `shop` | chỉ truy cập bucket của mình |

> **Redis key prefix:** app phải đặt prefix `shop:` — Laravel `REDIS_PREFIX`, BullMQ `prefix`,
> ioredis `keyPrefix`, Spring `spring.cache.redis.key-prefix`… App không đặt được prefix:
> `make new shop redis_full=1` (cấp quyền toàn bộ key).

### Bật / tắt service sau này

```bash
make enable shop            # menu — service đã bật hiện "(đã bật)" và bị khoá
make enable shop rabbitmq   # hoặc chỉ định luôn
make disable shop rabbitmq  # hỏi xác nhận; postgres được dump vào backups/dropped/ trước khi xoá
```

`enable` chỉ tạo tài nguyên cho service mới, **giữ nguyên credentials cũ**, và in ra các biến mới để
copy sang `.env` của repo. Backup và mail báo cáo tự động theo `INFRA_SERVICES` — service không có
project nào dùng thì không backup, không báo cáo chi tiết.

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
    restart: unless-stopped
    env_file: .env
    networks: [infra]

networks:
  infra:
    external: true      # network do repo infra tạo
```

App kết nối bằng **tên service** (`postgres`, `redis`, `rabbitmq`, `minio`), không cần IP.

---

## 4. Kết nối từ máy local

Mọi port chỉ mở trên `127.0.0.1` của server — từ ngoài internet không truy cập được.
Từ máy local dùng SSH tunnel (`make tunnel` in đủ lệnh):

```bash
ssh -N -L 5432:127.0.0.1:5432 -L 6379:127.0.0.1:6379 -L 5672:127.0.0.1:5672 \
       -L 15672:127.0.0.1:15672 -L 9000:127.0.0.1:9000 -L 9001:127.0.0.1:9001 \
       -L 5050:127.0.0.1:5050 -L 5540:127.0.0.1:5540 devops@<server-ip>
```

Giữ cửa sổ đó mở, rồi trên máy local:

- **DBeaver / TablePlus / DataGrip:** kết nối `localhost:5432` (credentials trong `projects/<tên>.env`, đổi host thành `localhost`)
- **Giao diện web** (tài khoản: `make ui`):

| Giao diện | URL |
|-----------|-----|
| pgAdmin | http://localhost:5050 |
| RedisInsight | http://localhost:5540 |
| RabbitMQ | http://localhost:15672 |
| MinIO Console | http://localhost:9001 |

> Muốn mở port ra internet: đổi `BIND_IP=0.0.0.0` trong `.env` rồi `make up`.
> ⚠️ Docker tự thêm rule iptables và **vượt qua ufw** — phải tự giới hạn IP (chain `DOCKER-USER`).

---

## 5. Backup

Cron chạy **2h sáng** hằng ngày (`make backup` để chạy tay). Chỉ backup service **đang có project dùng**,
mỗi mục là một file riêng:

| Mục | File trên Drive | Kiểm tra toàn vẹn |
|-----|-----------------|-------------------|
| Postgres roles | `postgres/_globals/globals_backup_<ngày>.sql.gz` | gzip + dòng kết thúc dump |
| Mỗi database | `postgres/<db>/<db>_backup_<ngày>.sql.gz` (SQL thuần) | gzip + dòng kết thúc dump |
| Redis | `redis/redis_backup_<ngày>.tar.gz` (dump.rdb + users.acl) | gzip |
| RabbitMQ | `rabbitmq/rabbitmq_backup_<ngày>.json.gz` (definitions) | gzip + JSON hợp lệ |
| Mỗi bucket MinIO | `minio/<bucket>/<bucket>_backup_<ngày>.tar.gz` | gzip |

Đích: `gdrive:infra_backups/<BACKUP_HOST_LABEL>/…`

**Luồng mỗi file:** dump → kiểm tra toàn vẹn → upload → so kích thước Drive/local → **xoá trên VPS**
→ giữ **5 bản mới nhất** của mục đó trên Drive.

- Một mục lỗi không dừng các mục khác; có lỗi → **mail 🚨 gửi ngay**.
- Upload lỗi → file giữ lại ở `backups/`, tự dọn sau 2 ngày. Chưa cấu hình rclone → chỉ lưu local 7 ngày.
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

# RabbitMQ definitions
zcat rabbitmq_backup_*.json.gz | docker compose exec -T rabbitmq rabbitmqctl import_definitions /dev/stdin

# Redis: dừng redis, giải nén dump.rdb + users.acl vào volume infra_redis_data, bật lại
# MinIO: giải nén tar rồi `mc mirror <thư-mục> local/<bucket>`
```

---

## 6. Mail báo cáo

Cron **7h sáng** gửi tới `REPORT_TO`. Tiêu đề cho biết ngay tình trạng:

- `[Infra vps2] ✅ OK — 28/11/2026`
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

## 7. Cấu hình (.env)

Sinh bằng `make init` từ `.env.example`. File có quyền `600` và nằm trong `.gitignore`.

| Biến | Mặc định | Ý nghĩa |
|------|----------|---------|
| `BIND_IP` | `127.0.0.1` | IP bind các port (`0.0.0.0` = mở public) |
| `TZ` | `Asia/Ho_Chi_Minh` | Múi giờ container |
| `POSTGRES_USER` / `_PASSWORD` | `admin` / random | Tài khoản admin Postgres |
| `REDIS_PASSWORD` | random | Mật khẩu user `default` (admin) của Redis |
| `RABBITMQ_USER` / `_PASSWORD` | `admin` / random | Admin RabbitMQ |
| `MINIO_ROOT_USER` / `_PASSWORD` | `admin` / random | Root MinIO |
| `PGADMIN_EMAIL` / `_PASSWORD` | `admin@infra.dev` / random | Đăng nhập pgAdmin |
| `BACKUP_RCLONE_REMOTE` | `gdrive:infra_backups` | Thư mục gốc trên Drive |
| `BACKUP_HOST_LABEL` | `vps2` | Thư mục con theo server |
| `BACKUP_DRIVE_KEEP` | `5` | Số bản giữ trên Drive cho mỗi mục |
| `BACKUP_LOCAL_KEEP_DAYS` | `7` | Ngày giữ file local khi chưa có rclone |
| `BACKUP_FAILED_KEEP_DAYS` | `2` | Ngày giữ file upload lỗi |
| `BACKUP_MINIO` | `auto` | `auto` = backup bucket của project dùng minio · `false` = bỏ qua |
| `REPORT_SMTP_HOST` / `_PORT` | `smtp.gmail.com` / `587` | SMTP gửi báo cáo |
| `REPORT_SMTP_USER` / `_PASSWORD` | — | Gmail gửi + App Password |
| `REPORT_FROM_NAME` | `"Infra Monitor"` | Tên người gửi |
| `REPORT_TO` | — | Người nhận, cách nhau dấu phẩy |
| `REPORT_DISK_WARN` / `REPORT_MEM_WARN` | `80` / `90` | Ngưỡng cảnh báo % đĩa / RAM |
| `REPORT_QUEUE_WARN` | `1000` | Ngưỡng message tồn trong queue |
| `REPORT_BACKUP_MAX_AGE_HOURS` | `26` | Backup cũ hơn mức này → cảnh báo |

Đổi biến của container (`BIND_IP`…) → `make up` để áp dụng. Lưu ý: mật khẩu admin Postgres /
RabbitMQ / MinIO chỉ được đặt **khi khởi tạo volume lần đầu** — đổi sau đó phải đổi cả bên trong service.

---

## 8. Cấu trúc thư mục

```
infra/
├── infra                     # CLI chính (bash)
├── Makefile                  # lối tắt: make <lệnh>
├── docker-compose.yml        # các service + network "infra"
├── .env.example              # mẫu cấu hình (.env thật không commit)
├── config/
│   ├── postgres/init.sql     # chặn user thường vào DB hệ thống
│   ├── redis/redis.conf      # persistence, maxmemory, ACL file
│   ├── redis/start.sh        # đồng bộ mật khẩu admin vào ACL khi khởi động
│   └── pgadmin/servers.json  # khai báo sẵn server postgres trong pgAdmin
├── scripts/
│   ├── lib.sh                # hàm dùng chung
│   ├── project.sh            # new / enable / disable / drop / list / info + menu chọn
│   ├── backup.sh             # backup → Google Drive
│   ├── report.py             # mail báo cáo
│   └── status.sh             # tình trạng dạng text
├── examples/
│   └── docker-compose.app.yml
├── projects/                 # <tên>.env — credentials từng project (không commit)
├── backups/                  # file backup tạm / upload lỗi / dropped (không commit)
└── logs/                     # backup.log, backup-last.json, cron.log (không commit)
```

Dữ liệu nằm trong Docker volume `infra_postgres_data`, `infra_redis_data`, `infra_rabbitmq_data`,
`infra_minio_data`, `infra_pgadmin_data`, `infra_redisinsight_data`.

---

## 9. Xử lý sự cố

| Triệu chứng | Cách xử lý |
|-------------|-----------|
| App báo không resolve được `postgres` | Container app chưa gắn network `infra` — kiểm tra `networks:` trong compose của app |
| `File .env có dòng sai cú pháp` | Giá trị có dấu cách phải đặt trong ngoặc kép |
| Redis `NOPERM No permissions to access a key` | App chưa đặt key prefix `<tên>:` — đặt prefix, hoặc tạo lại với `redis_full=1` |
| Mail báo `Không kết nối được Google Drive` / log `invalid_grant` | Token Drive bị thu hồi → `rclone config reconnect gdrive:` (qua SSH tunnel port 53682) |
| `Gửi mail thất bại: sai REPORT_SMTP_USER / PASSWORD` | Phải dùng App Password, không phải mật khẩu Gmail |
| Mail báo backup quá 26 giờ | Cron không chạy — xem `crontab -l` và `logs/cron.log` |
| Container restart liên tục | `make logs <service>` |

---

## 10. Bảo mật

- **Bí mật không commit:** `.env`, `projects/*.env` (quyền `600`, đã có trong `.gitignore`).
  Nên lưu bản sao vào password manager.
- `~/.config/rclone/rclone.conf` chứa token truy cập **toàn bộ Google Drive** của tài khoản — không copy đi nơi khác.
- Port chỉ bind `127.0.0.1`; truy cập từ ngoài qua SSH tunnel.
- Mỗi project có user riêng, quyền giới hạn trong tài nguyên của mình — không dùng tài khoản admin trong app.
- `make down` **không** mất dữ liệu. **Không** chạy `docker compose down -v` (xoá volume).
