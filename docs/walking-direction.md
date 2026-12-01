# 推步跟着人走，不跟着手机指向走

**旧路径（#109）：** [FusionAttitudeFilter.update](../ios/HPASSKit/Sources/HPASSKit/Fusion/FusionAttitude.swift) 用重力估计「向上」，积分陀螺竖直分量得到手机航向（手机 +y，竖持时 −z，可选罗盘校正）。[FusionEngine.process / headingSource / syncHeading](../ios/HPASSKit/Sources/HPASSKit/Fusion/FusionEngine.swift) 在插值和计步前同步航向；#109 可压摆动、加快跟随连续旋转，但不能分辨转手机和转身，转手机仍可能把轨迹带弯。[CarryModeClassifier.process / classify](../ios/HPASSKit/Sources/HPASSKit/Fusion/CarryModeClassifier.swift) 按重力倾角、陀螺 RMS、步态等分类；[携带表](../ios/HPASSKit/Sources/HPASSKit/Fusion/CarryMode.swift) 给看屏/竖持 0°、贴耳 +90°/−90°/180°、口袋/摆臂/包整圆先验。[MagneticLocalizer.apply / predict](../ios/HPASSKit/Sources/HPASSKit/Magnetic/MagneticLocalizer.swift) 按事件调整或重撒 `bias`，推步时用它旋转位移。它能吸收近似恒定的手机—行走夹角，但也兼任地图对齐，不能立即抵消同姿态下的转手机。

**新路径：** 选用重力对齐的水平加速度 PCA，参考 [RMPCA](https://pmc.ncbi.nlm.nih.gov/articles/PMC4610524/)；不用容易漂移的加速度双积分，也不采用 uDirect 的单步相位点作为唯一方向。取每步基频的水平主轴，再用竖直—水平基频的正交相位判前后（参考[步态相位法](https://www.jstage.jst.go.jp/article/transinf/E94.D/6/E94.D_6_1137/_pdf#page=5)）；相邻两步一致才混合。用三轴陀螺运输水平参考系。行进角 = 手机偏航 + 夹角；转动时先保留行进角，由夹角吸收手机转动；只有步态方向同向变或有持续向心加速度才让陀螺带着行进角转。无可靠证据就保持上次方向，扩大各粒子的行进夹角残差（上限 100°）；残差和地图对齐 `bias` 分开，随粒子重采样继承。携带分类继续服务步长与磁场权重，不重置行进方向。

**回放：** 2026-11-30 办公室开发测绘 `ios_survey_20261130_143338`；Python 移植计步、携带分类、#109 手机航向与新估计器。用重力核对相机与设备的轴约定，只用一帧 ARKit 手机航向对齐两版的初始坐标，之后不将 ARKit 喂给估计器。正常跟踪、以计步时刻为中心的 1 s 手机位移速度 ≥0.35 m/s，跳过对齐后 2 s；报告绝对圆周角误差（中位/P90）。这不是地图位置精度或 Swift 端到端回放。

| 样本 | 步数 | 旧 | 新 |
|---|---:|---:|---:|
| 全部 | 46 | 8.7° / 23.2° | 29.1° / 78.5° |
| 手机与行进角相差 ≥20° | 2 | 63.1° / 79.0° | 66.1° / 75.2° |
| 相差 ≥30°（也 ≥60°） | 1 | 83.0° / 83.0° | 77.4° / 77.4° |

相位符号曾在该开发采集上检查，不能把这里当作独立验证。整体退化，侧持样本太少，不能宣称改善。ARKit 手机速度在挥手和原地转手机时也不是人体速度。两批实时录制（左偏、卡墙）没有 ARKit 真值，不用于报角误差。复现：`python -B tools/research/walking_direction.py --synthetic <仓库外测绘目录>`（NumPy）。Python 合成轨迹过三例；Swift XCTest 待 Mac/CI。

**Lab / 实测：** 小地图无罗盘 `FusionConfig.live` 打开 `walkingDirectionPDR`；同版 `hpass-eval --no-walking-direction` 可关回 #109。办公室配对回放先看错锁、墙边卡顿/跳点、路程比和转角延迟；无参考场次不能报角误差或米级精度。请 Jerry 关相机，从走廊不同位置起步：① 直走往返，中途各转手机 ±90°、然后翻倾但不转身；② 手机从起步就横持、继续看屏斜走，另测口袋、包和自然摆臂；③ 手机随身转、以及手机固定方向时各走一个真 90° 弯，记录到转角恢复的步数。用地面标记或独立视角记录人体路线。优先排查直持回归、相位反号、停下转身再走、摆动误判和拐弯迟滞；确认前不建议发布。
