# Lối tắt cho ./infra — chạy `make help`
#   make new shop                          # menu tick chọn service
#   make new shop services=postgres,redis  # không cần menu
#   make enable shop                       # bật thêm service (menu)
#   make enable shop minio rabbitmq
#   make disable shop minio
#   make logs postgres

INFRA := ./infra
.DEFAULT_GOAL := help
SHELL := /bin/bash

# Các từ sau tên lệnh (vd: "shop minio" trong `make enable shop minio`) là tham số, không phải target
ARGS := $(filter-out $(firstword $(MAKECMDGOALS)),$(MAKECMDGOALS))
NAME := $(firstword $(ARGS))

need-name = @test -n "$(NAME)" || { echo "Thiếu tên project: make $@ <tên>"; exit 1; }

.PHONY: help init up down restart ps logs pull new enable disable drop list info grant-createrole revoke-createrole reprovision names status ui

help: ## Danh sách lệnh
	@echo "Dùng: make <lệnh> [tham số]"; echo
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  \033[36mmake %-18s\033[0m %s\n", $$1, $$2}'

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
disable: ## Tắt service (nén postgres/minio vào backups/dropped/ trước): make disable <tên> <service...>
	$(need-name)
	@$(INFRA) disable $(ARGS)
drop: ## Xoá project (nén dữ liệu vào backups/dropped/ trước): make drop <tên>
	$(need-name)
	@$(INFRA) drop $(NAME)
list: ## Bảng project × service
	@$(INFRA) list
info: ## Service + credentials: make info <tên>
	$(need-name)
	@$(INFRA) info $(NAME)
grant-createrole: ## Cho user postgres của project tạo role con: make grant-createrole <tên>
	$(need-name)
	@$(INFRA) grant-createrole $(NAME)
revoke-createrole: ## Thu quyền tạo role (role con vẫn giữ): make revoke-createrole <tên>
	$(need-name)
	@$(INFRA) revoke-createrole $(NAME)
reprovision: ## Dựng lại tài khoản từ projects/*.env (sau khi lỡ xoá volume): make reprovision [tên...]
	@$(INFRA) reprovision $(ARGS)
names: ## Kiểm tra tên container trùng trong network infra
	@$(INFRA) names

# ---------- Theo dõi
status: ## Tình trạng hạ tầng (text)
	@$(INFRA) status
ui: ## Địa chỉ + tài khoản admin các service
	@$(INFRA) ui

# Nuốt các tham số (tên project, service) để make không coi là target
%:
	@:
