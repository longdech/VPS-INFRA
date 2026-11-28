-- Chạy một lần khi khởi tạo volume Postgres lần đầu.
-- Không cho user thường kết nối vào DB hệ thống; mỗi project chỉ vào được DB của mình.
REVOKE CONNECT ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT ON DATABASE template1 FROM PUBLIC;
