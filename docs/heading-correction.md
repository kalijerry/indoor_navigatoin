# 室内航向：不用罗盘，局部用墙校正

## 旧版航向从哪来

1. **传感器。** `MotionRecorder.start`：采集用 `.xMagneticNorthZVertical`（不可用时用 `.xArbitraryCorrectedZVertical`）；定位有本机硬铁偏置档用 `.xArbitraryZVertical`，否则用 corrected 档保留 iOS 校准磁场。定位的 `MagneticEngine.handleIMU` 给 PDR 加速度、角速度、重力和校准磁场（gyro-only 参考系下用 raw 减偏置），**不**给它 CoreMotion 四元数的偏航或 `CMDeviceMotion.heading`。
2. **步行推算。** `FusionAttitudeFilter.update` 对去零偏的 (ω·up) 积分，静止时用 EMA 估陀螺零偏；前向在机体 +y 和 −z 之间切换并做投影角补偿。`FusionEngine.process / headingSource / syncHeading` 将航向送给 EKF 步进及步间内插（`FusionStepDetector` 检步；地图 +y 为 0，位移是 (L·sinθ,L·cosθ)）。摆臂／口袋可用约一个步幅的圆均值，姿态切换也会更新步长和步进噪声；`wireMotion → MagneticLocalizer.apply / carryModeChanged` 保留粒子位置，普通重分类在原偏差周围再撒，明显操作手机默认整圆再撒。
3. **罗盘参与的两条路。** 旧 `makeColdStart` 遇到地图有朝向，即使界面「用罗盘修正航向」默认关，也会令 `FusionAttitudeFilter` 用前 20 个合格磁样本初始化、随后慢牵引（平时增益 0.1/s，转动时 0.005/s）及令半数粒子接受该方向先验。`SensorLogger.locationManager(_:didUpdateHeading:)` 的 `heading.csv` 主要由 `MapBearingEstimator.loadHeadings / estimate` 用于通道图离线定向；房间图的 `hpass-build` 走 `estimateDeclination`（对齐轨迹与惯导罗盘），朝向写入地图包，App 读包，实时不读 `heading.csv`。另一条是位置观测：磁图存 `|B|、Bz、Bh`，这些量不含水平角，以位置和先后匹配间接选中某个航向；不能直接比较地图三轴矢量。
4. **粒子与显示。** `MagneticLocalizer.reset / predict`：通用高斯偏差 σ=12°、实时冷启动高斯分支 σ=30°；已知位置的 PDR 跟踪档为 10° 或 30°（朝向未知默认整圆），默认游走 σ=2°·√(位移/米)，携带档可改。偏差旋转位移；穿墙／家具拒走降权、无门换房另扣分，通道图已有轴向似然；`finishMagneticUpdate / resample` 按有效粒子数重采样并继承存活偏差。主簇返回圆均值和圆标准差；`MagneticEstimate.correctedHeading` 是 **θ−bias**，散布 >30° 或多峰不报精确箭头。`MagneticEngine.emit / applyFix`：`track.csv.heading_deg` 是未纠偏的融合航向，不是蓝点箭头；#105 的 `ui.csv` 才记录实际绘点。

## 11 月 30 日办公室离线诊断

用仓库外的同日六条相机关轨迹、一条独立采集和提供的新包。PDR 取不重叠的 ≥2 m 弦、≤5 s、弦长/弧长 ≥0.97；20 条长墙的主轴接近地图 x/y（偏约 0.14°）。偏离最近轴不等于相对真人的误差：实时轨迹没真值，且不知道这些段是否在走廊。纯陀螺按去零偏的竖直角速度积分，对齐首个日志航向；另用新包地图 +y 方位 159.7°模拟旧罗盘分支（未重跑步幅平均/EKF）。

| 会话尾号 | PDR 段数；最近轴偏差范围 | 日志 vs 陀螺 P90 | 日志 vs 罗盘模型 P90 |
|---|---:|---:|---:|
| 143437（旧包，方位用新包代理） | 4；2.3–28.8° | 19.9° | 0.9° |
| 143732 | 3；26.0–36.4° | 29.5° | <0.1° |
| 143832 | 7；0.3–36.0° | 38.3° | <0.1° |
| 143859 | 4；15.8–37.0° | 35.9° | 11.9° |
| 143931 | 5；0.1–40.7° | 1.0° | 0.3° |
| 143947 | 7；0.7–28.9° | 16.6° | 0.5° |

30 段中位 16.5°，12 段 ≥20°。六条均为 `xArbitraryZVertical`，IMU 系统航向 5938/5938 个为 −1，但 App 罗盘模型仍能复现绝大多数日志航向（143859 中位差 0.2°）。相对纯积分的残差趋势 −1.85～+2.20°/s **不是**陀螺漂移率。各条有 2–4 次自动携带标签变化，同拍最大航向变化 40.6°；未见前向轴切换，不能从同拍推断是拿法、转弯还是滤波。六条无 ≥50 连续样本的静止段通过零偏门，不能量它们的真实漂移或显示箭头误差。

独立采集以正常 ARKit 位姿及手工锚定对齐。七个直行窗口离最近墙轴 0.9–9.7°，手机前向离行进方向 0.3–17.5°。用同时段重力核对 ARKit/IMU 手机轴后，纯积分与 ARKit 手机相对偏航差 −3.5～+4.2°，段内折算 −0.9～+1.1°/s；这是该采集的短窗差值，含姿态投影误差，不是芯片零偏，也不外推到六条实时定位。

## 方案、复验和风险

- 小地图（外框面积 >0 且 ≤1000 m²）的 HPASSKit 实时冷启动和跟踪档默认开 `compassFreeHeading`。App 的同名 UserDefaults 只能关闭（设为 false 后重开会话回旧档）。冷启动显式以 0 启动相对陀螺，禁罗盘初始化/慢牵引，冷启动及未知朝向注入都覆盖整圆。不强制关闭 corrected **传感器**档：没有硬铁偏置时仍需其校准磁场匹配位置，偏航仍不取自它。
- 复用墙门约束、观测似然和原重采样；不额外全局吸附。只有相隔 0.9–3.5 m、重叠 ≥3 m 的近似平行实体墙提供局部无向轴，墙端、门、交叉轴不启用。直走至少 2 m（方向变化 ≤15°）后，只在同一局部轴、可达、与轴差 ≤45° 时轻推该粒子的 bias。拐弯、换拿法、冻结会重置直行窗，在续航中不再学习。#100 的挑战者、#104 的续航/重锚、#105 的锁定/换簇证据门及 `ui.csv` 不改。
- `python tools/research/heading_diagnose.py <外部目录>` 可复现上述聚合。Mac 用 `hpass-replay --session <目录> --package <离线包> --cold --live-profile`，同配置只追加 `--heading-correction` 做 A/B（旧包缺失的会话不是同包复验）。回放报告跟踪拍主簇航向散布和可报比例，不等于真值精度或实际 UI；携带、磁场新鲜度是离线近似。Windows 未运行 Swift。带真值的开发集再看 `unique10`、`wrong20`、穿墙/停滞与相机关的蓝点跳变；不动封存集和基线。
- Lab 的 `hpass-eval --motion pdr-imu` 从 IMU 重算陀螺航向，不读 `track.csv`。办公室成对回放用两版本各自的默认档；详见 [Lab CI](lab-ci.md)。当前版单独做 A/B 可用 `--no-compass-free-heading` 退回旧档。
- 预期先减少罗盘牵引、走廊顶墙和短段扫向；失去可靠罗盘时也可能更晚锁定或 180° 反锁。相似走廊、平坦磁场、开阔区长时间漂移、窄长房间误认走廊和地图几何误差仍有风险；墙轴不给方向正反或全局位置，冷启动锁定仍需独立证据。三轴磁序列要有地图坐标矢量与姿态对齐的数据，留待另一次建图验证。
