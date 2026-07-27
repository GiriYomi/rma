#!/bin/bash
# ==========================================================================
#  detect_cores.sh — 检测本机的大核(性能核)/ 小核(能效核)
#
#  为什么需要这个:
#    rma 的 benchmark 用 pin_thread_to_cpu() 把计时线程绑到"进程碰巧被调度到
#    的那个核"。在异构 CPU 上这等于每次运行掷一次骰子。实测在 i9-13900K 上,
#    同一份代码在 P 核和 E 核之间差 2.34 倍 —— 足以淹没任何真实的算法改进。
#    详见 HANDOFF.md 第 7.2 节。
#
#  两台已知机器的实际情况(注意 P 核编号规律完全不同,不能硬编码!):
#    i9-13900K   : P核 = 0-15      E核 = 16-31
#    DGX Spark   : P核 = 5-9,15-19  E核 = 0-4,10-14   ← taskset -c 0 会落到小核!
#
#  用法:
#    bash detect_cores.sh              # 人类可读
#    bash detect_cores.sh --pin-set    # 只输出推荐的 taskset 参数,给脚本用
#    bash detect_cores.sh --pin-one    # 只输出单个推荐大核
#    bash detect_cores.sh --json       # JSON
# ==========================================================================
set -uo pipefail

MODE="${1:-human}"

P_CORES=""      # 性能核
E_CORES=""      # 能效核
METHOD=""       # 用哪种方法判定的

# ---------------------------------------------------------------------------
# 方法 1:ARM cpu_capacity —— 最可靠(DT/ACPI 提供的标准归一化算力)
#
#   ⚠️ 注意:x86 内核也会导出 cpu_capacity,但常常是全部 1024 的占位值
#      (i9-13900K 上实测就是如此)。所以必须先确认这些值真的有差异,
#      否则会把混合架构误判成同构机器。
# ---------------------------------------------------------------------------
cap_varies=0
if ls /sys/devices/system/cpu/cpu*/cpu_capacity >/dev/null 2>&1; then
    _min=999999; _max=0
    for f in /sys/devices/system/cpu/cpu*/cpu_capacity; do
        c=$(cat "$f" 2>/dev/null) || continue
        [ "$c" -gt "$_max" ] && _max=$c
        [ "$c" -lt "$_min" ] && _min=$c
    done
    # 差异超过 15% 才认为是真的异构
    [ "$_max" -gt 0 ] && [ $(( _min * 115 / 100 )) -lt "$_max" ] && cap_varies=1
fi

if [ "$cap_varies" = "1" ]; then
    METHOD="cpu_capacity (ARM big.LITTLE)"
    # 容差 15%:同类核之间 capacity 会有小幅差异(如 997 vs 1024)
    threshold=$(( _max * 85 / 100 ))
    for f in /sys/devices/system/cpu/cpu*/cpu_capacity; do
        cpu=$(basename "$(dirname "$f")"); id=${cpu#cpu}
        c=$(cat "$f" 2>/dev/null) || continue
        if [ "$c" -ge "$threshold" ]; then P_CORES="$P_CORES $id"; else E_CORES="$E_CORES $id"; fi
    done

# ---------------------------------------------------------------------------
# 方法 2:Intel 混合架构的 /sys/devices/system/cpu/types/(较新内核)
# ---------------------------------------------------------------------------
elif [ -d /sys/devices/system/cpu/types ]; then
    METHOD="intel cpu types"
    for d in /sys/devices/system/cpu/types/*/; do
        name=$(basename "$d"); list=$(cat "$d/cpulist" 2>/dev/null) || continue
        expanded=$(python3 -c "
import sys
out=[]
for part in '$list'.split(','):
    if '-' in part:
        a,b=part.split('-'); out+=list(range(int(a),int(b)+1))
    elif part: out.append(int(part))
print(' '.join(map(str,out)))" 2>/dev/null)
        case "$name" in
            *core*) P_CORES="$P_CORES $expanded" ;;
            *atom*) E_CORES="$E_CORES $expanded" ;;
        esac
    done

# ---------------------------------------------------------------------------
# 方法 3:x86 混合架构 —— P 核有 SMT 兄弟(2 个逻辑核),E 核没有
#         在 i9-13900K 上实测有效
# ---------------------------------------------------------------------------
else
    # 注意 cpulist 有两种写法:"0,1" 和 "0-1"(范围)。必须都能数对。
    _count_cpulist() {   # "0-1" -> 2 ; "16" -> 1 ; "0,4" -> 2
        local total=0 part a b
        for part in $(echo "$1" | tr ',' ' '); do
            case "$part" in
                *-*) a=${part%-*}; b=${part#*-}; total=$(( total + b - a + 1 )) ;;
                "")  : ;;
                *)   total=$(( total + 1 )) ;;
            esac
        done
        echo "$total"
    }

    sib_varies=0; first_n=""
    for f in /sys/devices/system/cpu/cpu*/topology/core_cpus_list; do
        [ -f "$f" ] || continue
        n=$(_count_cpulist "$(cat "$f")")
        [ -z "$first_n" ] && first_n=$n
        [ "$n" != "$first_n" ] && sib_varies=1
    done

    if [ "$sib_varies" = "1" ]; then
        METHOD="SMT siblings (x86 hybrid)"
        for f in /sys/devices/system/cpu/cpu*/topology/core_cpus_list; do
            [ -f "$f" ] || continue
            cpu=$(basename "$(dirname "$(dirname "$f")")"); id=${cpu#cpu}
            n=$(_count_cpulist "$(cat "$f")")
            if [ "$n" -ge 2 ]; then P_CORES="$P_CORES $id"; else E_CORES="$E_CORES $id"; fi
        done
    else
        # -------------------------------------------------------------------
        # 方法 4:退化到按最大频率分组
        # -------------------------------------------------------------------
        METHOD="max frequency grouping"
        max_f=0
        for f in /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
            [ -f "$f" ] || continue
            v=$(cat "$f"); [ "$v" -gt "$max_f" ] && max_f=$v
        done
        if [ "$max_f" = "0" ]; then
            METHOD="homogeneous (no freq info)"
            P_CORES=$(seq 0 $(( $(nproc) - 1 )) | tr '\n' ' ')
        else
            threshold=$(( max_f * 90 / 100 ))
            for f in /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
                cpu=$(basename "$(dirname "$(dirname "$f")")"); id=${cpu#cpu}
                v=$(cat "$f")
                if [ "$v" -ge "$threshold" ]; then P_CORES="$P_CORES $id"; else E_CORES="$E_CORES $id"; fi
            done
        fi
    fi
fi

# 排序去重
P_CORES=$(echo $P_CORES | tr ' ' '\n' | sort -n -u | tr '\n' ' ' | sed 's/ $//')
E_CORES=$(echo $E_CORES | tr ' ' '\n' | sort -n -u | tr '\n' ' ' | sed 's/ $//')

# 若完全没区分出来 → 同构机器,全部当作 P 核
if [ -z "$P_CORES" ]; then
    METHOD="homogeneous"
    P_CORES=$(seq 0 $(( $(nproc) - 1 )) | tr '\n' ' ' | sed 's/ $//')
fi

P_LIST=$(echo "$P_CORES" | tr ' ' ',')
E_LIST=$(echo "$E_CORES" | tr ' ' ',')
# 推荐的单核:大核里的第 2 个(避开 cpu0,它常被中断/内核线程打扰)
PIN_ONE=$(echo $P_CORES | awk '{print ($2!=""?$2:$1)}')

case "$MODE" in
  --pin-set) echo "$P_LIST" ;;
  --pin-one) echo "$PIN_ONE" ;;
  --json)
      echo "{\"method\":\"$METHOD\",\"p_cores\":\"$P_LIST\",\"e_cores\":\"$E_LIST\",\"pin_one\":$PIN_ONE,\"nproc\":$(nproc)}" ;;
  *)
      echo "=========================================================="
      echo " CPU 核类型检测"
      echo "=========================================================="
      echo "  判定方法   : $METHOD"
      echo "  型号       : $(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^ //' || uname -m)"
      echo "  逻辑核总数 : $(nproc)"
      echo ""
      echo "  性能核(大核): $P_LIST"
      echo "  能效核(小核): ${E_LIST:-(无 / 同构机器)}"
      echo ""
      echo "  → 推荐 taskset 集合 : taskset -c $P_LIST     (并行预处理也能用上大核)"
      echo "  → 推荐单核(最确定): taskset -c $PIN_ONE"
      echo ""
      if [ -n "$E_LIST" ]; then
        echo "  ⚠️  本机是异构 CPU。所有 pmacomp 调用都必须绑核,"
        echo "     否则计时结果会在大核/小核之间随机跳变(实测可达 2.34 倍)。"
      else
        echo "  ✅ 本机是同构 CPU,但仍建议绑核以减少调度抖动。"
      fi
      echo "=========================================================="
      ;;
esac
