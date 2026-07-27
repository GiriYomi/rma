#!/bin/bash
# ==========================================================================
#  calibrate.sh — 在本机实测测量噪声,产出 machine_profile.json
#
#  回答三个问题:
#    Q1 不绑核到底有多不稳?
#    Q2 大核 vs 小核差多少?
#    Q3 绑"单个大核" 和 绑"整组大核" 有区别吗?
#       (rma 的工作负载生成是多线程的、在计时区之外 —— 见 HANDOFF 11.1b,
#        所以绑单核会让准备阶段变慢,但计时区本身是单线程的)
#
#  用法:
#    bash calibrate.sh                 # 默认 apma_int2b + sequential(最敏感)
#    bash calibrate.sh bh07_v2b 5      # 指定算法和重复次数
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PMACOMP="$ROOT/build/pmacomp"
OUT="$SCRIPT_DIR/machine_profile.json"

ALGO="${1:-apma_int2b}"
REPS="${2:-5}"
# extent_size 是 btreecc_pma7b / bh07_v2b / apma_int2b 的**必填**参数。
# 可用取值和机器相关:x86 上 1 就行,DGX Spark 上 bh07_v2b 需要 >= 4。
# 见 HANDOFF.md 12.4(b)。
EXTENT="${3:-1}"
N_INSERT=10000000
N_LOOKUP=1000000
DIST="apma_sequential"
EXTRA=""
[ "$ALGO" != "btree_pma_v2" ] && EXTRA="--extent_size $EXTENT"

[ -x "$PMACOMP" ] || { echo "找不到 $PMACOMP,先跑 bootstrap_remote.sh"; exit 1; }

CORE_JSON=$(bash "$SCRIPT_DIR/detect_cores.sh" --json)
P_LIST=$(echo "$CORE_JSON" | sed 's/.*"p_cores":"\([^"]*\)".*/\1/')
E_LIST=$(echo "$CORE_JSON" | sed 's/.*"e_cores":"\([^"]*\)".*/\1/')
PIN_ONE=$(echo "$CORE_JSON" | sed 's/.*"pin_one":\([0-9]*\).*/\1/')
E_ONE=$(echo "$E_LIST" | cut -d, -f2)
[ -z "$E_ONE" ] && E_ONE=$(echo "$E_LIST" | cut -d, -f1)

echo "=========================================================="
echo " 测量噪声标定   ($(hostname), $(uname -m))"
echo " 算法: $ALGO   负载: $DIST ${N_INSERT}   重复: $REPS 次"
echo " 大核: $P_LIST"
echo " 小核: ${E_LIST:-(无)}"
echo "=========================================================="
echo ""

run_once() {   # $1 = taskset 参数(空字符串=不绑核)
    local pin="$1" out
    if [ -z "$pin" ]; then
        out=$(timeout 900 "$PMACOMP" -a "$ALGO" -I $N_INSERT -L $N_LOOKUP \
              -e insert_lookup -d "$DIST" $EXTRA -v 2>&1)
    else
        out=$(taskset -c "$pin" timeout 900 "$PMACOMP" -a "$ALGO" -I $N_INSERT -L $N_LOOKUP \
              -e insert_lookup -d "$DIST" $EXTRA -v 2>&1)
    fi
    echo "$out" | grep -oP '# Insertion time:\s*\K\d+'
}

stats() {   # 从 stdin 读若干数字,输出 "min median max spread_pct"
    python3 -c "
import sys, statistics
v=[float(x) for x in sys.stdin.read().split() if x.strip()]
if not v: print('0 0 0 0'); raise SystemExit
mn,mx,md=min(v),max(v),statistics.median(v)
print(f'{mn:.0f} {md:.0f} {mx:.0f} {((mx-mn)/mn*100 if mn else 0):.1f}')"
}

declare -A RES

echo "[1] 不绑核(现状 —— 这是 2026-03 那批实验的做法)"
vals=""
for i in $(seq 1 $((REPS*2))); do
    t=$(run_once ""); vals="$vals $t"; printf "    run %-2s %6s ms\n" "$i" "$t"
done
read -r mn md mx sp <<< "$(echo $vals | stats)"
RES[unpinned]="$mn $md $mx $sp"
echo "    → min=$mn median=$md max=$mx  极差 ${sp}%"
echo ""

echo "[2] 绑单个大核 (taskset -c $PIN_ONE)"
vals=""
for i in $(seq 1 $REPS); do
    t=$(run_once "$PIN_ONE"); vals="$vals $t"; printf "    run %-2s %6s ms\n" "$i" "$t"
done
read -r mn md mx sp <<< "$(echo $vals | stats)"
RES[pin_one]="$mn $md $mx $sp"
P_MED=$md
echo "    → min=$mn median=$md max=$mx  极差 ${sp}%"
echo ""

echo "[3] 绑整组大核 (taskset -c $P_LIST)"
vals=""
for i in $(seq 1 $REPS); do
    t=$(run_once "$P_LIST"); vals="$vals $t"; printf "    run %-2s %6s ms\n" "$i" "$t"
done
read -r mn md mx sp <<< "$(echo $vals | stats)"
RES[pin_pset]="$mn $md $mx $sp"
PSET_MED=$md
echo "    → min=$mn median=$md max=$mx  极差 ${sp}%"
echo ""

E_MED=0
if [ -n "$E_LIST" ]; then
    echo "[4] 绑单个小核 (taskset -c $E_ONE) —— 用来量化大小核差距"
    vals=""
    for i in $(seq 1 $REPS); do
        t=$(run_once "$E_ONE"); vals="$vals $t"; printf "    run %-2s %6s ms\n" "$i" "$t"
    done
    read -r mn md mx sp <<< "$(echo $vals | stats)"
    RES[pin_ecore]="$mn $md $mx $sp"
    E_MED=$md
    echo "    → min=$mn median=$md max=$mx  极差 ${sp}%"
    echo ""
fi

RATIO=$(python3 -c "print(f'{$E_MED/$P_MED:.2f}' if $P_MED and $E_MED else 'n/a')")

echo "=========================================================="
echo " 标定结论"
echo "=========================================================="
printf " %-22s %-10s %-10s %s\n" "配置" "中位数" "极差" "说明"
printf " %-22s %-10s %-10s %s\n" "不绑核" "$(echo ${RES[unpinned]} | cut -d' ' -f2)ms" "$(echo ${RES[unpinned]} | cut -d' ' -f4)%" "← 绝不能这样跑"
printf " %-22s %-10s %-10s %s\n" "绑单个大核" "$(echo ${RES[pin_one]} | cut -d' ' -f2)ms" "$(echo ${RES[pin_one]} | cut -d' ' -f4)%" "最确定"
printf " %-22s %-10s %-10s %s\n" "绑整组大核" "$(echo ${RES[pin_pset]} | cut -d' ' -f2)ms" "$(echo ${RES[pin_pset]} | cut -d' ' -f4)%" "准备阶段可并行"
[ -n "$E_LIST" ] && \
printf " %-22s %-10s %-10s %s\n" "绑单个小核" "$(echo ${RES[pin_ecore]} | cut -d' ' -f2)ms" "$(echo ${RES[pin_ecore]} | cut -d' ' -f4)%" "小核/大核 = ${RATIO}×"
echo ""
echo " ⇒ 大小核差距: ${RATIO}×   (任何小于这个倍数的\"改进\"都可能只是噪声)"
echo " ⇒ 绑核后噪声基线: $(echo ${RES[pin_one]} | cut -d' ' -f4)%"
echo "    evaluator 里的\"可信改进\"阈值应设为它的 3 倍以上"
echo "=========================================================="

cat > "$OUT" <<EOF
{
  "hostname": "$(hostname)",
  "arch": "$(uname -m)",
  "cpu_model": "$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ //' || echo "$(uname -m)")",
  "detect_method": $(echo "$CORE_JSON" | sed 's/.*"method":"\([^"]*\)".*/"\1"/'),
  "p_cores": "$P_LIST",
  "e_cores": "$E_LIST",
  "recommended_pin_one": $PIN_ONE,
  "recommended_pin_set": "$P_LIST",
  "calibration": {
    "algorithm": "$ALGO", "workload": "$DIST", "n_insert": $N_INSERT, "reps": $REPS,
    "unpinned_median_ms":  $(echo ${RES[unpinned]} | cut -d' ' -f2),
    "unpinned_spread_pct": $(echo ${RES[unpinned]} | cut -d' ' -f4),
    "pin_one_median_ms":   $(echo ${RES[pin_one]} | cut -d' ' -f2),
    "pin_one_spread_pct":  $(echo ${RES[pin_one]} | cut -d' ' -f4),
    "pin_pset_median_ms":  $(echo ${RES[pin_pset]} | cut -d' ' -f2),
    "pin_pset_spread_pct": $(echo ${RES[pin_pset]} | cut -d' ' -f4),
    "ecore_median_ms":     $E_MED,
    "ecore_over_pcore_ratio": "$RATIO"
  },
  "generated_at": "$(date -Iseconds)"
}
EOF
echo ""
echo "机器画像已写入: $OUT"
