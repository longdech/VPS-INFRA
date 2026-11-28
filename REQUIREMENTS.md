# Yêu cầu VPS & các bước dựng

Checklist để dựng repo `infra` trên một VPS mới (hoặc dựng lại khi chuyển server).
Đã kiểm tra trên: **Ubuntu 22.04.5 LTS** (vps2).

---

## 1. Phần cứng

| | Tối thiểu | Khuyến nghị | Ghi chú |
|---|---|---|---|
| CPU | 2 vCPU | 4 vCPU+ | |
| RAM | 4 GB | 8 GB+ | Riêng infra lúc rảnh dùng khoảng **0,3–0,5 GB**. Hai Redis có thể dùng tới `REDIS_MAXMEMORY` + `REDIS_CACHE_MAXMEMORY` (mặc định 2 + 2 GB) khi đầy; tính phần này khi chọn RAM |
| Ổ đĩa | 40 GB SSD | 100 GB+ SSD | Image Docker khoảng 4 GB + dữ liệu database + chỗ trống cho file backup tạm |
| Mạng | IP public, mở chiều vào **cổng 22 (SSH)**, **80, 443 (TCP) và 443 (UDP)** | | 80/443 cho Caddy (website + xin chứng chỉ Let's Encrypt). Mở ở firewall của nhà cung cấp VPS nếu có |

Cần cho phép kết nối **chiều ra** tới:

| Đích | Cổng | Để làm gì |
|---|---|---|
| Docker Hub (`registry-1.docker.io`) | 443 | Tải image |
| Google Drive API (`www.googleapis.com`) | 443 | Upload backup |
| `smtp.gmail.com` | 587 | Gửi mail báo cáo |
| `downloads.rclone.org` | 443 | Cài rclone (chỉ một lần) |
| Let's Encrypt (`acme-v02.api.letsencrypt.org`) | 443 | Caddy xin và gia hạn chứng chỉ HTTPS |

---

## 2. Phần mềm cần cài

| Phần mềm | Phiên bản đã test | Dùng cho | Cài bằng |
|---|---|---|---|
| Docker Engine | 29.10 | Chạy toàn bộ service | `get.docker.com` (mục 3) |
| Docker Compose plugin | v5.8 (cần **v2+**) | `docker compose` | Đi kèm Docker Engine |
| make | 4.3 | Lệnh `make ...` | `apt` |
| git | 2.34 | Clone repo infra và các repo app | `apt` |
| python3 | 3.10 (cần **≥ 3.8**, chỉ dùng thư viện chuẩn) | Mail báo cáo (`report.py`) | Có sẵn trên Ubuntu |
| openssl | 3.0 | Sinh mật khẩu ngẫu nhiên | Có sẵn |
| curl, unzip | — | Cài rclone | `apt` |
| util-linux (`flock`), gzip, tar, cron | — | Khoá chống chạy trùng, nén, lập lịch | Có sẵn trên Ubuntu |
| rclone | 1.76 | Upload backup lên Google Drive | Cài vào `~/.local/bin` (mục 3), không cần sudo |

Không cần cài PostgreSQL, Redis, RabbitMQ, MinIO hay **nginx/Caddy** trên máy, vì tất cả đều chạy trong Docker.
Nếu máy đã có sẵn nginx hoặc apache chiếm cổng 80/443 thì phải gỡ hoặc tắt trước (`sudo systemctl disable --now nginx`).

---

## 3. Các bước cài (chạy một lần)

### 3.1. Hệ thống (cần sudo)

```bash
# Gói cơ bản
sudo apt update
sudo apt install -y make git curl unzip python3 openssl cron

# Docker Engine + Compose plugin
curl -fsSL https://get.docker.com | sudo sh

# Cho user hiện tại chạy docker không cần sudo (đăng xuất rồi SSH lại để có hiệu lực)
sudo usermod -aG docker "$USER"

# Múi giờ: cron và giờ trong báo cáo chạy theo múi giờ này
sudo timedatectl set-timezone Asia/Ho_Chi_Minh

# Bật cron và Docker khi khởi động máy
sudo systemctl enable --now cron docker
```

Kiểm tra lại sau khi SSH vào lại:

```bash
docker run --rm hello-world && docker compose version && make --version | head -1
```

### 3.2. rclone (không cần sudo)

```bash
mkdir -p ~/.local/bin && cd /tmp
curl -fsSLO https://downloads.rclone.org/rclone-current-linux-amd64.zip
unzip -q rclone-current-linux-amd64.zip
install -m 755 rclone-*-linux-amd64/rclone ~/.local/bin/rclone
rm -rf rclone-*-linux-amd64*
rclone version | head -1
```

Trên Ubuntu, `~/.local/bin` tự được thêm vào PATH khi đăng nhập. Nếu `rclone` báo không tìm thấy lệnh thì SSH vào lại.

---

## 4. Dựng hạ tầng

```bash
# 1. Lấy mã nguồn
mkdir -p ~/workspace && cd ~/workspace
git clone <url-repo-infra> infra && cd infra

# 2. Sinh .env (mật khẩu ngẫu nhiên) rồi khởi động
make init
make up
make ps                      # tất cả phải ở trạng thái "running" / "healthy"

# 3. Lệnh `infra` dùng được ở bất kỳ thư mục nào
ln -sfn "$PWD/infra" ~/.local/bin/infra
```

**Khi chuyển từ server cũ sang:** **không** chạy `make init` và `make up`. Kết nối Drive (mục 5) rồi chạy
`make restore-all from=<host cũ>`: lệnh tự giải mã `.env` và `projects/*.env` (hỏi mật khẩu khôi phục), khởi động,
và khôi phục toàn bộ dữ liệu. Chi tiết: [README → Chuyển sang server mới](README.md#chuyển-sang-server-mới).

---

## 5. Kết nối Google Drive (backup)

Làm theo [README → Cấu hình Google Drive](README.md#cấu-hình-google-drive-một-lần). Tóm tắt:

1. Trên Google Cloud Console: bật Drive API, tạo OAuth client loại **Desktop app**. Nếu Audience là External thì nhớ **Publish app**.
2. Từ máy local chạy `ssh -L 53682:127.0.0.1:53682 user@<vps>`, rồi trên VPS chạy `rclone config`: tạo remote tên **`gdrive`**, dùng client ID riêng, chọn auto config `y`, mở link trên trình duyệt máy local.
3. Kiểm tra bằng `rclone lsd gdrive:`.
4. Nếu đây là server thứ hai, đổi `BACKUP_HOST_LABEL` trong `.env` (ví dụ `vps3`) để backup không lẫn với server khác.

---

## 6. Domain (khi có app cần ra internet)

1. Trỏ bản ghi **A** của domain về IP VPS.
2. (Khuyến nghị) điền `ACME_EMAIL=` trong `.env` rồi `make up`.
3. `make site shop.example.com shop-app:3000`, rồi mở `https://shop.example.com`.

Chi tiết: [README → Domain & HTTPS](README.md#4-domain--https-caddy).

---

## 7. Cấu hình mail báo cáo

1. Tài khoản Gmail dùng để gửi phải bật Xác minh 2 bước, rồi tạo **App Password** tại https://myaccount.google.com/apppasswords.
2. Sửa `.env`:
   ```bash
   REPORT_SMTP_USER=email-gui@gmail.com
   REPORT_SMTP_PASSWORD="xxxx xxxx xxxx xxxx"     # phải có ngoặc kép
   REPORT_TO=nguoi-nhan@example.com
   ```
3. Thử bằng `make report`.

---

## 8. Backup cấu hình mã hoá + lập lịch

```bash
make recovery-setup     # đặt mật khẩu khôi phục (≥ 12 ký tự), chạy trong phiên SSH bình thường
make backup             # tạo bản cấu hình mã hoá đầu tiên trên Drive
make recovery-verify    # thử giải mã lại bằng mật khẩu
git add config/recovery.pub && git commit -m "Add recovery public key" && git push
```

Lưu **mật khẩu khôi phục** vào password manager **ngay**.

### Lập lịch (cron)

```bash
make cron        # tự thêm 2 dòng dưới vào crontab, đúng đường dẫn repo; chạy lại không sinh dòng trùng
```

```
0 2 * * * /home/devops/workspace/infra/infra backup >> /home/devops/workspace/infra/logs/cron.log 2>&1
0 8,16 * * * /home/devops/workspace/infra/infra report >> /home/devops/workspace/infra/logs/cron.log 2>&1
```

| Giờ | Việc |
|---|---|
| 02:00 | Backup lên Google Drive: Postgres giữ 5 bản, MinIO đồng bộ tăng dần. Nếu lỗi thì gửi mail 🚨 ngay |
| 08:00, 16:00 | Gửi mail báo cáo tình trạng hạ tầng |

Không cần thêm gì để các container tự chạy lại khi VPS khởi động lại, vì chúng đã có `restart: unless-stopped` và Docker được bật cùng hệ thống.

---

## 9. Kiểm tra sau khi dựng

```bash
make ps                                  # các container đều running / healthy
make new smoke --services postgres,redis # tạo thử một project
make backup                              # phải ra "Xong: N/N mục OK", và file xuất hiện trên Drive
make report                              # phải nhận được mail "✅ OK"
make drop smoke                          # xoá project thử
curl -s -o /dev/null -w '%{http_code}\n' http://<ip-vps>/   # từ máy local: phải ra 404 (Caddy đang trả lời)
make names                               # không có tên trùng
crontab -l                               # có đủ 2 dòng backup và report
```

- [ ] Docker và Compose chạy được mà không cần sudo
- [ ] `make ps`: các container đều healthy (gồm `caddy`)
- [ ] Từ máy local, `http://<ip-vps>/` trả 404 (cổng 80 đã mở)
- [ ] `rclone lsd gdrive:` liệt kê được thư mục
- [ ] `make backup` có file trên `gdrive:infra_backups/<host>/`
- [ ] `make report` gửi được mail tới hộp thư
- [ ] `crontab -l` có 2 dòng (`make cron`)
- [ ] `make recovery-verify` giải mã được bản cấu hình mới nhất
- [ ] Mật khẩu khôi phục đã nằm trong password manager

---

## 10. Những thứ cần giữ / sao lưu ngoài server

| Thứ cần giữ | Vì sao |
|---|---|
| **Mật khẩu khôi phục** (password manager) | Không có nó thì không giải mã được `.env` và `projects/*.env` trên Drive. Đây là thứ **duy nhất** bạn phải tự giữ |
| `.env`, `projects/*.env` | Đã được backup mã hoá lên Drive mỗi đêm (sau khi `make recovery-setup`). Chưa setup thì phải tự lưu bản sao |
| Volume `infra_caddy_data` | Chứng chỉ HTTPS. Mất thì Caddy tự xin lại, nhưng xin lại nhiều lần dễ bị Let's Encrypt chặn vài ngày. **Không** `docker volume rm` |
| `~/.config/rclone/rclone.conf` | Token Google Drive. Mất thì chỉ cần chạy lại `rclone config`, nhưng **không được để lộ** |

Dữ liệu Postgres và MinIO đã được backup lên Drive mỗi ngày. Redis và RabbitMQ không backup dữ liệu (cache, hàng đợi tạm); tài khoản dựng lại bằng `make reprovision`.
