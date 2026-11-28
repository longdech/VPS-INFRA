#!/usr/bin/env python3
"""
Báo cáo tình trạng hạ tầng infra qua email (Gmail SMTP).

  ./infra report                 gửi báo cáo hằng ngày tới REPORT_TO
  ./infra report --alert "..."   gửi cảnh báo khẩn (vd: backup thất bại)
  ./infra report --html out.html lưu bản HTML để xem trước, không gửi
  ./infra report --print         chỉ in bản text ra màn hình, không gửi

Cấu hình trong .env: REPORT_* (xem .env.example).
Exit code: 0 = OK, 1 = có cảnh báo/lỗi trong hạ tầng, 2 = không gửi được mail.
"""
import argparse
import html
import json
import re
import os
import shutil
import smtplib
import socket
import ssl
import subprocess
import sys
import time
from datetime import datetime
from email.message import EmailMessage
from email.utils import formataddr, make_msgid
from pathlib import Path

INFRA = Path(__file__).resolve().parent.parent
os.environ["PATH"] = f"{Path.home()}/.local/bin:/usr/local/bin:/usr/bin:/bin:" + os.environ.get("PATH", "")


# ---------------------------------------------------------------- helpers
def load_env(path):
    env = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        v = v.split(" #", 1)[0].strip().strip('"').strip("'")
        env[k.strip()] = v
    return env


def run(cmd, timeout=60):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, cwd=INFRA)
        return r.returncode, r.stdout.strip()
    except (subprocess.TimeoutExpired, FileNotFoundError) as e:
        return 1, str(e)


def dexec(service, *args, timeout=60):
    return run(["docker", "compose", "exec", "-T", service, *args], timeout=timeout)


def human(n):
    n = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024


# ---------------------------------------------------------------- collectors
class Report:
    def __init__(self, env):
        self.env = env
        self.issues = []        # (level, text)  level: "error" | "warn"
        self.sections = []      # (title, headers, rows)  hoặc (title, None, [text lines])

    def warn(self, text):
        self.issues.append(("warn", text))

    def error(self, text):
        self.issues.append(("error", text))

    def section(self, title, headers, rows):
        self.sections.append((title, headers, rows))

    @property
    def level(self):
        if any(l == "error" for l, _ in self.issues):
            return "error"
        return "warn" if self.issues else "ok"


def collect_host(r):
    disk_warn = int(r.env.get("REPORT_DISK_WARN", 80))
    mem_warn = int(r.env.get("REPORT_MEM_WARN", 90))
    du = shutil.disk_usage("/")
    disk_pct = du.used * 100 / du.total
    mem = {}
    for line in Path("/proc/meminfo").read_text().splitlines():
        k, v = line.split(":", 1)
        mem[k] = int(v.split()[0]) * 1024
    mem_used = mem["MemTotal"] - mem["MemAvailable"]
    mem_pct = mem_used * 100 / mem["MemTotal"]
    load1, load5, load15 = os.getloadavg()
    cpus = os.cpu_count() or 1
    uptime_days = float(Path("/proc/uptime").read_text().split()[0]) / 86400

    if disk_pct >= disk_warn:
        (r.error if disk_pct >= 95 else r.warn)(f"Ổ đĩa đã dùng {disk_pct:.0f}% (ngưỡng {disk_warn}%)")
    if mem_pct >= mem_warn:
        r.warn(f"RAM đã dùng {mem_pct:.0f}% (ngưỡng {mem_warn}%)")
    if load5 > cpus * 1.5:
        r.warn(f"Load trung bình 5 phút cao: {load5:.2f} ({cpus} CPU)")

    r.section("Máy chủ", ["Chỉ số", "Giá trị"], [
        ["Ổ đĩa /", f"{human(du.used)} / {human(du.total)} ({disk_pct:.0f}%), trống {human(du.free)}"],
        ["RAM", f"{human(mem_used)} / {human(mem['MemTotal'])} ({mem_pct:.0f}%)"],
        ["Load (1/5/15 phút)", f"{load1:.2f} / {load5:.2f} / {load15:.2f}  ({cpus} CPU)"],
        ["Uptime", f"{uptime_days:.1f} ngày"],
    ])


def collect_containers(r):
    code, out = run(["docker", "compose", "ps", "--all", "--format", "json"])
    if code != 0:
        r.error("Không đọc được trạng thái container (docker compose ps lỗi)")
        return
    items = [json.loads(l) for l in out.splitlines() if l.strip()]
    stats = {}
    code, sout = run(["docker", "stats", "--no-stream", "--format", "{{json .}}"] + [c["Name"] for c in items])
    if code == 0:
        for l in sout.splitlines():
            s = json.loads(l)
            stats[s["Name"]] = s
    rows = []
    for c in sorted(items, key=lambda c: c["Name"]):
        name, state, health = c["Name"], c.get("State", ""), c.get("Health", "")
        _, rc = run(["docker", "inspect", "-f", "{{.RestartCount}}", name])
        restarts = int(rc) if rc.isdigit() else 0
        if state != "running":
            r.error(f"Container {name} không chạy ({state})")
        elif health == "unhealthy":
            r.error(f"Container {name} unhealthy")
        if restarts > 0:
            r.warn(f"Container {name} đã tự khởi động lại {restarts} lần")
        s = stats.get(name, {})
        st = state + (f" ({health})" if health else "")
        rows.append([name.replace("infra-", ""), st, s.get("CPUPerc", "-"),
                     s.get("MemUsage", "-").split(" / ")[0], str(restarts)])
    r.section("Containers", ["Service", "Trạng thái", "CPU", "RAM", "Restart"], rows)


def collect_postgres(r):
    code, out = dexec("postgres", "psql", "-U", r.env["POSTGRES_USER"], "-d", "postgres", "-tAF", "\t", "-c",
                      "SELECT d.datname, pg_database_size(d.datname), "
                      "(SELECT count(*) FROM pg_stat_activity a WHERE a.datname = d.datname) "
                      "FROM pg_database d WHERE NOT d.datistemplate ORDER BY 2 DESC")
    if code != 0:
        r.error("Không truy vấn được Postgres")
        return
    rows = []
    for line in out.splitlines():
        db, size, conns = line.split("\t")
        rows.append([db, human(int(size)), conns])
    _, total = dexec("postgres", "psql", "-U", r.env["POSTGRES_USER"], "-d", "postgres", "-tAc",
                     "SELECT count(*) || ' / ' || current_setting('max_connections') FROM pg_stat_activity")
    r.section(f"Postgres — kết nối: {total}", ["Database", "Dung lượng", "Kết nối"], rows)


REDIS_SAMPLE = 300   # số key lấy mẫu để ước lượng dung lượng mỗi project


def redis_info(service):
    code, out = dexec(service, "redis-cli", "--no-auth-warning", "INFO")
    if code != 0:
        return None
    return dict(l.split(":", 1) for l in out.replace("\r", "").splitlines() if ":" in l and not l.startswith("#"))


def redis_prefix_usage(service, prefix):
    """(số key, dung lượng ước lượng) của các key bắt đầu bằng prefix — đếm bằng SCAN, lấy mẫu MEMORY USAGE"""
    pattern = "".join("\\" + ch if ch in "\\*?[]" else ch for ch in prefix) + "*"   # escape glob của SCAN
    code, out = dexec(service, "sh", "-c", 'redis-cli --no-auth-warning --scan --count 1000 --pattern "$0" | wc -l', pattern, timeout=120)
    count = int(out) if code == 0 and out.isdigit() else 0
    if count == 0:
        return 0, 0
    code, keys = dexec(service, "sh", "-c", f'redis-cli --no-auth-warning --scan --count 1000 --pattern "$0" | head -n {REDIS_SAMPLE}', pattern)
    sample = [k for k in keys.splitlines() if k]
    if not sample:
        return count, 0
    cmds = "".join('MEMORY USAGE "' + k.replace("\\", "\\\\").replace('"', '\\"') + '"\n' for k in sample)
    try:
        r = subprocess.run(["docker", "compose", "exec", "-T", service, "redis-cli", "--no-auth-warning"],
                           input=cmds, capture_output=True, text=True, timeout=60, cwd=INFRA)
        sizes = [int(x) for x in r.stdout.split() if x.isdigit()]
    except Exception:
        sizes = []
    return count, (sum(sizes) / len(sizes) * count) if sizes else 0


def collect_redis(r):
    warn = int(r.env.get("REPORT_REDIS_WARN", 70))
    rows, inst = [], {}
    for service, label in (("redis", "redis (hàng đợi)"), ("redis-cache", "redis-cache")):
        info = redis_info(service)
        if info is None:
            r.error(f"Không truy vấn được {service}")
            continue
        inst[service] = info
        used, maxm = int(info.get("used_memory", 0)), int(info.get("maxmemory", 0))
        pct = used * 100 / maxm if maxm else 0
        keys = sum(int(v.split(",")[0].split("=")[1]) for k, v in info.items() if re.fullmatch(r"db\d+", k))
        if service == "redis":
            # noeviction: đầy là MỌI app lỗi ghi -> cảnh báo sớm
            if pct >= 90:
                r.error(f"Redis (hàng đợi) đã dùng {pct:.0f}% — sắp đầy, mọi app sẽ lỗi ghi (OOM)")
            elif pct >= warn:
                r.warn(f"Redis (hàng đợi) đã dùng {pct:.0f}% (ngưỡng {warn}%) — xem bảng theo project bên dưới")
            if info.get("rdb_last_bgsave_status") != "ok" or info.get("aof_last_write_status", "ok") != "ok":
                r.error("Redis ghi dữ liệu xuống đĩa bị lỗi (RDB/AOF)")
            extra = f"policy {info.get('maxmemory_policy', '?')}"
        else:
            extra = f"policy {info.get('maxmemory_policy', '?')}, đã tự xoá {info.get('evicted_keys', '0')} key"
        rows.append([label, f"{info.get('used_memory_human', '?')} / {human(maxm) if maxm else '∞'} ({pct:.0f}%)",
                     str(keys), info.get("connected_clients", "?"), extra])
    if rows:
        r.section("Redis", ["Instance", "Bộ nhớ", "Key", "Client", "Ghi chú"], rows)

    # Dung lượng theo project (theo prefix) — để biết app nào làm đầy Redis
    prow = []
    for name in project_services():
        envf = INFRA / "projects" / f"{name}.env"
        if "redis" not in project_services()[name]:
            continue
        prefix = next((l.split("=", 1)[1] for l in envf.read_text().splitlines() if l.startswith("REDIS_PREFIX=")), "")
        if not prefix:
            prow.append([name, "toàn quyền key — không tách được", "", ""])
            continue
        cells = [name]
        for service in ("redis", "redis-cache"):
            if service not in inst:
                cells.append("?")
                continue
            n, est = redis_prefix_usage(service, prefix)
            used = int(inst[service].get("used_memory", 0)) or 1
            cells.append(f"{n} key, ~{human(est)} ({est * 100 / used:.0f}%)" if n else "—")
        prow.append(cells + [prefix])
    if prow:
        r.section("Redis theo project (ước lượng)", ["Project", "redis (hàng đợi)", "redis-cache", "Prefix"], prow)


def collect_rabbitmq(r):
    qwarn = int(r.env.get("REPORT_QUEUE_WARN", 1000))
    code, out = dexec("rabbitmq", "rabbitmqctl", "-q", "list_vhosts", "name")
    if code != 0:
        r.error("Không truy vấn được RabbitMQ")
        return
    rows = []
    for vh in [v for v in out.splitlines()[1:] if v.strip()]:
        _, q = dexec("rabbitmq", "rabbitmqctl", "-q", "list_queues", "-p", vh, "name", "messages", "consumers")
        for line in q.splitlines()[1:]:
            parts = line.split("\t")
            if len(parts) != 3:
                continue
            name, msgs, cons = parts
            if int(msgs) >= qwarn:
                r.warn(f"RabbitMQ queue {vh}/{name} tồn {msgs} message")
            if int(msgs) > 0 and int(cons) == 0:
                r.warn(f"RabbitMQ queue {vh}/{name} có {msgs} message nhưng không có consumer")
            rows.append([vh, name, msgs, cons])
    r.section("RabbitMQ — queues", ["Vhost", "Queue", "Messages", "Consumers"], rows or [["—", "(chưa có queue)", "", ""]])


def collect_minio(r):
    code, out = dexec("minio", "sh", "-c",
                      'mc alias set local http://localhost:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null '
                      '&& mc du --json --depth 2 local')
    if code != 0:
        r.error("Không truy vấn được MinIO")
        return
    rows = []
    for l in out.splitlines():
        d = json.loads(l)
        if d.get("prefix"):
            rows.append([d["prefix"].rstrip("/"), human(d.get("size", 0)), str(d.get("objects", 0))])
    r.section("MinIO — buckets", ["Bucket", "Dung lượng", "Số file"], rows or [["(chưa có bucket)", "", ""]])


def collect_backup(r):
    max_age = float(r.env.get("REPORT_BACKUP_MAX_AGE_HOURS", 26))
    f = INFRA / "logs" / "backup-last.json"
    if not f.exists():
        r.error("Chưa có kết quả backup nào")
        return
    try:
        d = json.loads(f.read_text())
        started = datetime.strptime(d["started"], "%Y%m%d_%H%M%S")
    except Exception:
        r.error("Không đọc được logs/backup-last.json")
        return
    age_h = (datetime.now() - started).total_seconds() / 3600
    if age_h > max_age:
        r.error(f"Backup gần nhất đã cách đây {age_h:.0f} giờ (cron có thể không chạy)")
    if d["status"] != "ok":
        r.error(f"Backup lần gần nhất lỗi {d['failed']}/{d['total']} mục")
    if not d.get("upload"):
        r.warn("Backup chỉ lưu trên VPS, chưa upload lên Drive")
    if not (INFRA / "config" / "recovery.pub").exists():
        r.warn("Chưa bật backup cấu hình mã hoá (.env, projects/*.env) — chạy: make recovery-setup")
    rows = [[("✅" if i["status"] == "ok" else "❌") + " " + i["item"], human(i["bytes"]), i["note"]] for i in d["items"]]
    title = (f"Backup — {started:%d/%m %H:%M}, {d['total'] - d['failed']}/{d['total']} OK, "
             f"{d['seconds']}s → {d['remote'] if d.get('upload') else 'chỉ local'}")
    r.section(title, ["Mục", "Dung lượng", "Ghi chú"], rows)


def collect_drive(r):
    remote = r.env.get("BACKUP_RCLONE_REMOTE", "gdrive:infra_backups")
    base = remote.split(":", 1)[0] + ":"
    if not shutil.which("rclone"):
        return
    code, out = run(["rclone", "about", base, "--json"], timeout=60)
    if code != 0:
        r.error(f"Không kết nối được Google Drive ({base}) — token có thể đã hết hạn: chạy rclone config reconnect {base}")
        return
    a = json.loads(out)
    host = r.env.get("BACKUP_HOST_LABEL", socket.gethostname().split(".")[0])
    _, sz = run(["rclone", "size", "--json", f"{remote}/{host}"], timeout=120)
    try:
        s = json.loads(sz)
        ours = f"{human(s['bytes'])} ({s['count']} file)"
    except Exception:
        ours = "?"
    total, used = a.get("total"), a.get("used", 0)
    if total and used * 100 / total >= 90:
        r.warn(f"Google Drive đã dùng {used * 100 / total:.0f}%")
    r.section("Google Drive", ["Chỉ số", "Giá trị"], [
        ["Backup của server này", ours],
        ["Drive đã dùng", f"{human(used)}" + (f" / {human(total)}" if total else "")],
    ])


SERVICES = ["postgres", "redis", "rabbitmq", "minio"]


def project_services():
    """{project: [services]} đọc từ dòng INFRA_SERVICES trong projects/*.env"""
    out = {}
    for f in sorted((INFRA / "projects").glob("*.env")):
        svcs = []
        for line in f.read_text().splitlines():
            if line.startswith("INFRA_SERVICES="):
                svcs = [x for x in line.split("=", 1)[1].split(",") if x]
                break
        out[f.stem] = svcs
    return out


def collect_projects(r):
    projects = project_services()
    rows = [[name] + ["✔" if s in svcs else "·" for s in SERVICES] for name, svcs in projects.items()]
    r.section(f"Projects ({len(projects)})", ["Project"] + SERVICES, rows or [["(chưa có project)"] + [""] * len(SERVICES)])


# ---------------------------------------------------------------- Caddy / domain
RESERVED_NAMES = {"postgres", "redis", "redis-cache", "rabbitmq", "minio", "caddy"}


def infra_dns_names():
    """[(tên_dns, container)] của mọi container trong network infra"""
    code, out = run(["docker", "network", "inspect", "infra", "-f", "{{range $id, $c := .Containers}}{{$id}} {{end}}"])
    ids = out.split() if code == 0 else []
    if not ids:
        return []
    code, out = run(["docker", "inspect", "-f", "{{json .Name}} {{json .NetworkSettings.Networks.infra.DNSNames}}"] + ids)
    pairs = set()
    for line in out.splitlines():
        name_json, _, dns_json = line.partition(" ")
        cname = json.loads(name_json).lstrip("/")
        for d in json.loads(dns_json) or []:
            if not (len(d) == 12 and all(ch in "0123456789abcdef" for ch in d)):
                pairs.add((d, cname))
    return sorted(pairs)


def cert_days_left(domain):
    """Số ngày còn lại của chứng chỉ Caddy đang phục vụ cho domain (kết nối thẳng 127.0.0.1:443)."""
    ctx = ssl.create_default_context()
    with socket.create_connection(("127.0.0.1", 443), timeout=10) as sock:
        with ctx.wrap_socket(sock, server_hostname=domain) as tls:
            not_after = ssl.cert_time_to_seconds(tls.getpeercert()["notAfter"])
    return (not_after - time.time()) / 86400


def parse_sites():
    """[(file, [domains], upstream)] từ config/caddy/sites/*.caddy"""
    sites = []
    for f in sorted((INFRA / "config" / "caddy" / "sites").glob("*.caddy")):
        domains, upstream = [], ""
        for line in f.read_text().splitlines():
            t = line.strip()
            if not domains and t.endswith("{") and not t.startswith("#"):
                domains = [d.strip() for d in t[:-1].split(",") if d.strip()]
            elif t.startswith("reverse_proxy ") and not upstream:
                upstream = t.split()[1]
        sites.append((f.name, domains, upstream))
    return sites


def collect_sites(r):
    names = infra_dns_names()
    owners = {}
    for d, c in names:
        owners.setdefault(d, []).append(c)
    # tên trùng: 1 tên -> nhiều container, hoặc container lạ chiếm tên service của infra
    for d, cs in sorted(owners.items()):
        if len(cs) > 1:
            r.warn(f"Tên '{d}' trong network infra trỏ tới {len(cs)} container: {', '.join(cs)}")
        elif d in RESERVED_NAMES and cs[0] != f"infra-{d}":
            r.warn(f"Container {cs[0]} dùng tên '{d}' — trùng service của infra")

    sites = parse_sites()
    if not sites:
        return
    warn_days = int(r.env.get("REPORT_CERT_WARN_DAYS", 14))
    rows = []
    for fname, domains, upstream in sites:
        host = upstream.rsplit(":", 1)[0]
        if host == "host.docker.internal":
            up = "host"
        else:
            n = len(owners.get(host, []))
            up = {0: "✘ không chạy", 1: "✔"}.get(n, f"⚠ trùng {n}")
            if n == 0:
                r.error(f"Site {domains[0] if domains else fname}: upstream {upstream} không chạy (502)")
        certs = []
        for d in domains:
            if d.startswith("http://"):
                certs.append("http")
                continue
            dom = d.removeprefix("https://").split(":")[0]
            try:
                days = cert_days_left(dom)
                certs.append(f"{days:.0f} ngày")
                if days < warn_days:
                    (r.error if days < 3 else r.warn)(f"Chứng chỉ {dom} còn {days:.0f} ngày")
            except Exception as ex:
                certs.append("lỗi")
                r.error(f"Chứng chỉ HTTPS của {dom} lỗi: {ex}")
        rows.append([", ".join(domains), upstream, up, ", ".join(certs)])
    r.section(f"Domain (Caddy) — {len(sites)}", ["Domain", "Upstream", "App", "Chứng chỉ"], rows)


# ---------------------------------------------------------------- render
COLORS = {"ok": "#1a7f37", "warn": "#9a6700", "error": "#cf222e"}
LABELS = {"ok": "✅ Bình thường", "warn": "⚠️ Có cảnh báo", "error": "❌ Có lỗi"}


def render_text(r, title, alert):
    out = [title, "=" * len(title), ""]
    if alert:
        out += [f"!!! {alert}", ""]
    out.append(f"Tổng quan: {LABELS[r.level]}")
    for lvl, t in r.issues:
        out.append(f"  [{'LỖI' if lvl == 'error' else 'CẢNH BÁO'}] {t}")
    for sec_title, headers, rows in r.sections:
        out += ["", f"## {sec_title}"]
        widths = [max(len(str(x)) for x in col) for col in zip(headers, *rows)]
        for row in [headers] + rows:
            out.append("  " + "  ".join(str(x).ljust(w) for x, w in zip(row, widths)))
    return "\n".join(out) + "\n"


def render_html(r, title, alert):
    e = html.escape
    color = COLORS[r.level]
    h = [f'<div style="font-family:-apple-system,Segoe UI,Roboto,Arial,sans-serif;max-width:760px;margin:auto;color:#1f2328">',
         f'<h2 style="margin:0 0 4px">{e(title)}</h2>',
         f'<div style="color:#656d76;font-size:13px;margin-bottom:16px">{datetime.now():%H:%M %d/%m/%Y} · {e(socket.gethostname())}</div>']
    if alert:
        h.append(f'<div style="background:#ffebe9;border:1px solid #cf222e;border-radius:6px;padding:12px;margin-bottom:12px">'
                 f'<b>🚨 {e(alert)}</b></div>')
    h.append(f'<div style="border-left:4px solid {color};background:#f6f8fa;padding:12px 16px;border-radius:4px;margin-bottom:20px">'
             f'<b style="color:{color};font-size:16px">{LABELS[r.level]}</b>')
    if r.issues:
        h.append('<ul style="margin:8px 0 0;padding-left:20px">')
        for lvl, t in r.issues:
            h.append(f'<li style="color:{COLORS[lvl]};margin:2px 0">{e(t)}</li>')
        h.append("</ul>")
    else:
        h.append('<div style="margin-top:4px;color:#656d76">Mọi service hoạt động bình thường, backup đã lên Drive.</div>')
    h.append("</div>")
    for sec_title, headers, rows in r.sections:
        h.append(f'<h3 style="font-size:15px;margin:20px 0 6px">{e(sec_title)}</h3>'
                 '<table style="border-collapse:collapse;width:100%;font-size:13px">'
                 '<tr>' + "".join(f'<th style="text-align:left;background:#f6f8fa;border:1px solid #d0d7de;padding:6px 8px">{e(x)}</th>' for x in headers) + '</tr>')
        for row in rows:
            h.append('<tr>' + "".join(f'<td style="border:1px solid #d0d7de;padding:6px 8px">{e(str(x))}</td>' for x in row) + '</tr>')
        h.append("</table>")
    h.append('<p style="color:#656d76;font-size:12px;margin-top:24px">Gửi tự động bởi infra/scripts/report.py · '
             'Xem chi tiết: <code>./infra status</code>, <code>logs/backup.log</code></p></div>')
    return "\n".join(h)


# ---------------------------------------------------------------- send
def send(env, subject, text, html_body):
    msg = EmailMessage()
    msg["Subject"] = subject
    sender = env.get("REPORT_FROM") or env.get("REPORT_SMTP_USER") or "infra@localhost"
    msg["From"] = formataddr((env.get("REPORT_FROM_NAME", "Infra Monitor"), sender))
    to = [x.strip() for x in env.get("REPORT_TO", "").split(",") if x.strip()]
    if not to:
        raise SystemExit("Chưa cấu hình REPORT_TO trong .env")
    msg["To"] = ", ".join(to)
    msg["Message-ID"] = make_msgid(domain=socket.gethostname())
    msg.set_content(text)
    msg.add_alternative(html_body, subtype="html")

    host = env.get("REPORT_SMTP_HOST", "smtp.gmail.com")
    port = int(env.get("REPORT_SMTP_PORT", 587))
    user, pwd = env.get("REPORT_SMTP_USER", ""), env.get("REPORT_SMTP_PASSWORD", "").replace(" ", "")
    if not user or not pwd:
        raise SystemExit("Chưa cấu hình REPORT_SMTP_USER / REPORT_SMTP_PASSWORD trong .env")
    ctx = ssl.create_default_context()
    last = None
    for attempt in range(3):
        try:
            if port == 465:
                s = smtplib.SMTP_SSL(host, port, context=ctx, timeout=30)
            else:
                s = smtplib.SMTP(host, port, timeout=30)
                s.starttls(context=ctx)
            with s:
                s.login(user, pwd)
                s.send_message(msg)
            return to
        except smtplib.SMTPAuthenticationError:
            raise
        except Exception as ex:
            last = ex
            time.sleep(10 * (attempt + 1))
    raise last


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--alert", help="gửi dạng cảnh báo khẩn với nội dung này")
    ap.add_argument("--html", metavar="FILE", help="lưu bản HTML ra file để xem trước, không gửi")
    ap.add_argument("--print", dest="print_only", action="store_true", help="chỉ in ra màn hình")
    args = ap.parse_args()

    env = load_env(INFRA / ".env")
    host = env.get("BACKUP_HOST_LABEL", socket.gethostname().split(".")[0])
    r = Report(env)
    used = {s for svcs in project_services().values() for s in svcs}
    collectors = [collect_host, collect_containers, collect_projects, collect_sites, collect_backup, collect_drive]
    # chỉ báo cáo chi tiết service đang có project dùng
    collectors += [fn for svc, fn in (("postgres", collect_postgres), ("redis", collect_redis),
                                      ("rabbitmq", collect_rabbitmq), ("minio", collect_minio)) if svc in used]
    for fn in collectors:
        try:
            fn(r)
        except Exception as ex:  # một phần lỗi không làm hỏng cả báo cáo
            r.error(f"Lỗi khi thu thập {fn.__name__.replace('collect_', '')}: {ex}")

    today = datetime.now().strftime("%d/%m/%Y %H:%M")    # có giờ: 2 mail/ngày không bị Gmail gộp luồng
    title = f"Báo cáo hạ tầng {host} — {today}"
    icon = {"ok": "✅", "warn": "⚠️", "error": "❌"}[r.level]
    if args.alert:
        subject = f"[Infra {host}] 🚨 {args.alert}"
    else:
        summary = "OK" if r.level == "ok" else f"{len(r.issues)} vấn đề"
        subject = f"[Infra {host}] {icon} {summary} — {today}"

    text = render_text(r, title, args.alert)
    if args.print_only:
        print(f"Subject: {subject}\n")
        print(text)
        return 0 if r.level == "ok" else 1
    html_body = render_html(r, title, args.alert)
    if args.html:
        Path(args.html).write_text(f"<!doctype html><meta charset=utf-8><title>{html.escape(subject)}</title>{html_body}")
        print(f"Đã lưu bản xem trước: {args.html}")
        return 0 if r.level == "ok" else 1

    try:
        to = send(env, subject, text, html_body)
    except smtplib.SMTPAuthenticationError:
        print("Gửi mail thất bại: sai REPORT_SMTP_USER / REPORT_SMTP_PASSWORD (cần App Password, không phải mật khẩu Gmail)", file=sys.stderr)
        return 2
    except SystemExit as ex:
        print(f"Gửi mail thất bại: {ex}", file=sys.stderr)
        return 2
    except Exception as ex:
        print(f"Gửi mail thất bại: {ex}", file=sys.stderr)
        return 2
    print(f"Đã gửi '{subject}' tới {', '.join(to)}")
    return 0 if r.level == "ok" else 1


if __name__ == "__main__":
    sys.exit(main())
