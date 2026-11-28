# Lối tắt cho ./infra — chạy `make help`
#   make new shop                          # menu tick chọn service
#   make new shop services=postgres,redis  # không cần menu
#   make enable shop                       # bật thêm service (menu)
#   make enable shop minio rabbitmq
#   make disable shop minio
#   make logs postgres
#   make site shop.example.com shop-app:3000

INFRA := ./infra
.DEFAULT_GOAL := help
SHELL := /bin/bash

# Các từ sau tên lệnh (vd: "shop minio" trong `make enable shop minio`) là tham số, không phải target
ARGS := $(filter-out $(firstword $(MAKECMDGOALS)),$(MAKECMDGOALS))
NAME := $(firstword $(ARGS))

need-name = @test -n "$(NAME)" || { echo "Thiếu tên project: make $@ <tên>"; exit 1; }

.PHONY: help init up down restart ps logs pull new enable disable drop list info backup status report report-preview tunnel ui site unsite sites reload names

help: ## Danh sách lệnh
	@echo "Dùng: make <lệnh> [tham số]"; echo
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  \033[36mmake %-16s\033[0m %s\n", $$1, $$2}'

# ---------- Hạ tầng
init: ## Tạo .env với mật khẩu ngẫu nhiên (lần đầu)
	@$(INFRA) init
up: ## Khởi động hạ tầng
	@$(INFRA) up
down: ## Dừng hạ tầng (giữ dữ liệu)
	@$(INFRA) down
restart: ## Khởi động lại: make restart [service]
	@$(INFRA) restart $(ARGS)
ps: ## Trạng thái container
	@$(INFRA) ps
logs: ## Xem log: make logs [service]
	@$(INFRA) logs $(ARGS)
pull: ## Cập nhật image rồi chạy lại
	@$(INFRA) pull

# ---------- Project
new: ## Tạo project: make new <tên> [services=postgres,redis] [redis_full=1]
	$(need-name)
	@$(INFRA) new $(NAME) $(if $(services),--services $(services)) $(if $(redis_full),--redis-full)
enable: ## Bật thêm service: make enable <tên> [service...]
	$(need-name)
	@$(INFRA) enable $(ARGS) $(if $(redis_full),--redis-full)
disable: ## Tắt service: make disable <tên> <service...>
	$(need-name)
	@$(INFRA) disable $(ARGS)
drop: ## Xoá project: make drop <tên>
	$(need-name)
	@$(INFRA) drop $(NAME)
list: ## Bảng project × service
	@$(INFRA) list
info: ## Service + credentials: make info <tên>
	$(need-name)
	@$(INFRA) info $(NAME)

# ---------- Domain (Caddy)
site: ## Đưa app ra domain: make site <domain> <container>:<port>
	@test -n "$(word 2,$(ARGS))" || { echo "Dùng: make site <domain[,domain2]> <container>:<port>   (vd: make site shop.example.com shop-app:3000)"; exit 1; }
	@$(INFRA) site $(ARGS)
unsite: ## Gỡ domain: make unsite <domain>
	$(need-name)
	@$(INFRA) unsite $(NAME)
sites: ## Danh sách domain + trạng thái upstream
	@$(INFRA) sites
reload: ## Kiểm tra rồi nạp lại cấu hình Caddy (sau khi sửa tay)
	@$(INFRA) reload
names: ## Kiểm tra tên container trùng trong network infra
	@$(INFRA) names

# ---------- Vận hành
backup: ## Backup service đang dùng lên Google Drive
	@$(INFRA) backup
status: ## Tình trạng hạ tầng (text)
	@$(INFRA) status
report: ## Gửi mail báo cáo ngay
	@$(INFRA) report
report-preview: ## Lưu báo cáo HTML ra /tmp/infra-report.html (không gửi)
	@$(INFRA) report --html /tmp/infra-report.html
tunnel: ## In lệnh SSH tunnel cho máy local
	@$(INFRA) tunnel
ui: ## Link + tài khoản các trang quản trị
	@$(INFRA) ui

# Nuốt các tham số (tên project, service) để make không coi là target
%:
	@:
