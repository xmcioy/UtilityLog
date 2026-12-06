#!/usr/bin/env bash
# ============================================================
# UtilityLog 服务守护（0.5.5）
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
# 中心化 supervisord（与 ShoppingLog 同一约定：~/myapp/supervisor，服务 ini 在 conf.d/）
SUP_CONF="${UL_SUPERVISOR_CONF:-$HOME/myapp/supervisor/supervisord.conf}"
SUP_PROG="utilitylog"

# Python 解释器（与 deploy.sh 同一策略：统一 3.14，回退系统 python3）
resolve_python() {
  local p
  if [ -n "${UL_PYTHON:-}" ]; then printf '%s' "$UL_PYTHON"; return 0; fi
  for p in "$HOME"/.local/share/uv/python/cpython-3.14.7-macos-*/bin/python3.14 \
           "$HOME"/.local/share/uv/python/cpython-3.14-macos-*/bin/python3.14; do
    if [ -x "$p" ]; then printf '%s' "$p"; return 0; fi
  done
  p=$(command -v python3.14 2>/dev/null || true)
  if [ -n "$p" ] && [ -x "$p" ]; then printf '%s' "$p"; return 0; fi
  printf '%s' /usr/bin/python3
}
PY="$(resolve_python)"

find_supctl() {
  local p
  p=$(ls "$HOME/.local/share/uv/python"/*/bin/supervisorctl 2>/dev/null | head -1 || true)
  [ -n "$p" ] || p=$(command -v supervisorctl 2>/dev/null || true)
  printf '%s' "$p"
}

sup() { "$(find_supctl)" -c "$SUP_CONF" "$@"; }

# 中心化 supervisord 是否活着（能应答 pid 查询）
supervisor_alive() {
  [ -f "$SUP_CONF" ] || return 1
  [ -x "$(find_supctl)" ] || return 1
  sup pid >/dev/null 2>&1   # pid 不带参数才是 supervisord 自身
}

# supervisord 在管 → 一切以它为准，watchdog 保持安静
if supervisor_alive; then
  exit 0
fi

# supervisord 挂了（配置在但无应答）：正常由 launchd（com.<user>.supervisord，
# KeepAlive + ThrottleInterval 10s）负责拉起；这里兜底再试一次 —— 若 launchd
# 已抢先复活，sock 会存在，本次启动会自己退出，不会产生第二个实例。
if [ -f "$SUP_CONF" ]; then
  sup_bin=$(ls "$HOME/.local/share/uv/python"/*/bin/supervisord 2>/dev/null | head -1 || true)
  [ -n "$sup_bin" ] || sup_bin=$(command -v supervisord 2>/dev/null || true)
  if [ -n "$sup_bin" ]; then
    echo "[watchdog $(stamp)] supervisord 未应答，尝试兜底拉起（launchd 未接管时）" >> "$LOG"
    "$sup_bin" -c "$SUP_CONF" >> "$APP_DIR/supervisord.log" 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if port_up; then
        echo "[watchdog $(stamp)] supervisord 已恢复，服务就绪（端口 ${PORT}）" >> "$LOG"
        exit 0
      fi
      sleep 1
    done
    echo "[watchdog $(stamp)] supervisord 拉起后服务仍未就绪（若已注册 com.<user>.supervisord 请由 launchd 接管），回退独立进程模式" >> "$LOG"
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
UL_APP_DIR="$APP_DIR" UL_BACKEND="${UL_BACKEND:-mysql}" UL_PYTHON="$PY" "$PY" - <<'PY'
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
py = os.environ.get("UL_PYTHON") or "/usr/bin/python3"
os.execv(py, [py, "auth_server.py"])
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
