#!/bin/bash
# claude-desktop-zh skill 配套脚本：先拉最新补丁仓库，再以脱离 app 的方式执行。
# 用法: run.sh install|restore|update|status [zh-CN|zh-TW|zh-HK]
set -euo pipefail

REPO_DIR="${CLAUDE_ZH_REPO:-$HOME/Tools/claude-desktop-zh-cn}"
REMOTE="https://github.com/javaht/claude-desktop-zh-cn.git"
PYTHON="/usr/bin/python3"
[ -x "$PYTHON" ] || PYTHON="$(command -v python3)"
LOG="$REPO_DIR/install.log"
GRACE="${CLAUDE_ZH_GRACE:-20}"   # 秒：留给 agent 发出告别消息，到点后补丁会退出 Claude

ACTION="${1:-install}"
LANG_CODE="${2:-zh-CN}"
case "$LANG_CODE" in zh-CN|zh-TW|zh-HK) ;; *) echo "无效语言: $LANG_CODE (应为 zh-CN / zh-TW / zh-HK)" >&2; exit 1 ;; esac

# ---- 运行环境预检：本 skill 只能在「本机 macOS + 未沙箱」的会话里跑。
# 云端/网页版会话（Linux 容器）、sandbox 模式、Linux/WSL/SSH 一律不可用：
# 沙箱里 /Applications 只读，且 launchctl 脱离进程树也逃不出沙箱 profile。
preflight() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "❌ 当前不是 macOS（uname -s = $(uname -s)），本 skill 只能在你的 Mac 本机运行。" >&2
    echo "   云端/网页版会话（Linux 容器）、Linux、WSL、远程 SSH 主机均不可用。" >&2
    echo "   请在你自己的 Mac 上打开「终端」(Terminal.app)，手动执行：bash $0 $ACTION $LANG_CODE" >&2
    exit 2
  fi
  if [ ! -d /Applications/Claude.app ]; then
    echo "❌ 未找到 /Applications/Claude.app。请确认 Claude Desktop 已安装在本机。" >&2
    exit 2
  fi
  for tool in codesign launchctl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "❌ 缺少系统工具 $tool，无法继续。" >&2; exit 2; }
  done
  # 写权限探测：沙箱会话里 /Applications 只读，install/restore 必然死在半路
  local probe="/Applications/.claude-zh-write-test.$$"
  if touch "$probe" 2>/dev/null; then
    rm -f "$probe"
  else
    case "$ACTION" in
      install|restore)
        echo "❌ /Applications 不可写：当前 Bash 运行在沙箱（或权限不足）里。" >&2
        echo "   沙箱会拦截补丁对 /Applications/Claude.app 的写入，launchctl 脱离进程树也无法绕过。" >&2
        echo "   请在 macOS 自带的「终端」(Terminal.app) 中手动执行：bash $0 $ACTION $LANG_CODE" >&2
        exit 2 ;;
      *)
        echo "⚠️  /Applications 不可写：当前应为沙箱/受限环境，install 与 restore 不可用。" >&2 ;;
    esac
  fi
}

preflight

# bash 不读 .zshenv：从 macOS 系统代理配置取 http(s) 代理，GitHub 访问需要
if [ -z "${HTTPS_PROXY:-}" ] && command -v scutil >/dev/null 2>&1; then
  _ph="$(scutil --proxy | awk '$1=="HTTPSProxy"{h=$3} $1=="HTTPSPort"{p=$3} $1=="HTTPSEnable"&&$3==1{en=1} END{if(en&&h&&p)print h":"p}')"
  [ -n "$_ph" ] && export http_proxy="http://$_ph" https_proxy="http://$_ph" HTTP_PROXY="http://$_ph" HTTPS_PROXY="http://$_ph"
  unset _ph
fi

ensure_repo() {
  if [ ! -d "$REPO_DIR/.git" ]; then
    mkdir -p "$(dirname "$REPO_DIR")"
    git clone --depth 1 "$REMOTE" "$REPO_DIR"
  fi
}

update_repo() {
  local br
  # CLAUDE_ZH_REF：固定拉取指定 ref（tag/分支名），默认跟随当前分支（main）。
  # 用途：上游修复已打 tag 但尚未合入 main 时先行使用（如 1.4.35 适配 app
  # 19.56994+ 的 i18n 结构变化）；上游合并后清掉该变量即回归跟随 main。
  br="${CLAUDE_ZH_REF:-$(cd "$REPO_DIR" && git rev-parse --abbrev-ref HEAD)}"
  # 保护用户自己改过的词表/脚本：已跟踪文件有本地改动就拒绝硬重置
  if [ -n "$(cd "$REPO_DIR" && git status --porcelain --untracked-files=no)" ]; then
    echo "补丁仓库有未提交的本地修改，拒绝更新以免丢失。请先自行处理（git stash / commit），或设 CLAUDE_ZH_FORCE_UPDATE=1 强制覆盖。" >&2
    [ "${CLAUDE_ZH_FORCE_UPDATE:-0}" = "1" ] || exit 1
    echo "CLAUDE_ZH_FORCE_UPDATE=1，继续强制更新……" >&2
  fi
  local before
  before="$(python3 -c "import json;print(json.load(open('$REPO_DIR/resources/release.json'))['release'])" 2>/dev/null || echo '?')"
  (cd "$REPO_DIR" && git fetch --depth 1 origin "$br" && git reset --hard FETCH_HEAD --quiet)
  local after
  after="$(python3 -c "import json;print(json.load(open('$REPO_DIR/resources/release.json'))['release'])" 2>/dev/null || echo '?')"
  echo "补丁仓库版本: $before -> $after"
}

status() {
  echo "=== Claude.app ==="
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/Claude.app/Contents/Info.plist 2>/dev/null || echo "未安装"
  # 签名判定不能走 codesign|grep -q 管道：pipefail 下 grep 命中提前退出，
  # codesign 剩余输出触发 SIGPIPE（退出码 141）→ 恒判"官方版"（12-16 实测，
  # 对已汉化 app 必现）。照 autopatch.sh 的写法：先取变量再 case 匹配。
  local sig
  sig="$(codesign -dv /Applications/Claude.app 2>&1)" || { echo "官方版（codesign 读取失败，可能正在被替换）"; return; }
  case "$sig" in
    *Signature=adhoc*|*"TeamIdentifier=not set"*) echo "已汉化（ad-hoc 签名）" ;;
    *) echo "官方版（未汉化或被更新覆盖）" ;;
  esac
  echo "=== 备份 ==="
  ls -d /Applications/Claude.backup-before-zh-* 2>/dev/null || echo "(无备份)"
  echo "=== locale ==="
  for f in "$HOME/Library/Application Support/Claude/config.json" "$HOME/Library/Application Support/Claude-3p/config.json"; do
    [ -f "$f" ] && echo "$(basename "$(dirname "$f")"): $(grep -o '"locale": *"[^"]*"' "$f" | head -1 || echo '(未设置)')"
  done
  echo "=== 补丁仓库 ==="
  [ -d "$REPO_DIR" ] && echo "$REPO_DIR @ $(python3 -c "import json;print(json.load(open('$REPO_DIR/resources/release.json'))['release'])" 2>/dev/null || echo unversioned)" || echo "(未 clone)"
}

case "$ACTION" in
  status) status; exit 0 ;;
  update) ensure_repo; update_repo; exit 0 ;;
esac

# install / restore：先更新，再脱离 Claude.app 进程树执行（否则退出 app 会连带杀掉本进程）
# 注意：测试桩仓库务必设 CLAUDE_ZH_SKIP_UPDATE=1，否则 update 会把 GitHub 真实代码拉下来覆盖桩
ensure_repo
[ "${CLAUDE_ZH_SKIP_UPDATE:-0}" = "1" ] || update_repo
case "$ACTION" in
  install) PYARGS=(--lang "$LANG_CODE" --launch) ;;
  restore) PYARGS=(--restore --launch) ;;
  *) echo "未知动作: $ACTION" >&2; exit 1 ;;
esac

# 单实例守卫：已有补丁在跑就拒绝并发
PIDFILE="$REPO_DIR/.patch.pid"
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "已有补丁进程在运行 (pid $(cat "$PIDFILE"))。等它结束，或先删除 ${PIDFILE}。" >&2
  exit 1
fi

# 陈旧 pidfile 清理：pidfile 存在但进程已死（崩溃/被杀/断电残留）就移除，
# 否则"疑似在跑"的状态会一直留着，排障时误导判断。
if [ -f "$PIDFILE" ]; then
  rm -f "$PIDFILE"
fi

# 12-10 事故第 1 层防护：app 正在运行时绝不替换 bundle。
# 12-16 调整：该不变量由第 2 层（任务内主动 quit + 等进程消失后才执行替换）真正保证；
# 此处不再拒绝启动，否则"会话内发起 → 20s 后自动退出重打"永远走不通，
# 任务里的主动退出沦为死代码（12-16 实测 exit 3 即此）。app 拒不退出时
# 任务在 QUIT_WAIT 后放弃，绝不替换。
case "$ACTION" in
  install|restore)
    # 用 ps 而非 pgrep：会话内（Claude 自身子进程树）pgrep 看不见主进程（12-15 实证），
    # 会导致预检漏报放行；ps -axo ucomm= 在任何调用上下文都可靠。
    if ps -axo ucomm= 2>/dev/null | awk '{print $1}' | grep -qx Claude; then
      echo "Claude Desktop 正在运行：任务将在约 ${GRACE}s 后请求退出它，进程消失后才会替换 bundle。"
    fi ;;
esac

echo "开始 ${ACTION} (语言 ${LANG_CODE})：补丁将在约 ${GRACE}s 后请求退出 Claude Desktop，本会话随之中断；完成后 app 自动重开。"
echo "日志: $LOG"
# 12-10 事故修复：补丁不能作为调用者的后台子进程存在。当调用者是 launchd 任务
# （autopatch.sh）时，任务进程退出后 launchd 会清理它的整个进程组，nohup+disown
# 连同 caffeinate 都保不住派生的孙子进程——当天 8 轮自动重打全部死在 grace sleep。
# 改为 launchctl submit：补丁成为 launchd 直接管理的独立任务，与调用者生命周期
# 彻底解耦；caffeinate -i 保留，防 App Nap。提交失败时回退旧机制（交互式会话场景）。
JOB_LABEL="com.haosq.claude-zh-patch"
JOB_SCRIPT="$REPO_DIR/.patch-job.sh"
launchctl remove "$JOB_LABEL" >/dev/null 2>&1 || true
# 12-10 事故第 2 层防护：替换动作只允许在 Claude 进程真正消失后才发生。
# 12-15 修复：2eb6023 曾把主动退出信号一起删掉（任务只被动等 app 自己退出，
# 用户正在用 app 时必然 120s 超时放弃）。现恢复主动退出：先等 GRACE 秒
# （留给 agent 发告别消息），再 osascript quit，然后等进程消失——
# "绝不替换运行中的 bundle"的实质保持不变。
QUIT_WAIT="${CLAUDE_ZH_QUIT_WAIT:-120}"   # 秒：发出 quit 后等待 app 消失的上限
cat > "$JOB_SCRIPT" <<EOF
#!/bin/bash
cd "$REPO_DIR" || exit 1
echo \$\$ > "$PIDFILE"
{ echo "==== $ACTION $LANG_CODE \$(date)"
  sleep $GRACE
  osascript -e 'tell application "Claude" to quit' >/dev/null 2>&1 || true
  waited=0
  while ps -axo ucomm= 2>/dev/null | awk '{print \$1}' | grep -qx Claude; do
    [ \$waited -ge $QUIT_WAIT ] && { echo "quit 发出后 ${QUIT_WAIT}s 内 app 未退出，本轮放弃（不替换运行中的 bundle） \$(date)"; rm -f "$PIDFILE"; GAVE_UP=1; break; }
    sleep 2; waited=\$((waited+2))
  done
  if [ "\${GAVE_UP:-0}" != "1" ]; then
    echo "app 已退出（等待 \${waited}s），开始替换"
    "$PYTHON" scripts/patch_claude_zh_cn.py --user-home "$HOME" ${PYARGS[*]} 2>&1
    echo "exit=\$? \$(date)"
  fi
  rm -f "$PIDFILE"
} >> "$LOG" 2>&1
launchctl remove "$JOB_LABEL" >/dev/null 2>&1 || true
EOF
chmod +x "$JOB_SCRIPT"
if launchctl asuser "$(id -u)" launchctl submit -l "$JOB_LABEL" -- /usr/bin/caffeinate -i "$JOB_SCRIPT" 2>&1; then
  :
else
  echo "launchctl submit 不可用，回退 nohup 方式（仅交互式会话场景可靠）" >&2
  launchctl asuser "$(id -u)" /bin/bash -c "nohup /usr/bin/caffeinate -i '$JOB_SCRIPT' >/dev/null 2>&1 & disown"
fi
sleep 1.5
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "已启动 (pid $(cat "$PIDFILE")，launchd 独立任务)。下一步：立刻向用户告别并结束回合，勿再执行其他操作。"
else
  echo "启动失败，请检查 $LOG"
fi
