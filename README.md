# Infra — hạ tầng dev trên Windows

Bộ **PostgreSQL · Redis · RabbitMQ · MinIO** chạy bằng Docker Desktop trên máy Windows, dùng chung cho nhiều repo khi dev.
Cùng image và phiên bản với VPS. Nhánh này chỉ để chạy hạ tầng: không có Caddy, backup, mail báo cáo hay cron.

```
┌──────────────────────── máy Windows ─────────────────────────┐
│                                                              │
│  app trong Docker ──┐  network      ┌─ postgres    :5432     │
│  (shop-app, ...)    ├─ infra ───────┼─ redis       :6379     │
│                     │               ├─ redis-cache :6380     │
│  app chạy thẳng ────┘  localhost    ├─ rabbitmq    :5672     │
│  (npm run dev, ...)                 └─ minio       :9000     │
│                                                              │
│  port chỉ mở trên 127.0.0.1 (BIND_IP trong .env)             │
└──────────────────────────────────────────────────────────────┘
```

## 1. Cài đặt

Yêu cầu: **Docker Desktop** (WSL 2 backend) đang chạy và **Git for Windows** (có Git Bash, `openssl`).

```bash
./infra init      # sinh .env với mật khẩu ngẫu nhiên
./infra up        # khởi động 5 container, chờ healthy: ./infra ps
./infra ui        # địa chỉ + tài khoản admin
```

Từ PowerShell / cmd dùng `.\infra.cmd` thay cho `./infra` (ví dụ `.\infra.cmd up`).

| Service | Image | Port (localhost) | Giao diện quản trị |
|---------|-------|------------------|--------------------|
| PostgreSQL 17 | `postgres:17-alpine` | 5432 | DBeaver, TablePlus… |
| Redis 8 (hàng đợi) | `redis:8-alpine` | 6379 | Redis Insight… |
| Redis 8 (cache) | `redis:8-alpine` | 6380 | Redis Insight… |
| RabbitMQ 4 | `rabbitmq:4-management-alpine` | 5672 | http://localhost:15672 |
| MinIO | `pgsty/minio` | 9000 | http://localhost:9001 |

## 2. Lệnh

| Lệnh | Mô tả |
|------|-------|
| `./infra up` / `down` / `ps` | Bật / tắt (giữ dữ liệu) / trạng thái |
| `./infra logs postgres` | Xem log một service |
| `./infra restart redis` | Khởi động lại |
| `./infra pull` | Cập nhật image rồi chạy lại |
| `./infra status` | Tình trạng hạ tầng dạng text |
| `./infra ui` | Địa chỉ + tài khoản admin |
| **`./infra new shop`** | **Tạo project, menu tick chọn service** |
| `./infra new shop --services postgres,redis` | Tạo project không cần menu |
| `./infra enable shop [minio]` | Bật thêm service |
| `./infra disable shop minio` | Tắt service, xoá dữ liệu service đó |
| `./infra drop shop` | Xoá project |
| `./infra list` | Bảng project × service |
| `./infra info shop` | Service + credentials của project |
| `./infra grant-createrole shop` / `revoke-createrole shop` | Cho / thu quyền tạo role con của user Postgres |
| `./infra reprovision` | Dựng lại tài khoản các service từ `projects/*.env`, giữ mật khẩu (sau khi lỡ xoá volume) |
| `./infra names` | Kiểm tra tên container trùng trong network `infra` (app nối nhầm Postgres/Redis) |

## 3. Tạo project và kết nối app

```bash
./infra new shop --services postgres,redis
```

Kết quả là **`projects/shop.env`** chứa credentials của các service đã chọn. Mỗi project có tài nguyên riêng, cách ly:

| Service | Tài nguyên | Cách ly |
|---------|-----------|---------|
| postgres | database `shop`, user `shop` | không kết nối được database khác |
| redis | ACL user `shop` trên `redis` và `redis-cache` | chỉ đọc/ghi key `shop:*` (app phải đặt prefix `shop:`; không đặt được thì `--redis-full`) |
| rabbitmq | vhost `shop`, user `shop` | chỉ thấy vhost của mình |
| minio | bucket `shop` (dấu `_` thành `-`), access key `shop` | chỉ truy cập bucket của mình |

`REDIS_URL` (instance hàng đợi, đầy thì từ chối ghi) dùng cho queue/lock; `REDIS_CACHE_URL` (đầy thì tự xoá key cũ) dùng cho cache/session.

**App chạy trong Docker:** copy `projects/shop.env` thành `.env` của repo, gắn container vào network `infra`
(mẫu: [`examples/docker-compose.app.yml`](examples/docker-compose.app.yml)). App kết nối bằng tên service
`postgres`, `redis`, `redis-cache`, `rabbitmq`, `minio`. Mỗi container đặt `container_name` có tiền tố project
(`shop-app`), **không** dùng các tên trên để tránh kết nối nhầm.

**App chạy thẳng trên Windows** (`npm run dev`, `php artisan serve`…): dùng cùng credentials, đổi host thành
`localhost`. Port giữ nguyên, riêng **redis-cache là `6380`**.

`drop` / `disable` nén dữ liệu Postgres và MinIO vào `backups/dropped/` trước khi xoá (Redis, RabbitMQ xoá luôn).

## 4. Cấu hình (.env)

| Biến | Mặc định | Ý nghĩa |
|------|----------|---------|
| `BIND_IP` | `127.0.0.1` | IP bind các port (`0.0.0.0` = máy khác trong LAN truy cập được) |
| `TZ` | `Asia/Ho_Chi_Minh` | Múi giờ container |
| `POSTGRES_USER` / `_PASSWORD` | `admin` / random | Admin Postgres |
| `REDIS_PASSWORD` | random | Mật khẩu user `default` (admin) của cả 2 Redis |
| `REDIS_MAXMEMORY` / `REDIS_CACHE_MAXMEMORY` | `2gb` | Giới hạn bộ nhớ 2 instance Redis |
| `RABBITMQ_USER` / `_PASSWORD` | `admin` / random | Admin RabbitMQ |
| `MINIO_ROOT_USER` / `_PASSWORD` | `admin` / random | Root MinIO |

Mật khẩu admin chỉ được đặt **khi khởi tạo volume lần đầu**; đổi sau đó phải đổi cả bên trong service.
Dữ liệu nằm trong volume `infra_postgres_data`, `infra_redis_data`, `infra_redis_cache_data`, `infra_rabbitmq_data`,
`infra_minio_data`. `./infra down` **không** mất dữ liệu; `docker compose down -v` thì có.

## 5. Ghi chú Windows

- Repo có `.gitattributes` ép mọi file về **LF**. Nếu clone trước khi có file này mà Redis báo lỗi `\r`,
  chạy `git rm -r --cached -q . && git reset --hard` (khi không có thay đổi chưa commit) để checkout lại.
- Script tự đặt `MSYS_NO_PATHCONV=1` để Git Bash không đổi đường dẫn trong container (`/tmp/...`) thành
  `C:/Program Files/Git/...` khi gọi `docker`.
- Postgres đặt `shared_buffers=2GB`, cùng 2 Redis tối đa 2 GB mỗi cái: Docker Desktop cần khoảng ≥ 8 GB RAM
  (Settings → Resources, hoặc `memory=` trong `%UserProfile%\.wslconfig`).

## 6. Xử lý sự cố

| Triệu chứng | Cách xử lý |
|-------------|-----------|
| `docker: command not found` / không kết nối được daemon | Mở Docker Desktop, chờ Engine running |
| Redis restart liên tục, log có `\r` | File bị CRLF, xem mục 5 |
| `port is already allocated` | Port đang bị chiếm (Postgres/Redis cài sẵn trên Windows, container khác…): tắt nó, hoặc sửa port trong `docker-compose.yml` |
| App báo không resolve được `postgres` | Container app chưa gắn network `infra`, hoặc app chạy ngoài Docker thì phải dùng `localhost` |
| Redis `NOPERM No permissions to access a key` | App chưa đặt key prefix `<tên>:`; đặt prefix, hoặc tạo lại với `--redis-full` |
| App lỗi `OOM command not allowed` | Redis hàng đợi đầy: chuyển cache sang `REDIS_CACHE_URL`, hoặc tăng `REDIS_MAXMEMORY` rồi `./infra up` |
