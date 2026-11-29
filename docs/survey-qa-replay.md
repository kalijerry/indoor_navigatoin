# 地磁路线质检与同地点偏置的配对回放

配对回放只读 Lab 已准备的调查会话。两个分支使用同一版程序、同一张图、同一批建图会话和相同的随机种子。建图分支复用基线的路线对齐、锚点修正和质量筛选时段，候选只用校准后的磁场重新融合。`existing` 关闭同地点偏置实验，`same_place_bias` 打开实验。两支都启用路线三轴诊断，标量评级单列。

```sh
swift build --package-path ios/HPASSKit -c release --product hpass-build
swift build --package-path ios/HPASSKit -c release --product hpass-eval
python3 tools/lab/survey_qa_replay.py --private "$WORK/private" \
  --build-exe ios/HPASSKit/.build/release/hpass-build \
  --eval-exe ios/HPASSKit/.build/release/hpass-eval
```

`--site` 可选，只跑一个 Lab 站点代号。默认每个留出会话跑一个相同的随机种子，可用 `--runs` 增加种子。GitHub Lab 对涉及路线或偏置的同仓库 PR 自动执行，也可手动运行 Lab 并将 `only` 设为 `survey-qa`。查看任务摘要或 `lab-survey-qa.json`。地图、会话名、原始坐标、时间戳、磁场向量、设备标识、详细命令输出和逐点轨迹只在运行机使用。

| 结果 | 口径 |
| --- | --- |
| 原始磁场与三轴覆盖 | 分列含原始记录的会话、含设备标识的会话、段样本中的地图三轴行数、匹配格比例和重叠长度。缺失有效三轴坐标系时仍报告标量质检。 |
| 交叉路线冲突 | 分列标量评级、三轴状态和三轴残差。`unavailable` 表示缺少比较输入，`inconclusive` 表示证据不足。两分支按同一段标识配对，同时报告只出现在单边的段。 |
| 同地点偏置 | 分列会话内与跨会话候选配对、支持位置、含跨会话配对的留出位置、留出残差、拒绝原因和实际应用的会话数。历史会话没有设备标识时，只使用该会话自身重复到访的配对。`not_attempted` 和 `not_applied` 各自代表证据状态。 |
| 留出定位 | 优先分开报告配对参考设备的 `companion_truth` 和测试会话的 `recorded_reference`。缺少这些输入时可用 `survey_reference`，由留出调查自身的 ARKit 和锚点产生。有单独测试会话则用测试会话，否则建图会话至少三条时逐条留出。 |

路线报告中的 `distance_since_survey_anchor_m` 是走过的路程。定位比较使用磁场与 IMU、已知起点和未知初始朝向，并报告参考位置覆盖率、报点率、误差和超过 5 m 的错报数。配对单位为相同的留出会话与随机种子，两支的报点可以出现在不同的时刻。调查参考可能随 ARKit 漂移，应用标定后的外部真值证据以 `companion_truth` 为准。

无可用私有输入时输出 `unavailable`。已准备的配对构建或留出命令出错时输出 `incomplete`；无设备标识、无可用留出参考或拟合未通过仍按各自字段报告。一次留出较小的残差属于校准诊断，启用默认标定还要看独立留出时的覆盖与错报表现。


## 用现有 iPhone 验证跨路线标定

1. 在同一张地图上用同一部已更新 App 的 iPhone 采集。保持手机壳、磁吸附件和大致持机高度一致。每条路线重新长按设实地起点。用双击手动定朝向，或沿线在已知位置多次长按修正，给算法提供独立的几何依据。
2. 沿同一条走廊正向和反向各采一趟。让两趟覆盖多个相隔几米的路段，并在经过共同地点时让手机有不同俯仰和侧倾。仅改变航向难以为三个偏置分量提供充分约束。另采一趟作定位验证，从建图输入中留出。
3. 先跑上面的配对回放。确认各组 `cross_session_pairs`、`held_out_cross_session_places` 和 `applied_sessions` 有实际样本，再比较留出位置的 P50、P90 残差及独立验证路线的定位覆盖率和错报。如果回放只用了旧采集，结果可能只有会话内重复经过的配对。
4. 看板用地图投影位置比较三轴向量。隔墙相邻的位置或不同持机高度也可能出现差异，三轴分歧标记用于人工检查。存在重叠地磁但无法区分位置时，界面单独显示证据不足。
