#!/bin/bash
# ==========================================================================
#  prepare_machine.sh — 每次开跑实验前把机器调到可测量状态
#
#  依据:Google Benchmark 的 docs/reducing_variance.md 与 LLVM 的
#  Benchmarking tips(照做后可期望 <0.1% 的运行间波动)。
#  详见 HANDOFF.md 第 8.7 节。
#
#  用法:
#    bash prepare_machine.sh          # 只检查,不改动(默认,安全)
#    sudo bash prepare_machine.sh --apply   # 实际调整(需要 root)
#
#  注意:--apply 会改动系统全局设置(CPU governor、turbo、ASLR、perf 权限)。
#        这些改动重启后失效。跑完实验建议用 --restore 还原。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODE="${1:-check}"

ok()   { echo "  ✅ $*"; }
warn() { echo "  ⚠️  $*"; }
bad()  { echo "  ❌ $*"; }

echo "=========================================================="
echo " 实验机器状态检查   ($(hostname), $(uname -m))"
echo "=========================================================="
echo ""

ISSUES=0

# ---------------------------------------------------------------------------
# 1. CPU 核类型
# ---------------------------------------------------------------------------
echo "[1] CPU 核类型"
CORE_JSON=$(bash "$SCRIPT_DIR/detect_cores.sh" --json)
P_LIST=$(echo "$CORE_JSON" | sed 's/.*"p_cores":"\([^"]*\)".*/\1/')
E_LIST=$(echo "$CORE_JSON" | sed 's/.*"e_cores":"\([^"]*\)".*/\1/')
METHOD=$(echo "$CORE_JSON" | sed 's/.*"method":"\([^"]*\)".*/\1/')
echo "     判定方法: $METHOD"
echo "     大核: $P_LIST"
echo "     小核: ${E_LIST:-(无)}"
if [ -n "$E_LIST" ]; then
    warn "异构 CPU —— 所有 pmacomp 调用必须 taskset 绑到大核"
else
    ok "同构 CPU"
fi
echo ""

# ---------------------------------------------------------------------------
# 2. CPU 频率调度器
# ---------------------------------------------------------------------------
echo "[2] CPU governor"
GOV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "unknown")
if [ "$GOV" = "performance" ]; then
    ok "governor = performance"
else
    bad "governor = $GOV(应为 performance,否则首次运行会因升频而偏慢)"; ISSUES=$((ISSUES+1))
    if [ "$MODE" = "--apply" ]; then
        if command -v cpupower >/dev/null 2>&1; then
            cpupower frequency-set --governor performance >/dev/null 2>&1 && ok "已设为 performance"
        else
            for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
                echo performance > "$f" 2>/dev/null
            done
            [ "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)" = "performance" ] && ok "已设为 performance"
        fi
    fi
fi
echo ""

# ---------------------------------------------------------------------------
# 3. Turbo / boost(会带来热漂移,应关闭)
# ---------------------------------------------------------------------------
echo "[3] Turbo / boost"
if [ -f /sys/devices/system/cpu/cpufreq/boost ]; then
    B=$(cat /sys/devices/system/cpu/cpufreq/boost)
    if [ "$B" = "0" ]; then ok "boost 已关闭"
    else
        warn "boost 开启(热漂移会污染长时间实验)"; ISSUES=$((ISSUES+1))
        [ "$MODE" = "--apply" ] && echo 0 > /sys/devices/system/cpu/cpufreq/boost 2>/dev/null && ok "已关闭 boost"
    fi
elif [ -f /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
    N=$(cat /sys/devices/system/cpu/intel_pstate/no_turbo)
    if [ "$N" = "1" ]; then ok "turbo 已关闭"
    else
        warn "turbo 开启(热漂移会污染长时间实验)"; ISSUES=$((ISSUES+1))
        [ "$MODE" = "--apply" ] && echo 1 > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null && ok "已关闭 turbo"
    fi
else
    ok "无 boost 开关(或已由固件禁用)"
fi
echo ""

# ---------------------------------------------------------------------------
# 4. ASLR(代码/栈对齐噪声)
# ---------------------------------------------------------------------------
echo "[4] ASLR"
A=$(cat /proc/sys/kernel/randomize_va_space 2>/dev/null || echo "?")
if [ "$A" = "0" ]; then ok "ASLR 已关闭"
else
    warn "ASLR 开启(=$A)。可以不改全局,改用 setarch \$(uname -m) -R 包住 pmacomp"
fi
echo ""

# ---------------------------------------------------------------------------
# 5. perf 权限(指令数交叉校验需要)
# ---------------------------------------------------------------------------
echo "[5] perf 硬件计数器权限"
PARANOID=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo "?")
if [ "$PARANOID" != "?" ] && [ "$PARANOID" -le 2 ] 2>/dev/null; then
    ok "perf_event_paranoid = $PARANOID(可读用户态计数器)"
else
    warn "perf_event_paranoid = $PARANOID —— 非特权用户读不到 instructions:u"
    echo "        修复: sudo sysctl -w kernel.perf_event_paranoid=1"
    [ "$MODE" = "--apply" ] && sysctl -w kernel.perf_event_paranoid=1 >/dev/null 2>&1 && ok "已设为 1"
fi
command -v perf >/dev/null 2>&1 && ok "perf 可用: $(command -v perf)" || warn "perf 未安装"
command -v valgrind >/dev/null 2>&1 && ok "valgrind 可用(可做确定性指令数校验)" \
    || warn "valgrind 未安装(指令数校验可改用 perf)"
echo ""

# ---------------------------------------------------------------------------
# 6. 机器负载(实验期间必须安静)
# ---------------------------------------------------------------------------
echo "[6] 当前负载"
LOAD=$(cut -d' ' -f1 /proc/loadavg)
echo "     load average (1m): $LOAD"
if awk "BEGIN{exit !($LOAD > 1.0)}"; then
    warn "负载偏高,实验期间应保持机器空闲"; ISSUES=$((ISSUES+1))
else
    ok "机器基本空闲"
fi
echo "     内存: $(free -g | awk '/^Mem:/{print $7" GB 可用 / "$2" GB 总计"}')"
echo ""

# ---------------------------------------------------------------------------
# 7. 透明大页(影响 PMA 的内存行为一致性)
# ---------------------------------------------------------------------------
echo "[7] 透明大页 (THP)"
THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null | grep -o '\[.*\]' || echo "?")
echo "     THP = $THP  (两台机器保持一致即可,不必强求某个值)"
echo "     页大小 = $(getconf PAGESIZE) 字节"
echo ""

echo "=========================================================="
if [ "$ISSUES" -eq 0 ]; then
    echo " 结论:机器状态可用于测量 ✅"
else
    echo " 结论:有 $ISSUES 项需要注意。"
    [ "$MODE" != "--apply" ] && echo " 用 'sudo bash $0 --apply' 自动修复可修复的项。"
fi
echo "=========================================================="
