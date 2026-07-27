# evolve/ — 用 OpenEvolve 自动优化 rma 的 PMA 算法

**先读 [HANDOFF.md](HANDOFF.md)。** 那是完整的交接文档,面向零上下文读者。

## ⚠️ 当前状态(2026-07-26)

**现有 evaluator 不可信,2026-03 那批实验的 8 次运行结论全部无效。**
在 [HANDOFF.md 第 9 章](HANDOFF.md) 的 checklist 落实之前,不要跑新实验。

一句话原因:评测器把"少干活"和"干得好"混为一谈了 —— 没有正确性闸门,
所以一个"插入 1000 万元素后容器是空的"程序拿了 11.24 分(基线是 1.0)。

## 目录

```
evolve/
├── HANDOFF.md           ← 完整交接文档(设置经验、失败分析、修改计划)
├── README.md            ← 本文件
├── evaluator.py         ← OpenEvolve 评测器(⚠️ 待重写,见 HANDOFF 第 11 章)
├── run_experiment.sh    ← 跑单个算法
├── run_all.sh           ← 依次跑 4 个算法
├── machine/             ← 实验机器准备与标定工具
│   ├── detect_cores.sh      检测大小核(x86 hybrid / ARM big.LITTLE 通用)
│   ├── prepare_machine.sh   检查/调整 governor、turbo、ASLR、perf 权限
│   ├── bootstrap_remote.sh  新机器从零:依赖 → 构建 → 冒烟测试
│   ├── calibrate.sh         实测噪声,产出 machine_profile.json
│   └── machine_profile.json 本机标定结果(每台机器一份)
├── <算法名>/            ← 4 个算法各一个目录
│   ├── config.yaml          OpenEvolve 配置 + system prompt
│   └── baseline.json        基线指标(机器相关,换机器必须重采)
└── archive/             ← 2026-03 历史结果的归档(不入库)
```

## 快速上手

### 在一台新机器上

```bash
bash evolve/machine/bootstrap_remote.sh              # 构建 + 冒烟测试
sudo bash evolve/machine/prepare_machine.sh --apply  # 调整机器状态
bash evolve/machine/calibrate.sh <算法> 3 <extent>   # 标定噪声
```

### 跑实验(evaluator 修好之后)

```bash
conda activate dgap_evolve
bash evolve/run_experiment.sh bh07_v2b 150
```

## 最重要的三件事

1. **所有 pmacomp 调用必须绑到大核。**
   ```bash
   taskset -c "$(bash evolve/machine/detect_cores.sh --pin-set)" ./pmacomp ...
   ```
   不绑核时同一份代码的时间差可达 **2.34×**(x86)/ **1.75×**(dgx-spark),
   足以淹没任何真实改进。**两台机器的大核编号规律完全相反,不要硬编码。**

2. **正确性必须是闸门,不是评分项。** 用 `pmacomp -e range_query`
   (自带 sum 校验)在计时之前把关,不通过直接 0 分。
   判失败要看"退出码非 0 **或** 输出含 `ERROR:`/`SANITY CHECK FAILED`
   **或** 没有 `Done`"三者取或(原因见 HANDOFF 7.11)。

3. **不要在 prompt 里告诉模型评分公式。** METR 实测:模型能看到评分函数时,
   作弊率高 **43 倍**。上一版 prompt 甚至直接写了"降低 elements_moved
   是最可靠的提分方式" —— 模型照做了,做法是不再维护数据结构。

## 已知阻塞项

- **`apma_int2b` 和 `btreecc_pma7b` 在 aarch64(dgx-spark)上挂死/段错误**,
  所有 extent_size 取值都不行。诊断线索见 HANDOFF 12.4(b)。
  在此之前 dgx-spark 上只能跑 `btree_pma_v2` 和 `bh07_v2b`。
