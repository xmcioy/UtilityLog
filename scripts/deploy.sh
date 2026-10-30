#!/usr/bin/env bash
# ============================================================
# UtilityLog 一键部署 / 升级脚本（0.4.1）
#
# 两种模式：
#   install  首次部署：解析 MySQL 连接 → 建库建表 → 同步源码到运行目录
#            → 生成 db_config.json → 配置并加载 launchd → 启动并验证
#   upgrade  升级：git pull 拉最新源码 → 同步源码到运行目录（排除运行数据与凭据）
#            → 幂等 schema 变更 + 数据迁移 → 重启服务 → 验证 → 端到端回归
#
# 设计要点：
#   - 数据与程序分离：程序（源码）与运行数据（data/ images/ 凭据/日志）分目录，
#     升级只替换程序，不触碰运行数据与凭据。
#   - 变量尽量用 $HOME 与环境变量，不硬编码用户路径。
#   - 幂等：重复执行 install / upgrade 均安全。
#   - 必须验证可用才允许发布：先 HTTP 探活，再用临时数据跑端到端回归
#     （UL_SKIP_E2E=1 可跳过，但不推荐）。
#   - launchd 不可用时（无 GUI 会话上下文的 SSH / CI / 自动化环境）
#     自动回退为独立后台进程，保证服务真的起来了而不是谎报成功。
#
# 用法：
#   ./deploy.sh install          # 首次部署（需 root 密码建库建用户）
#   ./deploy.sh upgrade          # 升级（git pull + 同步 + 重启）
# 环境变量（均可覆盖默认值）：
#   UL_REPO_DIR  UL_APP_DIR  UL_DB_NAME  UL_DB_USER  UL_DB_PASS
#   UL_MYSQL_HOST  UL_MYSQL_PORT  UL_MYSQL_ROOT_USER  UL_MYSQL_ROOT_PASS
#   UL_AUTH_PORT  UL_NGINX_PORT
# ============================================================
set -euo pipefail

# ---------- 路径与环境（$HOME 推导，不硬编码用户名） ----------
REPO_DIR="${UL_REPO_DIR:-$HOME/project/UtilityLog}"
APP_DIR="${UL_APP_DIR:-$HOME/myapp/utilitylog}"
# launchd 标签由当前用户名派生（可用 UL_LAUNCHD_LABEL 覆盖），不硬编码具体用户名
LAUNCHD_LABEL="${UL_LAUNCHD_LABEL:-com.$(id -un).utility-auth}"
PLIST="$HOME/Library/LaunchAgents/$LAUNCHD_LABEL.plist"

DB_NAME="${UL_DB_NAME:-utilitylog}"
DB_USER="${UL_DB_USER:-ul_app}"
DB_PASS="${UL_DB_PASS:-}"
MYSQL_HOST="${UL_MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${UL_MYSQL_PORT:-9306}"
MYSQL_ROOT_USER="${UL_MYSQL_ROOT_USER:-root}"
MYSQL_ROOT_PASS="${UL_MYSQL_ROOT_PASS:-}"
AUTH_PORT="${UL_AUTH_PORT:-8099}"
NGINX_PORT="${UL_NGINX_PORT:-8089}"
# 独立进程模式（launchd 不可用时）的 PID 记录文件
PIDFILE="$APP_DIR/.auth_server.pid"

# ---------- supervisord 托管（0.5.4，可选优先链路） ----------
# 装了 supervisor（uv 3.14 环境或 PATH 里）就优先交给它托管 auth_server：
#   supervisord 在跑        → supervisorctl restart，最干净
#   配置在但 supervisord 没跑 → 先清场再拉起 supervisord，让它接管
#   都没有                  → 走原来的 launchd → 独立进程链路
# 注意：supervisord 托管后不要再注册 utility-auth 的 launchd plist（会抢 8099 端口）。
SUPERVISOR_CONF="$APP_DIR/supervisord.conf"
SUPERVISOR_SOCK="$APP_DIR/supervisor.sock"
SUPERVISOR_SPLIST="$HOME/Library/LaunchAgents/com.$(id -un).utility-supervisor.plist"

# 定位 supervisord 可执行文件（uv 统一环境优先，其次 PATH）
find_supervisord() {
  local p
  p=$(ls "$HOME/.local/share/uv/python"/*/bin/supervisord 2>/dev/null | head -1 || true)
  if [ -z "$p" ]; then
    p=$(command -v supervisord 2>/dev/null || true)
  fi
  [ -n "$p" ] && printf '%s' "$p"
}

# supervisord 是否正在管理（sock 在且 supervisorctl 能应答）
supervisor_running() {
  [ -S "$SUPERVISOR_SOCK" ] || return 1
  local ctl
  ctl="$(dirname "$(find_supervisord)")/supervisorctl"
  [ -x "$ctl" ] || return 1
  "$ctl" -c "$SUPERVISOR_CONF" status >/dev/null 2>&1
}

# 生成 supervisord 托管配置（幂等；路径全部指向运行目录，与 launchd plist 同一原则）
write_supervisor_conf() {
  local sup_py="/usr/bin/python3"   # 与 launchd / e2e 保持一致（该解释器带 pymysql）
  cat > "$SUPERVISOR_CONF" <<EOF
; UtilityLog supervisord 托管配置（deploy.sh 生成，改 deploy.sh 后重跑 upgrade 会刷新）
[unix_http_server]
file=$SUPERVISOR_SOCK
chmod=0700

[supervisord]
logfile=$APP_DIR/supervisord.log
pidfile=$APP_DIR/supervisord.pid
nodaemon=false

[rpcinterface:supervisor]
supervisor.rpcinterface_factory=supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix://$SUPERVISOR_SOCK

[program:utilitylog]
command=$sup_py $APP_DIR/auth_server.py
directory=$APP_DIR
environment=UL_APP_DIR="$APP_DIR",UL_BACKEND="mysql",PYTHONUNBUFFERED="1"
autostart=true
autorestart=true
startsecs=3
startretries=20
stopsignal=TERM
stopwaitsecs=15
redirect_stderr=true
stdout_logfile=$APP_DIR/auth_server.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=5
EOF
  log "已生成 supervisord 配置: $SUPERVISOR_CONF"
}

# 启动 supervisord 自身（daemonize 双 fork，天然脱离启动会话；幂等）
start_supervisord() {
  local sup_bin
  sup_bin=$(find_supervisord)
  if [ -z "$sup_bin" ]; then
    warn "未找到 supervisord（~/.local/share/uv/python/*/bin 或 PATH），跳过 supervisord 链路"
    return 1
  fi
  # 残留 sock 会让 supervisord 误以为已有实例在跑（"Another program is already listening"）
  rm -f "$SUPERVISOR_SOCK"
  "$sup_bin" -c "$SUPERVISOR_CONF" >> "$APP_DIR/supervisord.log" 2>&1 || true
  sleep 2
  supervisor_running
}

# supervisord 自身的开机自启 LaunchAgent（文件自动生成；注册需在本机终端执行）
write_supervisor_plist() {
  local sup_bin
  sup_bin=$(find_supervisord)
  [ -n "$sup_bin" ] || return 0   # 没装 supervisor 就不生成
  cat > "$SUPERVISOR_SPLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.$(id -un).utility-supervisor</string>
  <key>ProgramArguments</key>
  <array>
    <string>$sup_bin</string>
    <string>-c</string>
    <string>$SUPERVISOR_CONF</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$APP_DIR/supervisord.log</string>
  <key>StandardErrorPath</key><string>$APP_DIR/supervisord.log</string>
</dict>
</plist>
EOF
  chmod 644 "$SUPERVISOR_SPLIST"
  log "已生成 supervisord 自启 plist: $SUPERVISOR_SPLIST
      注册（本机终端执行一次）：launchctl bootstrap gui/\$UID \"$SUPERVISOR_SPLIST\"
      ⚠️ 注册它之后不要再注册 utility-auth 的 launchd plist（二选一，否则抢端口）"
}

# 同步源码时排除的运行时产物 / 凭据 / 日志（升级必须保留）
# 原则：运行目录只放「程序副本 + 运行数据 + 凭据」，
#       不放本机协作文件（AGENTS.md / .agent-sync/ / .workbuddy/）。
RSYNC_EXCLUDES=(
  --exclude='.git/'
  --exclude='data/'
  --exclude='images/'
  --exclude='entries/'
  --exclude='temp*'
  --exclude='site/data.js'
  --exclude='db_config.json'
  --exclude='auth_config.json'
  --exclude='.auth_tokens.json'
  --exclude='.htpasswd'
  --exclude='*.log'
  --exclude='*.bak'
  --exclude='__pycache__/'
  --exclude='.DS_Store'
  --exclude='skill/'
  --exclude='.workbuddy/'
  --exclude='.agent-sync/'
  --exclude='AGENTS.md'
)

log()  { printf '\033[1;34m[deploy]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[deploy-warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[deploy-error]\033[0m %s\n' "$*" >&2; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1（请先安装）"; }

# 本地 HTTP 探测必须绕过代理：
# 环境里若设置了 HTTP_PROXY/http_proxy，curl 会把 127.0.0.1 的请求也发给代理，
# 结果拿到 502 而不是真实响应 —— 会让「服务不可用」的误判掩盖真正的问题。
http_code() {
  curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 8 \
    "http://127.0.0.1:$1$2" 2>/dev/null || echo 000
}

# POST 版状态码（MCP 端点验证用：未鉴权 POST /mcp 期望 401）
post_code() {
  curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 8 \
    -X POST -H 'Content-Type: application/json' -d '{}' \
    "http://127.0.0.1:$1$2" 2>/dev/null || echo 000
}

# 仅探测 TCP 端口是否可连（不依赖 curl）
port_open() {
  /usr/bin/python3 -c "
import socket,sys
s=socket.socket(); s.settimeout(1.0)
try:
    s.connect(('127.0.0.1', int(sys.argv[1]))); sys.exit(0)
except Exception:
    sys.exit(1)
finally:
    s.close()
" "$1"
}

# 探测 mysql 客户端（PATH 可能不含 /opt/homebrew/bin）
detect_mysql() {
  local c
  for c in "$(command -v mysql 2>/dev/null)" /opt/homebrew/bin/mysql /usr/local/bin/mysql /usr/bin/mysql; do
    [ -x "$c" ] && { MYSQL_CLI="$c"; return 0; }
  done
  die "未找到 mysql 客户端，请安装（brew install mysql）"
}
MYSQL_CLI=""

# 确保系统 python3 具备运行依赖（launchd 使用 /usr/bin/python3）
ensure_python_deps() {
  if ! /usr/bin/python3 -c "import pymysql" >/dev/null 2>&1; then
    log "安装 python 依赖 pymysql（用户级）..."
    /usr/bin/python3 -m pip install --user --quiet pymysql || die "pymysql 安装失败"
  fi
  /usr/bin/python3 -c "import pymysql" >/dev/null 2>&1 || die "pymysql 仍不可用，请手动安装"
  # pypdf 是「账单上传识别」的可选依赖（0.5.0）：缺失时功能降级提示，不阻塞部署
  if ! /usr/bin/python3 -c "import pypdf" >/dev/null 2>&1; then
    log "安装 python 可选依赖 pypdf（账单 PDF 识别）..."
    /usr/bin/python3 -m pip install --user --quiet pypdf \
      || warn "pypdf 安装失败，网页上传 PDF 识别不可用（图片识别不受影响）"
  fi
}

usage() {
  cat <<'EOF'
UtilityLog deploy.sh 0.5.4

用法:
  ./deploy.sh install    首次部署（建库建表 + 安装程序 + 配置服务 + 验证 + 端到端回归）
  ./deploy.sh upgrade    升级（git pull + 同步程序 + schema 变更与迁移
                          + 重启 + 验证 + 端到端回归）

服务托管优先级（0.5.4）：supervisord（已装则自动接管，supervisorctl status utilitylog
可查状态）→ launchd → 独立守护进程。supervisord 自身的开机自启 plist 由 upgrade
自动生成到 ~/Library/LaunchAgents/，注册命令见升级输出提示。

升级/部署的硬性顺序：先跑本脚本且看到「全部通过 ✅」，再提交源码。
未经验证的版本不得发布。

环境变量:
  UL_REPO_DIR           源码仓库路径（默认 $HOME/project/UtilityLog）
  UL_APP_DIR            运行目录（默认 $HOME/myapp/utilitylog）
  UL_DB_NAME            数据库名（默认 utilitylog）
  UL_DB_USER            低权限应用账号（默认 ul_app）
  UL_DB_PASS            应用账号密码（install 未指定则自动生成）
  UL_MYSQL_HOST          MySQL 主机（默认 127.0.0.1）
  UL_MYSQL_PORT          MySQL 端口（默认 9306）
  UL_MYSQL_ROOT_USER    MySQL 管理账号（默认 root）
  UL_MYSQL_ROOT_PASS    MySQL 管理密码（install 必填，交互输入或环境变量）
  UL_AUTH_PORT          auth_server 监听端口（默认 8099）
  UL_NGINX_PORT         nginx 反代端口（默认 8089，仅用于验证）
  UL_SKIP_E2E           设为 1 可跳过端到端回归（仅限排障，默认不跳过）
EOF
}

# ---------- 工具函数 ----------

mysql_root() {
  # 用管理账号执行 SQL（密码从环境变量或交互输入）
  if [ -z "$MYSQL_ROOT_PASS" ]; then
    read -rsp "请输入 MySQL $MYSQL_ROOT_USER 密码: " MYSQL_ROOT_PASS
    echo
  fi
  MYSQL_PWD="$MYSQL_ROOT_PASS" "$MYSQL_CLI" -h"$MYSQL_HOST" -P"$MYSQL_PORT" -u"$MYSQL_ROOT_USER" "$@"
}

mysql_app() {
  MYSQL_PWD="$DB_PASS" "$MYSQL_CLI" -h"$MYSQL_HOST" -P"$MYSQL_PORT" -u"$DB_USER" "$@"
}

sync_source() {
  # 源码 → 运行目录；排除运行数据 / 凭据 / 日志
  mkdir -p "$APP_DIR"
  log "同步源码到运行目录: $APP_DIR"
  rsync -a --delete "${RSYNC_EXCLUDES[@]}" "$REPO_DIR/" "$APP_DIR/"
}

link_images() {
  # 站点静态模板在运行目录的 site/ 下，账单截图在运行目录的 images/ 下。
  # 用软链把 site/images 指向 images/，使网页里的 images/<YYYY-MM>/xxx.jpg 可访问。
  # 软链是运行期产物，不随源码入库（.gitignore 已排除 site/images）。
  local site_dir="$APP_DIR/site" img_dir="$APP_DIR/images"
  mkdir -p "$site_dir" "$img_dir"
  if [ -L "$site_dir/images" ]; then
    local cur
    cur=$(readlink "$site_dir/images")
    if [ "$cur" = "$img_dir" ]; then
      log "site/images 软链已就绪"
      return 0
    fi
    rm -f "$site_dir/images"
  elif [ -e "$site_dir/images" ]; then
    # 是真实目录而非软链：备份后重建，避免覆盖用户已有数据
    warn "site/images 是真实目录（非软链），已备份为 site/images.bak-*"
    mv "$site_dir/images" "$site_dir/images.bak-$(date '+%Y%m%d%H%M%S')"
  fi
  ln -s "$img_dir" "$site_dir/images"
  log "已创建软链: site/images -> $img_dir"
}

write_db_config() {
  cat > "$APP_DIR/db_config.json" <<EOF
{
  "backend": "mysql",
  "mysql": {
    "host": "$MYSQL_HOST",
    "port": $MYSQL_PORT,
    "user": "$DB_USER",
    "password": "$DB_PASS",
    "database": "$DB_NAME",
    "charset": "utf8mb4"
  }
}
EOF
  chmod 600 "$APP_DIR/db_config.json"
  log "已生成运行目录 db_config.json（权限 600）"
}

write_plist() {
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LAUNCHD_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/python3</string>
        <string>$APP_DIR/auth_server.py</string>
    </array>
    <key>WorkingDirectory</key><string>$APP_DIR</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>UL_APP_DIR</key><string>$APP_DIR</string>
        <key>UL_BACKEND</key><string>mysql</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$APP_DIR/auth_server.log</string>
    <key>StandardErrorPath</key><string>$APP_DIR/auth_server.log</string>
</dict>
</plist>
EOF
  chmod 644 "$PLIST"
  log "已生成 launchd plist: ${PLIST}（程序指向运行目录，实现程序/数据分离）"
}

# 等待服务端口就绪（进程启动 + 绑定端口需要时间）
wait_ready() {
  local i=0
  while [ "$i" -lt 40 ]; do
    if [ "$(http_code "$AUTH_PORT" /login.html)" = "200" ]; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

# 停掉旧实例：supervisord 管理的 + launchd 管理的 + pidfile 记录的 + 仍占用端口的残留
stop_service() {
  # supervisord 托管中 → 先让它停 program（直接 kill 会被 autorestart 复活）
  if supervisor_running; then
    "$(dirname "$(find_supervisord)")/supervisorctl" -c "$SUPERVISOR_CONF" \
      stop utilitylog >/dev/null 2>&1 || true
    sleep 1
  fi

  launchctl bootout "gui/$UID/$LAUNCHD_LABEL" 2>/dev/null || true

  if [ -f "$PIDFILE" ]; then
    local oldpid
    oldpid=$(cat "$PIDFILE" 2>/dev/null || true)
    [ -n "${oldpid:-}" ] && kill "$oldpid" 2>/dev/null || true
    rm -f "$PIDFILE"
  fi

  # 兜底清理仍占用端口的进程（避免端口被占导致新实例起不来）
  local pids
  pids=$(lsof -ti "tcp:${AUTH_PORT}" 2>/dev/null || true)
  if [ -n "${pids:-}" ]; then
    kill $pids 2>/dev/null || true
    sleep 1
  fi
}

# 回退启动：在无 GUI 会话上下文的环境（SSH / CI / 自动化工具）里
# launchd 的 gui/$UID bootstrap 会直接失败（Input/output error），
# 此时仍需让服务可用 —— 用守护化后台进程兜底，而不是谎报成功或直接放弃。
#
# ⚠️ 必须走 ensure_service.sh 的双 fork + setsid：直接 nohup 起的进程会随
# 启动它的会话一起被回收（agent/CI 会话尤其明显），表现为「刚部署完是好的，
# 过一会儿就 502」。守护化后进程脱离会话，才能长期存活。
start_standalone() {
  warn "launchd 注册不可用（当前环境无 GUI 会话上下文），回退为独立守护进程"
  local ensure="$APP_DIR/scripts/ensure_service.sh"
  if [ ! -f "$ensure" ]; then
    warn "未找到 $ensure，退回普通后台启动（进程可能随会话被回收）"
    (
      cd "$APP_DIR"
      UL_APP_DIR="$APP_DIR" UL_BACKEND=mysql \
        nohup /usr/bin/python3 auth_server.py >> "$APP_DIR/auth_server.log" 2>&1 &
      echo $! > "$PIDFILE"
    )
    sleep 1
    return 0
  fi
  ( cd "$APP_DIR" && UL_APP_DIR="$APP_DIR" UL_BACKEND=mysql bash "$ensure" ) \
    >> "$APP_DIR/auth_server.log" 2>&1 || true
  sleep 1
}

restart_service() {
  # ---- 0.5.4：supervisord 优先链路 ----
  write_supervisor_conf

  # ① supervisord 已在管理 → 直接交给它重启（rsync 已同步新代码，restart 即生效）
  if supervisor_running; then
    if "$(dirname "$(find_supervisord)")/supervisorctl" -c "$SUPERVISOR_CONF" \
        restart utilitylog >/dev/null 2>&1 && wait_ready; then
      log "服务已由 supervisord 重启并就绪（supervisorctl status 可查）"
      return 0
    fi
    warn "supervisord restart 未就绪，尝试 start；仍失败则转 launchd / 独立进程"
    "$(dirname "$(find_supervisord)")/supervisorctl" -c "$SUPERVISOR_CONF" \
      start utilitylog >/dev/null 2>&1 || true
    if wait_ready; then
      log "服务已由 supervisord 启动并就绪"
      return 0
    fi
    "$(dirname "$(find_supervisord)")/supervisorctl" -c "$SUPERVISOR_CONF" \
      stop utilitylog >/dev/null 2>&1 || true
  # ② supervisord 没跑但已装好 → 清场后拉起 supervisord，让它接管
  #    （必须先停旧实例：8099 被占会让 supervisord 的 program 绑不上端口）
  elif find_supervisord >/dev/null 2>&1; then
    stop_service
    if start_supervisord && wait_ready; then
      write_supervisor_plist
      log "supervisord 已启动并接管 utilitylog"
      return 0
    fi
    warn "supervisord 链路未就绪，转 launchd / 独立进程"
    stop_service
  fi

  stop_service

  local boot_ok=0
  launchctl enable "gui/$UID/$LAUNCHD_LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$UID" "$PLIST" >/dev/null 2>&1 \
    || launchctl load "$PLIST" >/dev/null 2>&1 || true
  # launchctl load 就算失败也返回 0，不能拿它的退出码当结果；
  # 唯一可信的判据是「服务是否真的注册进了 launchd」。
  if launchctl print "gui/$UID/$LAUNCHD_LABEL" >/dev/null 2>&1; then
    boot_ok=1
  fi

  if [ "$boot_ok" -eq 1 ]; then
    if wait_ready; then
      log "launchd 服务已就绪: ${LAUNCHD_LABEL}"
      return 0
    fi
    warn "launchd 已注册但服务未在 ${AUTH_PORT} 就绪，改用独立进程启动"
    stop_service
  fi

  # 走到这里说明 launchd 这条路没走通 —— 必须让服务真的可用，不能假装成功
  # （否则就是「发布了不可用的程序」，违反项目铁律）
  if start_standalone && wait_ready; then
    # 变量名后紧跟中文时必须用 ${} 包裹：UTF-8 环境下 bash 会把后续字符
    # 当作变量名的一部分（$PIDFILE）会被解析成不存在的变量 → unbound variable
    log "服务已就绪（独立进程模式，PID $(cat "${PIDFILE}" 2>/dev/null)，已写入 ${PIDFILE}）"
    return 0
  fi

  die "服务启动失败，${AUTH_PORT} 端口未就绪。
      可能原因：launchd 无注册权限 + 独立进程无法拉起。
      手工排查（在真实终端里执行，那里有 GUI 会话上下文）：
        launchctl bootstrap gui/\$UID \"$PLIST\"
      或前台运行看报错：
        cd \"$APP_DIR\" && UL_APP_DIR=\"$APP_DIR\" UL_BACKEND=mysql /usr/bin/python3 auth_server.py
      服务日志：$APP_DIR/auth_server.log"
}

apply_schema() {
  # 幂等建表（schema 均为 CREATE TABLE IF NOT EXISTS）
  log "执行幂等 schema（$APP_DIR/db/schema.mysql.sql）"
  mysql_app "$DB_NAME" < "$APP_DIR/db/schema.mysql.sql"
}

apply_migrations() {
  # 数据迁移脚本（全部幂等；建表之外的字段/数据变更靠这里补齐）
  # 说明：schema 只建缺失的表，不会给已有表加列或回填数据 —— 那类变更必须走迁移脚本。
  # 新增迁移脚本时在这里登记，保持升级路径完整。
  #
  # ⚠️ 必须用 /usr/bin/python3 显式执行：PATH 里的 python3 可能是其他发行版
  # （如 Homebrew / pyenv / 各类工具自带的解释器），未必装了 pymysql；
  # 而 launchd 启动服务用的正是 /usr/bin/python3，迁移应与运行时环境一致。
  local py=/usr/bin/python3
  local mig="$APP_DIR/db/migrations/migrate_family_share.py"
  if [ ! -f "$mig" ]; then
    log "跳过迁移（未找到 migrate_family_share.py）"
    return 0
  fi
  log "执行迁移: migrate_family_share（family_members 回填）"
  ( cd "$APP_DIR" && UL_BACKEND=mysql UL_APP_DIR="$APP_DIR" \
      "$py" "$mig" ) || die "迁移失败，请检查后重试（数据未被破坏）"
}

verify() {
  log "验证服务..."
  local login_code data_code api_code set_code mcp_code
  login_code=$(http_code "$AUTH_PORT" /login.html)
  data_code=$(http_code "$AUTH_PORT" /data.js)
  api_code=$(http_code "$AUTH_PORT" /api/me)
  set_code=$(http_code "$AUTH_PORT" /settings.html)
  mcp_code=$(post_code "$AUTH_PORT" /mcp)
  echo "  auth_server 直连 :${AUTH_PORT} /login.html    -> ${login_code}（期望 200）"
  echo "  auth_server 直连 :${AUTH_PORT} /data.js       -> ${data_code}（期望 401）"
  echo "  auth_server 直连 :${AUTH_PORT} /api/me        -> ${api_code}（期望 401）"
  echo "  auth_server 直连 :${AUTH_PORT} /mcp(POST 未鉴权) -> ${mcp_code}（期望 401）"
  # 注意：settings.html 是页面，未登录时按设计回登录页（200），不是 401。
  echo "  auth_server 直连 :${AUTH_PORT} /settings.html -> ${set_code}（期望 200，未登录回登录页）"

  if [ "${NGINX_PORT}" != "${AUTH_PORT}" ]; then
    local ngx_code ngx_mcp_code ngx_big_code
    ngx_code=$(http_code "$NGINX_PORT" /login.html)
    ngx_mcp_code=$(post_code "$NGINX_PORT" /mcp)
    # 大 body 探测：账单上传的 PDF 可到 20MB，nginx client_max_body_size
    # 默认 1MB 会在应用层之前返回 413（未鉴权大 body 正常应先拿到 401）
    local bigf; bigf=$(mktemp)
    dd if=/dev/zero of="$bigf" bs=1048576 count=2 status=none
    ngx_big_code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 \
      -X POST -H 'Content-Type: application/json' --data-binary @"$bigf" \
      "http://127.0.0.1:$NGINX_PORT/mcp" 2>/dev/null || echo 000)
    rm -f "$bigf"
    echo "  nginx 反代 :${NGINX_PORT} /login.html  -> ${ngx_code}（期望 200）"
    echo "  nginx 反代 :${NGINX_PORT} /mcp(POST 未鉴权) -> ${ngx_mcp_code}（期望 401，MCP 与前端同端口）"
    echo "  nginx 反代 :${NGINX_PORT} /mcp(2MB 大body) -> ${ngx_big_code}（期望 401；413 = client_max_body_size 太小，账单上传会被挡）"
    if [ "$ngx_code" != "200" ]; then
      warn "nginx 反代未返回 200（可能 nginx 未启动或未配置 :${NGINX_PORT}）"
    fi
    if [ "$ngx_mcp_code" != "401" ]; then
      warn "nginx 反代 /mcp 未返回 401（MCP HTTP 端点异常，请检查 auth_server 是否为新版）"
    fi
    if [ "$ngx_big_code" = "413" ]; then
      warn "nginx client_max_body_size 过小：账单上传（≤20MB）会被 413 拦截，请在反代配置中加 client_max_body_size 25m"
    fi
  fi

  # 表检查按「核心表是否缺失」判定，不写死总数 —— 版本新增表时不会误报
  local missing
  missing=$(mysql_app -N -e "
    SELECT COUNT(*) FROM (
      SELECT 'users' t UNION ALL SELECT 'families' UNION ALL SELECT 'api_tokens'
      UNION ALL SELECT 'family_members'
      UNION ALL SELECT 'bills_water' UNION ALL SELECT 'bills_electric' UNION ALL SELECT 'bills_gas'
    ) core
    WHERE core.t NOT IN (
      SELECT table_name FROM information_schema.tables WHERE table_schema='${DB_NAME}'
    )" 2>/dev/null || echo "N/A")
  echo "  MySQL ${DB_NAME} 核心表缺失数量 -> ${missing}（期望 0）"

  if [ "$login_code" != "200" ] || [ "$data_code" != "401" ] \
     || [ "$api_code" != "401" ] || [ "$set_code" != "200" ] \
     || [ "$mcp_code" != "401" ] \
     || [ "$missing" != "0" ]; then
    die "服务验证未通过，请检查 auth_server.log：${APP_DIR}/auth_server.log"
  fi
  log "验证通过 ✅"
}

run_unit_tests() {
  # 后端层单元测试（0.5.2 接入）：SQL 方言与后端选择优先级是纯函数测试，
  # 不需要数据库，但正是「不报错、结果不对」那类静默错误的回归防线。
  local t="$APP_DIR/scripts/test_db_backend.py"
  if [ ! -f "$t" ]; then
    warn "未找到 $t，跳过后端层单元测试"
    return 0
  fi
  log "后端层单元测试（test_db_backend）..."
  ( cd "$APP_DIR" && /usr/bin/python3 "$t" ) \
    || die "后端层单元测试未通过 —— 该版本不可发布"
}

# 端到端回归：端口在听不代表功能可用。
# 用临时用户/临时家庭/临时账单真跑一遍核心链路，无论成败都自动清理。
run_e2e() {
  if [ "${UL_SKIP_E2E:-0}" = "1" ]; then
    warn "已按 UL_SKIP_E2E=1 跳过端到端验证（不推荐）"
    return 0
  fi
  local e2e="$APP_DIR/scripts/e2e_verify.py"
  if [ ! -f "$e2e" ]; then
    warn "未找到 $e2e，跳过端到端验证"
    return 0
  fi
  log "端到端回归验证（临时数据，跑完自动清理）..."
  ( cd "$APP_DIR" && UL_BACKEND=mysql UL_APP_DIR="$APP_DIR" \
      UL_REPO_DIR="$REPO_DIR" /usr/bin/python3 "$e2e" --no-server ) \
    || die "端到端验证未通过 —— 该版本不可发布，请修复后再升级"
}

# ---------- 首次部署 ----------
do_install() {
  need_cmd rsync
  need_cmd curl
  detect_mysql
  ensure_python_deps
  [ -d "$REPO_DIR" ] || die "源码仓库不存在: $REPO_DIR"
  [ -f "$REPO_DIR/auth_server.py" ] || die "$REPO_DIR 不是 UtilityLog 源码仓库根（缺少 auth_server.py）"

  # 1) 解析 MySQL 连接信息（root 建库建用户）
  log "检查 MySQL $MYSQL_HOST:$MYSQL_PORT 可达性"
  if [ -z "$DB_PASS" ]; then
    DB_PASS=$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)
    log "已为 $DB_USER 生成随机密码（保存在运行目录 db_config.json）"
  fi

  # 2) 建库建表（幂等）
  mysql_root <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` DEFAULT CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
CREATE USER IF NOT EXISTS '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASS';
CREATE USER IF NOT EXISTS '$DB_USER'@'%' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'%';
FLUSH PRIVILEGES;
SQL
  log "数据库 $DB_NAME 与账号 $DB_USER 就绪"

  # 3) 同步源码到运行目录（程序分离）
  sync_source

  # 3.1) 站点软链：site/images → 运行目录 images/（账单截图访问）
  link_images

  # 4) 生成 db_config.json
  write_db_config

  # 5) 幂等建表 + 数据迁移
  apply_schema
  apply_migrations

  # 6) 配置并加载 launchd
  write_plist
  restart_service

  # 7) 验证
  verify

  # 8) 单元测试 + 端到端回归
  run_unit_tests
  run_e2e

  log "首次部署完成。访问: http://127.0.0.1:$NGINX_PORT"
}

# ---------- 升级模式 ----------
do_upgrade() {
  need_cmd rsync
  need_cmd curl
  detect_mysql
  ensure_python_deps
  [ -d "$REPO_DIR" ] || die "源码仓库不存在: $REPO_DIR"
  [ -f "$APP_DIR/db_config.json" ] || die "运行目录缺少 db_config.json，请先执行 install"

  # 从现有 db_config.json 读取连接信息（升级不需要 root 密码，保留原凭据）
  if [ -z "$DB_PASS" ]; then
    read_cfg() {
      python3 -c "import json,sys;print(json.load(open('$APP_DIR/db_config.json')).get('mysql',{}).get(sys.argv[1],''))" "$1"
    }
    DB_USER=$(read_cfg user)
    DB_PASS=$(read_cfg password)
    MYSQL_HOST=$(read_cfg host)
    MYSQL_PORT=$(read_cfg port)
    DB_NAME=$(read_cfg database)
    log "已从运行目录 db_config.json 读取 MySQL 连接信息（${DB_USER}@${MYSQL_HOST}:${MYSQL_PORT}/${DB_NAME}）"
  fi

  # 1) git pull 拉取最新源码（失败不阻塞，继续用本地源码）
  if [ -d "$REPO_DIR/.git" ]; then
    log "git pull 拉取最新源码..."
    ( cd "$REPO_DIR" && git pull --ff-only ) || warn "git pull 失败，继续使用本地源码"
  fi

  # 2) 同步源码到运行目录（排除运行数据与凭据 → 保留 myapp 运行数据）
  sync_source

  # 2.1) 站点软链：site/images → 运行目录 images/（账单截图访问）
  link_images

  # 3) 必要 schema 变更（幂等，不触碰数据）+ 数据迁移
  apply_schema
  apply_migrations

  # 4) 刷新 launchd plist（确保程序指向运行目录，实现程序/数据分离）
  write_plist

  # 5) 重启 launchd 服务
  restart_service

  # 6) 验证
  verify

  # 7) 单元测试 + 端到端回归：服务能响应 ≠ 功能可用。
  #    单元测试守 SQL 方言/后端选择这类纯函数，端到端用临时数据真跑一遍
  #    MCP、家庭共享、网页 API、upsert 语义，跑完自动清理。
  run_unit_tests
  run_e2e

  log "升级完成。myapp 运行数据与凭据已保留（data/ db_config.json .auth_tokens.json 等未覆盖）"
}

# ---------- 入口 ----------
case "${1:-}" in
  install) do_install ;;
  upgrade) do_upgrade ;;
  *) usage; exit 1 ;;
esac
