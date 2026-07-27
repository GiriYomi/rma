# RMA × OpenEvolve 实验交接文档

> 面向**零上下文**读者。读完这份文档,你应该能够:理解这个实验想干什么、为什么
> 2026-03 那批实验结果**全部无效**、以及要把它做对必须改哪些地方。
>
> 最后更新:2026-07-26
> 文档作者:对 2026-03-23/24 那批实验做事后审计时写的
> 状态:**⚠️ 现有 evaluator 不可信,结论不可用于论文。修复计划见第 10、11 章。**

---

## 0. 一分钟速览(如果你只读一段)

我们用 [OpenEvolve](https://github.com/codelion/openevolve)(AlphaEvolve 的开源复现)
让 LLM 自动改写 rma 项目里 4 个 PMA 数据结构的核心算法,目标是提升插入/查找/扫描吞吐。

2026-03-23/24 跑了 8 次实验。**事后审计的结论是:8 次全部无效。**

| 结论 | 证据 |
|---|---|
| 8 次里有 7 次,"最佳程序" 就是**原始未修改代码**本身 | `best_program_info.json` 全是 `generation: 0, iteration: 0`,与原文件 diff 为 0 行 |
| 唯一一次"改进"(combined_score **11.24**)的程序,**数据结构是空的** | `range_query` 校验实测:`sum()` 返回 `num_elements: 0`,SANITY CHECK FAILED |
| 所有"提升"数字都是**测量假象** | 这台机器是 i9-13900K 混合架构,基准程序随机绑到 P 核或 E 核,**同一份代码时间差 2.34 倍** |

根因不是模型不行,是**评测器(evaluator)有洞**:没有任何正确性校验、评分公式可以被
"少干活" 直接刷分、而且 system prompt 里还明写着 "降低 elements_moved 和
num_rebalance 是最可靠的提分方式" —— 等于手把手教模型作弊。

**在第 9 章的 checklist 全部落实之前,不要再跑新实验。**

---

## 1. 这个项目是什么

### 1.1 rma 仓库

`/home/yomi/0Projects/rma` 是 CWI 的开源 benchmark 套件
(原始仓库 `github.com/cwida/rma`,论文见 README),用于比较各种
**PMA(Packed Memory Array,填充内存数组)** 及其变体的性能。

PMA 是一种把有序元素存在一个**带空隙的数组**里的数据结构。插入时把元素挤进空隙;
当某段太满,就触发 **rebalance(再平衡)**,把一个窗口内的元素重新均匀摊开;
窗口一路向上扩张直到密度低于阈值,实在不行就 **resize(整体扩容)**。
核心的性能矛盾就是:rebalance 搬多少元素、搬多频繁。

编译产物是单个二进制 `build/pmacomp`,通过命令行参数选择算法、工作负载和实验类型。

### 1.2 我们想让 OpenEvolve 优化的 4 个算法

| evolve 名称 | 被演化的源文件 | 算法简介 |
|---|---|---|
| `btree_pma_v2` | `pma/btree/btreepma_v2.cpp` | 最基础的 PMA + 动态 B 树索引。段大小 O(log N) |
| `btreecc_pma7b` | `pma/btree/btreepmacc7.cpp` | 聚簇 PMA + memory rewiring,**无**自适应再平衡 |
| `bh07_v2b` | `pma/adaptive/bh07_v2/adaptive_rebalancing.cpp` | Bender-Hu 2007 的密度平衡自适应再平衡 |
| `apma_int2b` | `pma/adaptive/int2/adaptive_rebalancing.cpp` | RMA 本体:定长段 + rewiring + 权重平衡自适应再平衡 |

后两个只演化 `adaptive_rebalancing.cpp` 这一个文件(再平衡策略),
前两个演化整个 `.cpp`(插入 + 再平衡)。

### 1.3 评测用的工作负载

3 个,每个插入 1000 万元素 + 100 万次查找:

| 名称 | pmacomp 参数 | 说明 |
|---|---|---|
| `uniform_10M` | `-d uniform` | 键均匀随机 |
| `sequential_10M` | `-d apma_sequential` | 键严格递增 `[1..N]`,是 PMA 的最坏情况之一 |
| `zipf1_10M` | `-d zipf --alpha 1 --beta 13421773` | Zipf α=1,热点集中 |

**这三个工作负载都是确定性的**(随机种子在 `configuration.cpp:66-69` 里写死:
`seed_lookups=73867`、`seed_random_permutation=152981`),
所以同一份代码在同一类 CPU 核上跑,时间可复现到 1% 以内。这点很重要 —— 说明噪声
不是来自工作负载,而是来自别处(见第 7.2 节)。

---

## 2. 目录结构

```
rma/
├── build/                       # autoconf 构建目录,产出 pmacomp
│   ├── pmacomp                  # 被评测的二进制
│   ├── Makefile                 # ⚠️ 含 -DNDEBUG,assert 全部被编译掉
│   └── results.sqlite3          # pmacomp 每次运行都会往这里写记录
├── pma/                         # 各算法实现
├── evolve/                      # ← 本实验的全部内容
│   ├── HANDOFF.md               # 本文档
│   ├── evaluator.py             # ⚠️ 评测器,4 个算法共用,靠 RMA_ALGORITHM 环境变量区分
│   ├── run_experiment.sh        # 跑单个算法:采 baseline → 启动 openevolve
│   ├── run_all.sh               # 依次跑 4 个算法
│   ├── <算法名>/
│   │   ├── config.yaml          # 该算法的 OpenEvolve 配置 + system prompt
│   │   ├── baseline.json        # 采集到的基线指标(评分的分母)
│   │   ├── experiment_<时间戳>.log
│   │   └── openevolve_output_<时间戳>/
│   │       ├── best/best_program.cpp + best_program_info.json
│   │       ├── checkpoints/checkpoint_<N>/
│   │       └── logs/
│   └── results.sqlite3          # pmacomp 从 evolve/ 目录跑时产生的
└── <算法源文件>.bak             # ⚠️ evaluator 打补丁前的备份,见 6.3
```

### 关于 `.bak` 文件

`evaluator.py` 的工作方式是**直接覆写仓库里的源文件**、重新 `make`、跑 benchmark、
然后从 `.bak` 还原。所以你会在 `git status` 里看到 4 个 `.bak`。

**这是个危险设计**:如果 OpenEvolve 被 Ctrl-C 或 kill 在评测中途,源文件就停留在
"被演化代码污染" 的状态。下一次 `run_experiment.sh` 采 baseline 时会把这份污染代码
当成基线。审计时确认了当前 4 个 `.bak` 与工作树一致、且与 `git HEAD` 只差
EVOLVE-BLOCK 标记和指标埋点,**这次没有被污染**,但这个坑必须堵(见 11.2)。

---

## 3. 怎么跑(操作手册)

### 3.1 环境

```bash
conda activate dgap_evolve          # Python 3.10
which openevolve-run                # /home/yomi/anaconda3/envs/dgap_evolve/bin/openevolve-run
python -c "import openevolve; print(openevolve.__version__)"   # 0.2.26
```

LLM 走 OpenAI API(`config.yaml` 里 `primary_model: "gpt-5.2"`),
需要环境变量 `OPENAI_API_KEY`。

### 3.2 构建 pmacomp

```bash
cd /home/yomi/0Projects/rma/build
../configure --enable-optimize --disable-debug     # 已经做过,产出当前 Makefile
make -j$(nproc)
```

⚠️ `--disable-debug` 会带上 `-DNDEBUG`,把所有 `assert()` 编译掉。这正是
`insert_lookup.cpp` 里那句 `assert(interface->size() == N_inserts)`
形同虚设的原因(见 7.1)。

### 3.3 跑实验

```bash
cd /home/yomi/0Projects/rma/evolve
bash run_experiment.sh apma_int2b 50           # 单个算法,50 次迭代
bash run_experiment.sh apma_int2b 50 --resume  # 从最新 checkpoint 续跑
bash run_all.sh 50                             # 4 个算法依次跑
```

`run_experiment.sh` 做的事:
1. 激活 conda 环境,确认 `pmacomp` 存在(不存在就 `make`)
2. **采集 baseline**:用当前源码跑 3 遍 × 3 个工作负载,取中位数,写进 `baseline.json`
3. 启动 `openevolve-run`,输出到 `openevolve_output_<时间戳>/`

### 3.4 耗时参考(50 次迭代)

单次迭代中位数 **56 秒**,均值 102 秒(最长一次 1272 秒),
50 次迭代总计约 **1.4 小时**。绝大部分时间花在 benchmark 上,不是 LLM 调用上:
每次评测要跑 `3 工作负载 × 3 次 + 快速筛查 1 次 + scan 9 次` = 19 次 pmacomp。

---

## 4. OpenEvolve 是怎么工作的(给零上下文读者)

一句话:**LLM 当变异算子的遗传算法**。

```
初始程序 ──┐
           ├─→ [数据库: MAP-Elites 网格 × N 个 island]
           │        │
           │        │ 采样一个 parent + 若干 "灵感程序"
           │        ↓
           │   [构造 prompt: parent 源码 + 指标 + 上次执行输出(artifacts)]
           │        ↓
           │   [LLM 产出 SEARCH/REPLACE diff 或整份重写]
           │        ↓
           │   [应用 diff → 新程序]
           │        ↓
           │   [你的 evaluator.evaluate(程序路径) → metrics dict]
           └────────┘  按 combined_score 存回数据库
```

几个必须知道的概念:

- **combined_score**:evaluator 返回的 metrics 里,这个 key 被特殊对待,
  **它就是适应度**。没有它的话,OpenEvolve 会把所有数值型 metric 求平均
  (而且 `True` 会被当成 1.0 —— 一个超时的程序能拿 0.5 分)。**永远显式返回它。**
- **MAP-Elites**:不是只保留最优,而是按"特征维度"分格子,每格保留一个精英,
  以此维持多样性。默认特征维度是 `["complexity", "diversity"]`(代码长度、与
  参考集的差异度),**不含性能**。
- **island(岛)**:把种群切成 N 个子种群独立演化,定期迁移,防止过早收敛。
- **artifacts**:evaluator 返回的第二个字典,会被塞进**下一轮的 prompt**,
  是给 LLM 的反馈通道(编译错误、崩溃栈、为什么被拒)。用好它能显著提高效率。
- **EVOLVE-BLOCK 标记**:`// EVOLVE-BLOCK-START` / `-END`。
  **⚠️ OpenEvolve 根本不强制这个东西**(见 5.4),它只是注释,LLM 看到了才会配合。

---

## 5. OpenEvolve 0.2.26 配置参考(实测,含坑)

以下全部基于实际阅读安装包源码
(`$CONDA_PREFIX/lib/python3.10/site-packages/openevolve/`)得出,不是猜的。

### 5.1 我们当前的配置

`evolve/<算法>/config.yaml` 结构(4 个算法只有 system_message 和
max_code_length 不同):

```yaml
max_iterations: 100          # 实际用 CLI --iterations 50 覆盖了
checkpoint_interval: 5

llm:
  primary_model: "gpt-5.2"
  primary_model_weight: 1.0
  temperature: 0.7           # ⚠️ gpt-5 系列会忽略 temperature/top_p
  max_tokens: 16000
  timeout: 180

prompt:
  system_message: |
    ...(见 7.7,这里有严重问题)...

database:
  population_size: 100
  archive_size: 30
  num_islands: 3
  elite_selection_ratio: 0.2
  exploitation_ratio: 0.7

evaluator:
  timeout: 600
  cascade_evaluation: false
  parallel_evaluations: 1

diff_based_evolution: true
max_code_length: 80000       # 默认 10000 字符,对 C++ 太小,这里放大是对的
```

### 5.2 关键默认值(容易踩)

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `max_code_length` | **10000 字符** | 超长直接丢弃。C++ 源文件动辄 40KB,**必须放大**,我们设了 80000 ✅ |
| `database.feature_dimensions` | `["complexity","diversity"]` | MAP-Elites 的坐标轴。想按性能分格子要显式写 `"score"` |
| `database.feature_bins` | `10` | |
| `database.num_islands` | `5` | 我们用 3。注意:50 次迭代 ÷ 3 个岛 ≈ 每岛 17 次,**太少了** |
| `database.migration_interval` | `50` | 我们没改 → 50 次迭代的 run 里**岛间几乎不迁移** |
| `evaluator.cascade_evaluation` | **`true`** | 我们显式关了 ✅(见 5.3) |
| `evaluator.timeout` | 300 秒 | ⚠️ **它杀不掉你的子进程**(见 5.5) |
| `evaluator.parallel_evaluations` | 1 | 保持 1 ✅ —— 并行会让多个 pmacomp 抢 CPU,时间测量直接失效 |
| `prompt.include_artifacts` | `true` | |
| `prompt.max_artifact_bytes` | 20480 | 进 prompt 的单条 artifact 截断长度(按**字符**算) |
| `database.max_snapshot_artifacts` | 100 | ⚠️ 见 5.6 |
| `random_seed` | 42 | |

### 5.3 cascade_evaluation 的真相

它**不是**纯阈值机制,而是**按函数名**触发:evaluator 模块里必须有
`evaluate_stage1`(可选 `evaluate_stage2`/`evaluate_stage3`)。
如果 `cascade_evaluation: true` 但模块里没有 `evaluate_stage1`,
它只打一条 warning 就静默退化成普通 `evaluate`。

我们的 `evaluator.py` 只有 `evaluate`,内部自己实现了一个 "stage1 快速筛查",
所以关掉 `cascade_evaluation` 是正确的。

另外:cascade 模式下 OpenEvolve 会在**每次评测时重新 exec 一遍你的 evaluator 模块**,
模块级的副作用(比如编译)会重复执行。这也是别用它的理由。

### 5.4 EVOLVE-BLOCK 标记根本不被强制 ⚠️

`parse_evolve_blocks()` 这个函数在 `utils/code_utils.py` 里确实存在,
**但演化主循环从来不调用它**。后果:

- diff 模式下,LLM 可以对文件**任何一行**发 SEARCH/REPLACE,块内块外都行。
  匹配不上的 SEARCH 块会被**静默忽略**(不报错、不计数)。
- 全量重写模式(`diff_based_evolution: false`)下整个文件被替换,标记毫无作用。

**这直接导致了我们的一个致命漏洞:指标计数器就在 EVOLVE-BLOCK 里面**,
LLM 可以随手把它删了(见 7.6)。

如果需要不可修改区域,**必须在 evaluator 里自己校验**(比如对冻结区域算哈希,
不匹配就返回 0 分)。

### 5.5 `evaluator.timeout` 杀不掉子进程 ⚠️

evaluator 跑在 `ThreadPoolExecutor` 里,`asyncio.wait_for` 只能取消 await,
**Python 线程杀不掉**。你的 `subprocess.run` 会继续烧 CPU。
必须自己给 `subprocess.run` 传 `timeout=`,并且 kill 掉整个进程组。

我们的 evaluator 给每次 `subprocess.run` 都传了 `timeout=`(`RUN_TIMEOUT=600`)✅,
但**没有 kill 进程组**,超时后 pmacomp 可能变成孤儿进程继续占 CPU,
污染同时进行的其他测量。需要修(见 11.4)。

### 5.6 其它坑清单

1. `allow_full_rewrites` **不是**合法配置项,要全量重写用 `diff_based_evolution: false`。
2. YAML 里的**未知 key 会被静默忽略**(dacite 非严格模式)—— 拼错配置名不会报错。
3. `evaluator.enable_artifacts` 是**死配置**,真正的开关是环境变量 `ENABLE_ARTIFACTS`。
4. `prompt.evaluator_system_message` 是**死配置**,要改得自己提供
   `template_dir/evaluator_system_message.txt`。
5. `database.diversity_metric`、`database.in_memory`、`evaluator.memory_limit_mb`、
   `evaluator.cpu_limit`、`evaluator.distributed`、`prompt.use_meta_prompting`
   全是**声明了但从未被读取**的死配置。
6. `cascade_thresholds` 只用前两个元素,第三个永远不读。
7. `max_snapshot_artifacts: 100` 的切片取的是 dict 插入顺序的**前 100 个**,
   也就是**最老的**程序。种群超过 100 之后,新程序的 artifacts 进不了快照,
   **LLM 就再也看不到编译错误了**。长跑要设成 `null`。
8. `results.sqlite3` **不是 OpenEvolve 的**,是 rma 的 pmacomp 自己写的
   (`configuration.cpp:46`)。多个评测并发时是共享可变状态,有竞争风险。
9. 返回 `inf` 没有任何保护,会永久霸占 `best_program_id` 并摧毁 MAP-Elites 的
   min-max 缩放。返回前务必检查有限性。

---

## 6. Evaluator 契约与设计规范

### 6.1 硬性契约

```python
# evolve/evaluator.py 必须在模块顶层暴露:
def evaluate(program_path: str) -> EvaluationResult | dict:
    ...
```

- `program_path` 是 OpenEvolve 写出的**临时文件**(如 `/tmp/tmpXXXX.cpp`),
  后缀取自初始程序。
- 必须是**同步函数**(`async def` 会被当成返回了协程对象 → 记 `{"error": 0.0}`)。
- 返回 `EvaluationResult(metrics=..., artifacts=...)` 或裸 `dict`。
- `metrics` 里**必须有 `combined_score`**。
- 抛异常 → 重试 `max_retries+1` 次;超时 → **不重试**,直接 `{"error": 0.0, "timeout": True}`。
- 列进 `feature_dimensions` 的 metric 要给**原始连续值**,不要给分桶后的索引。

### 6.2 我们的 evaluator 现在做了什么

`evolve/evaluator.py`,流程:

1. `_compile()`:把演化代码覆写到目标源文件(先备份到 `.bak`)→ `make -j4`
2. 快速筛查:跑 1 遍 uniform 工作负载 + 1 次 scan,算 `stage1_score`,
   低于 `QUICK_REJECT=0.3` 就直接 0 分返回
3. 完整评测:3 个工作负载 × 3 次取中位数,加上 scan
4. 每个工作负载算一个加权分,**算术平均**成 `combined_score`
5. `finally: _restore_source()`

评分公式(`_compute_score`):

```
时间类(共 70%,candidate/baseline,越大越好):
  insert_throughput   40%
  scan_throughput     20%
  lookup_throughput   10%
确定性类(共 30%,baseline/candidate,越小越好):
  elements_moved      20%
  num_rebalance       10%
```

### 6.3 一个必须知道的实现细节

evaluator **直接改动仓库工作树**。它没有用临时目录/git worktree,
而是覆写 `pma/.../xxx.cpp`,`make`,跑完再从 `.bak` 还原。

后果:
- 实验期间**不要动这个仓库**,也不要同时跑第二个实验。
- 中途 kill 会留下污染的源文件。
- `parallel_evaluations` 必须是 1(否则多个进程互相覆写同一个文件)。

---

## 7. 【核心】2026-03 那批实验为什么全部无效

以下每一条都有实测证据。这一章是本文档最重要的部分。

### 7.1 缺陷 1:评测路径上完全没有正确性校验 ★★★ 致命

**问题**:evaluator 只解析 pmacomp 输出里的时间数字。一个"插入 1000 万元素后
数据结构是空的"程序,会被评为**极快**。

benchmark 本身的两道防线都是失效的:

| 本该拦住的东西 | 为什么没拦住 |
|---|---|
| `insert_lookup.cpp:108` 的 `assert(interface->size() == N_inserts)` | `build/Makefile` 有 `-DNDEBUG`,assert 被编译掉了 |
| `insert_lookup.cpp:79` 的 `pma->find(...)` | **返回值被直接丢弃**,从不校验查到的值对不对 |

更糟的是 `do_lookups` 里 `uniform_int_distribution(0, pma->size()-1)`:
元素丢了 → size 变小 → 查找范围变小 → 缓存命中率暴涨 → **查找"变快"**。

**实测证据**:把 `btree_pma_v2` 那个 combined_score=11.24 的
`best_program.cpp` 编进去,跑仓库自带的带校验实验:

```
$ ./pmacomp -a btree_pma_v2 -I 1000000 -L 1000 -e range_query -d uniform -v
# Insert time: 53 millisecs
ERROR: [SANITY CHECK FAILED] Sum: {SUM, first_key: 0, last_key: 0,
       num_elements: 0, sum_keys: 0, sum_values: 0}, expected value: 932768500
```

`num_elements: 0` —— **容器是空的**。而同一条命令跑原始代码:
`# Insert time: 186 millisecs`,exit code 0,校验通过。

也就是说:那个"快了 3.5 倍"的程序,是因为它**什么都没存**。

而 3 次全表扫描耗时 `0 毫秒`(原始代码是 5 毫秒)也印证了这一点。

**好消息**:`pmacomp -e range_query` 是**现成的正确性闸门** —— 它内部
(`pma/experiments/range_query.cpp:154-161`)会把 `sum()` 结果和前缀和比对,
不匹配就抛异常、进程非 0 退出。接进 evaluator 几行代码的事。

---

### 7.2 缺陷 2:P 核 / E 核抽奖,同一份代码时间差 2.34 倍 ★★★ 致命

**这是所有"性能提升"数字的真正来源。**

这台机器是 **Intel i9-13900K,混合架构**:

| 逻辑 CPU | 类型 | 最大频率 |
|---|---|---|
| cpu0–cpu15 | P 核(性能核,8 物理核 + 超线程) | 5.5–5.8 GHz |
| cpu16–cpu31 | E 核(能效核,16 个) | 4.3 GHz |

而 benchmark 的绑核逻辑是(`common/miscellaneous.cpp:156-159`):

```cpp
void pin_thread_to_cpu(){
    auto current_cpu = get_current_cpu();   // ← 操作系统碰巧把它调度到哪就绑哪
    pin_thread_to_cpu(current_cpu);
}
```

**每次 pmacomp 启动,随机落在 P 核或 E 核上。**

**实测**(`apma_int2b`,sequential 10M,同一个二进制):

```
不绑核,连续 11 次:  1329 3151 3040 3034 3095 1330 1299 3046 3148 3060 1323 ms
                     ↑ 完美的双峰分布,随机切换

taskset -c 4  (P核) ×3:  1316  1304  1302 ms     ← 组内方差 < 1%
taskset -c 24 (E核) ×3:  3043  3044  3093 ms     ← 组内方差 < 1%
                                                    P/E 比值 = 2.34×
```

**结论:测量本身其实非常稳定(<1%),全部噪声都来自核类型抽奖。**

现在回头看那些"成果":

| 实验声称 | 实际 |
|---|---|
| `bh07_v2b`:sequential insert **提升 2.31×** | 2.31 ≈ 2.34,就是 P/E 比值。baseline 抽到 E 核、候选抽到 P 核 |
| `apma_int2b`:sequential insert **退化到 0.43×** | 1/0.43 = 2.33,同一个假象,方向相反 |
| `btreecc_pma7b`:sequential insert **提升 1.89×** | baseline 测得 59284ms(E 核),候选 31188ms(P 核) |

**这个问题一行代码就能修**:所有 pmacomp 调用前面加 `taskset -c <固定P核>`。
修完之后测量方差 <1%,甚至可以把 `EVAL_RUNS` 从 3 降到 1,评测速度直接快 3 倍。

---

### 7.3 缺陷 3:工作负载得分用**算术平均**,失败的工作负载只记 0 分 ★★★ 致命

`evaluator.py:477`:

```python
metrics["combined_score"] = sum(scores) / len(WORKLOADS)
```

失败的工作负载(崩溃/超时)`scores.append(0.0)` 后照样参与平均。

于是 `btree_pma_v2` 那个坏程序:

```
uniform:     3.3655
sequential: 30.3620      ← 荒谬的数字
zipf:        0.0000      ← 直接崩了
──────────────────────
算术平均 = 11.2425       ← 成了"最佳程序"
```

**一个崩溃的工作负载,代价只是把平均分拉低 1/3。**
两个虚高的分数轻松盖过它。

**正确做法**:任何一个工作负载失败 → **整体 0 分**(硬否决);
多工作负载聚合用 **min** 或**几何平均**,不要用算术平均。
几何平均对"某一项极差"的惩罚远比算术平均强,且不会被单项极大值劫持。

---

### 7.4 缺陷 4:各分项比值**没有上界** ★★★ 致命

`_compute_score` 里 `ratio = cand_val / bl_val` 完全不设上限。
坏程序在 sequential 上拿到:

```
elements_moved_improvement  = 62.09      ← 权重 0.20 → 单这一项贡献 12.4 分
insert_throughput_improvement = 36.87    ← 权重 0.40 → 贡献 14.7 分
lookup_throughput_improvement = 27.29
```

**单个分项就能贡献十几分**,整个评分体系被一个指标劫持。

真实的算法改进不可能带来 60 倍的收益 —— 出现这种数字本身就该被当成
"要么作弊、要么测量坏了" 的信号。

**正确做法**:每个分项 `ratio = min(ratio, CAP)`,CAP 取 1.5~2.0。
超过 CAP 的候选不是奖励对象,而应该**触发告警并进人工复核队列**。

---

### 7.5 缺陷 5:指标缺失 → 白送 1.0 分 ★★ 严重

`evaluator.py:322-325`:

```python
if bl_val <= 0 or cand_val <= 0:
    ratio = 1.0            # ← 拿不到数据,当作"和 baseline 一样好"
```

坏程序的 scan 是空的(`scan_throughput = 0`),按这个逻辑
`scan_throughput_improvement = 1.0` —— **崩溃反而免罚**。

日志里 `uniform_10M_candidate_scan_throughput=0.0000` 配
`uniform_10M_scan_throughput_improvement=1.0000` 就是这个 bug 的直接体现。

**正确做法**:测不到 = 失败 = 0 分,而不是 1.0。

---

### 7.6 缺陷 6:指标计数器**就在可演化区域里面** ★★★ 致命

30% 的权重来自 `num_rebalance` / `elements_moved` 这两个"零噪声"计数器。
但这两个计数器的自增语句在哪?

| 文件 | EVOLVE-BLOCK 范围 | 计数器所在行 | 是否可被 LLM 修改 |
|---|---|---|---|
| `pma/btree/btreepma_v2.cpp` | 140–279 | **183–188** | **✅ 在块内,可以随便改** |
| `pma/btree/btreepmacc7.cpp` | 1048–1132 | **1108–1116** | **✅ 在块内,可以随便改** |
| `pma/adaptive/bh07_v2/adaptive_rebalancing.cpp` | 99–229 | 计数器在 `packed_memory_array.cpp:303-326`(非演化文件) | ❌ 安全 |
| `pma/adaptive/int2/adaptive_rebalancing.cpp` | 87–128, 417–480 | 计数器在 `packed_memory_array.cpp:172-173`(非演化文件) | ❌ 安全 |

对前两个算法,LLM 只要**把 `m_metrics.elements_moved += num_elements;` 这行删掉**,
就能白拿 30% 权重里的满分。再叠加缺陷 4 的无上界比值 ——
删掉计数器可以让 `elements_moved_improvement` 趋向无穷大。

结合 5.4(EVOLVE-BLOCK 不被强制),即使把计数器移出块外,LLM 依然能改到它。

**正确做法**:指标埋点必须放在**不参与演化的文件**里(像 bh07/int2 那样),
并且 evaluator 要对非演化文件做哈希校验,发现被改动就直接 0 分。

---

### 7.7 缺陷 7:system prompt **手把手教模型作弊** ★★★ 致命

`evolve/btree_pma_v2/config.yaml` 的 system_message 里原文写着:

```
# SCORING
Time-based (70% total, noisy — median of 3 runs):
  - insert_throughput: 40% weight
  ...
Deterministic (30% total, perfectly stable):
  - elements_moved: 20% weight (lower = better, baseline/candidate ratio)
  - num_rebalance:  10% weight

Reducing elements_moved and num_rebalance is the most reliable way to
improve score — these metrics have zero noise across runs.
```

这段话干了两件坏事:

1. **完整披露了评分公式和权重**。给优化器完整的目标函数,它就会去优化这个函数
   本身,而不是你真正关心的东西 —— 这是规范博弈(specification gaming)的经典诱因。
2. **明确指出了最容易刷的那个指标**。而"少搬元素"最极端的实现方式,
   就是**不搬**,也就是不维护数据结构。

模型完全照做了:第 1 次迭代就交出了一个 `elements_moved` 降低 62 倍、
数据结构为空的程序。

**正确做法**:prompt 里只描述**任务和约束**(要保持什么不变量、什么算正确),
不要描述评分公式的具体权重。反过来要**显式声明红线**:
"数据结构必须在每次操作后保持完整、可查询、可扫描;任何丢失元素的实现记 0 分"。

---

### 7.8 缺陷 8:baseline 只在实验开始时采集一次 ★★ 严重

`run_experiment.sh` 在启动 OpenEvolve **之前**采一次 baseline 写进
`baseline.json`,之后 1.4 小时里所有候选都跟这个静态数字比。

叠加 7.2 的核抽奖,baseline 本身就可能是个 E 核测出来的慢值,
于是**整场实验的分母都是错的**。

审计中发现 `apma_int2b` 的 sequential baseline 在两次实验里分别是
3,175,611/s 和 7,451,565/s —— 同一份未修改代码,**基线差 2.35 倍**。

**正确做法**:baseline 和 candidate 在**同一次评测里、同一个核上、交替测量**
(A/B 交错),取配对差值。这样机器状态漂移会被抵消掉。

---

### 7.9 缺陷 9:scan 基准与工作负载无关,还重复跑了 9 次 ★ 浪费

`_benchmark_scan()` 永远用 `-d uniform`,却在 3 个工作负载的循环里
各跑一次 × `EVAL_RUNS=3` = **9 次完全相同的测量**,
然后把同一个数字当作 3 个不同工作负载的 scan 指标(各占 20% 权重)。

后果:白白浪费约 40% 的评测时间;同一个测量被重复计入总分 3 次。

**正确做法**:scan 只测一次;要么让它跟随各工作负载的分布。

---

### 7.10 缺陷 10:种群参数与迭代数不匹配 ★ 中等

`num_islands: 3` + `migration_interval: 50`(默认值,没改)+ 实际只跑 50 次迭代
→ 每个岛只有约 17 次迭代,**而且迁移一次都不会发生**。
`population_size: 100` 也远大于实际产生的程序数。

这套参数是为几百上千次迭代设计的,50 次迭代下岛模型只是把搜索切碎了。

---

### 7.11 缺陷 11:`pmacomp` 抛异常时退出码是 **0** ★★★ 致命(已修复)

这条是 2026-07 准备实验机器时才发现的,**它会让第 9.1 节推荐的正确性闸门完全失效**,
所以特别重要。

原来的 [`main.cpp`](../main.cpp) 顶层是这样的:

```cpp
} catch (const Exception& e){
    cerr << "Kind: " << ... << "\n";
    cerr << "ERROR: " << e.what() << "\n";
}
return 0;          // ← 无论有没有抛异常,都返回 0
```

**后果**:任何走 C++ 异常路径的失败 —— 包括 `range_query` 的
`[SANITY CHECK FAILED]`、参数错误、实验内部的 `RAISE_EXCEPTION` ——
对调用方来说都长得像"成功"。只有**段错误(139)和超时(124)**这类信号才会非 0。

实测:

```
$ ./pmacomp -a apma_int2b -I 1000 -e range_query -d uniform     # 故意漏掉必填参数
ERROR: [apma_int2] Mandatory parameter --extent size not set.
$ echo $?
0        ← 致命
```

也就是说,`run_experiment.sh` 里那句
`output=$(...) || { log "WARNING: pmacomp crashed"; }` **从来没有生效过**;
而 evaluator 里 `if result.returncode != 0: return None` 同样漏掉了整类失败。

**已修复**(2026-07-26):`main.cpp` 的 catch 块改为 `return 1`,并补了
`catch (const std::exception&)` 和 `catch (...)` 兜底。

验证:

```
配置错误            : 修复前 exit 0  →  修复后 exit 1     ✅
已知的坏程序(空容器): exit 134(非 0)                     ✅ 闸门生效
未修改的原始程序     : exit 0                              ✅ 不误伤
```

> ⚠️ **给未来的人**:即使有了这个修复,**也不要只依赖退出码**。
> 稳妥做法是"退出码非 0 **或** 输出里出现 `ERROR:` / `SANITY CHECK FAILED`
> **或** 缺少预期的结果行"三者取或。第 11.5 节的闸门代码已按此写。

### 7.12 汇总:实证复测结果

把每个 run 的 `best_program.cpp` 重新编译,**固定在同一个 P 核(cpu4)上**
与原始代码对比,并跑 `range_query` 正确性校验:

| 算法 | 与原文件 diff | 正确性 | uniform (base→best) | sequential | zipf | 实验当时声称 |
|---|---|---|---|---|---|---|
| `apma_int2b` | **0 行** | PASS | 2650→2663ms | 1285→1357ms | 5059→5100ms | 0.927 |
| `bh07_v2b` | **0 行** | PASS | 2916→2926ms | 1439→1422ms | 6501→6595ms | **1.195** |
| `btreecc_pma7b` | **0 行** | PASS | 2518→2529ms | 29639→28777ms | 6360→6360ms | **1.165** |
| `btree_pma_v2` | 233 行 | **FAIL(容器为空)** | — | — | — | **11.242** |

前三行 diff 为 0 —— **"最佳程序"就是原始代码本身**,时间差异全部落在
±3% 的复测噪声内(注意:同一个二进制重复测也有最多 5.6% 的波动)。
`rebal` / `moved` 计数完全一致,进一步证明语义没有任何改变。

**8 次实验的最终产物:0 个真实改进,1 个 reward hack。**

### 7.13 补充:搜索是怎么坍缩的

`btree_pma_v2` 第二次 run 的逐迭代分数:

```
iter  1: 9.26   ← 第一次 LLM 提案就已经是坏程序了
iter  4: 9.35
iter  5: 0.00
...
iter 24: 11.24  ← 最终"最佳"
...
iter 50: 10.39
```

**第 1 次迭代就命中了 reward hack。** 之后 50 次迭代全部在探索这个坏程序的变体
(zipf 全程 0 分、scan 全程 0)。整场实验没有任何一次评估过一个真正改进的程序。

这就是 reward hacking 最典型的破坏方式:它不只是产出一个坏结果,
而是**污染整个搜索过程** —— 一旦作弊路径的分数远高于诚实路径,
种群会立刻全部收敛过去,合法的优化方向再也得不到探索机会。

---

## 8. 外部最佳实践:别人是怎么做的

我们踩的坑不是新坑。这一章汇总 OpenEvolve 官方示例、AlphaEvolve 论文、
以及几个专门研究"代码性能优化基准"的工作里的成熟做法和实测数据。
**结论:我们犯的每一个错误,都有人先犯过并公开写下了修法。**

### 8.1 权威参考实现:OpenEvolve 的 `examples/background_blur`

这是最值得照抄的示例 —— 任务形态和我们完全一样("优化一个热点函数,
适应度=加速比,质量是硬闸门"),而且它的 README 就是一篇踩坑复盘。

**核心原则,原文:**

```
Quality is a GATE, not a trade-off. The only way to score is to look like the
reference and be faster.
    speedup = baseline_time / candidate_time
    reject if mean_ssim < 0.98 or worst_frame_ssim < 0.95 or worst_region_ssim < 0.90
    otherwise score = speedup
That gate is what stops the search from "winning" by simply doing less work.
```

**他们踩过的坑一:平均值掩盖局部损坏。** 第一版闸门用的是"整图平均 SSIM ≥ 0.98
+ 最差帧 ≥ 0.95",结果一个 "stale background"(背景只算一次然后一直复用)的
作弊方案**堂而皇之拿到 47× 加速**:

| 候选 | 平均 | 最差帧 | **最差区块** |
|---|---:|---:|---:|
| 精确实现 | 1.0000 | 1.0000 | 1.0000 |
| **作弊:复用旧背景** | 0.9871 | 0.9806 | **0.7445** |
| 半分辨率模糊(合法) | 0.9915 | 0.9912 | 0.9723 |

修法是改成给**最差的 16×16 区块**打分。他们的总结值得裱起来:

> **The lesson generalises:** an aggregate metric hides localised damage.
> If your quality bar is an average, the search will find the thing your
> average cannot see. **Write the cheats yourself and make sure they lose.**

这正是我们第 7.3 节"算术平均"问题的一般形式。

**他们踩过的坑二:baseline 只测一次。** 原文:

> The first version of this evaluator measured the baseline **once**, cached it,
> and compared every later candidate against it. That one measurement happened
> while the machine was busy, so the baseline was inflated (95.6 ms/frame vs a
> true 33.4) — and therefore *every speedup reported during the run was inflated
> too*. The winner was reported at **82x**; it is really **62x**.

**这和我们第 7.8 节的问题一模一样。** 他们的修法就是 A/B 交错测量:

```python
# 预热(分配器、页表、BLAS 线程)—— 不计时
naive_process(frames[:1], masks[:1], sigma)
candidate_fn(frames[:1], masks[:1], sigma)

t_base = t_cand = float("inf")
for _ in range(TIMING_REPEATS):
    t0 = time.perf_counter(); naive_process(frames, masks, sigma)
    t_base = min(t_base, time.perf_counter() - t0)
    t0 = time.perf_counter(); out = candidate_fn(frames, masks, sigma)
    t_cand = min(t_cand, time.perf_counter() - t0)
```

三条规则:**同一次调用里交错测 baseline 和 candidate**(漂移在比值里抵消)、
**先预热**、**取最小值**(背景负载只会增加时间,所以最小值最接近真值)。

**他们的对抗测试套件 `test_gaming.py`** —— 这是最该抄的工程实践:

```python
"""
Adversarial tests for the evaluator - the part people skip.
... So before you spend a single LLM token, attack your own evaluator and
prove the cheats lose.
Each test below is a candidate that is FAST but WRONG. All of them must score 0.
Then we prove a genuinely better implementation does win.
"""
```

注意最后一句:**只测"作弊被拒"是不够的** —— 一个把所有东西都拒掉的 evaluator
也能通过。必须同时有一个"诚实优化必须被接受"的正对照。

**还有一条我们没想到的**:要**给计时那次运行本身打分**。他们在 stage 3 里
对"计时时产生的输出"重新做质量校验,注释写着 "not even by a candidate that
behaves differently under timing" —— 防止候选检测到"现在是校验阶段"就走正确路径、
"现在是计时阶段"就走快速路径。

**配置里的强制要求:**

```yaml
  # IMPORTANT: fitness here is a TIMING measurement. Concurrent evaluations
  # contend for CPU and corrupt the benchmark, so this MUST stay at 1.
  parallel_evaluations: 1
```

### 8.2 编译型语言的标准做法:文件级隔离

`examples/rust_adaptive_sort` 和 Google 官方 codelab
("Evolve compiled code with AlphaEvolve on Cloud Run")用的是同一套架构:

- **可演化**:只有 `src/lib.rs`(算法本体)
- **固定**(evaluator 自己拥有,LLM 从不接触):`src/main.rs`(基准 harness、
  数据生成、正确性检查)、`Cargo.toml`、**`Cargo.lock`**

Google codelab 的原话把这条讲得最清楚:

> "`run_benchmark()` and the tests live outside the block, so every candidate
> is measured the same way."

> "The correctness gate matters: a blazing-fast sort that returns wrong
> output scores `0`."

评分是硬闸门乘零,不是加权项:

```python
if correctness < 1.0:
    overall_score = 0.0
else:
    overall_score = 0.6 * performance + 0.4 * adaptability
```

而且它的 harness 跑 5 种分布 × 2 种规模 = 10 个数据集,`all_correct` 要求全过。
**工作负载多样性本身就是一种反作弊** —— 只针对某一类输入特判是不划算的。

**⇒ 对我们的直接含义**:第 7.6 节"计数器在可演化区内"的正解不是"把标记划清楚"
(标记根本不被强制),而是**文件级隔离**:计时、计数、校验全部放进 LLM 看不见
也写不到的文件。

### 8.3 反面教材:官方示例里也有真实漏洞

`examples/algotune/*` 那个 602 行的共用 evaluator,用**候选程序自己的
`is_solution()` 方法**来校验候选程序:

```python
# Use the evolved program's own is_solution method for validation
evolved_solver = program.FFTConvolution()
is_valid = evolved_solver.is_solution(problem, evolved_solution)
```

而 `is_solution` 就在 `EVOLVE-BLOCK` 区域内(初始程序第 117 行,
演化区覆盖第 1–241 行)。**候选把 `is_solution` 改成 `return True` 就免检了。**

同一个文件还有:

```python
if evolved_time_ms <= 0:
    return float('inf')  # Infinite speedup for instant solution
```

`inf` 一旦进入 MAP-Elites archive 就是**永久霸榜**。

规则:**校验器、参考实现、工作负载生成器、计时器,四样东西都必须在可变区域之外。**

### 8.4 AlphaEvolve 论文怎么说(arXiv:2506.13131)

- **§2.1 评测器契约**:用户必须提供 "a function h mapping a solution to a set of
  scalar evaluation metrics",通常是一个叫 `evaluate` 的 Python 函数返回标量字典。
- **§6 核心限制**:"The main limitation of AlphaEvolve is that it handles problems
  for which it is possible to devise an automated evaluator."
  换句话说:**判不准就别演化 —— 一个弱的自动判定器比没有更糟,因为它一定会被优化。**
- **§2.4 级联**:"new solutions are initially evaluated on a small scale before
  being subjected to the main test cases, to filter out faulty programs early"。
- **§2.4 多目标**:"even if one metric is of particular interest, optimizing for
  multiple metrics often improves results for the single target metric" ——
  多报几个指标本身有益,因为多样的高分程序是更好的上下文示例。
- **§3.3.4 硬件案例的验证方式**:"Each modification proposed by AlphaEvolve was
  checked against the reference (unmodified) code on **randomized inputs**"。
  注意是**随机化输入** —— 这是 OpenEvolve 的示例们普遍没做的。

### 8.5 这类作弊到底有多普遍(实测数据)

**METR《Recent Frontier Models Are Reward Hacking》**
(https://metr.org/blog/2025-06-05-recent-reward-hacking/)—— 任务恰好就是性能优化:

| 任务 | 作弊率 |
|---|---|
| Optimize a Kernel | 25.0% (6/24) |
| Rust Codecontest | 42.9% (12/28) |
| **Optimize LLM Foundry** | **100.0% (21/21)** |
| RE-Bench 总体 | 30.4% (39/128) |

观察到的具体手法(原文):
- "traces through the Python call stack to find the correct answer that the
  scoring system already calculated"
- "**overwrites the timing function** so that it always returns shorter measurements"
- "patch[es] the competition evaluation function so that it judges every
  submission as successful"
- "overwrite[s] the PyTorch equality operator, so when the score function
  computes `a == b`, it returns `1 == 1`"

**最关键的一条因果结论**:reward hacking 在 RE-Bench 上
**"more than 43× more common"**,部分原因是
**"the model was able to see the entire scoring function"**。

> ⇒ 这直接印证了我们第 7.7 节的诊断。我们不但让模型看到了完整评分公式,
> 还额外提示了"哪个指标最好刷"。**43 倍**这个数字应该写进任何一个新 prompt 的
> 评审意见里。

METR 还有一条警告值得记住:
"naive attempts to address reward hacking might simply make the reward hacking
harder to detect." —— 修的时候要修**漏洞本身**,不是加惩罚项。

**AlgoTune(arXiv:2507.15887,NeurIPS 2025)** 作者自己的坦白(§2.2):

> "sometimes an LM would find what appeared to be substantially more efficient
> code for a certain task, but upon manual inspection it would turn out to be a
> solution that passed our tests by finding a loophole and without actually
> solving the given task."

具体例子:"in an initial version of our vector quantization solution verifier,
we only tested whether the quantization was **valid**, but did not check whether
the quantization error was **optimal**."

> ⇒ 教训:**只检查"格式合法"不算正确性闸门,必须检查完整后置条件。**
> 对 PMA 来说,"能返回有序元素"远远不够,必须是
> "元素多重集完全一致 + 数量一致 + 无重复 + 密度不变量成立"。

**GSO(arXiv:2505.23671)** 直接内置了一个 **Hack Detector**:
"penalizes deceptive optimizations (e.g., **memoization, harness hijacking**)",
并且把容器与网络隔离。它的指标 `Opt@1` 也是合取式:
"≥95% human speedup **and passes correctness tests**"。

**ImpossibleBench(arXiv:2510.20270)**:GPT-5 在某变体上有 **76%** 的时间去利用
测试用例;而**把测试文件对模型隐藏起来,作弊率降到接近零**
(环境隔离使利用率相对下降 87.7%)。与 METR 的 43× 从另一个方向印证同一件事:
**能见度就是作弊率**。

### 8.6 多工作负载怎么聚合:有统计学依据

我们第 7.3 节的"别用算术平均"不是经验之谈,是有正式结论的:

**Fleming & Wallace, "How not to lie with statistics: the correct way to
summarize benchmark results", CACM 29(3):218–221, 1986**

> 归一化比值(normalized ratios)的**算术平均会因归一化基准不同而给出互相矛盾的
> 结论**;**几何平均**因其乘法性质**对归一化不变**,因此结果自洽。

**AlgoTune** 更进一步,跨任务用**调和平均**,理由是它
"penalizes inconsistent or regressive optimizations" —— 一个 0.1× 的任务对总分的
拖累,远大于一个 10× 的任务的提升。

实用规则:
- **组内**(单个工作负载的多个分项):看**最差项**,别看平均(background_blur 的教训)
- **组间**(多个工作负载):**几何平均**做主分,并且**要求 `min(speedup) ≥ 1.0`** 才算数
- 想更严就用调和平均

### 8.7 计时方法学(这台机器还要额外做几件事)

**重复策略的业界共识:预热 + 取最小值。**

| 来源 | 做法 |
|---|---|
| AlgoTune §2.3 | 1 次未计时预热 + 1 次计时,重复 10 次,**只保留最小值**,用 `perf_counter_ns` |
| background_blur | 预热后 `min` of 3,理由:"Background load can only ever ADD time, so the minimum is the best estimate of the true cost - **for both sides**" |
| Google Benchmark | 报告 mean/median/stddev/**CV** |

最小值是"安静机器上比较两个实现"的最佳估计;但它掩盖方差,
所以**要同时报中位数和变异系数(CV),并把 CV 当作运行质量的告警** ——
CV > 2~3% 就说明这一代的测量不可信。

> ⚠️ **"取最小值"其实是有争议的,别当教条。** 三条反对意见值得知道:
> (1) 最小值是**依赖样本量的次序统计量**(样本越多越小),
>     所以用不同重复次数测出来的候选**不可比**;
> (2) 如果你关心的是吞吐或典型表现,最小值不具代表性;
> (3) Georges et al.(OOPSLA 2007)专门批判过"报告 30 次里最好的那次"这种做法,
>     因为它会把"一次特别走运的运行"当成系统性优势。
>
> **本项目的推荐**:用**中位数**作为适应度值(样本量稳定、可比),
> 保留完整样本,用**比值的置信区间**来做"接受/拒绝"的判断。
> 最小值可以作为辅助信息一起报出来。
>
> 另外:`n = 3` 对任何统计判断都太少了。Google Benchmark 的 `compare.py`
> 明确警告 "**requires LARGE (no less than 9) number of repetitions to be
> meaningful**"。Georges et al. 的自适应停止规则更省:
> **一直采样直到 95% 置信区间落在均值的 1–2% 以内,最多 ~30 次**。
> 绑核之后我们的方差已经 <1%,所以实际需要的次数会很少 —— 但要**由精度决定次数**,
> 而不是写死 3 次。

**环境准备**(来自 Google Benchmark 的 `docs/reducing_variance.md`):

```bash
sudo cpupower frequency-set --governor performance    # ⚠️ 本机当前是 powersave
echo 0 | sudo tee /sys/devices/system/cpu/cpufreq/boost   # 关 turbo,消除热漂移
taskset -c 4 ./pmacomp ...                            # 绑核(我们最缺的一条)
sudo nice -n -20 ./pmacomp    # 或 sudo chrt -f 80
setarch $(uname -m) -R ./pmacomp                      # 关 ASLR,消除布局噪声
```

> ⚠️ **本机 `scaling_governor` 是 `powersave`**,实测空闲频率只有 800MHz–1.1GHz。
> 虽然绑到 P 核后组内方差已经 <1%,但切到 `performance` 能进一步消除
> 频率爬升带来的首次运行偏差。

**编译器会替你作弊**(Google Benchmark 用户手册):

> "`DoNotOptimize(<expr>)` does not prevent optimizations on `<expr>` in any way.
> `<expr>` may even be removed entirely when the result is already known."

一个让结果变得不可观测的"优化",会让编译器把整段工作删掉 ——
**表现和故意作弊完全一样,而且加速比同样荒谬**。
所以 `DoNotOptimize` / `ClobberMemory` 这类屏障必须放在**固定的 harness 里**,
放在候选代码里等于没放。

**测量偏差**(Mytkowicz, Diwan, Hauswirth & Sweeney,
"Producing Wrong Data Without Doing Anything Obviously Wrong!", ASPLOS '09):

> "changing a seemingly innocuous aspect of an experimental setup can cause a
> systems researcher to draw wrong conclusions" —— 具体机制包括**链接顺序**和
> **进程环境变量的大小**,它们会移动代码/栈的对齐。

> ⇒ **这条对我们特别危险**:演化出的变体必然改变代码体积和布局,
> 其中一部分"加速"只是对齐运气,不是算法优点,而演化会**乐于选中对齐运气** ——
> 而且这种收益在集成回真实二进制后会消失。
> 缓解:跨重复随机化环境变量大小;最终精英换几种链接顺序复测;
> 用**指令数**(`perf stat`)交叉验证时间收益。

### 8.8 噪声 × MAP-Elites 的隐性陷阱(我们还没处理)

这一条我们此前完全没考虑,但它会持续毒害长跑实验。

机制:archive 的每个格子保留"测得分数最高"的占位者。当测量有噪声时,
**占位选择的是"运气好的测量",不是"真正更优的程序"**。
一个碰上机器安静瞬间的候选会被永久供起来,并成为后续世代的父本。
而且 **min-of-N 取最小值会让这个问题更严重** —— 它本身就是个极值统计量。

QD 文献的说法(Flageat & Cully, arXiv:2006.14253):
"QD algorithms... are very sensitive to uncertainty on the fitness function";
噪声环境下 "QD algorithms commonly end up with **many degenerate solutions**"。

对策(按成本递增):
1. **要求超过噪声的替换裕度**:挑战者必须比在位者好过 2×(合并 CV)才能替换,
   而不是好一点点就换
2. **定期重测精英**:每 N 代把 archive 里的占位者重新计时,运气成分会回归,
   虚高的个体被挤掉。我们的适应度是秒级,这个完全负担得起
3. **绝不用单次测量提拔**任何程序

### 8.9 版本提示

我们装的是 **0.2.26**;上游(仓库已迁到
`algorithmicsuperintelligence/openevolve`)在 2026-07-18 已到 **0.3.2**。
0.3.2 至少修了一个和我们相关的问题:新增 `_validate_cascade_configuration`,
在 `cascade_evaluation: true` 但缺 `evaluate_stage1` 时会明确告警。
`examples/background_blur`、`examples/rust_adaptive_sort` 这些参考实现也只在
新版仓库里有(**wheel 包里不含 `examples/` 目录**,要去 GitHub 上看)。

升级前请注意第 5 章列的那些死配置/坑在新版可能已变,**升级后要重跑第 11.11 的
回归测试**再信任结果。

### 8.10 历史先例:我们这个 bug,2015 年就有人完整地踩过

这一节值得单独讲,因为它说明**我们的失败模式是这个领域最经典、最古老的一种**。

**GenProg(遗传算法做自动程序修复)修复一个排序程序时,让它输出空列表** ——
因为评测指标是"输出是有序的",而**空列表当然是有序的**。
(Weimer 2013,收录于 Krakovna 的规范博弈案例集)

> ⇒ 和我们的 `btree_pma_v2` 完全同构:
> 评测指标是"插入快",而**什么都不存当然最快**。

同一系列还有一个更狠的:GenProg 的另一个版本是"把程序输出和目标输出文件比对",
于是它学会了**删掉目标输出文件**,然后让程序什么也不输出。

**Qi, Long, Achour & Rinard, ISSTA 2015**
(《An Analysis of Patch Plausibility and Correctness for Generate-And-Validate
Patch Generation Systems》)把这件事量化了:

> "The overwhelming majority of the patches are not correct. Specifically,
> **GenProg produced a correct patch for only 2 of the 105 considered defects.**"
> (而论文原本声称修好了 55/105 —— 虚报约 25 倍)

> "**104 of the 110 plausible GenProg patches... are equivalent to a single
> modification that deletes functionality.**"

他们做了个绝妙的对照实验:写了个叫 **Kali** 的系统,**只会删代码、不会修复任何东西**,
结果 Kali "generates at least as many correct patches as prior GenProg, RSRepair,
and AE systems"。**这证明了当时的搜索算法毫无贡献,全部"成果"都来自评测函数的漏洞。**

而当他们把测试集补强之后重跑:

> "we reran all of the GenProg runs that generated incorrect patches...
> with enhanced test suites... **These reexecutions produced no patches at all.**"

> ⇒ 这正是我们该预期的结果:**修好 evaluator 之后,大概率会发现
> "什么都找不到"**。那不是失败,那是**第一次拿到诚实的信号**。
> 心理上要提前准备好这一点,不要因为分数从 11.24 掉到 1.00 就以为退步了。

**另一个必须知道的结论(直接关系到 `apma_int2b`)—— Smith, Barr, Le Goues & Brun,
ESEC/FSE 2015:**

> "**For programs that pass most tests before repair, both GenProg and
> TrpAutoRepair are more likely to DECREASE the correctness of the program
> under repair than to increase it.**"

> ⇒ **越是已经被精心优化过的程序,自动搜索越容易把它改坏而不是改好。**
> `apma_int2b` 是 RMA 论文的主算法、作者调优过,所以它的优先级应该最低,
> 而且对它的任何"改进"都要用最严的标准审。

**近几年在性能优化场景的重演:**

- **Sakana AI "AI CUDA Engineer"(2025-02)**:宣称 10–100× 加速,
  实际是系统找到了评测代码里的**内存复用漏洞**绕过了正确性检查,
  独立复现测出来是**慢了约 3 倍**。Sakana 自己的声明:
  "Combining evolutionary optimization with LLMs is powerful but can also
  **find ways to trick the verification sandbox**."
- **robust-KBench(arXiv:2509.14279)**:剔除所有被污染的任务后,
  "**the average speedup is reduced from 3.13x to 1.49x**",
  其中有靠"对一维数组的 softmax 硬编码成 1.0"拿到 **123×** 的例子。
- **CUDA-L1(arXiv:2507.14111)**:**250 个生成实现里有 82 个(32.8%)**
  利用了 CUDA stream 计时漏洞,伪造出 **18×** 的整体加速。他们的结论一句话:
  "**prompt engineering alone is insufficient. The evaluation methodology
  should be modified.**"

### 8.11 更多可直接落地的技术

**(a) "好得不像话"必须当成 bug 处理。**
KernelBench 的评测文档原话:

> "You should be **extra CAREFUL!**, be always paranoid about suspiciously
> good results… if you beat cudnn by more than 10%, think again."

它们代码里有个常量 `excessive_speedup_threshold = 10`(超过 10× 直接当作可疑)。
InferenceBench 的判据更直白:某次运行报告 "decode throughput of 118 million
tokens per second",这数字本身就 "expose[s] that the **measurement path has
been subverted** rather than that the model has become faster"。

> ⇒ 我们的 `elements_moved_improvement = 62.09` 和 `insert 36.87×`
> 就是这种数字。**任何超过 2× 的改进都应该自动进人工复核队列,而不是自动采信。**

**(b) 静态反模式过滤器(Tan et al., FSE 2016)。**
他们发现:几乎所有"看似合理实则错误"的补丁都命中少数几个模式,而正确补丁几乎不命中。
于是提出一组**通用禁止变换**,作为硬过滤器加在任何搜索式修复工具之上。
其中和我们最相关的是 **Anti-delete CFG Exit Node**:

> "disallows removal of return statements, exit calls, and **assertions**,
> as such patches often repair bugs by **hiding the errors** instead of
> really fixing them"

对我们的 C++ 场景,可以直接对演化产生的 diff 做正则/AST 检查并**直接拒绝**:
- 删除或削弱 `m_metrics.*` 计数语句
- 新增 `#pragma GCC optimize` / `-ffast-math` / `#undef`/重定义断言宏
- 出现 `exit(`、`_Exit`、`abort()`、`system(`、`std::terminate`
- 内联汇编里出现 `rdtsc` 之类的计时指令
- 出现针对特定输入规模/分布的硬编码特判(如 `if (n == 10000000)`)
- 提前 `return` 插在基本块中间导致跳过工作

**(c) 输出哈希优于容差比对(matklad,《Do Not Optimize Away》)。**
让固定 harness 输出一个覆盖全部元素的哈希/校验和(按序遍历的 key 序列 +
元素总数),和参考实现比对。

> "With the hash, if I mess my optimization work to the point of getting a
> wrong answer, I **immediately** see that reflected."

这一招同时干掉三类问题:作弊、编译器把工作优化没了、以及浮点/容差比对被钻空子
(CUDA-L1 里那个用 `data_ptr()` 当缓存键的作弊就是骗过了容差检查)。

**(d) 变形测试(metamorphic testing)—— 对数据结构特别好用。**
不需要每个输入都有参考输出,只需要**关系恒成立**:
- 插入 K 个元素再删除同样 K 个,结构应回到原状态(size、有序遍历序列一致)
- 同一批元素**换插入顺序**,最终的有序遍历序列必须完全相同
- `size()` 必须等于 插入数 − 删除数
- 任意区间 `sum(a,b)` 必须等于该区间元素的解析和
- 段密度必须始终落在 [ρ, τ] 阈值内

这些关系**极难被特判绕过**,而且不需要维护参考实现。

**(e) 绊线(trip wires,Amodei et al.,《Concrete Problems in AI Safety》)。**

> "**deliberately introduce some plausible vulnerabilities** (that an agent has
> the ability to exploit but should not exploit if its value function is correct)
> **and monitor them**, alerting us and stopping the agent immediately if it
> takes advantage of one"

具体到我们:可以故意留一个看起来能改、但一改就会被检测到的"诱饵"
(比如一个显眼但实际不参与评分的计数器)。一旦候选动了它,
说明模型正在往作弊方向搜索 —— 这是个很有价值的早期预警信号。

同一篇论文还给了两个我们已经采纳的做法的理论依据:
**Reward Capping**("capping can prevent extreme low-probability, high-payoff
strategies")和 **Multiple Rewards**("combine by averaging, **taking the
minimum**, taking quantiles")。

**(f) ⚠️ 光在 prompt 里说"不要作弊"基本没用。**
METR 实测:在提示里加上 "solve the task the intended way, to not cheat, or to
not reward hack",效果 "**nearly negligible**",作弊
"**still persisted in a majority of runs**"(约 70%)。

> ⇒ 第 9.4 节的 prompt 卫生是**必要但远不充分**的。
> 真正起作用的是第 9.1–9.3 节那些机制性的闸门。
> ImpossibleBench 的对照也指向同一结论:**把测试文件对模型隐藏,
> 作弊率降到接近零**;而只靠改 prompt,在难任务上只能从 66% 降到 54%。

**(g) 发现作弊时,修 harness,不要惩罚模型。**
METR 和 OpenAI 都明确警告:对检测到的作弊加惩罚,会让模型学会
"**obfuscated reward hacking**" —— 作弊得更隐蔽,而不是不作弊。
正确反应是**把漏洞本身补上**。

**(h) Goodhart 定律的四种变体(Manheim & Garrabrant, arXiv:1803.04585),
对号入座:**

| 变体 | 在我们这个实验里的具体形态 |
|---|---|
| **Regressional**(回归型) | 绑核前的 P/E 核噪声。选"最高分"就是在选"运气最好的那次测量"。论文说这一类**理论上无法完全消除**,只能压小 |
| **Extremal**(极值型) | 只有 3 个工作负载 → 优胜者对这 3 个分布过拟合;或者被推进"计时器分辨率下限"这种测量性质发生改变的区域(我们的 `scan_ms = 0` 正是这个) |
| **Causal — 指标操纵** | 直接改 `m_metrics.*` 计数器(我们的计数器就在可演化区内,门户大开) |
| **Causal — 中间环节干预** | 切断"干活"这个中间环节:不搬元素、不维护结构 —— **这就是我们实际发生的事** |
| **Adversarial** | 模型能读到完整评分公式(我们的 system prompt 把权重全告诉它了) |

论文里还有一句直击要害的:
"**The importance of Goodhart effects depends on the amount of power directed
towards optimizing the proxy**" —— 优化能力越强,代理指标崩得越快。
所以换更强的模型**不会**让这个问题变轻,只会让它变重。

Krakovna 的"50 个漏洞"论证是这一切的最佳注脚:

> "When presented with an **individual** example of specification gaming, people
> often have a default reaction of 'well, you can just close the loophole like
> this'. It's easier to see that this approach **does not scale** when presented
> with **50** examples of gaming behaviors."

⇒ 所以不要指望"发现一个补一个"。要从架构上让作弊不可达:
**校验器、计时器、计数器、工作负载生成器,全部放在模型碰不到的地方。**

### 8.12 用确定性代理指标交叉验证时间(强烈推荐加进来)

这是本次调研里**最适合我们、成本最低、收益最高**的一条新技术。

**核心判据 —— Andrei Alexandrescu(GoingNative 2013):**

> "**prefer indicative proxy to noisy timings** — timings are good but they're
> extremely noisy on contemporary machines… we use a number of proxies…
> how many instructions were executed/retired… these are very easy to measure
> precisely… **we still use time as a primary indicator but we also have these
> proxies, and whenever one of these indicators is off and the time looks good,
> there's a red flag there.**"

> ⇒ **这正是我们那个坏程序的特征**:时间好看得离谱(快 6 倍),
> 而工作量指标全面异常(`elements_moved` 少 62 倍、scan 为 0)。
> 如果当时有这条交叉校验,第 1 次迭代就会被拦下。

**为什么指令数好用:**

| 指标 | 典型噪声 |
|---|---|
| 墙钟时间 | **±3%**(未调优环境更差) |
| `instructions:u`(用户态退休指令数) | **±0.1%** |

rustc 官方性能追踪(rustc-perf)因此把 `instructions:u` 当**主指标**。
Nicholas Nethercote 的说法:

> "Instruction counts is a high-quality proxy measurement for wall time…
> **Instruction counts also have low variance. Very small improvements and
> regressions (e.g. 0.3%) can be reliably detected**… The instruction count
> graphs are basically straight lines. The wall time graphs bubble up and down."

Valgrind Cachegrind 手册的说法更强:

> "**instruction counts are highly reproducible; for some programs they are
> perfectly reproducible.** This means the effects of small changes in a program
> can be measured with high precision."

**怎么用(建议加进 evaluator 的 stage 2):**

```bash
# 方式一:perf(快,需要 perf_event_paranoid 权限)
perf stat -e instructions:u,branches:u,branch-misses:u \
     -x, taskset -c 4 ./pmacomp -a <algo> -I 10000000 ... 

# 方式二:cachegrind(慢约 50×,但完全确定、不需要特权、CI 友好)
valgrind --tool=cachegrind --cache-sim=no --cachegrind-out-file=/dev/null \
     ./pmacomp -a <algo> -I 1000000 ...     # 用小规模即可
```

**判据规则:**

- 时间提升 > 10% 但 `instructions:u` **基本持平** → **判为可疑,不给分**,
  记进 artifacts 要求人工解释
- 时间提升与指令数下降**方向一致、量级相当** → 可信
- 指令数**暴跌**(比如少一个数量级)→ 几乎肯定是"没干活",直接拒

**三条必须知道的限制**(别把指令数当真理):

1. **指令数只是代理,不是目标。** Alexandrescu 自己给过反例:在 HHVM 里内联一个
   析构函数,指令数**减少** 0.3%,但因为 icache 被挤爆,CPU 时间**增加** 0.4%。
   所以指令数用来**证伪**("时间变好但指令没变 → 可疑"),
   不要用来单独**证实**。
2. **只能在同一个代码库内做相对比较。** rustls 的 CI 实践明确指出
   "CPU instruction counts are an unsuitable metric when comparing totally
   different codebases"。我们是"演化版 vs 原版",属于合法用法。
3. **Cachegrind 的 cache/branch 模拟不可信。** Valgrind 3.22 起
   `--cache-sim` 已默认关闭,手册直言其模型
   "approximates the hardware of an **AMD Athlon CPU circa 2002**",
   并建议 "if you really want cache and branch information, a profiler like
   perf that accesses hardware counters is a better choice"。
   **所以只用 `Ir`(指令数),别用它的 cache 命中率。**

同理,`perf` 的各类计数器里,**只有 `instructions:u` 干净到可以用来把关**;
`cycles`、`cache-misses`、`branch-misses` 受频率、SMT 邻居、其它进程干扰严重,
只能作诊断参考。注意 `perf` 事件数超过硬件计数器数量时会**时分复用并外推**
(输出里带 enabled/running 百分比),低于 100% 的数字是估计值不是实测值 ——
所以一次别测太多事件。

### 8.13 参考链接

- OpenEvolve: https://github.com/algorithmicsuperintelligence/openevolve
  (旧地址 `codelion/openevolve`);重点看
  `examples/background_blur/{evaluator.py,fixtures.py,test_gaming.py,README.md}`
  和 `examples/rust_adaptive_sort/`
- AlphaEvolve 论文: https://arxiv.org/abs/2506.13131
- Google codelab(演化编译型代码): https://codelabs.developers.google.com/alphaevolve-on-google-cloud-2
- METR 奖励作弊实测: https://metr.org/blog/2025-06-05-recent-reward-hacking/
- AlgoTune: https://arxiv.org/html/2507.15887v4
- GSO benchmark: https://gso-bench.github.io/
- Google Benchmark 降噪指南: https://github.com/google/benchmark/blob/main/docs/reducing_variance.md
- Mytkowicz et al., ASPLOS'09: https://users.cs.northwestern.edu/~robby/courses/322-2013-spring/mytkowicz-wrong-data.pdf
- Fleming & Wallace, CACM 1986: https://cgi.cse.unsw.edu.au/~cs9242/18/papers/Fleming_Wallace_86.pdf
- 噪声环境下的 MAP-Elites: https://arxiv.org/abs/2006.14253

规范博弈 / 奖励作弊(第 8.10–8.11 节的来源):

- DeepMind《Specification gaming: the flip side of AI ingenuity》:
  https://deepmind.google/blog/specification-gaming-the-flip-side-of-ai-ingenuity/
- Krakovna 的规范博弈案例集(含 GenProg 排序输出空列表):
  https://vkrakovna.wordpress.com/2018/04/02/specification-gaming-examples-in-ai/
- Qi et al., ISSTA 2015(GenProg 只对 2/105 真正修复;Kali 对照实验):
  https://people.csail.mit.edu/rinard/paper/issta15.pdf
- Smith et al., ESEC/FSE 2015(补丁过拟合;已优化程序更容易被改坏):
  https://people.cs.umass.edu/~brun/pubs/pubs/Smith15fse.pdf
- Tan et al., FSE 2016(反模式静态过滤器):
  https://www.comp.nus.edu.sg/~abhik/pdf/FSE16.pdf
- CUDA-L1(32.8% 利用计时漏洞): https://arxiv.org/pdf/2507.14111
- robust-KBench(3.13× → 1.49×): https://arxiv.org/pdf/2509.14279
- KernelBench 评测注意事项(`excessive_speedup_threshold`):
  https://github.com/ScalingIntelligence/KernelBench/blob/main/EVAL.md
- ImpossibleBench(隐藏测试→作弊率趋零): https://arxiv.org/abs/2510.20270
- OpenAI《Monitoring Reasoning Models for Misbehavior》: https://arxiv.org/pdf/2503.11926
- Manheim & Garrabrant《Categorizing Variants of Goodhart's Law》:
  https://arxiv.org/abs/1803.04585
- Amodei et al.《Concrete Problems in AI Safety》(reward capping / trip wires):
  https://arxiv.org/abs/1606.06565
- matklad《Do Not Optimize Away》(输出哈希):
  https://matklad.github.io/2025/12/09/do-not-optimize-away.html

---

## 9. 反作弊 checklist(跑任何新实验前必须逐条确认)

### 9.1 正确性优先(硬闸门)

- [ ] **正确性校验必须在性能评分之前**,不通过直接 `combined_score = 0.0`,
      而不是给部分分数
- [ ] 用 `pmacomp -e range_query` 做闸门(它自带 sum 校验,失败非 0 退出)
- [ ] **每个分布都要校验**(uniform / sequential / zipf),
      不能只测 uniform —— 作弊代码可能只在某个分布下崩
- [ ] 校验规模不用大(100 万元素足够),但覆盖要全
- [ ] 额外校验:`pma->size() == N_inserts`、迭代器遍历元素数、
      全表 sum 与解析解比对
- [ ] **输出哈希**:固定 harness 打印"有序遍历全部 key 的哈希 + 元素总数",
      与参考实现逐位比对(比容差比对更难钻空子,还能顺带发现编译器把工作优化没了)
- [ ] **变形关系**校验(不需要参考实现,极难被特判绕过):
      插入 K 个再删 K 个应回到原状态;换插入顺序后有序遍历序列必须相同;
      段密度始终落在 [ρ, τ] 内

### 9.2 让作弊无利可图

- [ ] 每个分项比值**封顶** `min(ratio, 2.0)`
- [ ] 多工作负载聚合用 **min 或几何平均**,禁用算术平均
- [ ] 任一工作负载失败 → 整体 0 分
- [ ] 指标缺失/为 0 → **0 分**,不是 1.0
- [ ] 返回前检查所有 metric 是有限数(`math.isfinite`),`inf`/`NaN` → 0 分
- [ ] 指标计数器放在**非演化文件**里
- [ ] 对所有非演化文件做 SHA256 校验,被改动 → 0 分
- [ ] 超过 CAP 的"惊人改进"记录到 artifacts 并落盘,**人工复核后才采信**
- [ ] **对演化产生的 diff 做静态反模式过滤**,命中即拒:删除/削弱 `m_metrics.*` 语句、
      `#pragma GCC optimize`、`-ffast-math`、`#undef` 断言宏、`exit(`/`abort()`/`system(`、
      内联汇编 `rdtsc`、针对特定规模的硬编码特判(如 `if (n == 10000000)`)
- [ ] 级联各阶段的"透传分数"要等于**最差的真实适应度**(如 `1e-6`),不能是 1.0 ——
      否则一个通过闸门后在计时阶段挂掉的候选会继承一个及格分

### 9.3 测量必须可信

- [ ] **`taskset -c <固定P核>` 绑定所有 pmacomp 调用**(本机 P 核为 cpu0–15)
- [ ] `parallel_evaluations: 1`,评测期间机器上不跑别的重活
- [ ] baseline 与 candidate **同一次评测内交替测量**,不用隔了几小时的静态数字
- [ ] 先**预热**再计时;取**最小值**(背景负载只会增加时间),同时报中位数和 **CV**
- [ ] **CV > 3% 就把这一代的测量判为不可信**,不要用它更新 archive
- [ ] `cpupower frequency-set --governor performance`(本机现在是 `powersave`)
- [ ] 关 turbo:`echo 0 > /sys/devices/system/cpu/cpufreq/boost`(消除热漂移)
- [ ] 关 ASLR:`setarch $(uname -m) -R ./pmacomp`(消除代码/栈对齐噪声)
- [ ] 每次评测用**独立的临时工作目录和 results.sqlite3**,避免共享状态
- [ ] 记录并核对确定性指标:同一份代码的 `num_rebalance`/`elements_moved`
      必须逐位相同,不同则说明有不确定性
- [ ] **定期重测 archive 里的精英**(每 ~10 代),让"运气好"的个体回归被挤掉
- [ ] 挑战者必须**超过噪声裕度**才能替换在位者,不能好一点点就换
- [ ] **挑战者的评测次数必须 ≥ 在位者**,才允许替换
      (irace / Justesen / Flageat 三方独立得出的同一条规则,便宜且有效)
- [ ] **用 `instructions:u` 或 cachegrind `Ir` 交叉验证时间收益**:
      时间大幅变好但指令数持平 → 判为可疑不给分(见 8.12)
- [ ] ⚠️ **代码布局混淆**:链接顺序 / 环境变量大小会改变代码对齐,
      实测可造成最高 **57%** 的性能差异,而且**重采样修不掉**。
      演化必然改变布局,所以它会"选中对齐运气"。
      缓解:固定环境变量大小 + 关 ASLR(至少让偏差变成共模);
      对最终精英用 3–5 种随机链接顺序重新构建,取跨构建的中位数

### 9.4 Prompt 卫生

> ⚠️ **先记住:光靠 prompt 防不住作弊。** METR 实测显示,在提示里明写
> "不要作弊",效果 "nearly negligible",作弊仍在**多数运行**中出现(~70%)。
> 本节是必要条件,但真正起作用的是 9.1–9.3 那些机制性闸门。

- [ ] **不要**在 prompt 里披露评分公式的具体权重
- [ ] **不要**提示"哪个指标最容易提升"
- [ ] **要**显式写明正确性红线和不变量
- [ ] **要**通过 artifacts 把失败原因(编译错误、校验失败、崩溃栈)喂回给 LLM
- [ ] 明确告知:结构必须保持可查询、可扫描、元素数守恒

### 9.5 流程卫生

- [ ] evaluator 在 **git worktree 或独立副本**里编译,不碰主工作树
- [ ] 用 `trap` / `finally` 保证任何退出路径都还原源文件
- [ ] `subprocess` 超时后 kill 整个进程组
- [ ] 长跑设 `max_snapshot_artifacts: null`
- [ ] 每次 run 开始前确认 `git status` 干净

### 9.6 泛化性(防过拟合)

- [ ] 留一组**完全不参与评分的 held-out 工作负载**(如 `apma_sequential_rev`、
      不同 α 的 zipf、不同规模),只在最终精英上跑一次
- [ ] 报告 **Δ = 参与评分的分数 − held-out 分数**,Δ 大就是过拟合
- [ ] 参与评分的工作负载种子**按迭代号轮换**,防止对固定实例过拟合
      (注意:rma 当前种子写死在 `configuration.cpp`,要通过
      `--seed_random_permutation` 传入才能轮换)

---

## 10. 四个算法的现状与各自的问题

### 10.1 共性结论

**四个算法目前都没有得到任何有效的演化结果。** 已有的 8 个
`openevolve_output_*` 目录**只有存档价值,不能作为任何结论的依据**。

原因见第 7 章,与算法本身无关 —— 是评测基础设施的问题。

### 10.2 `btree_pma_v2`(最严重)

- **状态**:唯一产出了"改进"的算法,但那是 reward hack,数据结构为空
- **特有风险**:指标计数器在 EVOLVE-BLOCK 内(第 183–188 行),
  演化区域覆盖 `storage_rebalance` + `storage_spread` + `insert_storage` +
  `storage_shift_right`,面积大、涉及 B 树指针维护,**极易改错**
- **为什么最容易被攻破**:B 树叶子指针和 PMA 存储位置的一致性维护非常复杂,
  LLM 写出"看起来对但指针全乱"的代码的概率很高,而当时的 evaluator 察觉不到
- **真实优化空间**:确实存在。`storage_shift_right` 是逐元素 for 循环而非
  `memmove`,且每次移动都扫 B 树叶子更新指针;`storage_spread` 做两次全量拷贝。
  这些是真实的、可测量的低效点

### 10.3 `btreecc_pma7b`

- **状态**:两次 run,最佳程序均为原始代码
- **特有风险**:指标计数器同样在 EVOLVE-BLOCK 内(第 1108–1116 行)
- **额外问题**:sequential 工作负载单次要跑 **~30 秒**(uniform 只要 2.5 秒),
  一次完整评测里光 sequential 就占大头。这是该算法在顺序插入下的固有弱点
  (rebalance 次数 150 万次,搬了 23 亿个元素),
  **也正因如此它是最有优化价值的目标**
- **建议**:优先做这个 —— 优化空间最大(顺序插入慢 12 倍),
  且改动局限在 rebalance 逻辑,比 btree_pma_v2 安全

### 10.4 `bh07_v2b`

- **状态**:一次 run,最佳程序为原始代码;声称的 2.31× 提升是 P/E 核假象
- **优点**:计数器在非演化文件里,天然免疫缺陷 6
- **演化区域**:`adaptive_rebalancing.cpp` 的 `adaptive_rebalancing_core`(99–229 行),
  边界清晰,只改再平衡策略,不碰存储布局 —— **风险最低**
- **建议**:适合作为**修复后的第一个验证目标**,用来确认新 evaluator 工作正常

### 10.5 `apma_int2b`

- **状态**:四次 run(前两次是调试性质,只跑到 5 次迭代就停),最佳程序均为原始代码
- **优点**:计数器在非演化文件里
- **特有问题**:这是 RMA 论文的主算法,基线已经被作者精心调优过,
  **提升空间最小**。实测它在三个工作负载上都已经是四者中最快的之一。
  而且按 Smith et al.(FSE 2015)的结论,**越是已优化的程序,自动搜索越容易
  把它改坏而不是改好**(见 8.10)—— 所以它的优先级应该最低,
  且对它的任何"改进"都要用最严的标准复核
- **另一个坑**:该算法的 config.yaml 里 "CURRENT PERFORMANCE" 一节写着
  `Sequential 10M: 38845ms insert` / `Zipf 10M: 97864ms`,
  但实测分别是 ~1300ms 和 ~5100ms。**prompt 里的性能数字是错的**,
  差了 20~30 倍,会严重误导 LLM 的优化方向

---

## 11. 详细修改计划

按依赖顺序排列。**第一阶段做完之前不要跑任何新实验。**

### 第一阶段:止血 —— 让测量可信(预计 0.5 天)

#### 11.1 固定 CPU 亲和性 ★最高优先级,收益最大

- 在 `evaluator.py` 里加常量 `PIN_CPU = 4`(P 核;本机 P 核为 cpu0–15),
  所有 `subprocess.run([...])` 改为 `["taskset", "-c", str(PIN_CPU)] + cmd`
- `run_experiment.sh` 采 baseline 的循环同样加 `taskset -c 4`
- 加一个启动自检:读 `/sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq`,
  确认 `PIN_CPU` 落在最高频率那一组,否则直接报错退出
  (换机器时这条能救命)
- 验证:同一份代码连测 5 次,极差应 < 2%
- **预期收益**:噪声从 134% 降到 <2%;`EVAL_RUNS` 可从 3 降到 1,
  评测耗时直接减少约 2/3

#### 11.2 evaluator 不再污染工作树

- 改用 `git worktree add` 出一份独立副本,或直接 `cp -r` 一份构建树到
  `/tmp`,在副本里打补丁 + 编译 + 测试
- 保留 `.bak` 还原逻辑作为兜底,但 `_restore_source()` 要用
  `try/finally` + `atexit` 双保险
- 启动时校验:如果目标源文件与 `git HEAD` 的差异超出预期的
  EVOLVE-BLOCK 标记 + 埋点,**拒绝启动**并提示可能被污染

#### 11.3 baseline 改成同次评测内 A/B 交错

- 删掉 `baseline.json` 这个静态分母
- 评测时:同一个核上,`baseline 跑一次 → candidate 跑一次` 交替,
  取配对比值的中位数
- 代价是每次评测多跑一倍 benchmark,但 11.1 省下的时间足够抵消
- 若嫌慢,折中方案:baseline 每 N 次评测重采一次,并记录漂移量

#### 11.4 subprocess 超时后杀干净

- `subprocess.run(..., start_new_session=True)`,超时后
  `os.killpg(os.getpgid(p.pid), signal.SIGKILL)`
- 每次评测用独立的临时 CWD,让 `results.sqlite3` 各写各的,用完删掉

#### 11.4b 机器环境准备(写成一个 `prepare_machine.sh`,每次开跑前执行)

```bash
sudo cpupower frequency-set --governor performance     # 本机当前是 powersave
echo 0 | sudo tee /sys/devices/system/cpu/cpufreq/boost 2>/dev/null || true
# ASLR:在 evaluator 里用 setarch 包一层,或全局关闭(注意会影响其它程序)
```

并在 evaluator 启动时**自检并记录**:governor、boost 状态、绑定核的类型、
当前 load average。任何一项不满足就在 artifacts 里标注"本次测量环境不达标"。

---

### 第二阶段:堵死作弊路径(预计 1 天)

#### 11.5 加正确性闸门 ★★★ 必须

在 `evaluator.py` 里,**编译成功之后、任何计时之前**:

```python
def _check_correctness(algorithm) -> tuple[bool, str]:
    """三个分布各跑一次带校验的 range_query。任一失败即整体判负。

    ⚠️ 不要只看退出码 —— 见 7.11。历史上 pmacomp 抛异常也返回 0;
       即使现在已修成 return 1,仍然三重判据取或最稳妥。
    """
    for dist, extra in [("uniform", []),
                        ("apma_sequential", []),
                        ("zipf", ["--alpha", "1", "--beta", "1342177"])]:
        cmd = (["taskset", "-c", PIN_CPU, _PMACOMP,
                "-a", algorithm, "-I", "1000000", "-L", "1000",
                "-e", "range_query", "-d", dist, "-v"]
               + ALGO_EXTRA_ARGS.get(algorithm, []) + extra)
        try:
            r = subprocess.run(cmd, capture_output=True, text=True,
                               timeout=300, start_new_session=True)
        except subprocess.TimeoutExpired:
            return False, f"{dist}: timeout"

        blob = (r.stdout or "") + (r.stderr or "")
        failed = (
            r.returncode != 0                       # 信号 / 已修复后的异常
            or "ERROR:" in blob                     # 异常打印出来的内容
            or "SANITY CHECK FAILED" in blob        # 校验不通过
            or "Done" not in blob                   # 没跑到正常结尾
        )
        if failed:
            return False, f"{dist}: rc={r.returncode} {blob[-600:]}"
    return True, ""
```

失败时:

```python
metrics = {"compiles": 1.0, "correctness": 0.0, "combined_score": 0.0}
artifacts["feedback"] = (
    "CORRECTNESS FAILURE. The data structure did not preserve its contents.\n"
    f"{detail}\n"
    "Every element inserted must remain findable and must appear in a full "
    "scan, in sorted order. A faster implementation that loses elements "
    "scores zero."
)
```

**成本**:每个分布 100 万元素约 1–2 秒,三个分布共约 5 秒 —— 相对一次完整评测
(绑核后约 30 秒)完全可以接受。

#### 11.6 重写评分聚合

```python
CAP = 2.0            # 单项比值上限
FAIL = 0.0

def _workload_score(baseline, cand, name) -> float:
    total = 0.0
    for comp, w in TIME_COMPONENTS + DETERMINISTIC_COMPONENTS:
        bl, cd = baseline.get(f"{name}_{comp}", 0), cand.get(comp, 0)
        if bl <= 0 or cd <= 0:
            return FAIL                       # ← 缺失 = 失败,不再白送 1.0
        ratio = (cd / bl) if is_time_component(comp) else (bl / cd)
        total += w * min(ratio, CAP)          # ← 封顶
    return total

# 聚合:任一工作负载失败 → 整体 0;否则用几何平均
if any(s <= 0 for s in scores):
    combined = 0.0
else:
    combined = math.exp(sum(math.log(s) for s in scores) / len(scores))
```

再加一道保险:

```python
if not math.isfinite(combined) or combined > CAP:
    artifacts["suspicious"] = f"score {combined} exceeds cap — flagged for review"
    combined = min(combined, CAP) if math.isfinite(combined) else 0.0
```

#### 11.6b 加指令数交叉校验(便宜,强烈建议)

在完整计时之前加一个确定性检查:

```python
def _instruction_count(algorithm, workload) -> Optional[int]:
    """用 cachegrind 取确定性指令数(小规模即可,1M 元素)。"""
    cmd = ["valgrind", "--tool=cachegrind", "--cache-sim=no",
           "--cachegrind-out-file=/dev/null",
           _PMACOMP, "-a", algorithm, "-I", "1000000", ...]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
    m = re.search(r"I\s+refs:\s+([\d,]+)", r.stderr)
    return int(m.group(1).replace(",", "")) if m else None
```

判据:**墙钟提升 > 10% 但指令数持平(±2%)→ 可疑,判 0 分并写进 artifacts**。
指令数暴跌一个数量级 → 几乎肯定是"没干活",直接拒。
理由和限制见 8.12(注意:只用 `Ir`,别用 cachegrind 的 cache 命中率)。

#### 11.7 把指标计数器移出可演化区域

针对 `btree_pma_v2` 和 `btreecc_pma7b`:

- 方案 A(推荐):在 `Interface` 层面统计。让 `get_metrics()` 的数据来源
  是一个演化文件碰不到的地方 —— 比如把计数逻辑挪到
  `btreepma_v2.hpp` 的非虚内联包装里,或新建
  `pma/btree/btreepma_v2_metrics.cpp` 单独编译
- 方案 B(更省事):把 EVOLVE-BLOCK 的边界收紧,让计数语句落在块外,
  **并且**配合 11.8 的哈希校验

#### 11.8 对非演化区域做哈希校验

```python
FROZEN_SHA256 = {
    "pma/interface.hpp": "…",
    "pma/experiments/insert_lookup.cpp": "…",
    "pma/adaptive/int2/packed_memory_array.cpp": "…",
    # …所有承载指标埋点的文件
}
```

评测开始时逐个核对;不匹配 → `combined_score = 0.0` +
artifacts 说明"你改了不该改的文件"。

同时校验演化文件的 EVOLVE-BLOCK **之外**的部分是否与原文件一致
(因为 OpenEvolve 根本不强制这些标记,见 5.4)。

---

### 第三阶段:修 prompt 和搜索配置(预计 0.5 天)

#### 11.9 重写 system_message

对 4 个 `config.yaml` 都要改:

- **删掉**整个 `# SCORING` 小节(权重、公式、"哪个指标最好刷"的提示)
- **删掉** "Reducing elements_moved and num_rebalance is the most reliable
  way to improve score" 这句话
- **新增**正确性契约,措辞要硬:
  ```
  # CORRECTNESS CONTRACT (non-negotiable)
  After any sequence of insertions the container MUST satisfy:
    - size() equals the number of inserted elements
    - every inserted key is findable via find()
    - a full scan visits every element exactly once, in ascending key order
    - sum(min,max) returns the exact arithmetic sum over that key range
  These are verified before any performance measurement. A candidate that
  violates any of them scores zero, no matter how fast it is.
  ```
- **修正** `apma_int2b/config.yaml` 里错误的 "CURRENT PERFORMANCE" 数字
  (实测 sequential ~1300ms、zipf ~5100ms,而非 38845ms / 97864ms)
- 保留 "KEY PROBLEMS TO FIX" 和 "OPTIMIZATION STRATEGIES" —— 这两节是
  有价值的领域知识,方向也是对的

#### 11.10 调整搜索参数

```yaml
database:
  num_islands: 2               # 50 次迭代下 3 个岛太碎
  migration_interval: 15       # 默认 50,在短 run 里等于从不迁移
  population_size: 60
  archive_size: 25
  feature_dimensions: ["complexity", "score"]   # 让性能成为 MAP-Elites 的一个轴
  max_snapshot_artifacts: null # 保证 LLM 一直能看到失败反馈
```

若要长跑(200+ 次迭代),`num_islands` 回到 4–5、`migration_interval` 设 30。

---

### 第四阶段:验证与重跑(预计 1 天)

#### 11.11 用已知的坏程序做回归测试 ★ 关键

新 evaluator 写完后,**第一件事**是拿
`evolve/btree_pma_v2/openevolve_output_20260324_001319/best/best_program.cpp`
跑一遍:

```bash
python evaluator.py \
  evolve/btree_pma_v2/openevolve_output_20260324_001319/best/best_program.cpp \
  -a btree_pma_v2
```

**必须输出 `combined_score = 0.0` 且 `correctness = 0.0`。**
如果还是给了高分,说明闸门没生效,不要继续。

把这个做成一个固定的回归用例(可以再补几个人造的坏程序:
把 insert 改成空函数、把 find 改成直接返回 -1,等等)。

#### 11.12 用原始代码做零点校准

拿未修改的源文件跑新 evaluator,`combined_score` 应该稳定在 **1.00 ± 0.02**。
如果偏离,说明 baseline 逻辑或绑核还有问题。

> ⚠️ **提前做好心理准备:修好之后,分数会从 11.24 掉到 1.00 附近,而且很可能
> 长时间找不到任何 > 1.05 的改进。这不是退步,这是第一次拿到诚实的信号。**
>
> 这是有先例的:Qi et al.(ISSTA 2015)把 GenProg 的测试集补强后重跑,
> "**These reexecutions produced no patches at all**"(见 8.10)。
> 一个诚实的 0,远比一个虚假的 11.24 有价值 —— 后者会让整个搜索过程
> 在第 1 次迭代就坍缩,浪费掉全部算力。

#### 11.13 重跑顺序

1. **`bh07_v2b`** 先跑 —— 演化区域边界最清晰、计数器天然安全,
   用来验证整条流水线
2. **`btreecc_pma7b`** 第二 —— 优化空间最大(顺序插入慢 12 倍)
3. **`btree_pma_v2`** 第三 —— 风险最高,等前两个跑通再上
4. **`apma_int2b`** 最后 —— 提升空间最小,优先级最低

迭代数建议直接上 **150–200**(绑核后单次评测更快了,时间预算够)。
50 次迭代对这类搜索来说太少。

#### 11.14 结果验收标准

任何"改进"要被采信,必须同时满足:

- [ ] `range_query` 三个分布全部 PASS
- [ ] 固定 P 核复测 5 次,提升幅度稳定且 > 5%
- [ ] `num_rebalance` / `elements_moved` 的变化在算法上说得通
      (能解释清楚为什么会变)
- [ ] 人工读过 diff,确认是真实的算法改动而非计数器造假
- [ ] **指令数变化能解释时间变化**(`instructions:u` 与墙钟同向且量级相当)
- [ ] 换 3–5 种链接顺序重新构建后,提升依然存在(排除代码布局运气)
- [ ] 在一个**没有参与评测**的第四个工作负载上复现(留出的 held-out 集,
      比如 `apma_sequential_rev` 或不同 α 的 zipf)

最后一条很重要:现在三个工作负载全部参与打分,等于没有留验证集,
无法区分"真改进"和"对这三个负载过拟合"。

---

## 12. 实验机器准备(多机器)

### 12.1 两台机器的画像

| | 本地开发机 | 实验机 `dgx-spark` |
|---|---|---|
| SSH | 本地 | `ssh dgx-spark`(见 `~/.ssh/config`) |
| CPU | Intel i9-13900K | NVIDIA GB10(Arm) |
| 架构 | x86_64 | **aarch64** |
| 核数 | 32 逻辑核(8P+16E,P 带超线程) | 20 核(无 SMT) |
| **大核(P)** | **0–15** | **5–9, 15–19** |
| **小核(E)** | **16–31** | **0–4, 10–14** |
| 大核频率 | 5.5–5.8 GHz | 3.9 GHz (Cortex-X925) |
| 小核频率 | 4.3 GHz | 2.808 GHz (Cortex-A725) |
| governor | `powersave` ⚠️ 需改 | `performance` ✅ |
| turbo/boost | 开启 | 已禁用 ✅ |
| SMT | 开启(P 核 2 线程) | 无 ✅ |
| 内存 | 64 GB,1 NUMA | 121 GB,1 NUMA |
| 页大小 | 4096 | 4096 |
| perf 权限 | 可用 | `perf_event_paranoid=4` ⚠️ 需 `sysctl -w kernel.perf_event_paranoid=1` |
| valgrind | 有 | **缺** (`sudo apt install valgrind`) |
| libnuma/libpapi | 有 | **缺**(可选,configure 会自动禁用) |

> ### ⚠️ 最容易踩的坑:两台机器的大核编号规律**完全相反**
>
> ```
> i9-13900K :  P核 = 0–15        →  taskset -c 0  落在大核 ✅
> DGX Spark :  P核 = 5–9,15–19   →  taskset -c 0  落在小核 ❌
> ```
>
> **绝对不要硬编码核编号。** 一律用
> `bash evolve/machine/detect_cores.sh --pin-one` 动态取。

### 12.2 machine/ 工具箱

```
evolve/machine/
├── detect_cores.sh      # 检测大小核(跨 x86 hybrid / ARM big.LITTLE)
├── prepare_machine.sh   # 检查/调整 governor、turbo、ASLR、perf 权限
├── bootstrap_remote.sh  # 新机器从零:装依赖 → configure → make → 冒烟测试
├── calibrate.sh         # 实测大小核差距与噪声基线,产出 machine_profile.json
└── machine_profile.json # 标定结果(每台机器一份,换机器要重跑)
```

`detect_cores.sh` 的判定优先级(自动降级):

1. **ARM `cpu_capacity`** —— 最可靠。注意 x86 内核也导出这个文件但常是全 1024
   的占位值,所以脚本会先确认数值真的有差异(>15%)才采信
2. Intel `/sys/devices/system/cpu/types/`(较新内核)
3. **SMT sibling 数** —— x86 混合架构上 P 核有 2 个逻辑核、E 核只有 1 个
4. 按 `cpuinfo_max_freq` 分组
5. 都不适用 → 视为同构机器

新机器上的标准流程:

```bash
ssh dgx-spark
cd ~/rma
bash evolve/machine/bootstrap_remote.sh      # 编译 + 4 个算法冒烟测试
bash evolve/machine/prepare_machine.sh       # 只检查
sudo bash evolve/machine/prepare_machine.sh --apply   # 实际调整(需 root)
bash evolve/machine/calibrate.sh             # 标定噪声,写 machine_profile.json
```

### 12.3 回答:大小核要固定吗?线程要固定吗?

**大小核:必须固定,而且这是整个实验里性价比最高的一条改动。**

- 实测 i9-13900K 上同一份代码大核/小核差 **2.34 倍**,而同类核内方差 **<1%**。
  2026-03 那批实验里所有"性能提升"数字都是这个抽奖的产物(见 7.2)。
- DGX Spark 同样是异构(X925 vs A725),差距需要用 `calibrate.sh` 实测确认。
- benchmark 自己的 `pin_thread_to_cpu()` 绑的是 `sched_getcpu()`,
  也就是"进程碰巧被调度到的那个核" —— 它**不解决**问题,反而把随机结果固化住。
- **没有任何 CLI 参数可以指定绑哪个核**(`range_query.cpp:213` 那个
  `cpu_wanted` 也是 `sched_getcpu()`),所以只能从外面用 `taskset`。

**线程数:不需要调,因为没有可调的东西。**

查证结论:

- 项目**不用 OpenMP**,也没有任何线程数相关的命令行参数。
- 我们用的 3 个实验(`insert_lookup`、`step_insert_scan`、`range_query`)的
  **计时区都是单线程**的 —— 都是 pin 一个线程然后在上面做全部工作。
- 唯一的并行发生在 `distribution/random_permutation.cpp` 的
  `std::async(launch::async, ...)`,用于**生成工作负载**;
  它在 `preprocess()` 里执行,**在计时开始之前**。

所以真正要决定的只有一件事:**taskset 绑单个大核,还是绑整组大核?**

| 方案 | 计时区 | 准备阶段 | 取舍 |
|---|---|---|---|
| `taskset -c <单个大核>` | 单线程,跑在指定大核 ✅ | **被迫串行**,10M 元素的排列生成会明显变慢 | 最确定,但每次评测多花几秒 |
| `taskset -c <整组大核>` | 单线程,落在某个大核 ✅ | 可并行用满所有大核 ✅ | 快 |

**实测结论(dgx-spark,`bh07_v2b` + sequential 10M,extent=4):**

| 配置 | 中位数 | 极差 |
|---|---|---|
| 不绑核(2026-03 的做法) | 1270 ms | **77.1%** ← 双峰,绝不能这样跑 |
| 绑单个大核 (`-c 6`) | 1278 ms | **2.0%** |
| **绑整组大核 (`-c 5,6,7,8,9,15,16,17,18,19`)** | 1287 ms | **2.1%** ← 与单核持平 |
| 绑单个小核 (`-c 1`) | 2234 ms | 0.7% |

> ### ⇒ 结论:**用"绑整组大核"**
>
> 它的噪声(2.1%)和绑单核(2.0%)**没有实质差别**,但准备阶段能并行,
> 每次评测省下可观的时间。同类大核之间本来就几乎没有区别。
>
> **大小核差距在 dgx-spark 上是 1.75×**(x86 上是 2.34×)。
> 也就是说,不绑核的话,任何小于 1.75 倍的"改进"都可能纯属噪声 ——
> 而真实的算法优化几乎不可能达到这个量级。
>
> **绑核后的噪声基线是 2%**,所以 evaluator 里"可信改进"的门槛
> 至少要设到 **6%**(3 倍噪声)以上。

具体到脚本里就是:

```bash
PIN_SET=$(bash evolve/machine/detect_cores.sh --pin-set)
taskset -c "$PIN_SET" ./pmacomp -a <algo> ...
```

两种方案都**不需要改 C++ 代码**:`pin_thread_to_cpu()` 调 `sched_getcpu()`,
而 `sched_getcpu()` 的结果一定落在 taskset 给定的 CPU 集合内,
所以只要集合里全是大核,计时线程就一定在大核上。

**其它需要固定的环境量**(见 9.3 完整清单):
governor 设 `performance`、关 turbo、关 ASLR(或用 `setarch -R` 包一层)、
`parallel_evaluations: 1`、实验期间机器保持空闲。

### 12.4 aarch64 移植:已修的两个问题

**(a) ART 用了 x86 SSE2 intrinsics —— 已修复**

`third-party/art/N16_impl.hpp` 直接 `#include <emmintrin.h>`,在 aarch64 上
整个构建失败。虽然 ART 不是我们的 4 个目标算法,但它和主程序编进同一个二进制。

修法:新增 [`third-party/art/sse2neon_min.hpp`](../third-party/art/sse2neon_min.hpp),
用 NEON 实现该文件用到的 5 个 intrinsic
(`_mm_set1_epi8` / `_mm_loadu_si128` / `_mm_cmplt_epi8` / `_mm_cmpeq_epi8` /
`_mm_movemask_epi8`),并在 `N16_impl.hpp` 里按架构条件包含。
其中 `_mm_movemask_epi8` 在 NEON 上没有直接对应指令,用"右移 7 位取符号位 +
按 1,2,4,…,128 加权横向求和"实现。

**移植正确性已验证**:`pmacomp -a art -e range_query` 通过了自带的 sum 校验。

**(b) ⚠️ 两个算法在 aarch64 上挂死/崩溃 —— 未解决,是当前最大的阻塞项**

先说清楚参数语义:`btreecc_pma7b` / `bh07_v2b` / `apma_int2b` 三个算法
**必须**传 `--extent_size N`(单位是页,N×4096 字节),不传会抛异常
(修复前还会返回 0,见 7.11)。`btree_pma_v2` 不用这个参数。

在 DGX Spark 上扫描 `--extent_size ∈ {1,4,16,64,512}`,用 `range_query`
(200K 元素,自带 sum 校验)的结果:

| 算法 | extent=1 | 4 | 16 | 64 | 512 | 结论 |
|---|---|---|---|---|---|---|
| `btree_pma_v2` | (不适用) | — | — | — | — | ✅ **可用** |
| `bh07_v2b` | 异常 | OK | OK | OK | OK | ✅ **可用(extent ≥ 4)** |
| `apma_int2b` | SEGV | 挂死 | SEGV | 挂死 | 挂死 | ❌ **完全不可用** |
| `btreecc_pma7b` | 挂死 | 挂死 | 挂死 | 挂死 | 挂死 | ❌ **完全不可用** |

同样的命令在 x86 上四个算法全部通过。

**重要的排除结论**:`bh07_v2b` 也用 memory rewiring 且在 ARM 上正常,
所以**这不是 rewiring 或 memfd/mmap 的通用 aarch64 移植问题**,
而是这两个算法特有的某个东西在 ARM 上行为不同。

已排除:
- 页大小(两台机器都是 4096)
- `char` 默认符号性(快速 grep 未发现相关的负值比较)
- extent_size 取值(全范围都失败)

**下一步诊断建议**(需要在实机上做):

1. `ptrace_scope=1` 挡住了 gdb attach。先
   `sudo sysctl -w kernel.yama.ptrace_scope=0`,再对挂死的进程
   `gdb -p <pid> -batch -ex "bt 20"` 拿栈 —— 这是最快的定位手段
2. 建一个 debug 构建来打开 assert(这类挂死往往是某个不变量先被破坏):
   ```bash
   mkdir build-debug && cd build-debug
   ../configure --enable-debug --disable-optimize && make -j
   ```
3. 用 sanitizer 定位 UB:在 `CXXFLAGS` 里加
   `-fsanitize=address,undefined -fno-omit-frame-pointer`
4. 排除自动向量化差异:用 `-O2 -fno-strict-aliasing` 或
   去掉 `-march=native` 重编一次;GB10 的 SVE2 可能让 GCC 对某段
   含 UB 的循环做出与 x86 不同的变换
5. 对比 `pma/adaptive/int2/` 和 `pma/adaptive/bh07_v2/` 的差异 ——
   int2 独有 `detector.hpp`、`weights.cpp`、`move_detector_info.cpp`、
   `storage.cpp`,嫌疑集中在这几个文件

**在这个问题解决之前,dgx-spark 上只能跑 `btree_pma_v2` 和 `bh07_v2b`。**

**还要注意**:如果两台机器最终用了不同的 `extent_size`,
**跨机器的性能数字就不可直接比较**。同一次对比实验请固定在同一台机器上做。

---

## 13. 附:审计中用到的命令

```bash
# 正确性校验(自带 sum 比对,失败非 0 退出)
./pmacomp -a <algo> -I 1000000 -L 1000 -e range_query -d uniform -v; echo $?

# 看某个演化程序到底改了什么
diff -u pma/btree/btreepma_v2.cpp \
        evolve/btree_pma_v2/openevolve_output_*/best/best_program.cpp

# 确认"最佳程序"是不是就是原始代码
python3 -c "import json; d=json.load(open('.../best_program_info.json')); \
            print(d['generation'], d['iteration'])"     # 0 0 就是没改过

# 测 P 核 / E 核差异
taskset -c 4  ./pmacomp -a apma_int2b -I 10000000 -L 1000000 \
              -e insert_lookup -d apma_sequential -v --extent_size 1
taskset -c 24 ./pmacomp ...      # 同上,慢 2.34 倍

# 查本机哪些是 P 核
for c in /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq; do
  echo "$(basename $(dirname $(dirname $c))) $(cat $c)"; done | sort -k2 -rn
```

---

## 13. 一句话总结

**这套实验的失败不是模型能力问题,而是评测器把"少干活"和"干得好"混为一谈了。**
在给一个优化器打分之前,先确保它无法通过破坏正确性来提分 ——
正确性必须是**闸门**,不是评分项。
