#!/bin/bash
# ==========================================================================
#  bootstrap_remote.sh — 在一台新机器上把 rma 从零装好并自检
#
#  在目标机器上执行(不是在本地):
#    cd ~/rma && bash evolve/machine/bootstrap_remote.sh
#
#  它会:
#    1. 检查/安装编译依赖
#    2. configure + make
#    3. 跑一次带正确性校验的冒烟测试
#    4. 检测大小核并输出建议的绑核参数
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BUILD="$ROOT/build"

echo "=========================================================="
echo " rma bootstrap   ($(hostname), $(uname -m))"
echo " 仓库根目录: $ROOT"
echo "=========================================================="
echo ""

# ---------------------------------------------------------------------------
# 1. 依赖
# ---------------------------------------------------------------------------
echo "[1/4] 检查编译依赖"
MISSING=""
need_pkg() {   # $1=检测文件 $2=apt 包名
    if [ ! -e "$1" ]; then MISSING="$MISSING $2"; echo "     缺少 $2"; else echo "     ✅ $2"; fi
}
command -v g++   >/dev/null 2>&1 && echo "     ✅ g++ ($(g++ -dumpversion))" || MISSING="$MISSING g++"
command -v make  >/dev/null 2>&1 && echo "     ✅ make" || MISSING="$MISSING make"

# libnuma / libpapi 都是**可选**的:configure 检测不到会自动禁用对应功能。
# rma 的核心 benchmark 不依赖它们。
need_pkg /usr/include/numa.h  libnuma-dev
[ -e /usr/include/papi.h ] && echo "     ✅ libpapi-dev(可选)" || echo "     ○ libpapi-dev 缺失(可选,只影响 profiler)"
command -v valgrind >/dev/null 2>&1 && echo "     ✅ valgrind(可选,用于指令数校验)" \
                                    || echo "     ○ valgrind 缺失(可选但建议装)"

if [ -n "$MISSING" ]; then
    echo ""
    echo "     请先安装:  sudo apt-get install -y$MISSING valgrind"
    echo "     (libnuma-dev 缺失也能编,只是禁用 NUMA 绑定;本机单 NUMA 节点,影响很小)"
    echo ""
    read -rp "     已经装好了吗?继续请按 Enter,退出按 Ctrl-C " _ || true
fi
echo ""

# ---------------------------------------------------------------------------
# 2. 构建
# ---------------------------------------------------------------------------
echo "[2/4] 构建 pmacomp"
mkdir -p "$BUILD"
cd "$BUILD"

if [ ! -f Makefile ]; then
    echo "     运行 configure(--enable-optimize --disable-debug)"
    # 注意:--disable-debug 会带上 -DNDEBUG,把 assert 全部编译掉。
    # 这正是 HANDOFF.md 7.1 节说的"benchmark 自带的防线失效"的原因,
    # 所以正确性必须由 evaluator 用 range_query 显式校验,不能依赖 assert。
    "$ROOT/configure" --enable-optimize --disable-debug 2>&1 | tail -5
fi

echo "     make -j$(nproc)"
if make -j"$(nproc)" 2>&1 | tail -20; then
    if [ -x "$BUILD/pmacomp" ]; then
        echo "     ✅ 构建成功: $BUILD/pmacomp"
    else
        echo "     ❌ 构建失败:没有产出 pmacomp"; exit 1
    fi
else
    echo "     ❌ make 失败"; exit 1
fi
echo ""

# ---------------------------------------------------------------------------
# 3. 冒烟测试 —— 必须用带正确性校验的实验
# ---------------------------------------------------------------------------
echo "[3/4] 冒烟测试(range_query 自带 sum 校验,失败会非 0 退出)"
PIN=$(bash "$SCRIPT_DIR/detect_cores.sh" --pin-one)
FAILED=0
for algo in btree_pma_v2 btreecc_pma7b bh07_v2b apma_int2b; do
    EXTRA=""
    [ "$algo" != "btree_pma_v2" ] && EXTRA="--extent_size 1"
    if taskset -c "$PIN" timeout 300 "$BUILD/pmacomp" -a "$algo" \
         -I 500000 -L 500 -e range_query -d uniform $EXTRA >/dev/null 2>&1; then
        echo "     ✅ $algo  正确性校验通过"
    else
        echo "     ❌ $algo  正确性校验失败"; FAILED=$((FAILED+1))
    fi
done
rm -f "$BUILD/results.sqlite3" "$ROOT/results.sqlite3" 2>/dev/null
echo ""

# ---------------------------------------------------------------------------
# 4. 机器画像
# ---------------------------------------------------------------------------
echo "[4/4] 机器画像"
bash "$SCRIPT_DIR/detect_cores.sh"
echo ""

echo "=========================================================="
if [ "$FAILED" -eq 0 ]; then
    echo " ✅ bootstrap 完成,4 个算法全部通过正确性校验"
    echo ""
    echo " 下一步:"
    echo "   1. bash evolve/machine/prepare_machine.sh        # 检查机器状态"
    echo "   2. bash evolve/machine/calibrate.sh              # 标定大小核差距与噪声基线"
    echo "   3. 按 evolve/HANDOFF.md 第 11 章改 evaluator,再跑实验"
else
    echo " ❌ 有 $FAILED 个算法冒烟测试失败,先解决再往下走"
fi
echo "=========================================================="
