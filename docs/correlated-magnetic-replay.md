# 办公室冷启动实验的测量口径

[第三方设计 #89](https://github.com/kalijerry/indoor_navigatoin/pull/89) 把工作分成地磁序列似然（C1）、地图系三轴观测（C2）和全图冷启动搜索（C3）。本次实现让 C1 在同一份手机 IMU 回放上和原粒子滤波器比较。App 的默认定位流程继续用于生产。

## C1 能验证什么

对地图中每个候选位置，分别计算竖直磁场 Bz 和水平场强 Bh 的残差。每个分量有两个隐藏量：随步行距离缓慢漂移的设备偏移，以及一段路内相关的地图误差。上次走动的地图误差按 `exp(−距离 / 相关长度)` 衰减。每个粒子携带自己的状态和协方差，重采样时随父粒子继承。观测密度计入新息方差的对数项，避免仅靠放大格子方差就获得更好的匹配。总场强由 Bz 与 Bh 决定，此实验只对后两项计分。

这是给定路线、两分量独立、线性高斯模型下的计算。整套定位还包含地图缺测处理、重采样和报点规则。按步行距离建模会把回到同一格子的磁场当成一次新的访问；实地绕圈时应另查残差。改变相关长度、加入重尾噪声、或让不同粒子共享协方差，都需要重新比较模型和数据。[Hartikainen 与 Särkkä 的状态空间推导](https://doi.org/10.1109/MLSP.2010.5589113) · [Roth 等人的重尾滤波分析](https://arxiv.org/abs/1703.02428)

初始实验的传感器标准差为 3 µT、地图相关误差标准差 3 µT、相关长度 600 cm、偏移漂移方差 0.25 µT²/m、初始偏移标准差 12 µT。这组数值用于可复现的比较。正式标定时，在每个外层留出会话之外选参数，固定参数后再评价该会话。

在准备好 Lab 数据的仓库根目录运行：

```sh
swift build --package-path ios/HPASSKit -c release --product hpass-eval
SWIFT_DETERMINISTIC_HASHING=1 python3 tools/lab/lab.py run --tier pr \
  --work "$WORK" --eval ios/HPASSKit/.build/release/hpass-eval --only c1- --out c1-results.json
```

两个实验组共用测试会话和随机种子，均使用 `--motion pdr-imu --no-ble --no-cold-compass`。实验组额外传入 `--correlated-likelihood`。有办公室数据时，Lab 用生产建图模式逐会话留一回放；公开数据使用既有的固定划分。这里评价整段会话，专门评价走廊 10 m 和 20 m 窗口需要独立启动位置、逐次发布记录及区域掩膜。

## 解读历史结果

历史办公数据的 10 m 窗口只有 15 个，部分重叠。标量排名第一且位置正确的比例为 73%，矢量为 93%；再要求领先指定范围外的候选，原研究报告分别给出 60% 与 73%。研究脚本拿留出会话的 ARKit 轨迹形状与姿态来检验特征能否区分地点。关摄像头的顾客定位还要承受步长、倾角、航向和手持方式误差。[基线报告第 3 节](https://github.com/kalijerry/indoor_navigatoin/blob/5763a5354da4d8c6b6da7af2de86490545710660/docs/flat-field-localization.md)

## C2 上机前的校验

现有地图采用屏幕坐标，+x 向右、+y 向下。设计稿附录把 +y 写成向上。用已知 90° 左转、右转、180° 掉头，以及保持航向只倾斜手机的序列校验完整变换。只比较 Bz 会漏掉水平镜像或 180° 偏差。实验须记录姿态参考系；磁力计校正过的航向会让同一笔地磁数据同时参与姿态和位置打分。[仓库坐标约定](https://github.com/kalijerry/indoor_navigatoin/blob/5763a5354da4d8c6b6da7af2de86490545710660/ios/HPASSKit/Sources/HPASSKit/Fusion/FusionTypes.swift#L8) · [Apple 参考系说明](https://developer.apple.com/documentation/coremotion/cmattitudereferenceframe/xarbitrarycorrectedzvertical) · [四元数惯性姿态推导](https://arxiv.org/abs/1711.02508)

建图质量可以先用现有手机检查。同一段走廊正向、反向各走一遍，在地图上叠加水平地磁矢量。相邻测线同位置的矢量若系统性反向，先查配准和坐标转换，再比较定位模型。IndoorAtlas 公开了用这样的叠图定位问题测线的方法，并说明仅凭地磁首次定点需要行走积累观测。[IndoorAtlas 地图质量检查](https://indooratlas.freshdesk.com/support/solutions/articles/36000050540-checking-and-improving-map-quality) · [首次定位说明](https://indooratlas.freshdesk.com/support/solutions/articles/36000035917-why-i-have-to-walk-in-order-to-get-the-location-fix-)

## C3 如何控制误报与计算量

- 按固定起点、朝向和尺度推进各个假设，便于复用过去的滤波状态。如果固定终点网格后每步重新对齐整段轨迹，以前的地图采样点也会移动；滑动窗口剔除旧点时，旧观测的影响仍留在状态里。用小地图上全量重算的结果校验缓存版本。
- 可先用磁序列检索候选路段，再用墙、门和序列似然重排。对现有手机分别记录正确路段入围率、候选数、峰值内存及一次更新的 P95 耗时。将检索结果和穷举作对照，测出剪枝代价。[Magil 的路段检索与路径连接方法](https://doi.org/10.1145/3342517)
- 区域概率要累加该区域中各个假设带先验的质量；最大似然值只能代表区内最好的单个假设。若网格加密，应按空间、角度和尺度的网格体积加权，检验区域概率是否稳定。允许返回无定位，并把缺测区、重复的两条走廊和地图外轨迹作为负例。
- 每 2 m 开始的窗口及同一轨迹的不同随机种子属于相关重复。按会话分组留出，用所有实际发布的位置统计前 20 m 内是否曾经错报，分别报告从未定到、正确首定和错误首定。单次二选一阈值不能直接充当反复搜索全图的误报保证。即便把 20 次零误报试验视为独立二项试验，单侧 90% 精确上界仍为 `1 − 0.1^(1/20) ≈ 10.9%`。[固定时点与序贯推断](https://doi.org/10.1214/20-AOS1991)
