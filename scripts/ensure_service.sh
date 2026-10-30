#!/usr/bin/env bash
# ============================================================
# UtilityLog 服务守护（0.5.4）
#
# 用途：launchd 注册不了的环境（SSH / CI / agent 会话没有 GUI 上下文），
#       由 cron 每 2 分钟调用一次，发现服务没在听就拉起来。
#       服务正常时本脚本立即退出，不做任何操作。
#
# 0.5.4 supervisord 托管适配：
#   - supervisord 在管（sock 应答正常）→ 立即退出，program 重启是它的事；
#   - supervisord 本身挂了（配置在但 sock 无应答）→ 先拉起 supervisord，
#     program 交给它 autostart，不再自己直接拉 auth_server（避免双实例抢端口）。
#
# 与 deploy.sh 的关系：deploy.sh 负责「升级时重启」，本脚本负责「挂了自愈」。
# 两者都遵守同一约定 —— 服务必须真的可用，而不是假装可用。
#
# 安装（本机终端执行一次）：
#   (crontab -l 2>/dev/null; echo '*/2 * * * * $HOME/myapp/utilitylog/scripts/ensure_service.sh >> /tmp/ul_watchdog.log 2>&1') | crontab -
# 查看：crontab -l | grep ensure_service
# ============================================================
set -u

APP_DIR="${UL_APP_DIR:-$HOME/myapp/utilitylog}"
PORT="${UL_AUTH_PORT:-8099}"
LOG="$APP_DIR/auth_server.log"
PIDFILE="$APP_DIR/.auth_server.pid"
SUPERVISOR_CONF="$APP_DIR/supervisord.conf"
SUPERVISOR_SOCK="$APP_DIR/supervisor.sock"

stamp() { date '+%Y-%m-%d %H:%M:%S'; }

# 用 bash 内置的 /dev/tcp 探测，避免内嵌 python 的引号地狱（也少一次进程启动）
port_up() {
  (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null
}

# 定位 supervisord（uv 统一环境优先，其次 PATH）
find_supervisord() {
  local p
  p=$(ls "$HOME/.local/share/uv/python"/*/bin/supervisord 2>/dev/null | head -1 || true)
  [ -n "$p" ] || p=$(command -v supervisord 2>/dev/null || true)
  printf '%s' "$p"
}

# supervisord 是否正在管理（sock 在且 supervisorctl 能应答）
supervisor_running() {
  [ -S "$SUPERVISOR_SOCK" ] || return 1
  local ctl
  ctl="$(dirname "$(find_supervisord)")/supervisorctl"
  [ -x "$ctl" ] || return 1
  "$ctl" -c "$SUPERVISOR_CONF" status >/dev/null 2>&1
}

# supervisord 在管 → 一切以它为准，watchdog 保持安静
if supervisor_running; then
  exit 0
fi

# supervisord 挂了但配置还在 → 拉起 supervisord，让 program 随 autostart 回来
if [ -f "$SUPERVISOR_CONF" ]; then
  sup_bin=$(find_supervisord)
  if [ -n "$sup_bin" ]; then
    echo "[watchdog $(stamp)] supervisord 未在运行，拉起 supervisord 接管" >> "$LOG"
    rm -f "$SUPERVISOR_SOCK"
    "$sup_bin" -c "$SUPERVISOR_CONF" >> "$APP_DIR/supervisord.log" 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null; then
        echo "[watchdog $(stamp)] supervisord 已接管，服务恢复（端口 ${PORT}）" >> "$LOG"
        exit 0
      fi
      sleep 1
    done
    echo "[watchdog $(stamp)] supervisord 拉起后服务仍未就绪，回退独立进程模式" >> "$LOG"
  fi
fi

# 独立进程兜底：服务已在跑 → 什么都不做（守护脚本必须足够安静，否则日志会被刷爆）
if port_up; then
  exit 0
fi

echo "[watchdog $(stamp)] 服务未在 127.0.0.1:${PORT} 监听，尝试启动" >> "$LOG"

# 启动前清理可能残留的 pid 记录，避免误判
rm -f "$PIDFILE"
cd "$APP_DIR" || { echo "[watchdog $(stamp)] 运行目录不存在: $APP_DIR" >> "$LOG"; exit 1; }

# 双 fork + setsid 守护化：直接 nohup 起的进程会随启动它的会话一起被回收
# （agent/CI 会话尤其明显），守护化后进程脱离会话领导，才能长期存活。
UL_APP_DIR="$APP_DIR" UL_BACKEND="${UL_BACKEND:-mysql}" /usr/bin/python3 - <<'PY'
import os

app_dir = os.environ.get("UL_APP_DIR", os.path.expanduser("~/myapp/utilitylog"))
log = os.path.join(app_dir, "auth_server.log")
pidfile = os.path.join(app_dir, ".auth_server.pid")

# 第一次 fork：让父进程退出，子进程成为孤儿（被 init 收养）
if os.fork() > 0:
    os._exit(0)
os.setsid()                      # 新会话 + 新进程组，摆脱启动者的进程组
# 第二次 fork：确保再也无法重新取得控制终端
if os.fork() > 0:
    os._exit(0)

# 标准输入接 /dev/null；输出与错误接日志文件
devnull = os.open(os.devnull, os.O_RDWR)
os.dup2(devnull, 0)
os.close(devnull)
logfd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
os.dup2(logfd, 1)
os.dup2(logfd, 2)

with open(pidfile, "w") as f:
    f.write(str(os.getpid()))

os.chdir(app_dir)
os.environ["UL_APP_DIR"] = app_dir
os.environ.setdefault("UL_BACKEND", "mysql")
os.execv("/usr/bin/python3", ["/usr/bin/python3", "auth_server.py"])
PY

# 给进程一点时间绑定端口，再确认一次
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if port_up; then
    # 先把 PID 取出来再拼字符串：bash 3.2 对「双引号里嵌带引号的命令替换」解析不稳定
    pid=$(cat "$PIDFILE" 2>/dev/null || echo "?")
    echo "[watchdog $(stamp)] 服务已恢复（PID ${pid}，端口 ${PORT}，守护进程）" >> "$LOG"
    exit 0
  fi
  sleep 1
done

echo "[watchdog $(stamp)] 启动失败，请检查 $LOG" >> "$LOG"
exit 1
