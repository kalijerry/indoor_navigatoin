import Foundation

// 地磁定位：粒子滤波。
//
// 运动模型：惯导（FusionEngine 的位移增量，cm）。每个粒子带一个航向偏差和一个步长比例，
//          用来吸收惯导的航向漂移和步长误差。
// 观测模型：粒子位置处地图里的 (|B|, Bz, Bh) 与实测特征比较，重尾似然（Student-t，ν = 4），
//          只在累计走过一段距离之后才更新一次，避免站着不动时权重被越压越窄。
// 通道约束：（可选）粒子必须在通道里走，不能穿货架；单一走向的通道里，行走方向应沿通道轴线。
// 冷启动：  没有起点时在可走区域均匀撒粒子，收敛后缩到较少的粒子数。

public struct MagneticConfig {
    enum CorrelatedLikelihoodPolicy {
        case fixed(CorrelatedResidualModel.Parameters?)
        case pdrTracking
    }
    var correlatedLikelihoodPolicy: CorrelatedLikelihoodPolicy = .fixed(nil)

    /// Resolved Bz/Bh likelihood. An explicit assignment (including nil for the legacy
    /// model) overrides the profile and survives odometry changes.
    public var correlatedLikelihood: CorrelatedResidualModel.Parameters? {
        get {
            switch correlatedLikelihoodPolicy {
            case .fixed(let parameters): return parameters
            case .pdrTracking: return trackingOdometry == .pdr ? .exploratory : nil
            }
        }
        set { correlatedLikelihoodPolicy = .fixed(newValue) }
    }

    /// 按场景调地磁权重（见 MagneticLocalizer.magneticWeight）：磁场图稀、走得还短、磁场平、和标签对不上时，
    /// 地磁似然打折，交给标签 / 通道 / 运动去定，免得地磁把位置带偏（公开数据集上「只用地磁比纯推算还差」）
    public var adaptiveMagWeight = false
    public var magWeightFloor = 0.15
    /// 已知起点或收敛之后用的粒子数。
    public var particleCount = 1500
    /// 冷启动（没有起点）时用的粒子数，收敛后自动缩到 `particleCount`。
    public var coldStartParticleCount = 6000
    /// Experimental independent sequence validation for an unconstrained global search.
    public var coldSequenceValidation = false
    /// Experimental: veto only when a fresh, distinct sequence winner contradicts the filter.
    public var coldSequenceVeto = false
    /// Experimental pose proposals for the particle filter's first blind fix after a global reset.
    public var coldSequenceHandoff = false
    /// Experimental PF-only control using the same explicit global reset as sequence handoff.
    public var coldSequenceGlobalResetControl = false
    /// Use bounded retrieval on maps exceeding the exhaustive handoff budget.
    public var coldSequenceLargeMapRetrieval = false
    /// 收敛判据：簇内不确定度小于该值（cm）、置信度大于 `convergedConfidence`，连续 3 次更新。
    public var convergedUncertaintyCm: Double = 200
    public var convergedConfidence: Double = 0.6
    /// 丢失判据：已经收敛之后，置信度低于 `lostConfidence`、或不确定度超过 `lostUncertaintyCm`，
    /// 连续 `lostUpdates` 次更新，就认为丢了（`converged` 变回 false），要重新收敛才恢复。
    public var lostConfidence: Double = 0.2
    /// 用过外部位置先验（蓝牙粗定位 / 标签范围 / 区域观测，见 `MagneticLocalizer.externalPriorApplied`）之后的丢失置信度门限。
    /// nil = 同 `lostConfidence`。跟踪档用：只有地磁时门限放宽（不然位置没错也频繁判丢），有蓝牙时判丢之后蓝牙能很快把它拉回来，
    /// 门限放宽只会让锁错的位置多显示一会儿，所以照旧 0.2（见 `TrackingProfile.lostConfidenceWithExternalPrior`）。
    public var lostConfidenceWithExternalPrior: Double?
    public var lostUncertaintyCm: Double = 600
    public var lostUpdates: Int = 4
    /// 不知道朝向（冷启动，或只知道位置不知道朝向）时，每个粒子的航向偏差在整圆上均匀取值，
    /// 靠通道走向和磁场匹配把它挑出来；不依赖罗盘或「地图朝向」。
    public var uniformHeadingWhenUnknown = true
    /// 重采样时注入的随机粒子：航向未知时航向偏差也在整圆上均匀取值（false = 沿用 N(0, `initialHeadingBiasSigmaDeg`)）。
    /// 默认关，保持原有冷启动行为；由需要的配置档显式打开。
    public var uniformHeadingForInjection = false

    /// 累计位移达到多少 cm 才做一次观测更新。
    public var updateDistanceCm: Double = 50
    /// 每走 1 cm 附加的位置噪声比例，外加一个固定底噪（cm）。
    public var positionNoiseFraction: Double = 0.08
    /// 收敛之后用的位置噪声比例（nil = 同上）。运动模型很准（视觉里程计）时调小，粒子不会沿通道「滑」到别处。
    public var convergedPositionNoiseFraction: Double?
    public var positionNoiseFloorCm: Double = 2
    /// 冷启动时每个粒子的航向偏差 1σ（度）；以及每走 1 m 的随机游走（度）。
    public var initialHeadingBiasSigmaDeg: Double = 12
    public var headingBiasWalkDegPerM: Double = 2
    /// 步长比例的初始 1σ 与每走 1 m 的随机游走。
    public var initialScaleSigma: Double = 0.06
    public var scaleWalkPerM: Double = 0.005

    /// 观测噪声下限（µT），与地图格子的标准差合成。
    public var observationSigmaFloorUT: Double = 1.5
    /// 只比「起伏」不比「绝对值」：读数和地图各减去最近一段路的平均再比。
    /// 实测两次采集同一处的磁场起伏很像（相关 0.78），但整体差 10～16 µT（手机磁力计偏置每次估得不一样），
    /// 按绝对值比就对不上。打开后整体偏移被抵消掉。
    public var offsetInvariant = false
    /// 混合模式：没定到时按「起伏」找（不怕整体偏移），定到之后估出这次的整体偏移、改回按绝对值比（更准），
    /// 偏移在定位过程中慢慢跟踪。优先于 offsetInvariant。
    public var hybridOffset = false
    /// 定到之后偏移跟踪的速度（每次更新）
    public var offsetTrackRate = 0.03
    /// 稳健偏移估计（混合模式）：定到之后先继续按「起伏」比，攒够这么多次更新的残差（读数 − 认定位置的地图值）
    /// 再取各分量的中位数当偏移；之后偏移 = 最近 `offsetMedianWindow` 次残差的中位数（慢、且不怕个别离群）。
    /// 0 = 原有行为（刚定到时用一次读数估偏移，之后按 `offsetTrackRate` 指数跟踪）。
    public var offsetWarmupUpdates = 0
    public var offsetMedianWindow = 60
    /// 「最近一段路」有多长：按观测更新次数算的指数平均（每次约 20 cm，40 次约 8 m）
    public var offsetWindowUpdates: Double = 40
    /// 起伏模式下绝对值还占多少分量（0 = 完全不看绝对值）；绝对值那一项的标准差加上 offsetSlackUT
    public var absoluteWeight: Double = 0
    public var offsetSlackUT: Double = 12
    /// 总强度、垂直分量、水平分量的权重（Bh 与前两者相关，权重低一些）。
    public var featureWeights: (Double, Double, Double) = (1.0, 1.0, 0.5)
    /// 对数似然除以这个温度，抵消特征之间的相关性造成的过度自信。
    public var likelihoodTemperature: Double = 1.5
    /// 地磁残差的相关长度（cm）：相邻观测更新（每 `updateDistanceCm` 一次）的「读数 − 地图」残差高度相关
    /// （地图误差、偏移误差都是成片的），走这么远才算一次独立观测。地磁似然再除以 max(1, 相关长度 / updateDistanceCm)。
    /// 只作用于地磁，不影响横向距离等其他观测。0 = 原有行为（每次更新都当独立的）。
    public var magneticCorrelationCm: Double = 0
    /// 每个粒子自己估整体偏移（Rao-Blackwell）：「读数 − 粒子处地图」= 偏移 b + 白噪声，b 沿路随机游走，
    /// 每个粒子带一个 b 的估计（三个分量），方差 P 全体共用（只取决于更新节拍）。似然看新息 ν = 残差 − b̂（t4，方差 P + q + R + 格子方差），
    /// 再用 ν 更新 b̂（卡尔曼增益，|ν| 截到 3σ）。打开后：不用全局偏移（hybridOffset 的预热 / 中位数）、不按相关长度折算、
    /// 不乘 `convergedMagWeight`（配置档钉死的除外），强度只由温度定。false = 原有行为（地图标定过时见 `particleOffsetFromMap`）。
    /// 为什么：实测残差（扣会话整体偏移后）沿路高度相关、慢慢漂（相邻 50 cm 相关 0.94～0.96），原来按「每 12 次更新算一次独立观测」
    /// 整体打折，地图很准时（合成小场地）也只用到百分之一的信息；偏移随机游走把慢漂的部分吸收掉，只用局部的起伏比，
    /// 不用打那么大的折。
    public var particleOffsetFilter = false
    /// 计步跟踪时，地图带了跟踪似然标定（`MagneticFieldMap.trackingTemperature` ≤ `TrackingCalibration.maxTemperature`）
    /// 就自动用「每个粒子自己估偏移」，温度取地图标定的值。只在跟踪档、运动来源是计步、地磁权重没被配置档钉死时；
    /// 视觉里程计（推算本来就准）、冷启动、没标定的图照旧。
    public var particleOffsetFromMap = false
    /// 偏移随机游走每次更新（`updateDistanceCm`）的方差 q（µT²），按实际走过的距离折算
    public var particleOffsetWalkVarUT2: Double = 16
    /// 白噪声方差 R（µT²），和格子方差相加
    public var particleOffsetWhiteVarUT2: Double = 9
    /// 对数似然除以的温度（含特征之间的相关；不再乘 `likelihoodTemperature`、不按相关长度折算）。
    /// 只给 `particleOffsetFilter` 用；`particleOffsetFromMap` 用地图标定的温度
    public var particleOffsetTemperature: Double = 2.4
    /// 粒子所在位置没有地图数据时的对数似然惩罚。要比「在对的地方但读数有点对不上」重得多，
    /// 否则粒子会跑到没采集过的地方去（实测：−4 时估计会跳到一百多米外）。
    public var missingDataPenalty: Double = -20
    /// 步长比例的上下限。计步在手机竖拿时可能少算三成，所以给足范围。
    public var scaleRange: ClosedRange<Double> = 0.6...1.7

    /// 通道约束：新位置不在可走区域、或中途穿过货架时的对数惩罚。
    public var blockedPenalty: Double = -4
    /// 整步撞墙时贴墙滑（先只走 x，再只走 y，按地图坐标轴），滑得过去就不原地不动。false = 原有行为。
    /// 产品（跟踪配置档）不打开：只在公开基准上量过（和不滑差不多），斜的货架 / 走廊上按坐标轴滑不合适，自采数据也没量过；
    /// 评估用 hpass-eval --wall-slide 打开对比。
    public var wallSlide = false
    /// 贴墙滑过去的粒子的对数惩罚（比原地不动轻：方向偏了一点，但不是穿墙）。
    public var wallSlidePenalty: Double = -1
    /// 小场地 PDR 跟踪：按真实接触边的切线滑动（不同于按地图轴的 wallSlide 实验）。
    public var wallTangentMotion = false
    /// 小场地 PDR：迎面卡在墙角时，允许一次同侧、有前向净空的局部重锚。
    public var wallCornerRecovery = false
    /// 发布点被墙挡在 A 房、粒子后验已经整体进了相邻的 B 房（经门 / 无墙分界）时，把发布点挪到 B 房的粒子中心。
    public var roomFollowReanchor = false
    /// 跟进隔壁房间时，落点只用发布点卡住以来走过的距离（+1.5 m）以内的粒子，不取整个房间的平均；够得着的没有时退回整个房间平均，但不超过 5 m。
    public var roomFollowNearReach = false
    /// 发布点转弯顶墙（不是擦墙）连续 2 次：沿墙两侧 2.5 m 内找能朝新方向走过去的门洞 / 缺口（可以进隔壁房间），
    /// 按粒子在墙的哪一侧决定往哪边找，把发布点挪到缺口前。人转弯基本都在门口转，顶墙多半是沿走廊方向差了一两米。
    public var wallDoorSeek = false
    /// 跟 `wallDoorSeek` 同一套：迎面顶到家具（桌子、柜子）时也沿家具边找绕过去的口子，往粒子多的一侧挪，
    /// 不再停在家具前等后验整体搬走（12/8 会议桌）。
    public var furnitureDetour = false
    /// 持续迎面受阻、仅一侧能绕过墙端时，受阻粒子用后续 PDR 距离逐拍走向那条路线。
    public var wallCornerPassMotion = false
    /// Repeated head-on contact: test nearby pose/heading hypotheses without moving the report.
    public var wallFlankProposals = false
    /// At a blocked anchor, follow the side where nearby particles actually advanced.
    public var wallSupportedLaneMotion = false
    /// Gently favour interior clearance on legal moves during small-map PDR tracking.
    public var wallClearancePrior = false
    /// Only score clearance where a blocked raster cell lies on the particle's stride axis.
    public var courseGatedWallClearance = false
    /// 小场地计步冷启动定到后，整团撞墙时先在当前位置重试运动假设。
    var wallStallRecovery = false
    /// 房间约束（办公室地图，可走区域要用 `WalkableMap(roomsOf:)` / `WalkableMap(units:doors:walls:obstacles:)` 建，带 `rooms`）：
    /// 粒子一步换了房间却没经过连接两个房间的门洞，就当穿墙：原地不动，扣 `blockedPenalty` 之外再扣 `roomCrossingPenalty`；
    /// 重采样抖动跨了房间也退回来源粒子。false = 原有行为（墙缝本来就不可走，但 IMDF 地图相邻单元贴着，没有这条就能直接穿过去）。
    public var roomConstraints = false
    /// 不经门换房间的额外对数惩罚（在 `blockedPenalty` 之外）。占位值（待自采 iPhone 双机数据标定）
    public var roomCrossingPenalty: Double = -4
    /// 估计结果带房间：`MagneticEstimate.roomId`、`roomMass`、`roomOnly`。false 时这几个字段为 nil / 0 / false
    public var reportRoom = false
    /// 房间置信度（roomMass）低于这个值时只报房间级（`MagneticEstimate.roomOnly`），UI 不画点。占位值（待自采 iPhone 双机数据标定）
    public var roomPointMassThreshold: Double = 0.7
    /// 静止冻结（见 `StationaryFreezeDetector`、`MagneticLocalizer.freezeStationary`）：在房间里静止够久就把粒子收拢、
    /// 冻结期间不推粒子（坐着时的伪步不推）；起身后散布放大。false 时 freezeStationary 什么都不做
    public var stationaryFreeze = false
    /// 冻结时粒子散布（加权 RMS，cm）收拢到不超过这个值。占位值（待自采 iPhone 双机数据标定）
    public var stationaryFreezeSpreadCm: Double = 50
    /// 解冻（起身）时粒子散布放大倍数。占位值（待自采 iPhone 双机数据标定）
    public var stationaryReleaseSpreadFactor: Double = 1.5
    /// 权重最多的房间占比至少这么多才冻结（不然冻结会把房间之争定死）。占位值（待自采 iPhone 双机数据标定）
    public var stationaryFreezeMinRoomMass: Double = 0.7
    /// 通道走向先验的标准差（度）。行走方向偏离通道轴线越多，扣分越多。
    public var corridorHeadingSigmaDeg: Double = 22
    /// 走向先验的整体强度，0 关闭。
    public var corridorHeadingWeight: Double = 1.0
    /// Use an all-direction prior when PDR has no absolute heading, and softly steer each
    /// particle's bias on straight segments between paired walls. The caller must also
    /// seed its relative PDR and disable its compass (see `FusionEngine.live`).
    public var compassFreeHeading = false

    /// 横向距离（深度相机量到的左右货架距离）观测的权重，0 = 不用。需要设置 `raycaster`。
    public var lateralWeight: Double = 0
    /// 横向距离观测的 1σ（cm），再加上距离的 15%。
    public var lateralSigmaCm: Double = 35
    /// 超过这个距离的墙不参与比较（深度相机量程之外）。
    public var lateralMaxCm: Double = 450

    /// 已收敛后，估计位置想跳到 `jumpGateCm` 以外的另一个簇，要连续 `jumpConfirmUpdates` 次更新都指向那里才切换；
    /// 期间继续跟着原来的簇走。防止一两次读数异常（比如系统重新校准磁力计）就把位置甩到别处。
    public var jumpGateCm: Double = 300
    public var jumpConfirmUpdates: Int = 6
    /// 小场地冷启动：连续新鲜磁证据才能首锁；已锁后普通大跳还必须有直达的可走路段。
    public var sustainedClusterEvidence = false
    /// 判断原簇是否失去支持的权重占比；旧换簇策略允许据此立即切换。
    public var keepClusterMinMass: Double = 0.12
    /// 已收敛时注入随机粒子的比例（没收敛时用 `randomInjection`）。
    public var randomInjectionConverged: Double = 0.003

    /// 有效粒子数低于 N × 该比例时重采样。
    public var resampleThreshold: Double = 0.5
    /// 重采样后的位置抖动（cm），以及注入的随机粒子比例（用于跟丢后重新找回）。
    public var roughenCm: Double = 6
    public var randomInjection: Double = 0.02
    /// 估计位置取「最重粒子周围这个半径内」的加权平均，避免多峰时平均到两个峰中间。
    public var clusterRadiusCm: Double = 250
    /// 置信度的参考尺度：不确定度达到该值时置信度归零（cm）。
    public var confidenceScaleCm: Double = 400

    // MARK: 跟踪策略（默认全是原有行为；跟踪配置档 `MagneticConfig.tracking` 打开）

    /// 已收敛后地磁似然乘的权重（adaptiveMagWeight 打开时不用这个）。1 = 原有行为。
    public var convergedMagWeight: Double = 1
    /// In stable PDR tracking, apply convergedMagWeight to C1 pose scores, not to the
    /// per-particle Bz/Bh bias estimates. Search and carry-mode reacquisition use full evidence.
    public var temperCorrelatedTracking = false
    /// 已收敛时，地磁似然再乘 g = clamp((有数据粒子的权重占比 − 0.5) / 0.4, 0, 1)：
    /// 粒子大多落在没采过磁场的格子上时，这一段完全靠推算，不让少数「有数据」的粒子把权重抢走。
    public var coverageGatedMagWeight = false
    /// 估计点落在没有磁场数据的格子上时置信度归零（于是持续几次就判丢）。跟踪时关掉：没采过的地方本来就该纯推算。
    public var zeroConfidenceOffMap = true
    /// 已有可信起点的跟踪：进入基本未采磁的显式房间时按惯导和几何续航，之后只在附近重新锚定。
    public var inertialCoast = false
    /// 原来的簇权重占比低于 `keepClusterMinMass` 时立刻切换——只在新簇离得近（≤ 2 × `jumpGateCm`）时这样做；
    /// 远处的簇照样要连续 `jumpConfirmUpdates` 次确认，确认期间原来的簇权重低也不算「走向丢失」
    /// （否则判丢之后估计直接取最重的簇，等于绕过了确认）。false = 原有行为（不管远近都立刻切）。
    public var keepClusterRequiresNear = false
    /// 已知起点开始的定位自己丢了（置信度持续低）：只在最后一次可靠位置（按推算一路平移）附近找回，
    /// 半径 = `localRecoveryBaseCm` + `localRecoveryPerCm` × 丢了之后走过的路（上限 `localRecoveryMaxCm`）。
    /// 这个圆只限制「注入的新粒子撒在哪」：已有的粒子不拉回圆里、也不因为在圆外扣分（公开数据集的移植上量过：
    /// 圆外扣分让 P90 变差，丢了的时候真实位置常常就在圆外的那部分粒子里），估计和重新收敛照样看全部粒子。
    /// 找回期间没有磁场数据的粒子不罚（不用 missingDataPenalty）。
    /// 外部判定定错（declareLost，例如蓝牙说离得很远）不走局部找回：最后的「可靠位置」正是被否定的那个，直接全图找。
    /// 丢了之后走了 `localRecoveryGlobalAfterCm` 还没找回，也改回全图找（起点 / 最后的可靠位置本身可能就是错的）。
    /// false = 原有行为（全图重新找）。冷启动（没有起点）不受影响。
    public var localRecovery = false
    public var localRecoveryBaseCm: Double = 300
    public var localRecoveryPerCm: Double = 0.2
    public var localRecoveryMaxCm: Double = 3000
    /// nil = 一直局部找回
    public var localRecoveryGlobalAfterCm: Double?

    // MARK: 冷启动收敛门（默认全是原有行为；`applyColdStartGate()` 打开）
    //
    // 只在冷启动（reset 没给起点）、还没收敛、并且还没用过任何外部位置先验（蓝牙粗定位 / 标签范围 / 区域观测）时生效。
    // 只靠地磁找位置时，走了十几米的磁场序列在大楼层里往往能对上好几处，过早宣布定到就是「很自信地定错」；
    // 这几道门让滤波器宁可先不报位置。已知起点（跟踪）从不受影响。

    /// 找位置（冷启动或丢了之后重新找）至少走了这么远（cm）才允许宣布定到。0 = 不限制。
    public var coldMinPathCm: Double = 0
    /// 最重的簇的权重 ÷ 离它 `coldModeSeparationCm` 以外最重的另一个簇的权重，至少这么大才允许定到。0 = 不看。
    public var coldModeRatio: Double = 0
    public var coldModeSeparationCm: Double = 500
    /// 冷启动时要连续几次更新都满足收敛条件（原有行为 3 次）。
    public var coldMinStreak: Int = 3
    /// 首锁唯一性（冷启动 / 丢了重找、还没定到时）：簇半径内的粒子权重 ÷ 离簇中心 `coldLockAlternativeSeparationCm`
    /// 以外的全部粒子权重，至少这么大才算「只有这一处对得上」。0 = 不看。
    /// 和 `coldModeRatio` 的区别：那个只比远处最重的一个簇，这个把 3 m 外所有地方加起来比（几处各占一点也算没定下来）。
    public var coldLockAlternativeRatio: Double = 0
    public var coldLockAlternativeSeparationCm: Double = 300
    /// 首锁残差（只在相关残差似然 `correlatedLikelihood` 下有）：簇里粒子估出的整体偏移（垂直、水平分量，µT）
    /// 超过这么多就不锁——读数在这里要靠很大的整体偏移才对得上，说明哪儿都对不上（地图里没有的强磁点、没采过的地方）。0 = 不看。
    public var coldLockMaxBiasUT: Double = 0
    /// 有效粒子数 / 总粒子数至少这么大才允许定到（粒子太少撑着的「峰」不可信）。0 = 不看。
    public var coldMinEffectiveRatio: Double = 0
    /// 收敛门起作用时地磁似然用的温度（0 = 同 `likelihoodTemperature`）。
    public var coldSearchTemperature: Double = 0
    /// 只靠地磁的冷启动报不报位置（产品决定，不是收敛判据）。false：冷启动（reset 没给起点）之后、还没用过任何外部位置先验
    /// （蓝牙粗定位 / 标签范围 / 区域观测）之前，一律不宣布定到，等外部先验或用户指起点。默认 true（原有行为）。
    /// 公开商场楼层上量过：只靠地磁冷启动，各种收敛门（走够路、峰够突出、连续更多次、有效粒子）组合下错定都还有 91～100%，
    /// 十几米的磁场序列在八千多平米的楼层里能对上很多处。hpass-eval `--no-mag-only-cold-fix`。
    public var magOnlyColdStartReports = true
    // MARK: 冷启动挑战者（默认关；小场地的 `liveColdStart` 打开）
    //
    // 只靠地磁冷启动定到之后，后台再跑一个从零开始的冷启动搜索（挑战者）。粒子滤波的权重是相对的：
    // 整团粒子都锁在错的地方时，归一化之后它照样「很有把握」，自己判不了丢；随机注入的零星新粒子在
    // 位置 × 航向 × 步长比例里几乎碰不到对的假设。挑战者也定到了、而且离主滤波器的位置远（两个不同的假设）时，
    // 两边在同一段观测上比证据（只比有地图数据粒子的地磁预测似然，不把运动扣分当成新观测），
    // 达到换位门限就采用挑战者的粒子；小地图 PDR 的 C1 换位另需多个窗口支持（见 corroborateC1Challenger）。
    // 主滤波器先到门限、或比满一个窗口都没分出胜负，就留主滤波器（维持现状），挑战者从零重新搜。
    // 挑战者定到的位置离主滤波器很近 = 印证，也从零重新搜。用过外部位置先验（蓝牙 / 区域观测）或已知起点时不跑。

    /// 打开冷启动挑战者
    public var coldChallenger = false
    /// 一轮比证据最多比多少次观测更新（每次约 `updateDistanceCm`）
    public var coldChallengerWindowUpdates = 20
    /// 对数贝叶斯因子门限（任何一方领先这么多就判胜负）
    public var coldChallengerLogBayesFactor: Double = log(100)
    /// C1 远端换位要由多个有新读数的窗口支持；扣掉最有利的一次，剩余证据仍须过原门限。
    public var corroborateC1Challenger = false
    /// 挑战者定到的位置离主滤波器超过这么远（cm）才算另一个假设
    public var coldChallengerSeparationCm: Double = 500
    /// 挑战者搜索时的粒子数（nil = 同 `coldStartParticleCount`）
    public var coldChallengerParticleCount: Int?

    /// 报的不确定度（`MagneticEstimate.uncertaintyCm`）用误差模型（`ReportedUncertainty`：全部粒子相对报的位置的散布，
    /// 加上粒子步长比例散布塌缩后补回的那部分推算误差），不用簇内散布。只改报的数，位置、收敛 / 丢失判定都不变
    /// （内部照旧用簇内散布，见 `MagneticEstimate.clusterUncertaintyCm`）。false = 原有行为。跟踪档、实时冷启动档打开
    public var honestUncertainty = false
    /// 误差模型里「这次推算的步长比例真实有多不准」（1σ，见 `ReportedUncertainty`）：计步 0.10、视觉里程计 0.02，配置档按运动来源给
    public var reportScaleSigma: Double = ReportedUncertainty.pdrScaleSigma

    /// 跟踪配置档的运动来源（nil = 不是跟踪档）。运动来源中途变了（视觉里程计没对齐 / 跟丢时计步顶上）
    /// 用 `MagneticLocalizer.setOdometry` 换成对应那一套参数。
    public var trackingOdometry: OdometrySource?
    public var trackingHeadingKnown = true
    /// 配置档钉死的定到后地磁权重：`setOdometry` 换运动来源时不覆盖（Wi-Fi 冷启动档钉成 0）。nil = 按运动来源给
    public var pinnedConvergedMagWeight: Double?
    /// 已知起点开始的跟踪里，蓝牙（BLEAssist）只做软约束，而且只在蓝牙底图学过本场地标签范围时
    /// （`BLEAssist.supportsSoftTracking`；人工打点的标签位置表合成的底图没有，照旧用硬约束）：
    /// 有上限的软范围约束（见下；`bleSoftRangeWeight = 0` 时改用宽位置先验 σ ≥ `bleSoftPriorSigmaCm`、权重 `bleSoftPriorWeight`）；
    /// 不挡收敛；蓝牙持续对不上时先只触发局部找回（`declareLost(local: true)`），找回后蓝牙还是不认就升级成全图找
    /// （`BLEAssist.softEscalateAfter`）。
    /// false = 原有行为（标签范围硬约束、对不上 / 不在采集区域就判丢全图找、挡收敛）。冷启动不受影响（学到的范围只在软约束里用）。
    public var bleSoftTracking = false
    public var bleSoftPriorSigmaCm: Double = 700
    public var bleSoftPriorWeight: Double = 0.2
    /// 软约束时、底图学过本场地标签范围（`BLEFingerprintMap.learnedRanges`）：每片强标签一个有上限的软范围约束
    /// 代替上面的宽位置先验。超出学到的 P90 范围才罚（σ `bleSoftRangeSigmaCm`），每片每次最多罚 `bleSoftRangeCapLog`，
    /// 整体乘 `bleSoftRangeWeight`（0 = 不用，一律用宽位置先验）。
    public var bleSoftRangeWeight: Double = 1
    public var bleSoftRangeSigmaCm: Double = 300
    public var bleSoftRangeCapLog: Double = 1
    /// 软约束时蓝牙持续对不上是否触发局部找回（false = 只给先验，从不判丢）
    public var bleSoftLocalRecovery = true

    // MARK: 携带模式（默认关：原有行为）

    /// 按携带模式切换分模式参数（`carryTable`），携带姿态变了就按新模式的先验重撒航向偏差 / 步长比例、粒子位置不动、
    /// 之后走一段不判丢（`MagneticLocalizer.setCarryMode` / `apply(_:)`）。只对计步运动来源有意义。
    public var carryModeAdaptive = false
    /// 分模式参数表（占位值，待自采 iPhone 双机数据标定；见 `CarryMotionTable.placeholder`）。
    public var carryTable = CarryMotionTable.placeholder

    // MARK: 冷启动定到之后换跟踪档

    /// 冷启动（reset 没给起点）定到之后打开跟踪档的跟踪策略（`applyTrackingStrategy`）：走到没采过的地方不算丢、
    /// 远处的簇要连续确认、不在全图注入、丢了先在最后可靠位置附近找回，和已知起点跟踪一样。
    /// 似然标定（观测噪声、相关长度、地磁权重、偏移估计）不换：后台挑战者用冷启动档，换位比证据时两边要是同一套似然。
    /// 全图重找（declareLost、局部找回走太远还没找回）时换回冷启动档。false = 原有行为（一直用冷启动档）。
    public var trackingAfterColdConvergence = false

    public init() {}

    /// 打开冷启动收敛门（推荐值见 `ColdStartGate`）：只用地磁冷启动时宁可不报位置，也不报错的。
    public mutating func applyColdStartGate() {
        coldMinPathCm = ColdStartGate.minPathCm
        coldModeRatio = ColdStartGate.modeRatio
        coldMinStreak = ColdStartGate.minStreak
        coldMinEffectiveRatio = ColdStartGate.minEffectiveRatio
        coldSearchTemperature = ColdStartGate.searchTemperature
    }

    /// 关掉冷启动收敛门（恢复原有行为）。
    public mutating func clearColdStartGate() {
        let d = MagneticConfig()
        coldMinPathCm = d.coldMinPathCm
        coldModeRatio = d.coldModeRatio
        coldMinStreak = d.coldMinStreak
        coldMinEffectiveRatio = d.coldMinEffectiveRatio
        coldSearchTemperature = d.coldSearchTemperature
    }

    /// 冷启动收敛门是否打开（任何一道门不是原有行为）
    public var coldStartGateEnabled: Bool {
        let d = MagneticConfig()
        return coldMinPathCm != d.coldMinPathCm || coldModeRatio != d.coldModeRatio
            || coldMinStreak != d.coldMinStreak || coldMinEffectiveRatio != d.coldMinEffectiveRatio
            || coldSearchTemperature != d.coldSearchTemperature
    }
}

/// 冷启动收敛门的推荐值（见 `MagneticConfig.applyColdStartGate`）。
public enum ColdStartGate {
    public static let minPathCm: Double = 4000
    public static let modeRatio: Double = 5
    public static let minStreak = 10
    public static let minEffectiveRatio: Double = 0.2
    public static let searchTemperature: Double = 0
}

public enum MagneticPositionChange: String, Sendable {
    case clusterSwitch = "cluster_switch"
    case challengerRelocation = "challenger_relocation"
    case recoveryAfterLost = "recovery_after_lost"
    case reacquisition
    case coastReanchor = "coast_reanchor"
    case wallStallReanchor = "wall_stall_reanchor"
    case wallStallSidestep = "wall_stall_sidestep"
}

/// Filter evidence on the same map and tick as the published estimate (not the smoothed UI point).
public struct MagneticPublicationEvidence {
    public let anchor: Point2
    public let cloudMean: Point2
    public let bestCenter: Point2
    public let bestMass: Double
    public let bestMappedShare: Double?
    public let clusterGate: String
    public let challengerCenter: Point2?
    public let challengerGate: String?

    public var anchorMeanCm: Double { anchor.distance(to: cloudMean) }
    public var anchorBestCm: Double { anchor.distance(to: bestCenter) }
    public var meanBestCm: Double { cloudMean.distance(to: bestCenter) }
}

public struct MagneticEstimate {
    /// Only populated when the caller is recording filter publications.
    public internal(set) var publicationEvidence: MagneticPublicationEvidence? = nil
    var displayDisagreementCm: Double? = nil
    /// UI/CSV radius. Falls back to the original σ when no display projection was requested.
    /// Navigation, radio priors and scoring must use `uncertaintyCm`, not this value.
    public var reportedUncertaintyCm: Double {
        displayDisagreementCm.map { max(uncertaintyCm, $0) } ?? uncertaintyCm
    }
    /// 位置，cm，地图系。
    public var position: Point2
    /// 报的 1σ 位置不确定度（cm，均方根半径 √(σx² + σy²)）。`MagneticConfig.honestUncertainty` 打开时是误差模型
    /// （`ReportedUncertainty`），否则是最重粒子簇的簇内散布（原有行为）。
    public var uncertaintyCm: Double
    /// 0...1。簇内权重占比 × (1 − 不确定度 / 参考尺度)。
    public var confidence: Double
    /// 有效粒子数 / 总粒子数。
    public var effectiveRatio: Double
    /// 已经做过几次观测更新。
    public var updates: Int
    /// 是否已经收敛（冷启动时从 false 变 true）。
    public var converged: Bool
    /// 位置仍在跟踪，但地磁尚未重新锚定；置信度和不确定度会随续航距离改变。
    public var inertialCoasting = false
    /// Render this geometry-checked trajectory without extra chord interpolation at corners.
    public internal(set) var wallMotionConstrained = false
    /// 锚点在原地或同侧重锚后，局部粒子试探仍在进行。
    public internal(set) var wallProbeActive = false
    /// 本节拍实际通过的定位分支；是否跳过 3 m 由显示端以实际绘点为准。
    public var positionChange: MagneticPositionChange? = nil
    /// 估计点所在的房间（map.json 单元 id）。没有房间图或没打开 `MagneticConfig.reportRoom` 时为 nil
    public var roomId: String? = nil
    /// 房间置信度：全部粒子里落在 `roomId` 这个房间的权重占比（0...1）
    public var roomMass: Double = 0
    /// 房间置信度不够（< `MagneticConfig.roomPointMassThreshold`）：只报房间级，不画点
    public var roomOnly: Bool = false
    /// 权重第二多的房间和它的权重占比（两个房间势均力敌时界面可以都提）
    public var roomRunnerUpId: String? = nil
    public var roomRunnerUpMass: Double = 0
    /// 最重粒子簇的簇内散布（cm，收敛 / 丢失判定用的那个数；nil = 和 uncertaintyCm 相同）
    public var clusterUncertaintyCm: Double? = nil
    /// 主簇（`clusterRadiusCm` 以内）粒子航向偏差的加权圆周均值（rad，(−π, π]，NAV-003）。
    /// 粒子推算方向 = 计步位移按 `bias` 逆时针旋转（见 predict）；没有粒子时 nil
    public var headingBiasRad: Double? = nil
    /// 主簇航向偏差的圆周标准差 √(−2 ln R)（rad）
    public var headingBiasSigmaRad: Double? = nil
    /// 主簇里航向偏差有两个以上相隔 ≥ 90° 的峰（第二峰权重 ≥ 20%）：航向有多个假设，不该给精确箭头
    public var headingMultimodal: Bool = false

    /// 航向不确定度超过它就不出修正后的航向（rad）
    public static let maxHeadingSigmaRad: Double = 30 * Double.pi / 180

    /// 计步航向（`FusionTypes` 约定：0 = 地图 +y，dx = L·sinθ、dy = L·cosθ）按粒子后验修正后的航向。
    ///
    /// 粒子把计步位移 (L·sinθ, L·cosθ) 按 bias 做标准旋转 (x·cos b − y·sin b, x·sin b + y·cos b)，
    /// 结果 = (L·sin(θ − b), L·cos(θ − b))：所以修正后的航向是 **θ − b**，不是 θ + b。
    /// 航向偏差散布 > `maxHeadingSigmaRad` 或多峰时返回 nil（不给假的精确箭头）。
    public func correctedHeading(pdrHeadingRad: Double) -> Double? {
        guard let b = headingBiasRad, let sd = headingBiasSigmaRad, pdrHeadingRad.isFinite,
              sd <= Self.maxHeadingSigmaRad, !headingMultimodal else { return nil }
        var h = (pdrHeadingRad - b).truncatingRemainder(dividingBy: 2 * Double.pi)
        if h < 0 { h += 2 * Double.pi }
        return h
    }
}

/// 报的不确定度的误差模型（`MagneticConfig.honestUncertainty`）。
///
/// 簇内散布当 1σ 太自信（Lab：真实计步跟踪 误差 / 1σ 的中位 2.4，自采办公室留一法 1.2、门店 3.8～5，二维高斯应是 0.83）：
/// 1. 簇半径 2.5 m 截断：簇内散布最大也就 1.5～1.8 m，多峰时其余的峰不算；
/// 2. 粒子的步长比例散布会塌：通道 / 墙把「走得太远」的粒子不断挡掉、重采样，步长比例的加权标准差从先验的 0.06
///    掉到 0.01～0.03，粒子云沿走向的散布跟着变窄——但滤波器其实学不到步长（真实步长比例偏 1 的 0.1～0.2 在先验 2σ 外），
///    塌了的时候误差反而最大（开发集：步长散布 < 0.04 的点误差中位 5～10 m，簇内散布才 0.5～1 m）。
/// 基础 1σ² = 全部粒子相对报的位置的均方距离 + (√(σ_真² − σ_粒子²)₊ · min(L, 地图外框边长))²：
/// σ_真 = 这次推算的步长比例真实有多不准（`MagneticConfig.reportScaleSigma`：计步 0.10 = 实测同一台 iPhone 各次的离散，
/// 设备之间的偏差 0.84～1.18 更大；视觉里程计 0.02），σ_粒子 = 粒子步长比例的加权标准差，
/// L = 上一次定位依据（已知起点、收敛、换成挑战者）之后走过的推算路程。粒子还留着这么大的步长散布时第二项为 0（散布本身就诚实）；
/// 塌了多少就补回多少。地图外框边长封顶：误差不会比场地还大，小房间里墙不断把沿走向的误差「卡」回去。
/// 标定只用开发集（公开 ILC 建图会话两折交叉的真实计步回放、另一套种子的合成办公室 / 两间房 / 冷启动），不用 Lab 打分的测试会话：
/// 开发集 误差 / 1σ 的中位（目标 0.83，见 docs/lab-ci.md），σ_真 = 0.08 / 0.10 / 0.12：真实计步 1.22 / 1.08 / 0.98、
/// 合成办公室 1.15 / 0.92 / 0.78、合成办公室冷启动 1.25 / 1.16 / 1.09；封顶改成 0.5 / 2 倍边长时差别不大（办公室 1.3 / 0.6 是两头）。
/// 合成的「无偏」漂移（public/pdr、public/vio：起点就是真值、尺度误差零均值）本来就偏保守（0.3～0.7），这里只会更保守。
/// 显示半径另取下限：发布点到全云加权均值、到最重簇中心两段距离的较大值。RMS 本已覆盖均值差，
/// 但多峰时远处最重簇仍可能比 RMS 更远。这不是外部真值，不能检测粒子与发布点一起走错的共同偏差。
/// 只有显示 / 录制端请求这个下限；有录制才查簇内地图覆盖。融合、导航和评测仍用原 1σ。
public enum ReportedUncertainty {
    /// 计步的步长比例真实离散（1σ）
    public static let pdrScaleSigma: Double = 0.10
    /// 视觉里程计的尺度离散（1σ）
    public static let vioScaleSigma: Double = 0.02
}

/// 可复现的随机数（测试要求结果稳定）。
struct MagRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }

    mutating func normal() -> Double {
        let u1 = max(uniform(), 1e-12), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}

/// 非线程安全，与其他 HPASSKit 对象一样要在同一串行队列上使用。
public final class MagneticLocalizer {
    private struct ClusterEvidence {
        var center: Point2?
        var startCm = 0.0
        var count = 0

        mutating func confirm(_ point: Point2, motion: Point2, pathCm: Double,
                              updates: Int, minPathCm: Double) -> Bool {
            if let center, (center + motion).distance(to: point) <= 100 {
                count += 1
            } else {
                startCm = pathCm
                count = 1
            }
            center = point
            return count >= updates && pathCm - startCm >= minPathCm
        }
    }

    public var config: MagneticConfig {
        didSet {
            if oldValue.compassFreeHeading != config.compassFreeHeading {
                rebuildCorridorHeadingMap()
            }
            if oldValue.sustainedClusterEvidence != config.sustainedClusterEvidence { clearClusterEvidence() }
            if oldValue.correlatedLikelihood != config.correlatedLikelihood {
                clearMagneticWindow() // Don't feed a partial old-model window into a fresh residual prior.
                resetMagneticHistory()
                normalize()
                challenger = nil
            }
        }
    }
    public let field: MagneticFieldMap
    /// 可走区域。nil 表示整张地图都能走（10×10 m 测试区）。定位中途地图几何变了用 `replaceGeometry` 换
    public private(set) var walkable: WalkableMap?
    /// 货架射线投射，用于横向距离观测。
    public var raycaster: ShelfRaycaster?

    private var rng: MagRNG
    private var corridorHeadingMap: CorridorHeadingMap?
    private var cachedWallClearance: WallClearancePrior?
    private var straightHeadingMotion = StraightHeadingMotion()
    // Eval-only diagnostics: unweighted proposal counts for the latest step's motion prediction.
    var captureWallHits = false
    private(set) var lastWallHits: (hits: Int, trials: Int)?
    private(set) var lastWallMotion: WallMotionDiagnostic?

    private func rebuildCorridorHeadingMap() {
        if config.compassFreeHeading, let rooms = walkable?.rooms {
            corridorHeadingMap = CorridorHeadingMap(rooms: rooms)
        } else {
            corridorHeadingMap = nil
        }
        straightHeadingMotion = StraightHeadingMotion()
    }
    private var xs: [Double] = []
    private var ys: [Double] = []
    private var bias: [Double] = []     // 航向偏差，弧度
    // Separate from the long-lived inertial-to-map bias. Each particle carries a
    // standardized phone-to-walk residual (maps/likelihood select its ancestry).
    private struct WalkingDraw {
        let quantile: Double
        let priorNormal: Double
        var turnNormal: Double
    }
    private var walkingOffsets: [WalkingDraw] = []
    private var walkingOffsetStep: Int?
    private var scale: [Double] = []    // 步长比例
    private var logw: [Double] = []
    private struct ResidualPair {
        var vertical: CorrelatedResidualModel.State
        var horizontal: CorrelatedResidualModel.State

        init(_ parameters: CorrelatedResidualModel.Parameters) {
            vertical = .init(parameters: parameters)
            horizontal = vertical
        }
    }
    private var residuals: [ResidualPair] = []
    // Actual odometry since the last prediction, including movement with no trusted readings.
    private var residualDistanceCm = 0.0
    /// 起伏模式：每个粒子沿自己走过的路，地图值的指数平均；读数的指数平均（NaN = 还没有）
    private var ema0: [Double] = [], ema1: [Double] = [], ema2: [Double] = []
    /// 每个粒子自己的偏移估计（`particleOffsetFilter`；NaN = 还没有），和共用的方差 P（nil = 还没开始）
    private var off0: [Double] = [], off1: [Double] = [], off2: [Double] = []
    private var offP: (Double, Double, Double)?
    /// 上一次更新有没有用「每个粒子自己估偏移」（运动来源中途换了时开关会变，变了就把两边的偏移状态清掉）
    private var particleOffsetWasActive = false

    /// 这次更新用不用「每个粒子自己估偏移」：用的话返回温度
    var particleOffsetTemperatureInUse: Double? {
        if config.particleOffsetFilter { return max(config.particleOffsetTemperature, 1e-6) }
        guard config.particleOffsetFromMap, config.trackingOdometry == .pdr, config.pinnedConvergedMagWeight == nil,
              let t = field.trackingTemperature, t <= TrackingCalibration.maxTemperature else { return nil }
        return max(t, 1)
    }
    private var obsEma: (Double, Double, Double)?
    /// 混合模式：这次读数相对地图的整体偏移（定到之后才有）
    private var offsetEst: MagneticFeature?
    /// 稳健偏移估计攒的残差（offsetWarmupUpdates > 0 时）
    private var offsetResiduals: [MagneticFeature] = []
    public var currentOffset: MagneticFeature? { offsetEst }
    /// 粒子的加权平均位置（测试用）
    var particleMean: Point2 {
        let m = logw.max() ?? 0
        var w = 0.0, x = 0.0, y = 0.0
        for i in xs.indices { let e = exp(logw[i] - m); w += e; x += e * xs[i]; y += e * ys[i] }
        return w > 0 ? Point2(x / w, y / w) : Point2(0, 0)
    }

    private var travelledCm = 0.0
    private var featureSum = MagneticFeature(total: 0, vertical: 0, horizontal: 0)
    private var featureCount = 0
    private var trustSum = 0.0
    private var magneticWindowHasFreshEvidence = false
    private var coldEvidence = ClusterEvidence()
    private var switchEvidence = ClusterEvidence()
    // Per-step reporting only; never inputs to prediction, convergence or challenger arbitration.
    private enum ClusterGate: String {
        case noUpdate = "no_update", accepted, path, fresh, mapped, mass, confirmation, coverage
        case wallProbe = "wall_probe", wallRetry = "wall_retry", wallReanchor = "wall_reanchor"
        case coast, coastHandoff = "coast_handoff"
    }
    private enum ChallengerGate: String {
        case wallRetry = "wall_retry", near, window, incomparable, evidence, frozen, coverage, path, adopted
    }
    /// UI/CSV consumers opt in; replay scoring and independent challengers need only the original σ.
    public var includeDisplayUncertainty = false
    private struct StepPublication {
        var clusterGate: ClusterGate = .noUpdate
        var challengerGate: ChallengerGate?
        var comparedChallenger: Point2?
        // Reuse this tick's winner (including ties) until the posterior changes.
        var comparedBest: Point2?
    }
    private var stepPublication: StepPublication?
    private var positionChange: MagneticPositionChange?
    private var hasLockedSinceReset = false
    private var latLeftSum = 0.0, latLeftN = 0
    private var latRightSum = 0.0, latRightN = 0
    private var latHeadingSin = 0.0, latHeadingCos = 0.0, latN = 0
    private var updateCount = 0
    private var lastEffectiveRatio = 1.0
    private var coldStart = false
    /// 冷启动定到后换成了跟踪档（`MagneticConfig.trackingAfterColdConvergence`）；换之前的冷启动档存在 `coldProfile`
    public private(set) var trackingAfterCold = false
    private var coldProfile: MagneticConfig?
    /// 已知起点开始，或冷启动定到后已换成跟踪档：可以围着最后一次可靠位置局部找回
    private var trackingAnchored: Bool { startedFromPrior || trackingAfterCold }
    var stableClusterTies = false
    var coldSequenceDiagnostics = false
    private var coldSequence = ColdMagneticSequence()
    private var sequenceHandoffAvailable = true
    private var sequenceHandoffAtCm: Double?
    private(set) var sequenceHandoffOccurred = false
    var sequenceEndpointCount: Int { mappedCells.count }
    var sequenceRetrievalStatus: String {
        if sequenceHandoffOccurred { return "handed_off" }
        guard usesColdSequence || usesSequenceHandoff || (coldSequenceDiagnostics && coldStart) else { return "inactive" }
        return coldSequence.retrievalStatus.rawValue
    }
    var sequenceRetrievalMethod: String {
        sequenceHandoffMethod?.rawValue ?? coldSequence.retrievalMethod.rawValue
    }
    var sequenceSearchIndex: Int? { coldSequence.searchElapsedMs.map { _ in coldSequence.searchIndex } }
    var sequenceSearchPoses: Int { coldSequence.searchedPoses }
    var sequenceSearchElapsedMs: Double? { coldSequence.searchElapsedMs }
    private var sequenceHandoffMethod: ColdMagneticSequence.RetrievalMethod?
    private var usesSequenceHandoff: Bool {
        config.coldSequenceHandoff && coldStart && !hasConverged && !externalPriorApplied
            && (sequenceHandoffAvailable || sequenceHandoffAtCm != nil)
    }

    func sequenceDiagnostics() -> [Point2] {
        guard coldSequenceDiagnostics else { return [] }
        return coldSequence.diagnostics(field: field, endpoints: mappedCells, walkable: walkable, rooms: roomGraph)
    }

    func sequenceAudit(minimumDistanceCm: Double = 0) -> SequenceRetrievalAudit? {
        guard coldSequence.currentDistanceCm >= minimumDistanceCm else { return nil }
        return coldSequence.audit(field: field, endpoints: mappedCells, walkable: walkable, rooms: roomGraph)
    }

    func stampSequenceObservation(motionMs: Int64, magneticMs: Int64) {
        coldSequence.stampObservation(motionMs: motionMs, magneticMs: magneticMs)
    }
    private var usesColdSequence: Bool {
        (config.coldSequenceValidation || config.coldSequenceVeto) && coldStart && !hasConverged && !externalPriorApplied
    }
    private var usesExplicitGlobalSequenceReset: Bool {
        config.coldSequenceValidation
            || ((config.coldSequenceHandoff || config.coldSequenceGlobalResetControl) && !externalPriorApplied)
    }
    private var convergedStreak = 0
    private var hasConverged = false
    private var lowStreak = 0
    private var firstUpdateDone = false
    private var headingUnknown = false
    /// 有磁场数据（并且能走）的格子中心，冷启动撒点和跟丢后注入粒子都只在这里面。
    private var mappedCells: [Point2] = []
    /// 当前认定的位置（簇中心）。跳到远处另一个簇需要连续确认。
    private var committed: Point2?
    private var lastTrackedPosition: Point2?
    private var unsurveyedCoastRooms: Set<Int>?
    private static let coastMaxMappedShare = 0.02
    private static let coastReturnCm = 100.0
    private static let coastOutsideRoomLimitCm = 500.0
    private static let coastTotalLimitCm = 3000.0
    private var coastDistanceCm: Double?
    private var coastHasCoverage = false
    private var coastConfirmUpdates = 0
    private var coastReportCovered = false
    private var coastCoveredCm = 0.0
    private var coastFreshAtCm: Double?
    private var coastOutsideRoomCm = 0.0
    private var coastEntryBlocked = false
    /// 交回跟踪后，在下一次有新鲜、有图的观测更新前，维持推算锚点和不确定度下限。
    private var coastHandoffSigmaCm: Double?
    private var switchStreak = 0
    /// 收敛判定要求「簇的移动和实际走的一致」：上次更新时的簇中心，以及之后累计的平均位移。
    private var lastCenter: Point2?
    private var motionSinceUpdate = Point2.zero
    /// 这次是从已知起点开始的（reset 给了 start）
    public private(set) var startedFromPrior = false
    /// 局部找回：最后一次可靠位置（丢了之后按粒子平均位移一路平移）和之后走过的路
    private var lastGoodFix: Point2?
    private var sinceGoodCm = 0.0
    /// 正在局部找回（已知起点开始、现在没把握、打开了 localRecovery）
    private var recoveringLocally: Bool { config.localRecovery && trackingAnchored && !hasConverged && lastGoodFix != nil }
    /// 局部找回的半径（cm）
    public var localRecoveryRadiusCm: Double? {
        guard recoveringLocally else { return nil }
        return min(config.localRecoveryBaseCm + config.localRecoveryPerCm * sinceGoodCm, config.localRecoveryMaxCm)
    }
    /// 局部找回的中心（只读，测试 / 调试用）
    public var localRecoveryCenter: Point2? { recoveringLocally ? lastGoodFix : nil }
    /// 局部找回没找到、改回全图找的次数
    public private(set) var globalFallbackCount = 0
    /// 正在为远处的簇做跳转确认（keepClusterRequiresNear），这次更新不算「走向丢失」
    private var holdingAgainstFar = false
    /// reset 之后用过外部位置先验（蓝牙粗定位、标签范围、区域观测）。冷启动收敛门只在没用过时生效
    public private(set) var externalPriorApplied = false
    /// 这一轮找位置（冷启动或丢了之后）走过的路（cm），冷启动收敛门的「至少走多远」用
    public private(set) var searchPathCm = 0.0
    /// 冷启动收敛门现在是否在起作用（冷启动、没收敛、没用过外部先验、配置打开了）
    public var coldStartGateActive: Bool {
        coldStart && !hasConverged && !externalPriorApplied && config.coldStartGateEnabled
    }
    /// 现在用的丢失置信度门限（用过外部位置先验之后可以不同，见 `MagneticConfig.lostConfidenceWithExternalPrior`）
    public var effectiveLostConfidence: Double {
        externalPriorApplied ? (config.lostConfidenceWithExternalPrior ?? config.lostConfidence) : config.lostConfidence
    }
    /// 现在是「只靠地磁的冷启动、按配置不报位置」（`MagneticConfig.magOnlyColdStartReports = false`）
    public var magOnlyColdStartSuppressed: Bool {
        !config.magOnlyColdStartReports && coldStart && !hasConverged && !externalPriorApplied
    }

    // MARK: 携带模式

    /// 当前携带模式（`setCarryMode` / `apply` 给的；reset 后回到 unknown，调用方要重新告知）。
    public private(set) var carryMode: CarryMode = .unknown
    /// 携带模式重撒之后还剩多远（cm）不判丢。
    private var lostSuppressRemainingCm = 0.0
    /// 正处在「刚重撒、不判丢」的保护期。
    public var lostSuppressed: Bool { lostSuppressRemainingCm > 0 }
    /// 重撒过几次（诊断 / 测试）。
    public private(set) var respreadCount = 0

    /// 携带模式变了 / 「操作手机」事件：每个粒子的航向偏差和步长比例重新撒开，**粒子位置不动**（不是全图找回），
    /// 之后走 `suppressLostCm` 不判丢（航向整圆撒开后置信度必然先掉，等走一段磁场把航向挑出来）。
    /// 扩展自 `setOdometry` 的做法（来源变了按初始 σ 再撒开），区别是这里可以整圆、多峰、也可以不保留原偏差：
    /// - `spreadDeg` nil：整圆均匀（夹角完全未知：口袋 / 包 / 摆臂）；
    /// - 否则偏差 = (keepBias ? 原偏差 : 0) + 随机选一个 `centersDeg` 里的中心 + N(0, spreadDeg)（通话 ±90° 双峰）；
    /// - 步长比例在原值附近再撒 N(0, scaleSigma ?? config.initialScaleSigma)。
    /// 冷启动（没收敛）时只重撒航向偏差 / 步长比例，**不进**「刚重撒」保护期：保护期里地磁按找位置的强度、不按残差相关长度折算，
    /// 冷启动收敛门的温度是带着这个折算调的，冷启动时进保护期会过度自信地错定（评审；违反「只靠地磁冷启动不报错位置」）。
    public func carryModeChanged(spreadDeg: Double?, centersDeg: [Double] = [0], scaleSigma: Double? = nil,
                                 keepBias: Bool = false, suppressLostCm: Double = 1500) {
        straightHeadingMotion = StraightHeadingMotion()
        guard !xs.isEmpty else { return }
        let centers = centersDeg.isEmpty ? [0.0] : centersDeg
        let ss = scaleSigma ?? config.initialScaleSigma
        for i in 0..<xs.count {
            if let sd = spreadDeg {
                let c = centers[min(Int(rng.uniform() * Double(centers.count)), centers.count - 1)] * Double.pi / 180
                bias[i] = (keepBias ? bias[i] : 0) + c + rng.normal() * sd * Double.pi / 180
            } else {
                bias[i] = (rng.uniform() * 2 - 1) * Double.pi
            }
            scale[i] = min(max(scale[i] + rng.normal() * ss, config.scaleRange.lowerBound), config.scaleRange.upperBound)
        }
        if !(coldStart && !hasConverged) {
            lostSuppressRemainingCm = max(lostSuppressRemainingCm, max(suppressLostCm, 0))
        }
        lowStreak = 0
        clearClusterEvidence()
        respreadCount += 1
    }

    /// 告知携带模式（App 自己的分类器，或 FusionEngine 的事件）。`config.carryModeAdaptive` 关着、不是携带姿态、
    /// 或运动来源是视觉里程计时什么都不做。切分模式参数；`respread` 且携带姿态真的变了（上一个也是携带姿态）才重撒。
    /// 第一次告知不重撒：起点 / 上一轮的航向先验还有效。返回是否重撒了。
    @discardableResult
    public func setCarryMode(_ mode: CarryMode, respread: Bool = true) -> Bool {
        guard config.carryModeAdaptive, mode.isCarryPosture else { return false }
        challenger?.setCarryMode(mode, respread: respread)
        let prev = carryMode
        carryMode = mode
        guard config.applyCarryMode(mode) else { return false }
        guard respread, prev.isCarryPosture, prev != mode else { return false }
        let p = config.carryTable[mode]
        carryModeChanged(spreadDeg: p.headingSpreadDeg, centersDeg: p.headingCentersDeg, scaleSigma: p.initialScaleSigma,
                         keepBias: false, suppressLostCm: p.lostSuppressCm)
        return true
    }

    /// 吃 FusionEngine 的携带模式事件：initial 只切参数；changed 按新模式先验重撒；handled 在原偏差附近撒开。
    /// 混合 PDR 传入 `preserveHeading`：携带夹角由独立的方向先验处理，不重撒地图对齐偏差。
    /// `config.carryModeAdaptive` 关着或运动来源是视觉里程计时什么都不做。返回是否重撒了。
    @discardableResult
    public func apply(_ ev: CarryMotionEvent, preserveHeading: Bool = false) -> Bool {
        guard config.carryModeAdaptive, config.trackingOdometry != .vio else { return false }
        if preserveHeading {
            // Keep mode-dependent magnetic weights and step tuning, but never
            // re-seed map heading from a phone posture on the gait-based path.
            if ev.kind != .handled { _ = setCarryMode(ev.to, respread: false) }
            return false
        }
        challenger.map { _ = $0.apply(ev) }
        switch ev.kind {
        case .initial:
            return setCarryMode(ev.to, respread: false)
        case .changed:
            _ = setCarryMode(ev.to, respread: false)
            carryModeChanged(spreadDeg: ev.headingSpreadDeg, centersDeg: ev.headingCentersDeg, scaleSigma: ev.initialScaleSigma,
                             keepBias: ev.keepBias, suppressLostCm: ev.lostSuppressCm)
            return true
        case .handled:
            guard carryMode.isCarryPosture || ev.to.isCarryPosture else { return false }
            if carryMode != ev.to { _ = setCarryMode(ev.to, respread: false) }
            carryModeChanged(spreadDeg: ev.headingSpreadDeg, centersDeg: ev.headingCentersDeg, scaleSigma: ev.initialScaleSigma,
                             keepBias: ev.keepBias, suppressLostCm: ev.lostSuppressCm)
            return true
        }
    }

    /// 粒子步长比例的加权中位数和加权标准差（在线标定步长 K 用：收敛后走一段，中位数回写当前模式的 K）。
    public func scaleStatistics() -> (median: Double, sigma: Double) {
        guard !xs.isEmpty else { return (1, 0) }
        let mx = logw.max() ?? 0
        var total = 0.0, mean = 0.0
        for i in xs.indices { let w = exp(logw[i] - mx); total += w; mean += w * scale[i] }
        guard total > 0 else { return (1, 0) }
        mean /= total
        var acc = 0.0, med = scale[0]
        for i in scale.indices.sorted(by: { scale[$0] < scale[$1] }) {
            acc += exp(logw[i] - mx)
            if acc >= total / 2 { med = scale[i]; break }
        }
        var v = 0.0
        for i in xs.indices { let w = exp(logw[i] - mx); v += w * (scale[i] - mean) * (scale[i] - mean) }
        return (med, (v / total).squareRoot())
    }

    /// 步长 K 吸收了 `factor` 之后，把每个粒子的步长比例除以同一个 factor：净位移不变，比例回到 1 附近。
    public func absorbStepScale(_ factor: Double) {
        guard factor.isFinite, factor > 0.3, factor < 3 else { return }
        challenger?.absorbStepScale(factor)
        for i in scale.indices {
            scale[i] = min(max(scale[i] / factor, config.scaleRange.lowerBound), config.scaleRange.upperBound)
        }
    }

    public init(field: MagneticFieldMap, walkable: WalkableMap? = nil,
                config: MagneticConfig = .init(), seed: UInt64 = 1) {
        self.field = field
        self.walkable = walkable
        self.config = config
        self.rng = MagRNG(seed: seed)
        challengerSeed = seed &* 0xD1B5_4A32_D192_ED03 &+ 1
        mappedCells = Self.mappedCells(field: field, walkable: walkable)
        rebuildCorridorHeadingMap()
        reset(start: nil)
    }

    static func mappedCells(field: MagneticFieldMap, walkable: WalkableMap?) -> [Point2] {
        var out: [Point2] = []
        for j in 0..<field.rows {
            for i in 0..<field.cols {
                let c = Point2((Double(i) + 0.5) * field.cellCm, (Double(j) + 0.5) * field.cellCm)
                guard field.sample(at: c) != nil else { continue }
                if let w = walkable, !w.isWalkable(c) { continue }
                out.append(c)
            }
        }
        return out
    }

    /// 定位中途地图几何变了（挪了货架 / 墙 / 门、改了通道，NAV-001）：换成新的可走区域和射线模型，不重新开始。
    /// 冷启动撒粒子的范围按新可走区域重算；落进新障碍物里的粒子挪到 2 m 内最近的可走处，挪不了的大幅降权。
    /// 后台挑战者一起换。
    public func replaceGeometry(walkable w: WalkableMap?, raycaster rc: ShelfRaycaster?) {
        clearClusterEvidence()
        walkable = w
        cachedWallClearance = nil
        rebuildCorridorHeadingMap()
        unsurveyedCoastRooms = nil
        raycaster = rc
        clearWallStall()
        mappedCells = Self.mappedCells(field: field, walkable: w)
        coldSequence.reset()
        if sequenceHandoffAtCm != nil { sequenceHandoffAtCm = 0 }
        if let w {
            for i in xs.indices {
                let p = Point2(xs[i], ys[i])
                guard !w.isWalkable(p) else { continue }
                if let q = w.nearestWalkable(to: p, radiusCm: 200) {
                    xs[i] = q.x; ys[i] = q.y
                    forgetResidual(at: i)
                } else {
                    logw[i] -= 20
                }
            }
            normalize()
        }
        challenger?.replaceGeometry(walkable: w, raycaster: rc)
    }

    /// 有磁场数据的面积（m²），冷启动只在这里面找。
    public var mappedAreaM2: Double { Double(mappedCells.count) * field.cellCm * field.cellCm / 10_000 }

    private func resetMagneticHistory() {
        resetResidualHistory()
        ema0 = [Double](repeating: .nan, count: xs.count); ema1 = ema0; ema2 = ema0
        off0 = ema0; off1 = ema0; off2 = ema0
        offP = nil
        particleOffsetWasActive = false
        obsEma = nil
        offsetEst = nil
        offsetResiduals.removeAll()
    }

    private func resetResidualHistory() {
        residualDistanceCm = 0
        residuals = config.correlatedLikelihood.map { Array(repeating: ResidualPair($0), count: xs.count) } ?? []
    }

    private func predictResiduals(_ parameters: CorrelatedResidualModel.Parameters) {
        guard residualDistanceCm > 0, let transition = parameters.transition(distanceCm: residualDistanceCm) else { return }
        for i in residuals.indices {
            residuals[i].vertical.predict(transition)
            residuals[i].horizontal.predict(transition)
        }
        residualDistanceCm = 0
    }

    private func forgetResidual(at index: Int) {
        guard let parameters = config.correlatedLikelihood else { return }
        // Birth is at the relocation, possibly between two magnetic observations.
        predictResiduals(parameters)
        residuals[index] = ResidualPair(parameters)
    }

    private func forgetWalkingOffset(at index: Int) {
        if index < walkingOffsets.count { walkingOffsets[index] = drawWalkingOffset() }
    }

    private func randomPosition() -> Point2 { randomPositionWithAnchor().point }

    /// 随机位置，外加一个保证可走的「锚点」（选中的有数据格子中心；没有时为 nil）。
    /// 格内偏移最多半格，可能落到通道外，调用方可以退回锚点。
    private func randomPositionWithAnchor() -> (point: Point2, anchor: Point2?) {
        // 只在有磁场数据的地方找：没采集过的地方本来就没法用地磁定位
        if !mappedCells.isEmpty {
            let c = mappedCells[min(Int(rng.uniform() * Double(mappedCells.count)), mappedCells.count - 1)]
            let h = field.cellCm / 2
            return (Point2(c.x + (rng.uniform() * 2 - 1) * h, c.y + (rng.uniform() * 2 - 1) * h), c)
        }
        if let w = walkable, let p = w.randomPoint(u1: rng.uniform(), u2: rng.uniform(), u3: rng.uniform()) {
            return (p, p)
        }
        return (Point2(rng.uniform() * field.widthCm, rng.uniform() * field.heightCm), nil)
    }

    /// 重新开始。start 为 nil 时在可走区域（没有通道信息就是整张图）均匀撒点；
    /// 否则以 start 为中心，spreadCm 为 1σ。
    ///
    /// - Parameter headingUnknown: 位置已知但朝向不知道（或冷启动）。此时粒子的航向偏差在整圆上均匀取值。
    /// - Parameter priorFraction: 朝向不知道时，有一部分粒子仍按惯导给的方向（偏差 1σ = `initialHeadingBiasSigmaDeg`），
    ///   其余在整圆上均匀。惯导方向来自罗盘 + 地图朝向时设 0.5 左右；完全没有参考时设 0。
    /// - Parameter walkableTries: 给了 start 时，撒到不可走区域的粒子重新抽几次（0 = 原有行为：直接挪到 3 m 内最近的可走点）。
    ///   撒得很开（例如 Wi-Fi 粗定位，σ 8 m）时用：挪到最近可走点会把粒子堆在通道边上。
    public func reset(start: Point2?, spreadCm: Double = 150, headingUnknown: Bool = false, priorFraction: Double = 0,
                      walkableTries: Int = 0) {
        straightHeadingMotion = StraightHeadingMotion()
        leaveTrackingProfile()
        clearInertialCoast()
        clearClusterEvidence()
        magneticWindowHasFreshEvidence = false
        positionChange = nil
        hasLockedSinceReset = start != nil
        lastTrackedPosition = nil
        coldSequence.reset()
        sequenceHandoffAvailable = true
        sequenceHandoffAtCm = nil
        sequenceHandoffOccurred = false
        sequenceHandoffMethod = nil
        pathSinceResetCm = start == nil ? 0 : 3000     // 已知起点：不用等走够路
        sinceFixCm = 0
        stationaryFrozen = false
        frozenBuffer.removeAll()
        recentTotals = []
        magneticWeight = 1
        coldStart = start == nil
        let blindSequence = coldStart && config.coldSequenceValidation
        self.headingUnknown = (start == nil || headingUnknown)
            && (config.uniformHeadingWhenUnknown || blindSequence || config.compassFreeHeading)
        firstUpdateDone = false
        lowStreak = 0
        let n = max(coldStart ? config.coldStartParticleCount : config.particleCount, 10)
        xs = [Double](repeating: 0, count: n)
        ys = xs
        bias = xs
        walkingOffsets.removeAll()
        walkingOffsetStep = nil
        scale = [Double](repeating: 1, count: n)
        resetMagneticHistory()
        let initialLogWeight = config.correlatedLikelihood == nil ? 0 : -log(Double(n))
        logw = [Double](repeating: initialLogWeight, count: n)
        let globalPriorFraction = blindSequence || config.compassFreeHeading ? 0 : priorFraction
        for i in 0..<n {
            var p: Point2
            if let s = start {
                p = Point2(s.x + rng.normal() * spreadCm, s.y + rng.normal() * spreadCm)
                if let w = walkable {
                    var k = 0
                    while k < walkableTries && !w.isWalkable(p) {
                        p = Point2(s.x + rng.normal() * spreadCm, s.y + rng.normal() * spreadCm)
                        k += 1
                    }
                    if !w.isWalkable(p) { p = w.nearestWalkable(to: p, radiusCm: 300) ?? s }
                }
            } else {
                p = randomPosition()
            }
            xs[i] = min(max(p.x, 0), field.widthCm)
            ys[i] = min(max(p.y, 0), field.heightCm)
            let usePrior = !self.headingUnknown || Double(i) < Double(n) * min(max(globalPriorFraction, 0), 1)
            bias[i] = usePrior ? rng.normal() * config.initialHeadingBiasSigmaDeg * Double.pi / 180
                               : (rng.uniform() * 2 - 1) * Double.pi
            scale[i] = 1 + rng.normal() * config.initialScaleSigma
        }
        travelledCm = 0
        featureSum = MagneticFeature(total: 0, vertical: 0, horizontal: 0)
        featureCount = 0
        trustSum = 0
        committed = start
        startedFromPrior = start != nil
        lastGoodFix = start
        sinceGoodCm = 0
        switchStreak = 0
        holdingAgainstFar = false
        lastCenter = nil
        motionSinceUpdate = .zero
        clearLateral()
        updateCount = 0
        lastEffectiveRatio = 1
        convergedStreak = 0
        hasConverged = !coldStart
        externalPriorApplied = false
        searchPathCm = 0
        carryMode = .unknown
        lostSuppressRemainingCm = 0
        challenger = nil
        duel = ChallengerDuel()
        lastLogEvidence = -.infinity
        lastMappedWeight = 0
        clearWallStall()
    }

    /// 是否已经收敛（有把握）
    public var isConverged: Bool { hasConverged }

    /// 外部判断「现在不在采集过的区域」（例如听到的标签大多不在指纹里）时设为 true：不允许收敛，
    /// 宁可不显示位置，也不在别处「定」一个错的。
    public var convergenceBlocked = false
    /// 有标签约束时（BLEAssist 设）：没有磁场数据的地方不罚。全场只有一小部分采过磁场，重罚会把粒子都推到
    /// 采过的地方，人在没采过的地方时就会「先漂到别处、走几步再被标签拉回来」；标签全场都有，交给标签定。
    public var missingDataPenaltyOverride: Double?
    /// 外部（BLEAssist）给的：当前位置落在几成强标签的范围里；nil = 不知道
    public var externalAgreement: Double?
    /// 当前地磁权重（0…1，adaptiveMagWeight 打开时才变），和它的各项因子（调试 / 日志用）
    public private(set) var magneticWeight = 1.0
    public private(set) var magWeightFactors: (coverage: Double, path: Double, info: Double, agree: Double) = (1, 1, 1, 1)
    private var pathSinceResetCm = 0.0
    /// 上一次定位依据（reset 给了起点、收敛、换成挑战者）之后走过的推算路程（cm），报的不确定度用（见 `ReportedUncertainty`）
    public private(set) var sinceFixCm = 0.0
    private var recentTotals: [Double] = []
    private var weightUpdates = 0

    /// 外部判断「定错了」（例如蓝牙粗定位持续离得很远）：退回没把握的状态，重新找。
    /// 粒子不清空，靠后面的观测和外部粗定位把它们拉回去。
    /// 不做局部找回：最后一次可靠位置就是刚被否定的那个，围着它找等于往回拉。
    /// - Parameter local: true 且是已知起点开始、打开了 localRecovery 时，只在最后一次可靠位置附近找回（和自己丢了一样），
    ///   不全图找；用于外部证据（跟踪时的蓝牙）只说明「不太对」、但不足以否定整个跟踪的情况。
    public func declareLost(local: Bool) {
        guard local, config.localRecovery, trackingAnchored, hasConverged else { declareLost(); return }
        let fix = coastDistanceCm != nil ? committed : (lastGoodFix ?? committed)
        loseTrack()
        lastGoodFix = fix
        sinceGoodCm = 0
    }

    public func declareLost() {
        clearWallStall()
        clearInertialCoast()
        clearMagneticWindow()
        clearClusterEvidence()
        lastTrackedPosition = nil
        leaveTrackingProfile()
        if config.coldSequenceVeto || coldSequenceDiagnostics { coldSequence.reset() }
        if usesExplicitGlobalSequenceReset {
            resetGlobalSequenceSearch()
            return
        }
        if config.correlatedLikelihood != nil { resetResidualHistory() }
        pathSinceResetCm = 0
        searchPathCm = 0
        recentTotals = []
        hasConverged = false
        convergedStreak = 0
        committed = nil
        switchStreak = 0
        holdingAgainstFar = false
        lastGoodFix = nil
        sinceGoodCm = 0
    }

    private func resetGlobalSequenceSearch() {
        reset(start: nil, headingUnknown: true)
        weightUpdates = 0
        magWeightFactors = (1, 1, 1, 1)
        meanMotion = .zero
    }

    /// 运动来源换了（视觉里程计 ↔ 计步）：跟踪配置档换成对应的参数，粒子的航向偏差 / 步长比例按新来源的初始 1σ
    /// 再撒开一些（两路的误差互不相关，之前学到的偏差不能直接沿用）。不是跟踪档（冷启动）或来源没变时什么都不做。
    public func setOdometry(_ o: OdometrySource) {
        guard let cur = config.trackingOdometry, cur != o else { return }
        straightHeadingMotion = StraightHeadingMotion()
        config.applyTrackingOdometry(o)
        let hs = config.initialHeadingBiasSigmaDeg * Double.pi / 180
        for i in 0..<xs.count {
            bias[i] += rng.normal() * hs
            scale[i] = min(max(scale[i] + rng.normal() * config.initialScaleSigma, config.scaleRange.lowerBound),
                           config.scaleRange.upperBound)
        }
    }

    /// 外部给的「粗位置」（蓝牙指纹）：每个粒子按离 `center` 的距离加权（高斯，σ = sigmaCm）。
    /// 还没收敛时再把权重最低的一部分粒子换成撒在 `center` 附近的新粒子（朝向全方向），冷启动几秒就能圈到对的区域。
    /// - Parameter weight: 0...1，收敛后应该给小一点（只当约束，不抢地磁的主导）。
    public func applyPositionPrior(_ center: Point2, sigmaCm: Double, weight: Double, injectFraction: Double = 0) {
        guard !xs.isEmpty, sigmaCm > 0, weight > 0 else { return }
        externalPriorApplied = true
        let s2 = 2 * sigmaCm * sigmaCm
        for i in 0..<xs.count {
            let dx = xs[i] - center.x, dy = ys[i] - center.y
            logw[i] += weight * -(dx * dx + dy * dy) / s2
        }
        if !hasConverged && injectFraction > 0 {
            let m = Int(Double(xs.count) * min(injectFraction, 0.5))
            let order = logw.indices.sorted { logw[$0] < logw[$1] }
            let floorW = logw.max() ?? 0
            for k in order.prefix(m) {
                var p = Point2(center.x + rng.normal() * sigmaCm, center.y + rng.normal() * sigmaCm)
                if let w = walkable, !w.isWalkable(p) { p = w.nearestWalkable(to: p, radiusCm: 300) ?? p }
                xs[k] = min(max(p.x, 0), field.widthCm)
                ys[k] = min(max(p.y, 0), field.heightCm)
                bias[k] = headingUnknown ? (rng.uniform() * 2 - 1) * Double.pi : rng.normal() * config.initialHeadingBiasSigmaDeg * Double.pi / 180
                forgetWalkingOffset(at: k)
                scale[k] = 1 + rng.normal() * config.initialScaleSigma
                logw[k] = floorW - 2          // 新粒子先给一个中等偏低的权重，靠后面的地磁观测说话
                forgetResidual(at: k)
                if k < ema0.count { ema0[k] = .nan; ema1[k] = .nan; ema2[k] = .nan }
                if k < off0.count { off0[k] = .nan; off1[k] = .nan; off2[k] = .nan }
            }
        }
        normalize()
    }

    /// 重尾的「粗位置」观测（Wi-Fi 指纹等，偶尔偏很远）：每个粒子按离 `center` 的距离加 Student-t 对数似然
    /// −(ν+1)/2 · ln(1 + (d/σ)²/ν) × weight。比高斯（applyPositionPrior）宽容：一次离谱的粗定位不会把对的粒子全压掉。
    /// 有效粒子数低了就重采样（不等下一次地磁更新）。
    public func applyRobustPositionPrior(_ center: Point2, sigmaCm: Double, nu: Double = 3, weight: Double = 1) {
        guard !xs.isEmpty, sigmaCm > 0, nu > 0, weight > 0 else { return }
        let inv = 1 / (sigmaCm * sigmaCm * nu), k = weight * (nu + 1) / 2
        for i in 0..<xs.count {
            let dx = xs[i] - center.x, dy = ys[i] - center.y
            logw[i] -= k * log(1 + (dx * dx + dy * dy) * inv)
        }
        normalize()
        lastEffectiveRatio = effectiveCount() / Double(xs.count)
        if lastEffectiveRatio < config.resampleThreshold { resample(to: xs.count) }
    }

    /// 全部粒子的加权平均位置、位置散布（cm，√(σx² + σy²)）和航向偏差的圆周标准差（度），不分簇。
    public func weightedSpread() -> (mean: Point2, spreadCm: Double, headingSpreadDeg: Double) {
        guard !xs.isEmpty else { return (.zero, .infinity, 180) }
        let mx = logw.max() ?? 0
        var sw = 0.0, sx = 0.0, sy = 0.0, sc = 0.0, ss = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx)
            sw += w; sx += w * xs[i]; sy += w * ys[i]; sc += w * cos(bias[i]); ss += w * sin(bias[i])
        }
        let m = Point2(sx / sw, sy / sw)
        var v = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx), dx = xs[i] - m.x, dy = ys[i] - m.y
            v += w * (dx * dx + dy * dy)
        }
        // 圆周标准差 √(−2 ln R)，R = 平均合向量长度
        let r = min(max((sc * sc + ss * ss).squareRoot() / sw, 1e-12), 1)
        return (m, (v / sw).squareRoot(), (-2 * log(r)).squareRoot() * 180 / Double.pi)
    }

    /// 航向偏差的加权直方图（整圆分 `bins` 格，第 k 格 = [−180° + k·360°/bins, …)，和为 1）。诊断用（hpass-eval --diag-out）
    public func headingBiasHistogram(bins: Int = 12) -> [Double] {
        let nb = max(bins, 1)
        var h = [Double](repeating: 0, count: nb)
        guard !xs.isEmpty else { return h }
        let mx = logw.max() ?? 0
        var tot = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx)
            var a = bias[i].truncatingRemainder(dividingBy: 2 * Double.pi)
            if a < -Double.pi { a += 2 * Double.pi } else if a >= Double.pi { a -= 2 * Double.pi }
            h[min(Int((a + Double.pi) / (2 * Double.pi) * Double(nb)), nb - 1)] += w
            tot += w
        }
        return tot > 0 ? h.map { $0 / tot } : h
    }

    /// 标签范围约束：每片听到的标签都要求「人在它 rangeCm 以内」（按信号强弱定，实测 P90：−75 dBm 2.5 m、
    /// −80 3.2 m、−85 5 m、−90 8 m）。磁场平缓的地方几处长得像，粒子会被拉到别处；附近没有这片标签的位置直接被压下去。
    /// 每片标签的惩罚有上限 capLog（标签表个别位置不对、反射，不至于一片就把正确的位置否掉）。
    /// 还没定到时，把一部分最差的粒子撒到最强那片标签的范围里。
    public func applyTagRanges(_ tags: [(position: Point2, rangeCm: Double)], sigmaCm: Double = 150, capLog: Double = 3,
                               weight: Double = 1, injectFraction: Double = 0) {
        guard !xs.isEmpty, !tags.isEmpty, weight > 0 else { return }
        externalPriorApplied = true
        let s2 = 2 * sigmaCm * sigmaCm
        for i in 0..<xs.count {
            var pen = 0.0
            for t in tags {
                let d = ((xs[i] - t.position.x) * (xs[i] - t.position.x) + (ys[i] - t.position.y) * (ys[i] - t.position.y)).squareRoot()
                let e = d - t.rangeCm
                if e > 0 { pen += min(e * e / s2, capLog) }
            }
            logw[i] -= weight * pen
        }
        if !hasConverged && injectFraction > 0, let best = tags.min(by: { $0.rangeCm < $1.rangeCm }) {
            let m = Int(Double(xs.count) * min(injectFraction, 0.5))
            let order = logw.indices.sorted { logw[$0] < logw[$1] }
            let floorW = logw.max() ?? 0
            for k in order.prefix(m) {
                let a = rng.uniform() * 2 * Double.pi, r = best.rangeCm * rng.uniform().squareRoot()
                var p = Point2(best.position.x + cos(a) * r, best.position.y + sin(a) * r)
                if let w = walkable, !w.isWalkable(p) { p = w.nearestWalkable(to: p, radiusCm: 300) ?? p }
                xs[k] = min(max(p.x, 0), field.widthCm)
                ys[k] = min(max(p.y, 0), field.heightCm)
                bias[k] = headingUnknown ? (rng.uniform() * 2 - 1) * Double.pi : rng.normal() * config.initialHeadingBiasSigmaDeg * Double.pi / 180
                forgetWalkingOffset(at: k)
                scale[k] = 1 + rng.normal() * config.initialScaleSigma
                logw[k] = floorW - 2
                forgetResidual(at: k)
                if k < ema0.count { ema0[k] = .nan; ema1[k] = .nan; ema2[k] = .nan }
                if k < off0.count { off0[k] = .nan; off1[k] = .nan; off2[k] = .nan }
            }
        }
        normalize()
    }

    /// 确定的区域观测（读到货架标签、手机贴近蓝牙标签）：区域外的粒子按离区域的距离重罚（上限 capLog），
    /// 并把一部分最差的粒子撒进区域。已经定到、但当前估计离区域超过 relocateCm：说明定错了，先退回没把握，再多撒一些。
    /// - distance: 点到区域的距离（区域内为 0）；sample: 在区域里随机取一点
    /// - Returns: 是否判定为定错并重新定位
    @discardableResult
    public func applyRegion(distance: (Point2) -> Double, sample: () -> Point2, sigmaCm: Double = 80, capLog: Double = 12,
                            injectFraction: Double = 0.3, relocateCm: Double = 300) -> Bool {
        guard !xs.isEmpty else { return false }
        externalPriorApplied = true
        var wsum = 0.0, mx = 0.0, my = 0.0
        let mw = logw.max() ?? 0
        for i in xs.indices { let w = exp(logw[i] - mw); wsum += w; mx += w * xs[i]; my += w * ys[i] }
        let mean = Point2(mx / max(wsum, 1e-12), my / max(wsum, 1e-12))
        var relocated = false
        if hasConverged && distance(mean) > relocateCm { declareLost(); relocated = true }
        let s2 = 2 * sigmaCm * sigmaCm
        for i in xs.indices {
            let d = distance(Point2(xs[i], ys[i]))
            if d > 0 { logw[i] -= min(d * d / s2, capLog) }
        }
        let frac = hasConverged ? 0 : (relocated ? max(injectFraction, 0.5) : injectFraction)
        if frac > 0 {
            let m = Int(Double(xs.count) * min(frac, 0.6))
            let order = logw.indices.sorted { logw[$0] < logw[$1] }
            let top = logw.max() ?? 0
            for k in order.prefix(m) {
                var p = sample()
                if let w = walkable, !w.isWalkable(p) { p = w.nearestWalkable(to: p, radiusCm: 200) ?? p }
                xs[k] = min(max(p.x, 0), field.widthCm)
                ys[k] = min(max(p.y, 0), field.heightCm)
                bias[k] = headingUnknown ? (rng.uniform() * 2 - 1) * Double.pi : rng.normal() * config.initialHeadingBiasSigmaDeg * Double.pi / 180
                forgetWalkingOffset(at: k)
                scale[k] = 1 + rng.normal() * config.initialScaleSigma
                logw[k] = top - 1
                forgetResidual(at: k)
                if k < ema0.count { ema0[k] = .nan; ema1[k] = .nan; ema2[k] = .nan }
                if k < off0.count { off0[k] = .nan; off1[k] = .nan; off2[k] = .nan }
            }
        }
        normalize()
        return relocated
    }

    /// 送入一次惯导位移增量（cm，地图系）和这段时间内最新的磁场特征，返回当前估计。
    ///
    /// - Parameter trust: 这一刻磁场读数可信度 0...1（见 `MagneticTrustMonitor`）。
    ///   可信度低时观测更新的权重按比例缩小，为 0 时这段读数完全不参与；位置预测不受影响。
    /// - Parameter magneticReadingFresh: false 表示这条读数已经用过或超时，等同于传入 nil。
    @discardableResult
    public func step(delta: Point2, feature: MagneticFeature?, trust: Double = 1,
                     lateral: LateralObservation? = nil, magneticReadingFresh: Bool = true,
                     walkingDirection: WalkingDirectionMotion? = nil, recordDiagnostics: Bool = false) -> MagneticEstimate {
        if recordDiagnostics || (includeDisplayUncertainty && config.honestUncertainty) {
            stepPublication = StepPublication()
        }
        defer { stepPublication = nil }
        positionChange = nil
        lastWallHits = nil
        lastWallMotion = nil
        wallObstructedThisStep = false
        wallAnchorBlockedThisStep = false
        wallHeadOnThisStep = nil
        if externalPriorApplied, wallProbe != nil { clearReportedWallStall() }
        if stationaryFrozen {
            frozenBuffer.append((stationaryClockMs, delta, walkingDirection))
            if frozenBuffer.count > 600 { frozenBuffer.removeFirst(frozenBuffer.count - 600) }
        }
        let dist = stationaryFrozen ? 0 : delta.length
        let updatesBefore = updateCount
        if let l = lateral {
            if let v = l.leftCm { latLeftSum += v; latLeftN += 1 }
            if let v = l.rightCm { latRightSum += v; latRightN += 1 }
            latHeadingSin += sin(l.headingRad); latHeadingCos += cos(l.headingRad); latN += 1
        }
        if dist > 0 {
            predict(delta: delta, dist: dist, walkingDirection: walkingDirection)
        }
        advanceInertialCoast(dist: dist)
        if dist > 0 && coastDistanceCm != nil { normalize() }
        if dist > 0 {
            var evidenceMotion = meanMotion
            // 认定的位置跟着粒子的平均位移走
            if coastDistanceCm == nil, let c = committed {
                let p = c + meanMotion
                if let w = activeWallMotionMap {
                    doorSeekFired = false
                    advanceWallAnchor(w, from: c, toward: p, dist: dist)
                    // 找门洞挪过去的那段是改发布点，不是走过的路
                    evidenceMotion = doorSeekFired ? .zero : (committed ?? c) - c
                } else if !config.sustainedClusterEvidence || !hasConverged || isOrdinaryCorrectionClear(from: c, to: p) {
                    committed = p
                }
            }
            motionSinceUpdate = motionSinceUpdate + evidenceMotion
            if config.localRecovery && trackingAnchored && coastDistanceCm == nil {
                // 有把握（且没在走向丢失）时记下可靠位置；否则让它跟着推算走，并累计走过的路
                if hasConverged && lowStreak == 0, let c = committed {
                    lastGoodFix = c
                    sinceGoodCm = 0
                } else if let g = lastGoodFix {
                    lastGoodFix = g + meanMotion
                    sinceGoodCm += dist
                    // 走了这么远还没找回：最后的可靠位置本身可能就是错的（起点给错 / 早就锁错），改回全图找
                    if !hasConverged, let lim = config.localRecoveryGlobalAfterCm, sinceGoodCm >= lim {
                        lastGoodFix = nil
                        sinceGoodCm = 0
                        globalFallbackCount += 1
                        leaveTrackingProfile()
                        if usesExplicitGlobalSequenceReset {
                            resetGlobalSequenceSearch()
                            return publishedEstimate(recordDiagnostics: recordDiagnostics)
                        }
                    }
                }
            }
        }

        // 同一原始读数只能参与一次似然。低可信的新样本可降权打分，但不确认首锁或换簇。
        let observation = feature.flatMap { f in
            magneticReadingFresh && trust.isFinite && trust > 0
                && f.total.isFinite && f.vertical.isFinite && f.horizontal.isFinite ? f : nil
        }
        let freshFeature = trust >= 0.5 ? observation : nil
        if (usesColdSequence || usesSequenceHandoff || (coldSequenceDiagnostics && coldStart)) && !stationaryFrozen {
            coldSequence.collectRanking = coldSequenceDiagnostics || usesSequenceHandoff
            coldSequence.allowCoarseToFine = config.coldSequenceHandoff && config.coldSequenceLargeMapRetrieval
            coldSequence.observe(delta: delta, feature: freshFeature)
        }
        travelledCm += dist
        if config.correlatedLikelihood != nil { residualDistanceCm += dist }
        sinceFixCm += dist
        // 两个滤波器在续航期间也用同样的新鲜读数和距离窗口。没图时主滤波器只跳过打分。
        let duelFeature = coastDistanceCm == nil ? observation : freshFeature
        if let f = duelFeature {
            let t = min(trust, 1)
            featureSum = featureSum + f * t
            trustSum += t
            featureCount += 1
            if freshFeature != nil {
                magneticWindowHasFreshEvidence = true
            }
        }
        // 冷启动时站着不动也要先做一次观测更新：把「全图任何地方」缩小到「磁场长这样的地方」，走起来才有的放矢
        let firstDue = coldStart && !firstUpdateDone && featureCount >= 3
        let due = travelledCm >= config.updateDistanceCm || firstDue
        let mainWindowFresh = magneticWindowHasFreshEvidence  // 磁更新后窗口会清空
        if due && !magneticWindowHasFreshEvidence {
            clearClusterEvidence()
            // 整窗没有读数时，两边都跳过打分，不能靠下一次对决来识别这次断档。
            if featureCount == 0 { duel = ChallengerDuel() }
        }
        if due, config.lateralWeight > 0, raycaster != nil, latN > 0 {
            updateLateral()
        }
        if due, featureCount > 0 {
            if firstDue { firstUpdateDone = true }
            // 特征按可信度加权平均；整体似然再乘以平均可信度
            if trustSum > 1e-6 && (coastDistanceCm == nil || coastHasCoverage) {
                update(feature: featureSum * (1 / trustSum), trust: trustSum / Double(featureCount))
            } else if coastDistanceCm != nil {
                coastConfirmUpdates = 0
            }
            clearMagneticWindow()
        } else if due, coastDistanceCm != nil {
            coastConfirmUpdates = 0
        }
        if due { clearLateral() }
        if config.coldChallenger || challenger != nil {
            runChallenger(delta: stationaryFrozen ? .zero : delta, feature: duelFeature, trust: trust,
                          mainUpdated: updateCount != updatesBefore, mainWindowFresh: mainWindowFresh,
                          walkingDirection: walkingDirection)
        }
        handOffCoastIfReady(hasFreshReading: freshFeature != nil)
        // Wall-stall handling can seed new particles. Keep main's pre-probe σ unless
        // the anchor itself is re-estimated; decorate the final result only after all decisions.
        var e = estimate(reportingUncertainty: true)
        if roomFollowIfPosteriorLeft(dist: dist) { e = estimate(reportingUncertainty: true) }
        if let w = activeWallMotionMap, coastDistanceCm == nil, !externalPriorApplied, dist > 0,
           updateReportedWallStall(w, position: e.position, dist: dist) {
            loseTrack()
            return publishedEstimate(recordDiagnostics: recordDiagnostics)
        }
        if positionChange == .wallStallSidestep { e = estimate(reportingUncertainty: true) }
        e.wallProbeActive = wallProbe != nil
        if e.wallProbeActive { e.uncertaintyCm = max(e.uncertaintyCm, Self.wallProbeRadiusCm) }
        if config.inertialCoast || config.sustainedClusterEvidence || config.wallTangentMotion {
            lastTrackedPosition = e.converged ? e.position : nil
        }
        return publication(e, recordDiagnostics: recordDiagnostics)
    }

    private func clearMagneticWindow() {
        travelledCm = 0
        featureSum = MagneticFeature(total: 0, vertical: 0, horizontal: 0)
        featureCount = 0
        trustSum = 0
        magneticWindowHasFreshEvidence = false
    }

    private func clearClusterEvidence() {
        coldEvidence = ClusterEvidence()
        switchEvidence = ClusterEvidence()
    }

    private func clearInertialCoast() {
        if coastDistanceCm != nil { clearMagneticWindow() }
        coastDistanceCm = nil
        coastHasCoverage = false
        coastConfirmUpdates = 0
        coastReportCovered = false
        coastCoveredCm = 0
        coastFreshAtCm = nil
        coastOutsideRoomCm = 0
        coastEntryBlocked = false
        coastHandoffSigmaCm = nil
    }

    private func restartCoastObservationWindow() {
        clearMagneticWindow()
        challenger?.clearMagneticWindow()
        coastConfirmUpdates = 0
        duel = ChallengerDuel()
    }

    private func coastSegmentIsClear(from a: Point2, to b: Point2) -> Bool {
        guard field.contains(b) else { return false }
        guard let w = walkable else { return true }
        if activeWallMotionMap != nil { return w.wallMotionIsClear(from: a, to: b) }
        return w.isSegmentClear(from: a, to: b) && !(roomGraph?.crossesWithoutDoor(from: a, to: b) ?? false)
    }

    private func isUnsurveyedCoastRoom(at p: Point2, in rooms: RoomGraph) -> Bool {
        guard let room = rooms.roomIndex(at: p), pointInPolygon(p, rooms.rooms[room].polygon) else { return false }
        if unsurveyedCoastRooms == nil { unsurveyedCoastRooms = rooms.unsurveyedRoomIndices(in: field) }
        return unsurveyedCoastRooms?.contains(room) == true
    }

    private func advanceInertialCoast(dist: Double) {
        guard config.inertialCoast, trackingAnchored, hasConverged,
              let rooms = roomGraph, rooms.hasExplicitUnits,
              let start = lastTrackedPosition ?? committed else { clearInertialCoast(); return }
        guard dist > 0 || coastDistanceCm != nil else { return }
        let proposed = dist > 0 ? start + meanMotion : start
        if coastDistanceCm == nil, unsurveyedCoastRooms?.isEmpty == true { return }
        let p: Point2
        if coastSegmentIsClear(from: start, to: proposed) {
            p = proposed
        } else if let w = activeWallMotionMap {
            let slide = w.wallMotionSlide(from: start, toward: proposed, intended: meanMotion)
            p = slide.point.flatMap { field.contains($0) ? $0 : nil } ?? start
            if coastDistanceCm != nil { lastWallMotion?.record(slide) }
            if p == start { wallObstructedThisStep = true }
        } else if config.wallSlide {
            p = [Point2(proposed.x, start.y), Point2(start.x, proposed.y)]
                .first { $0 != start && coastSegmentIsClear(from: start, to: $0) } ?? start
        } else {
            p = start
        }
        if coastDistanceCm == nil {
            if coastEntryBlocked {
                // 总里程耗尽时仍在未采房间，不在下一步立刻开启一轮新的续航。
                if isUnsurveyedCoastRoom(at: p, in: rooms) { return }
                coastEntryBlocked = false
            }
            // 单个缺格不能接管跟踪。报告轨迹实际走入基本未采磁的房间才开始续航；
            // 门口仍在有图的尾部粒子不阻止进入，它们的权重只用于决定何时恢复观测。
            guard p != start, field.contains(start), field.sample(at: p) == nil,
                  isUnsurveyedCoastRoom(at: p, in: rooms) else { return }
            coastDistanceCm = (p - start).length
            coastHandoffSigmaCm = nil
            lowStreak = 0
            switchStreak = 0
            switchEvidence = ClusterEvidence()
            holdingAgainstFar = false
            clearWallStall()
            lastMappedWeight = 0
            lastLogEvidence = -.infinity
            restartCoastObservationWindow()
        } else {
            coastDistanceCm = (coastDistanceCm ?? 0) + dist
            coastOutsideRoomCm = isUnsurveyedCoastRoom(at: p, in: rooms) ? 0 : coastOutsideRoomCm + dist
            let reportCovered = field.sample(at: p) != nil
            if reportCovered && coastReportCovered {
                coastCoveredCm += (p - start).length
            } else {
                coastCoveredCm = 0
                coastFreshAtCm = nil
            }
            coastReportCovered = reportCovered
            let covered = hasMeaningfulMappedWeight()
            if covered != coastHasCoverage {
                // 不把覆盖恢复前后的读数混成一次更新；比较双方仍使用同一窗口。
                restartCoastObservationWindow()
                coastHasCoverage = covered
            }
        }
        committed = p
    }

    private func handOffCoastIfReady(hasFreshReading: Bool) {
        guard let distance = coastDistanceCm, !stationaryFrozen else { return }
        var returnedToCoverage = false
        if coastReportCovered && hasFreshReading {
            if let first = coastFreshAtCm, coastCoveredCm - first <= 2 * Self.coastReturnCm {
                // 两次新读数之间至少走一个正常更新间隔；同一位置的高频采样不凑次数。
                returnedToCoverage = coastCoveredCm >= Self.coastReturnCm
                    && coastCoveredCm - first >= config.updateDistanceCm
            } else {
                coastFreshAtCm = coastCoveredCm
            }
        }
        let exhausted = distance >= Self.coastTotalLimitCm
        guard returnedToCoverage || coastOutsideRoomCm >= Self.coastOutsideRoomLimitCm || exhausted else { return }
        // 覆盖只是恢复跟踪的许可，不是位置观测。保留本拍的惯导锚点；
        // 不把续航窗口的读数带入下一拍，也不把交接记成磁重锚。
        let sigma = coastSigmaCm
        restartCoastObservationWindow()
        clearInertialCoast()
        coastEntryBlocked = exhausted
        coastHandoffSigmaCm = sigma
        lastCenter = committed
        motionSinceUpdate = .zero
    }

    private var coastSigmaCm: Double { (coastDistanceCm ?? 0) * max(0.15, config.reportScaleSigma) }
    private var coastRadiusCm: Double { min(config.clusterRadiusCm, 250, 50 + 2 * coastSigmaCm) }

    /// 预测先验中有地图的权重占比（不是粒子数量，也不要求报告点本身有图）。
    private func hasMeaningfulMappedWeight() -> Bool {
        guard let maxLogWeight = logw.max(), maxLogWeight.isFinite else { return false }
        let threshold = Self.coastMaxMappedShare * logw.reduce(0.0) { $0 + exp($1 - maxLogWeight) }
        var mapped = 0.0
        for i in xs.indices {
            if logw[i].isFinite, field.sample(at: Point2(xs[i], ys[i])) != nil {
                mapped += exp(logw[i] - maxLogWeight)
                if mapped > threshold { return true }
            }
        }
        return false
    }

    private func confirmCoastReanchor() {
        guard let c = committed else { return }
        let candidate = cluster(from: c)
        let supported = lastMappedWeight > Self.coastMaxMappedShare && candidate.mass >= 0.6
            && candidate.center.distance(to: c) <= coastRadiusCm
            && coastSegmentIsClear(from: c, to: candidate.center)
            && field.sample(at: candidate.center) != nil
        coastConfirmUpdates = supported ? coastConfirmUpdates + 1 : 0
        guard coastConfirmUpdates >= 2, !stationaryFrozen else { return }
        // 保留 c 当种子：本拍 estimate() 会得到上面已经检查过的同一个簇中心。
        lastGoodFix = candidate.center
        sinceGoodCm = 0
        sinceFixCm = 0
        lastCenter = candidate.center
        motionSinceUpdate = .zero
        if config.sustainedClusterEvidence { committed = candidate.center }
        positionChange = .coastReanchor
        clearInertialCoast()
    }

    private func clearLateral() {
        latLeftSum = 0; latLeftN = 0; latRightSum = 0; latRightN = 0
        latHeadingSin = 0; latHeadingCos = 0; latN = 0
    }

    /// 横向距离观测：每个粒子在自己位置、自己的行进方向上射线投射，与实测的左右距离比较。
    private func updateLateral() {
        guard let rc = raycaster else { return }
        let left = latLeftN > 0 ? latLeftSum / Double(latLeftN) : nil
        let right = latRightN > 0 ? latRightSum / Double(latRightN) : nil
        guard left != nil || right != nil else { return }
        let heading = atan2(latHeadingSin, latHeadingCos)
        let maxCm = config.lateralMaxCm
        let nu = 4.0
        func t(_ d2: Double) -> Double { -(nu + 1) / 2 * log(1 + d2 / nu) }
        func side(_ measured: Double?, _ predicted: Double?) -> Double {
            switch (measured, predicted) {
            case let (m?, p?):
                let sigma = config.lateralSigmaCm + 0.15 * p
                let d = (m - p) / sigma
                return t(d * d)
            case (_?, nil): return -2           // 实测有墙，模型里这个位置前方没墙
            case (nil, let p?): return p < maxCm * 0.7 ? -1 : 0   // 模型里该有墙，实测没看到（可能被视野挡了，轻罚）
            default: return 0
            }
        }
        for i in 0..<xs.count {
            let h = heading + bias[i]
            let (pl, pr) = rc.lateral(from: Point2(xs[i], ys[i]), headingRad: h, maxCm: maxCm)
            logw[i] += config.lateralWeight * (side(left, pl) + side(right, pr)) / config.likelihoodTemperature
        }
        normalize()
        let neff = effectiveCount()
        lastEffectiveRatio = neff / Double(xs.count)
        if lastEffectiveRatio < config.resampleThreshold { resample(to: xs.count) }
    }

    // MARK: 预测

    private var meanMotion = Point2.zero

    private var wallBlockedCm = 0.0
    private var wallBlockedUpdates = 0
    private var wallRetryRemainingCm = 0.0
    private var wallRetryMotion = Point2.zero
    private var wallRetryExhausted = false
    private var wallClearCm = 0.0
    private var wallObstructedThisStep = false
    private var wallAnchorBlockedThisStep = false
    private var wallBlockedShare = 0.0
    private var wallAnchorCourse: Point2?
    private var wallLaneStrides: [WallLaneStride] = []
    private var wallLaneMinMass = 0.0
    private var reportedStallStart: Point2?
    private var reportedStallCm = 0.0
    private var wallHeadOnThisStep: (course: Point2, tangent: Point2)?
    private var reportedHeadOnCourse: Point2?
    private var reportedHeadOnCm = 0.0
    private var reportedHeadOnUpdates = 0
    private var triedWallFlanks = false
    private struct WallCornerPass {
        let origin: Point2, launch: Point2, side: Point2, course: Point2
        let room: Int
        let expiresAtCm: Double
    }
    private var cornerPass: WallCornerPass?
    private var triedCornerPass = false
    private struct WallProbe {
        let startedAtCm: Double
        let origin: Point2
        let alternate: Point2?
        var magneticWins = 0
    }
    private var wallProbe: WallProbe?
    private static let wallProbeRadiusCm = 100.0

    private var activeWallMotionMap: WalkableMap? {
        guard config.wallTangentMotion, hasConverged, config.trackingOdometry != .vio,
              let w = walkable, w.wallMotionFaces != nil else { return nil }
        return w
    }

    private func wallMotionIsClear(_ map: WalkableMap, from a: Point2, to b: Point2) -> Bool {
        field.contains(b) && map.wallMotionIsClear(from: a, to: b)
    }

    private func advanceWallAnchor(_ w: WalkableMap, from c: Point2, toward p: Point2, dist: Double) {
        let clear = wallMotionIsClear(w, from: c, to: p)
        let course = wallAnchorCourse ?? meanMotion
        let nominal = c + course
        // The post-penalty mean can be nearly zero (or dominated by a different
        // cluster). Look for contact using the intended course near the reporting
        // anchor when the weighted update stalls, not a zero-length probe.
        let nearStopped = meanMotion.length < 0.35 * dist
        let nominalBlocked = (!clear || nearStopped) && course.length >= 1
            && !wallMotionIsClear(w, from: c, to: nominal)
        var localGrazingBlock = false
        if nominalBlocked || !clear {
            let shift = !externalPriorApplied && wallRetryRemainingCm > 0 ? 50.0 : nil
            let slide = w.wallMotionSlide(from: c, toward: nominalBlocked ? nominal : p, intended: course,
                                         retryShiftCm: shift)
            lastWallMotion?.record(slide)
            wallObstructedThisStep = true
            if let q = slide.point, field.contains(q) {
                committed = q
            } else if nominalBlocked, config.wallSupportedLaneMotion, !externalPriorApplied, wallProbe == nil,
                      slide.contact.obstacle == .wall, slide.contact.approach == .headOn,
                      let tangent = slide.contact.tangent, let intended = wallAnchorCourse,
                      let q = w.supportedWallLaneStep(from: c, reportedAt: lastTrackedPosition ?? c,
                                                     intended: intended, tangent: tangent, dist: dist,
                                                     strides: wallLaneStrides, minMass: wallLaneMinMass),
                      field.contains(q) {
                lastWallMotion?.lateralAttempted = true
                committed = q
            } else {
                if clear { committed = p }
                wallAnchorBlockedThisStep = nearStopped || !clear
                localGrazingBlock = slide.contact.approach == .grazing
                if wallAnchorBlockedThisStep,
                   config.wallCornerRecovery || config.wallFlankProposals || config.wallCornerPassMotion,
                   slide.contact.obstacle == .wall,
                   slide.contact.approach == .headOn, let tangent = slide.contact.tangent,
                   let intended = wallAnchorCourse {
                    wallHeadOnThisStep = (intended * (1 / intended.length), tangent)
                }
            }
        } else {
            committed = p
        }
        // 发布点这一步几乎没动（被墙顶住）：沿墙找门洞。用全部粒子的 PDR 意图方向，锚点附近的粒子可能已经走光了。
        // 沿墙滑开不算前进：只看沿 PDR 意图方向走了多少
        let forwardCm = intendedCourse.length >= 1
            ? ((committed ?? c) - c).dot(intendedCourse * (1 / intendedCourse.length)) : dist
        if config.wallDoorSeek, !externalPriorApplied, forwardCm < 0.35 * dist,
           let q = doorSeekTarget(w, from: c, course: intendedCourse) {
            lastWallMotion?.lateralAttempted = true
            wallObstructedThisStep = true
            // 顶在同一面墙下的粒子也是同一个沿墙方向的误差：一起平移到门前（路径要通），别的粒子不动
            let offset = q - c
            for i in xs.indices {
                let p = Point2(xs[i], ys[i])
                guard p.distance(to: c) <= 150, w.wallMotionIsClear(from: p, to: p + offset),
                      !w.wallMotionIsClear(from: p, to: p + intendedCourse * (100 / intendedCourse.length)) else { continue }
                xs[i] = p.x + offset.x
                ys[i] = p.y + offset.y
            }
            reanchorAfterWallStall(at: q, reason: .wallStallReanchor)
            doorSeekFired = true
            return
        } else if forwardCm >= 0.35 * dist {
            doorSeekStreak = 0
        }
        lastWallMotion?.belowGlobalRetryGate = localGrazingBlock && wallBlockedShare < 0.9
        if !externalPriorApplied {
            updateWallStall(blockedShare: wallBlockedShare, dist: dist, tangentRetry: true,
                            localGrazingBlock: localGrazingBlock)
        }
    }

    private func updateReportedWallStall(_ w: WalkableMap, position: Point2, dist: Double) -> Bool {
        let start = reportedStallStart ?? lastTrackedPosition ?? position
        if positionChange != nil { cornerPass = nil }
        if positionChange != nil || position.distance(to: start) >= 30
            || (!wallObstructedThisStep && wallProbe == nil) {
            clearReportedWallStall()
            return false
        }
        reportedStallStart = start
        reportedStallCm += dist
        if let probe = wallProbe {
            // Give magnetic recovery another 5 m of walking, not 1.5 m from first contact.
            return pathSinceResetCm - probe.startedAtCm >= 500
        }
        if let hit = wallHeadOnThisStep {
            // Use the anchor-local map-frame course; raw compass-free PDR is not map-aligned.
            if let first = reportedHeadOnCourse, first.dot(hit.course) >= cos(Double.pi / 6) {
                reportedHeadOnCm += dist
                reportedHeadOnUpdates += 1
            } else {
                reportedHeadOnCourse = hit.course
                reportedHeadOnCm = dist
                reportedHeadOnUpdates = 1
            }
        } else {
            reportedHeadOnCourse = nil
            reportedHeadOnCm = 0
            reportedHeadOnUpdates = 0
        }
        if config.wallCornerPassMotion, !triedCornerPass, cornerPass == nil, reportedStallCm < 150,
           reportedHeadOnCm >= 50, reportedHeadOnUpdates >= 2,
           let hit = wallHeadOnThisStep, let c = committed, let room = w.rooms?.roomIndex(at: c) {
            triedCornerPass = true
            if let launch = wallCornerLaunch(w, from: c, reportedAt: position, tangent: hit.tangent,
                                             forward: hit.course * 150) {
                let offset = launch - c
                cornerPass = WallCornerPass(origin: c, launch: launch, side: offset * (1 / offset.length),
                                            course: hit.course, room: room,
                                            expiresAtCm: pathSinceResetCm + Self.wallProbeRadiusCm)
            }
        }
        if reportedStallCm >= 150, let c = committed, field.contains(c), w.isWalkable(c) {
            if config.wallCornerRecovery, reportedHeadOnCm >= 150, reportedHeadOnUpdates >= 2, let hit = wallHeadOnThisStep {
                let forward = hit.course * 150
                // Reanchor along the wall face, not through the corner.
                // The next PDR updates (not this correction) advance along the clear lane.
                if let launch = wallCornerLaunch(w, from: c, reportedAt: position,
                                                tangent: hit.tangent, forward: forward) {
                    reanchorAfterWallStall(at: launch, reason: .wallStallSidestep)
                    seedWallProbe(w, at: launch, forward: forward)
                    return false
                }
            }
            seedWallProbe(w, at: c)
        }
        return false
    }

    private func wallCornerLaunch(_ w: WalkableMap, from c: Point2, reportedAt position: Point2,
                                  tangent: Point2, forward: Point2) -> Point2? {
        guard let rooms = w.rooms, rooms.hasExplicitUnits, let room = rooms.roomIndex(at: c),
              rooms.roomIndex(at: position) == room,
              !wallMotionIsClear(w, from: c, to: c + forward) else { return nil }
        let radius = Self.wallProbeRadiusCm
        let count = Int(ceil(radius / (w.cellCm * 0.5)))
        var unique: Point2?
        for sign in [-1.0, 1.0] {
            for i in 1...count {
                let q = c + tangent * (sign * min(radius, Double(i) * w.cellCm * 0.5))
                let next = q + forward
                guard q.distance(to: position) <= radius + 1e-6, rooms.roomIndex(at: q) == room,
                      rooms.roomIndex(at: next) == room,
                      wallMotionIsClear(w, from: c, to: q),
                      wallMotionIsClear(w, from: position, to: q),
                      wallMotionIsClear(w, from: q, to: next) else { continue }
                if unique != nil { return nil }   // Don't guess at an ambiguous two-sided detour.
                unique = q
                break
            }
        }
        return unique
    }

    // A clear launch for the anchor isn't necessarily clear for a particle a few
    // cells away. Validate its own two legs; only spend this tick on the first leg.
    private func cornerPassStep(_ pass: WallCornerPass, in w: WalkableMap, from p: Point2,
                                intended: Point2, budget: Double) -> Point2? {
        let length = intended.length
        let offset = (pass.launch - p).dot(pass.side)
        guard budget > 0, length >= 1, offset > 0, offset <= Self.wallProbeRadiusCm + 1e-6,
              p.distance(to: pass.origin) <= Self.wallProbeRadiusCm + 1e-6,
              intended.dot(pass.course) >= cos(Double.pi / 6) * length,
              let rooms = w.rooms, rooms.roomIndex(at: p) == pass.room else { return nil }
        let lane = p + pass.side * offset
        let ahead = lane + intended * (150 / length)
        let step = p + pass.side * min(offset, length, budget)
        guard rooms.roomIndex(at: lane) == pass.room, rooms.roomIndex(at: ahead) == pass.room,
              rooms.roomIndex(at: step) == pass.room,
              wallMotionIsClear(w, from: pass.origin, to: p),
              wallMotionIsClear(w, from: p, to: step),
              wallMotionIsClear(w, from: p, to: lane),
              wallMotionIsClear(w, from: lane, to: ahead) else { return nil }
        return step
    }

    private func seedWallProbe(_ w: WalkableMap, at c: Point2, forward: Point2? = nil) {
        cornerPass = nil
        let radius = Self.wallProbeRadiusCm
        let order = logw.indices.sorted { logw[$0] == logw[$1] ? $0 < $1 : logw[$0] > logw[$1] }
        let count = max(1, xs.count / 5)
        let survivors = order.dropLast(count)
        let maxWeight = logw[order[0]]
        var home: [Int] = [], other: [Int] = []
        var homeMass = 0.0, otherMass = 0.0
        var alternate: Point2?
        for i in survivors {
            let p = Point2(xs[i], ys[i])
            guard p.distance(to: c) <= radius, w.isWalkable(p) else { continue }
            let weight = exp(logw[i] - maxWeight)
            if w.wallMotionIsClear(from: c, to: p) {
                home.append(i)
                homeMass += weight
            } else if forward == nil {
                if alternate == nil {
                    let contact = w.wallMotionContact(from: c, toward: p, intended: p - c)
                    guard contact.obstacle == .wall, contact.tangent != nil else { continue }
                    alternate = p
                }
                if let a = alternate, w.wallMotionIsClear(from: a, to: p) {
                    other.append(i)
                    otherMass += weight
                }
            }
        }
        // Do not create an opposite-side hypothesis from a wall alone: the
        // surviving local posterior must genuinely support both sides.
        let countSupport = min(home.count, other.count) >= max(2, count / 2)
            && Double(min(home.count, other.count)) >= 0.2 * Double(home.count + other.count)
        if !countSupport && min(homeMass, otherMass) < 0.12 * (homeMass + otherMass) { alternate = nil }
        for i in order.suffix(count) { logw[i] = -.infinity }
        normalize()
        let seedShare = Double(count) / Double(xs.count)
        let spread = forward == nil ? radius : min(radius, w.cellCm * 0.5)
        for i in survivors { logw[i] += log1p(-seedShare) }
        for (sample, i) in order.suffix(count).enumerated() {
            let toOther = alternate != nil && sample.isMultiple(of: 2)
            let base = toOther ? (alternate ?? c) : c
            let pool = toOther ? other : home
            let donors = pool.isEmpty ? Array(survivors.prefix(1)) : Array(pool.prefix(16))
            let donor = donors[min(Int(rng.uniform() * Double(donors.count)), donors.count - 1)]
            var point = base
            for _ in 0..<12 {
                let angle = 2 * Double.pi * rng.uniform()
                let p = c + Point2(cos(angle), sin(angle)) * (spread * rng.uniform().squareRoot())
                guard wallMotionIsClear(w, from: base, to: p),
                      forward.map({ wallMotionIsClear(w, from: p, to: p + $0) }) ?? true,
                      !toOther || !w.wallMotionIsClear(from: c, to: p) else { continue }
                point = p
                break
            }
            xs[i] = point.x; ys[i] = point.y
            bias[i] = bias[donor]; scale[i] = scale[donor]
            if i < walkingOffsets.count { walkingOffsets[i] = walkingOffsets[donor] }
            logw[i] = -log(Double(xs.count))
            forgetWallProbeHistory(at: i)
        }
        stepPublication?.comparedBest = nil // Probe seeding changed the posterior after the cluster comparison.
        wallProbe = WallProbe(startedAtCm: pathSinceResetCm, origin: c, alternate: alternate)
        lowStreak = 0
    }

    private func forgetWallProbeHistory(at i: Int) {
        forgetResidual(at: i)
        if i < ema0.count { ema0[i] = .nan; ema1[i] = .nan; ema2[i] = .nan }
        if i < off0.count { off0[i] = .nan; off1[i] = .nan; off2[i] = .nan }
    }

    // Use the change in *magnetic* evidence on each side, not the weight increase
    // from an opposite-side particle merely avoiding a motion collision.
    private func wallProbeMagneticChoice(_ scores: [Double?], multiplier: Double) -> Point2? {
        guard magneticWindowHasFreshEvidence, var probe = wallProbe, let alternate = probe.alternate,
              let w = activeWallMotionMap, let c = committed, !externalPriorApplied else { return nil }
        var groups: [[Int]] = [[], []]
        for i in xs.indices where scores[i]?.isFinite == true && logw[i].isFinite {
            let p = Point2(xs[i], ys[i])
            guard p.distance(to: probe.origin) <= Self.wallProbeRadiusCm,
                  p.distance(to: lastTrackedPosition ?? c) <= Self.wallProbeRadiusCm else { continue }
            if w.wallMotionIsClear(from: c, to: p) {
                groups[0].append(i)
            } else if w.wallMotionIsClear(from: alternate, to: p) {
                groups[1].append(i)
            }
        }
        func evidence(_ indices: [Int], useScore: Bool) -> (mass: Double, peak: Int)? {
            func value(_ i: Int) -> Double { logw[i] + (useScore ? multiplier * (scores[i] ?? 0) : 0) }
            guard let peak = indices.max(by: { value($0) < value($1) }) else { return nil }
            let top = value(peak)
            return (top + log(indices.reduce(0.0) { $0 + exp(value($1) - top) }), peak)
        }
        guard let homeBefore = evidence(groups[0], useScore: false),
              let otherBefore = evidence(groups[1], useScore: false),
              let homeAfter = evidence(groups[0], useScore: true),
              let otherAfter = evidence(groups[1], useScore: true),
              (otherAfter.mass - otherBefore.mass) - (homeAfter.mass - homeBefore.mass) >= log(2),
              otherAfter.mass - homeAfter.mass >= log(2) else {
            wallProbe?.magneticWins = 0
            return nil
        }
        probe.magneticWins += 1
        wallProbe = probe
        guard probe.magneticWins >= 2, !stationaryFrozen else { return nil }
        return Point2(xs[otherAfter.peak], ys[otherAfter.peak])
    }

    private var tryingWallLocally: Bool {
        config.wallStallRecovery && !externalPriorApplied && !wallRetryExhausted
            && (wallBlockedCm > 0 || wallRetryRemainingCm > 0)
    }

    private func clearWallStall() {
        cornerPass = nil
        clearReportedWallStall()
        clearWallRetry()
    }

    private func clearReportedWallStall() {
        reportedStallStart = nil
        reportedStallCm = 0
        reportedHeadOnCourse = nil
        reportedHeadOnCm = 0
        reportedHeadOnUpdates = 0
        triedWallFlanks = false
        triedCornerPass = false
        wallProbe = nil
    }

    private func clearWallRetry() {
        wallBlockedCm = 0
        wallBlockedUpdates = 0
        wallRetryRemainingCm = 0
        wallRetryMotion = .zero
        wallRetryExhausted = false
        wallClearCm = 0
    }

    private func updateWallStall(blockedShare: Double, dist: Double, tangentRetry: Bool,
                                 localGrazingBlock: Bool = false) {
        let blocked = blockedShare >= 0.9 || localGrazingBlock
        if wallRetryRemainingCm > 0 {
            wallRetryRemainingCm = max(0, wallRetryRemainingCm - dist)
            wallRetryMotion = wallRetryMotion + meanMotion
            if !blocked && wallRetryMotion.length >= 75 {
                clearWallRetry()
            } else if wallRetryRemainingCm == 0 {
                // 局部重试未恢复：允许后台全图搜索再凭新观测竞争，不直接搬走正在报告的粒子。
                wallRetryExhausted = true
            }
        } else if wallRetryExhausted {
            // 同一次贴墙只局部重试一次；确实重新走起来后才重新武装。
            wallClearCm = !blocked && meanMotion.length >= 0.35 * dist ? wallClearCm + dist : 0
            if wallClearCm >= 100 { clearWallRetry() }
        } else {
            wallBlockedCm = blocked ? wallBlockedCm + dist : 0
            wallBlockedUpdates = blocked ? wallBlockedUpdates + 1 : 0
            if tangentRetry {
                guard wallBlockedUpdates >= 2, wallBlockedCm >= 50 else { return }
                // 下一拍仅给有可信切线的受阻粒子试同侧横移，不把迎面撞墙改成随机转身。
            } else {
                guard wallBlockedCm >= 100 else { return }
                // #98: 只重撒运动参数，位置、权重及当前位置的匹配历史不动。
                for i in xs.indices {
                    bias[i] = (rng.uniform() * 2 - 1) * Double.pi
                    scale[i] = min(max(1 + rng.normal() * config.initialScaleSigma, config.scaleRange.lowerBound),
                                   config.scaleRange.upperBound)
                }
            }
            wallRetryRemainingCm = 250
            wallRetryMotion = .zero
            lowStreak = 0
        }
    }

    /// 房间约束打开且可走区域带房间图时的房间图
    private var roomGraph: RoomGraph? { config.roomConstraints ? walkable?.rooms : nil }

    private func drawWalkingOffset() -> WalkingDraw {
        WalkingDraw(quantile: rng.uniform(), priorNormal: rng.normal(), turnNormal: rng.normal())
    }

    private func updateWalkingOffsets(_ motion: WalkingDirectionMotion) {
        if walkingOffsets.count != xs.count || (walkingOffsetStep.map { motion.stepCount < $0 } ?? false) {
            walkingOffsets = xs.map { _ in drawWalkingOffset() }
        } else if motion.sigmaRad > 0, motion.stepCount != walkingOffsetStep {
            for i in walkingOffsets.indices {
                walkingOffsets[i].turnNormal = 0.6 * walkingOffsets[i].turnNormal + 0.8 * rng.normal()
            }
        }
        walkingOffsetStep = motion.stepCount
    }

    private func predict(delta: Point2, dist: Double, walkingDirection: WalkingDirectionMotion?) {
        let stepStartCm = pathSinceResetCm
        pathSinceResetCm += dist
        if !hasConverged { searchPathCm += dist }
        if lostSuppressRemainingCm > 0 { lostSuppressRemainingCm = max(0, lostSuppressRemainingCm - dist) }
        var mx = 0.0, my = 0.0, mw = 0.0
        let distM = dist / 100
        let frac = hasConverged ? (config.convergedPositionNoiseFraction ?? config.positionNoiseFraction) : config.positionNoiseFraction
        let posSigma = frac * dist + config.positionNoiseFloorCm
        let biasWalk = config.headingBiasWalkDegPerM * Double.pi / 180 * distM.squareRoot()
        let scaleWalk = config.scaleWalkPerM * distM.squareRoot()
        let hs = config.corridorHeadingSigmaDeg * Double.pi / 180
        let walkSigma = walkingDirection?.sigmaRad ?? 0
        let walkPrior = walkingDirection?.prior
        let hasWalkUncertainty = walkSigma > 0 || walkPrior != nil
        if hasWalkUncertainty, let motion = walkingDirection {
            updateWalkingOffsets(motion)
        } else if walkingOffsetStep != nil {
            walkingOffsets.removeAll()
            walkingOffsetStep = nil
        }
        let confidentDirection = walkSigma <= FusionMath.radians(35) && walkPrior == nil
        let useHeading = confidentDirection && config.corridorHeadingWeight > 0 && dist >= 10
        let corridor = coastDistanceCm == nil && config.trackingOdometry != .vio ? corridorHeadingMap : nil
        let useCorridor = confidentDirection && corridor != nil && straightHeadingMotion.observe(delta, distance: dist)
        if corridor == nil || !confidentDirection { straightHeadingMotion = StraightHeadingMotion() }
        let rawAngle = useCorridor ? atan2(delta.y, delta.x) : 0
        let wallMotion = activeWallMotionMap
        let monitorWall = (config.wallStallRecovery || wallMotion != nil) && hasConverged && !externalPriorApplied && walkable != nil
            && coastDistanceCm == nil
        let weighGeometry = monitorWall || wallMotion != nil
        var clearance: WallClearancePrior?
        if config.wallClearancePrior, monitorWall, let w = wallMotion, w.rooms?.hasExplicitUnits == true {
            if cachedWallClearance == nil { cachedWallClearance = WallClearancePrior(w) }
            clearance = cachedWallClearance
        }
        let priorMax = weighGeometry ? (logw.max() ?? 0) : 0
        var priorMass = 0.0, blockedMass = 0.0, obstructedMass = 0.0
        let countWallHits = captureWallHits
        var wallHits = 0
        var courseSum = Point2.zero, courseMass = 0.0
        var allCourseSum = Point2.zero, allCourseMass = 0.0
        var diagnostic = countWallHits && wallMotion != nil ? WallMotionDiagnostic() : nil
        var diagnosticPrior = -1.0
        let anchor = wallMotion == nil ? nil : committed
        let pass = cornerPass.flatMap { candidate -> WallCornerPass? in
            guard config.wallCornerPassMotion, monitorWall, wallProbe == nil, let anchor,
                  anchor.distance(to: candidate.origin) <= Self.wallProbeRadiusCm + 1e-6,
                  wallMotion?.rooms?.roomIndex(at: anchor) == candidate.room else { return nil }
            return candidate
        }
        var usedCornerPass = false
        let collectWallLanes = config.wallSupportedLaneMotion && monitorWall && wallProbe == nil
            && wallMotion?.rooms?.hasExplicitUnits == true && anchor != nil
        wallLaneStrides.removeAll(keepingCapacity: true)
        // The report has failed to advance for a step. Only retry particles which
        // now hit a wall head-on again, with a course consistent with that contact.
        let flankCourse = config.wallFlankProposals && monitorWall && wallMotion != nil && wallProbe == nil
            && reportedHeadOnCm >= 50 && !triedWallFlanks ? reportedHeadOnCourse : nil
        for i in 0..<xs.count {
            let prior = weighGeometry ? exp(logw[i] - priorMax) : 0
            var blocked = false
            var hitGeometry = false
            bias[i] += rng.normal() * biasWalk
            scale[i] = min(max(scale[i] + rng.normal() * scaleWalk, config.scaleRange.lowerBound), config.scaleRange.upperBound)
            let old = Point2(xs[i], ys[i])
            // WalkingDirection uses atan2(dx,dy); Particle xy rotation has the opposite sign.
            var walkRotation = 0.0
            if hasWalkUncertainty {
                let draw = walkingOffsets[i]
                walkRotation = -(draw.turnNormal * walkSigma
                                 + (walkPrior?.residual(quantile: draw.quantile, normal: draw.priorNormal) ?? 0))
            }
            if useCorridor, let corridor, let w = walkable, let rooms = w.rooms,
               let axis = corridor.axis(at: old, rooms: rooms) {
                // PF bias rotates the xy vector counterclockwise, so add (axis − course).
                let error = CorridorHeadingMap.axisDifference(axis - rawAngle - bias[i])
                if abs(error) <= .pi / 4 {
                    let change = error * min(0.55 * distM, 0.30)
                    let angle = rawAngle + bias[i] + walkRotation + change
                    let end = old + Point2(cos(angle), sin(angle)) * (dist * scale[i])
                    if let endAxis = corridor.axis(at: end, rooms: rooms),
                       abs(CorridorHeadingMap.axisDifference(endAxis - axis)) < 10 * .pi / 180,
                       field.contains(end), w.isSegmentClear(from: old, to: end),
                       !rooms.crossesWithoutDoor(from: old, to: end) {
                        bias[i] += change
                    }
                }
            }
            let angle = bias[i] + walkRotation
            let c = cos(angle), s = sin(angle)
            let dx = (delta.x * c - delta.y * s) * scale[i]
            let dy = (delta.x * s + delta.y * c) * scale[i]
            let anchorDistance = anchor.map { old.distance(to: $0) } ?? .infinity
            let nearAnchor = anchorDistance <= 150
            let intended = Point2(dx, dy)
            let courseWeight = exp(logw[i])
            allCourseSum = allCourseSum + intended * courseWeight
            allCourseMass += courseWeight
            if nearAnchor {
                courseSum = courseSum + intended * prior
                courseMass += prior
            }
            var nx = old.x + dx + rng.normal() * posSigma
            var ny = old.y + dy + rng.normal() * posSigma
            let hitBounds = nx < 0 || nx > field.widthCm || ny < 0 || ny > field.heightCm
            if hitBounds {
                nx = min(max(nx, 0), field.widthCm)
                ny = min(max(ny, 0), field.heightCm)
                logw[i] -= 2           // 撞墙：扣分
            }
            var np = Point2(nx, ny)
            var flankPoint: Point2?
            if let w = wallMotion {
                if hitBounds || !w.wallMotionIsClear(from: old, to: np) {
                    hitGeometry = true
                    let jitter = min(3, max(-3, (np - old - intended).cross(intended) / max(intended.length, 1)))
                    let shift = monitorWall && wallRetryRemainingCm > 0 ? 50 + 50 * rng.uniform() : nil
                    let slide = w.wallMotionSlide(from: old, toward: np, intended: intended,
                                                 jitterCm: jitter, retryShiftCm: shift)
                    if countWallHits, nearAnchor {
                        diagnostic?.recordAttempts(slide)
                        if prior > diagnosticPrior {
                            diagnostic?.contact = slide.contact
                            diagnosticPrior = prior
                        }
                    }
                    if let p = slide.point, field.contains(p) {
                        np = p
                        logw[i] += config.wallSlidePenalty
                    } else {
                        let roomCrossing = roomGraph?.crossesWithoutDoor(from: old, to: np) ?? false
                        np = old
                        blocked = true
                        logw[i] += config.blockedPenalty + (roomCrossing ? config.roomCrossingPenalty : 0)
                        // At the wall end two faces can be equally close. The
                        // certified lane, not a newly guessed normal, supplies the side.
                        if let pass, !hitBounds, nearAnchor, slide.contact.obstacle == .wall,
                           slide.contact.approach != .grazing,
                           let q = cornerPassStep(pass, in: w, from: old, intended: intended,
                                                  budget: min(dist, pass.expiresAtCm - stepStartCm)) {
                            // Still score the collision. An unobstructed hypothesis should
                            // not lose to this detour just because the map affords one.
                            np = q
                            blocked = false
                            usedCornerPass = true
                            if countWallHits { diagnostic?.lateralAttempted = true }
                        } else if let course = flankCourse, i.isMultiple(of: 5), !hitBounds, nearAnchor,
                           slide.contact.obstacle == .wall, slide.contact.approach == .headOn,
                           let tangent = slide.contact.tangent, let anchor,
                           intended.dot(course) >= cos(Double.pi / 6) * intended.length {
                            triedWallFlanks = true
                            if countWallHits { diagnostic?.lateralAttempted = true }
                            if let proposal = w.wallFlankProposal(from: old, anchor: anchor, tangent: tangent,
                                                                  intended: intended, sample: i / 5),
                               field.contains(proposal.point) {
                                flankPoint = proposal.point
                                bias[i] += proposal.turn
                                forgetWallProbeHistory(at: i)
                            }
                        }
                    }
                }
            } else if let w = walkable {
                if !w.isWalkable(np) || !w.isSegmentClear(from: old, to: np) {
                    hitGeometry = true
                    // 贴墙滑：整步走不过去时先试只走 x、再试只走 y（人沿墙 / 店铺边走，推算的方向偏了一点）
                    let slide = config.wallSlide
                        ? [Point2(np.x, old.y), Point2(old.x, np.y)].first { $0 != old && w.isWalkable($0) && w.isSegmentClear(from: old, to: $0) }
                        : nil
                    if let sp = slide, !(roomGraph?.crossesWithoutDoor(from: old, to: sp) ?? false) {
                        np = sp
                        logw[i] += config.wallSlidePenalty
                    } else {
                        np = old                      // 不能穿货架：原地不动并扣分
                        blocked = true
                        logw[i] += config.blockedPenalty
                    }
                } else if let g = roomGraph, g.crossesWithoutDoor(from: old, to: np) {
                    hitGeometry = true
                    np = old                          // 不经门换房间：当穿墙，原地不动，再多扣一笔
                    blocked = true
                    logw[i] += config.blockedPenalty + config.roomCrossingPenalty
                } else if useHeading, let ax = w.axisAngle(at: np) {
                    // 行走方向相对通道轴线的夹角（模 π：沿轴线正反两个方向都可以）
                    let walk = atan2(dy, dx)
                    var d = abs(walk - ax).truncatingRemainder(dividingBy: Double.pi)
                    d = min(d, Double.pi - d)
                    logw[i] -= config.corridorHeadingWeight * 0.5 * (d / hs) * (d / hs)
                }
            }
            if weighGeometry {
                priorMass += prior
                if blocked || (hitBounds && (np - old).length < 0.1 * dist) { blockedMass += prior }
                if hitBounds || hitGeometry { obstructedMass += prior }
            }
            if countWallHits && (hitBounds || hitGeometry) { wallHits += 1 }
            if collectWallLanes, anchorDistance <= Self.wallProbeRadiusCm, !hitBounds, !hitGeometry, prior > 0 {
                wallLaneStrides.append(WallLaneStride(origin: old, motion: np - old, mass: prior))
            }
            if let prior = clearance, np != old {
                // Use intended PDR, not the direction of proposal jitter or a collision slide.
                logw[i] += prior.logChange(from: old, to: np, along: config.courseGatedWallClearance ? intended : nil)
            }
            let w = exp(logw[i])
            mx += (np.x - old.x) * w; my += (np.y - old.y) * w; mw += w
            // The sideways offset is a pose hypothesis, not measured PDR. Keep the
            // blocked-step penalty and zero motion above; ordinary PF updates select it.
            let posterior = flankPoint ?? np
            xs[i] = posterior.x
            ys[i] = posterior.y
        }
        meanMotion = mw > 0 ? Point2(mx / mw, my / mw) : delta
        if !usedCornerPass || pathSinceResetCm >= (pass?.expiresAtCm ?? 0) { cornerPass = nil }
        let course = courseMass > 0 ? courseSum * (1 / courseMass) : .zero
        wallAnchorCourse = course.length >= 0.5 * dist ? course : nil
        intendedCourse = allCourseMass > 0 ? allCourseSum * (1 / allCourseMass) : .zero
        // Votes and denominators all use pre-collision weights: a lone survivor
        // must not win just because the hypotheses that hit a wall were penalized.
        wallLaneMinMass = max(0.25 * courseMass, 0.10 * priorMass)
        wallBlockedShare = priorMass > 0 ? blockedMass / priorMass : 0
        lastWallMotion = diagnostic
        if countWallHits, !xs.isEmpty { lastWallHits = (wallHits, xs.count) }
        if priorMass > 0 {
            wallObstructedThisStep = obstructedMass >= 0.5 * priorMass
            if monitorWall && wallMotion == nil {
                updateWallStall(blockedShare: wallBlockedShare, dist: dist, tangentRetry: false)
            }
        }
    }

    // MARK: 观测更新

    private func update(feature f: MagneticFeature, trust: Double = 1) {
        if let parameters = config.correlatedLikelihood {
            updateCorrelated(f, trust: trust, parameters: parameters)
            return
        }
        let nu = 4.0
        let w = config.featureWeights
        let floor2 = config.observationSigmaFloorUT * config.observationSigmaFloorUT
        func t(_ d2: Double) -> Double { -(nu + 1) / 2 * log(1 + d2 / nu) }

        // 没有地图数据的粒子：
        // - 还没收敛（冷启动）时重罚，免得定到没采集过的地方；
        // - 已经收敛后不奖不罚（给有数据粒子的平均似然），否则路上一个数据空洞就会把整团粒子「赶」回别处有数据的地方
        var lls = [Double?](repeating: nil, count: xs.count)
        var sumLL = 0.0, sumW = 0.0
        let a = 1 / max(config.offsetWindowUpdates, 1)
        let poTemp = particleOffsetTemperatureInUse
        if (poTemp != nil) != particleOffsetWasActive {
            // 开关变了（计步 ↔ 视觉里程计）：粒子偏移从头估；关掉时原来的偏移估计（offsetEst）留着，起伏平均从头攒
            off0 = [Double](repeating: .nan, count: xs.count); off1 = off0; off2 = off0
            offP = nil
            if poTemp == nil {
                ema0 = off0; ema1 = off0; ema2 = off0
                obsEma = nil
                offsetResiduals.removeAll()
            }
            particleOffsetWasActive = poTemp != nil
        }
        let usesEma = (config.offsetInvariant || config.hybridOffset) && poTemp == nil
        // 读数沿路的平均（原始读数）
        if usesEma {
            if let o = obsEma { obsEma = (o.0 + a * (f.total - o.0), o.1 + a * (f.vertical - o.1), o.2 + a * (f.horizontal - o.2)) }
            else { obsEma = (f.total, f.vertical, f.horizontal) }
        }
        // 混合模式：没定到 / 丢了 → 按起伏找；刚定到 → 偏移 = 读数平均 − 粒子沿路地图平均（按权重）；之后按绝对值比
        if config.hybridOffset && poTemp == nil {
            if !hasConverged {
                offsetEst = nil
                offsetResiduals.removeAll()
            } else if offsetEst == nil, config.offsetWarmupUpdates <= 0, let o = obsEma {
                var w0 = 0.0, s0 = 0.0, s1 = 0.0, s2 = 0.0
                let mx = logw.max() ?? 0
                for i in 0..<xs.count where !ema0[i].isNaN {
                    let wi = exp(logw[i] - mx); w0 += wi; s0 += wi * ema0[i]; s1 += wi * ema1[i]; s2 += wi * ema2[i]
                }
                if w0 > 0 { offsetEst = MagneticFeature(total: o.0 - s0 / w0, vertical: o.1 - s1 / w0, horizontal: o.2 - s2 / w0) }
            }
        }
        if config.adaptiveMagWeight { updateMagWeight(f) }
        // 携带模式刚重撒（航向偏差重新未知）：虽然还报位置，但证据权重按「找位置」给满，不打跟踪时的折扣，
        // 不然整圆撒开的航向要走很远才挑得出来
        let reacquiring = lostSuppressRemainingCm > 0 && hasConverged && !coldStartGateActive
        let mw = config.adaptiveMagWeight ? magneticWeight : (hasConverged && !reacquiring ? config.convergedMagWeight : 1)
        let rel = config.hybridOffset ? offsetEst == nil : config.offsetInvariant
        let fAbs = offsetEst.map { f - $0 } ?? f
        let slack2 = config.offsetSlackUT * config.offsetSlackUT
        // 冷启动收敛门起作用时（只靠地磁找位置）可以用更高的温度：相邻几次读数高度相关，按独立算会过度自信，
        // 峰的权重比就量不准。再按残差相关长度折算（跟踪档；0 = 原有行为）
        let baseTemp = coldStartGateActive && config.coldSearchTemperature > 0 ? config.coldSearchTemperature : config.likelihoodTemperature
        // 相关长度折算是给稳定跟踪用的（地图误差成片）；携带模式刚重撒时是在几米到几十米外的假设之间挑，
        // 残差差别大、彼此独立，按「找位置」的强度更新，不然走反的那团粒子要几十米才死
        let corrFactor = reacquiring ? 1 : max(config.magneticCorrelationCm / max(config.updateDistanceCm, 1), 1)
        let temp = baseTemp * corrFactor
        if let poTemp {
            // 强度全由温度定（标定量的就是「权重 1 / 温度」）：不乘 convergedMagWeight，配置档钉死的权重（Wi-Fi 冷启动档的 0）照乘
            let pw = config.adaptiveMagWeight || config.pinnedConvergedMagWeight != nil ? mw : 1
            particleOffsetLikelihoods(f, weight: pw * trust / poTemp, lls: &lls, sumLL: &sumLL, sumW: &sumW)
        } else {
            for i in 0..<xs.count {
                guard let m = field.sample(at: Point2(xs[i], ys[i])) else { continue }
                let v0 = m.sigma.total * m.sigma.total + floor2
                let v1 = m.sigma.vertical * m.sigma.vertical + floor2
                let v2 = m.sigma.horizontal * m.sigma.horizontal + floor2
                if usesEma {
                    // 粒子沿自己的路累积地图的平均；新粒子（NaN）从当前值开始
                    if ema0[i].isNaN { ema0[i] = m.mean.total; ema1[i] = m.mean.vertical; ema2[i] = m.mean.horizontal }
                    else {
                        ema0[i] += a * (m.mean.total - ema0[i]); ema1[i] += a * (m.mean.vertical - ema1[i]); ema2[i] += a * (m.mean.horizontal - ema2[i])
                    }
                }
                var ll: Double
                if rel, let o = obsEma {
                    let r0 = (f.total - o.0) - (m.mean.total - ema0[i])
                    let r1 = (f.vertical - o.1) - (m.mean.vertical - ema1[i])
                    let r2 = (f.horizontal - o.2) - (m.mean.horizontal - ema2[i])
                    ll = w.0 * t(r0 * r0 / v0) + w.1 * t(r1 * r1 / v1) + w.2 * t(r2 * r2 / v2)
                    if config.absoluteWeight > 0 {
                        let d0 = f.total - m.mean.total, d1 = f.vertical - m.mean.vertical, d2 = f.horizontal - m.mean.horizontal
                        ll += config.absoluteWeight * (w.0 * t(d0 * d0 / (v0 + slack2)) + w.1 * t(d1 * d1 / (v1 + slack2)) + w.2 * t(d2 * d2 / (v2 + slack2)))
                    }
                    ll *= mw * trust / temp
                } else {
                    let d0 = fAbs.total - m.mean.total, d1 = fAbs.vertical - m.mean.vertical, d2 = fAbs.horizontal - m.mean.horizontal
                    ll = mw * trust * (w.0 * t(d0 * d0 / v0) + w.1 * t(d1 * d1 / v1) + w.2 * t(d2 * d2 / v2)) / temp
                }
                lls[i] = ll
                let pw = exp(logw[i])
                sumLL += pw * ll
                sumW += pw
            }
        }
        var neutral = sumW > 0 ? sumLL / sumW : 0
        // 覆盖门：已收敛时按「有数据粒子的权重占比」给地磁打折，大多落在没采过的地方时完全靠推算
        var gate = 1.0
        if config.coverageGatedMagWeight && hasConverged {
            var total = 0.0
            for v in logw { total += exp(v) }
            let share = total > 0 ? sumW / total : 0
            gate = min(max((share - 0.5) / 0.4, 0), 1)
            neutral *= gate
        }
        // 局部找回时没有数据的粒子也不罚（和已收敛时一样给平均值）：找回范围本来就只在附近
        // 没数据的罚分代替的是一次地磁观测，按同一个相关长度折算（不然地磁变软之后它相对重了 corrFactor 倍）。
        // 撞墙 / 走向这些运动约束不折算：它们是地图的物理约束，不是地磁证据
        let missing = (hasConverged || recoveringLocally) ? neutral : (missingDataPenaltyOverride ?? config.missingDataPenalty) / corrFactor
        applyMagneticScores(lls, multiplier: gate, missing: missing)
        // 混合模式：定到之后慢慢跟踪偏移（读数 − 地图在当前位置的值）
        if poTemp != nil {
            offsetEst = weightedParticleOffset()
        } else if coastDistanceCm == nil, config.hybridOffset, config.offsetWarmupUpdates > 0 {
            updateRobustOffset(f)
        } else if coastDistanceCm == nil, config.hybridOffset, let off = offsetEst, let c = committed ?? lastCenter, let m = field.sample(at: c) {
            let r = config.offsetTrackRate
            offsetEst = MagneticFeature(total: off.total + r * ((f.total - m.mean.total) - off.total),
                                        vertical: off.vertical + r * ((f.vertical - m.mean.vertical) - off.vertical),
                                        horizontal: off.horizontal + r * ((f.horizontal - m.mean.horizontal) - off.horizontal))
        }
        finishMagneticUpdate()
    }

    private func updateCorrelated(_ f: MagneticFeature, trust: Double,
                                  parameters: CorrelatedResidualModel.Parameters) {
        guard f.vertical.isFinite, f.horizontal.isFinite,
              let initialScore = parameters.expectedInitialLogDensity(trust: trust) else { return }
        predictResiduals(parameters)
        let poseWeight = config.temperCorrelatedTracking && config.trackingOdometry == .pdr
            && hasConverged && !lostSuppressed ? min(max(config.convergedMagWeight, 0), 1) : 1
        var scores = [Double?](repeating: nil, count: xs.count)
        var maxPrior = -Double.infinity, maxPosterior = -Double.infinity
        for i in xs.indices {
            guard let cell = field.sample(at: Point2(xs[i], ys[i])) else { continue }
            var pair = residuals[i]
            guard let v = pair.vertical.observe(residual: f.vertical - cell.mean.vertical,
                        cellSigmaUT: cell.sigma.vertical, parameters: parameters, trust: trust),
                  let h = pair.horizontal.observe(residual: f.horizontal - cell.mean.horizontal,
                        cellSigmaUT: cell.sigma.horizontal, parameters: parameters, trust: trust) else { continue }
            residuals[i] = pair
            let score = (v + h) * poseWeight
            scores[i] = score
            maxPrior = max(maxPrior, logw[i])
            maxPosterior = max(maxPosterior, logw[i] + score)
        }
        // A hole has no residual to condition on. Compare log densities on the same scale:
        // use the diffuse prior expectation in search and a neutral mapped score in tracking.
        let unmapped = (2 * initialScore) * poseWeight
        var missing = unmapped
        if maxPrior.isFinite && maxPosterior.isFinite && (hasConverged || recoveringLocally || missingDataPenaltyOverride != nil) {
            // Mean likelihood (not mean log likelihood) preserves the prior fraction of mass in holes.
            var prior = 0.0, posterior = 0.0
            for i in xs.indices {
                guard let score = scores[i] else { continue }
                prior += exp(logw[i] - maxPrior)
                posterior += exp(logw[i] + score - maxPosterior)
            }
            missing = (maxPosterior - maxPrior) + log(posterior / prior)
        }
        applyMagneticScores(scores, missing: missing, unmappedEvidence: unmapped)
        finishMagneticUpdate()
    }

    /// 比较 E[L | 有读数、预测位置]。运动约束仍然改变相对先验权重，但不能贡献先验总质量的得失；
    /// 没地图数据时用于跟踪的中性分/惩罚也不是观测，不能凭它在挑战者比较中占便宜。
    private func applyMagneticScores(_ scores: [Double?], multiplier: Double = 1, missing: Double,
                                     unmappedEvidence: Double? = nil) {
        let wallReanchor = wallProbeMagneticChoice(scores, multiplier: multiplier)
        let priorMax = logw.max() ?? -.infinity
        var total = 0.0, mapped = 0.0
        var posteriorMax = -Double.infinity
        for i in xs.indices {
            let prior = priorMax.isFinite ? exp(logw[i] - priorMax) : 0
            total += prior
            if let score = scores[i] {
                mapped += prior
                logw[i] += multiplier * score
                posteriorMax = max(posteriorMax, logw[i])
            } else {
                logw[i] += missing
            }
        }
        lastMappedWeight = total > 0 ? mapped / total : 0
        lastLogEvidence = -.infinity
        if mapped > 0 && posteriorMax.isFinite {
            var posterior = 0.0
            for i in xs.indices where scores[i] != nil { posterior += exp(logw[i] - posteriorMax) }
            lastLogEvidence = (posteriorMax - priorMax) + log(posterior / mapped)
        } else if total > 0 && mapped == 0, let unmappedEvidence {
            // Report the correlated model's prior prediction, not a mapped observation.
            lastLogEvidence = unmappedEvidence
        }
        normalize()
        if let point = wallReanchor {
            reanchorAfterWallStall(at: point, reason: .wallStallReanchor)
        }
    }

    private var roomFollowStreak = 0
    private static let roomFollowReachSlackCm = 150.0
    private static let roomFollowFallbackMaxCm = 500.0
    private var doorSeekStreak = 0
    private var doorSeekFired = false
    private var intendedCourse = Point2.zero
    private static let doorSeekRadiusCm = 250.0

    /// 见 `MagneticConfig.wallDoorSeek`。返回缺口前的点；没把握（两边都有缺口且粒子不偏向一边、或粒子偏向的那边没缺口）就返回 nil。
    private func doorSeekTarget(_ w: WalkableMap, from c: Point2, course: Point2) -> Point2? {
        guard course.length >= 1 else { doorSeekStreak = 0; return nil }
        let contact = w.wallMotionContact(from: c, toward: c + course * (100 / course.length), intended: course)
        let detourable = contact.obstacle == .wall || (config.furnitureDetour && contact.obstacle == .furniture)
        guard detourable, let tangent = contact.tangent else { doorSeekStreak = 0; return nil }
        let u = course * (1 / course.length)
        var inward = Point2(-tangent.y, tangent.x)
        if inward.dot(u) < 0 { inward = inward * -1 }
        // 转向墙的分量要够（≥ 30°），擦着墙走的交给沿墙滑动
        guard inward.dot(u) >= 0.5 else { doorSeekStreak = 0; return nil }
        doorSeekStreak += 1
        guard doorSeekStreak >= 1 else { return nil }
        let radius = Self.doorSeekRadiusCm
        let stepCm = w.cellCm * 0.5
        var found: [Double: Point2] = [:]
        for sign in [-1.0, 1.0] {
            var d = stepCm
            while d <= radius + 1e-6 {
                let q = c + tangent * (sign * d)
                if !wallMotionIsClear(w, from: c, to: q) { break }   // 沿墙走不过去（拐角 / 家具）就不再往这边找
                if field.contains(q), wallMotionIsClear(w, from: q, to: q + inward * 120) { found[sign] = q; break }
                d += stepCm
            }
        }
        guard !found.isEmpty else { return nil }
        // 粒子在墙的哪一侧（沿墙方向）
        let mx = logw.max() ?? 0
        var side: [Double: Double] = [-1: 0, 1: 0]
        var total = 0.0
        for i in xs.indices {
            let d = Point2(xs[i], ys[i]) - c
            guard d.length <= 2 * radius else { continue }
            let wt = exp(logw[i] - mx)
            total += wt
            let s = d.dot(tangent)
            if abs(s) >= stepCm { side[s > 0 ? 1 : -1, default: 0] += wt }
        }
        guard total > 0 else { return nil }
        let pick = found.keys.max { (side[$0] ?? 0) < (side[$1] ?? 0) }!
        let share = (side[pick] ?? 0) / total
        // 只有一边有缺口：粒子不明显在另一边就去；两边都有：粒子要明显偏向一边
        let need = found.count == 1 ? 0.35 : 0.6
        guard share >= need else { return nil }
        doorSeekStreak = 0
        return found[pick]
    }

    /// 发布点所在房间几乎没有粒子了（≤ 15%），而相邻房间（有门或无墙分界相通）拿到 ≥ 80% 的权重，连续 2 次：
    /// 说明人已经进了隔壁房间、发布点被墙扣在原地。只在相邻房间之间挪，不做全图重定位。
    private func roomFollowIfPosteriorLeft(dist: Double) -> Bool {
        guard config.roomFollowReanchor, hasConverged, dist > 0, coastDistanceCm == nil,
              let w = activeWallMotionMap, let g = w.rooms, g.hasExplicitUnits,
              let c = committed, let home = g.roomIndex(at: c) else { roomFollowStreak = 0; return false }
        let m = roomMasses(in: g)
        guard let top = m.indices.max(by: { m[$0] < m[$1] }), top != home, m[top] >= 0.8, m[home] <= 0.15,
              g.neighbours(ofRoom: home).contains(top) else { roomFollowStreak = 0; return false }
        roomFollowStreak += 1
        guard roomFollowStreak >= 2 else { return false }
        let mx = logw.max() ?? 0
        // 落点只取「发布点卡住以来走过的距离」够得着的那部分粒子：隔壁房间的粒子可能散开好几米，
        // 整个房间取平均会把点甩过头。够得着的一个都没有时退回整个房间的平均，但离发布点超过 5 m 就不跟：
        // 那是远处另一团粒子，不是人刚走进的隔壁房间。
        let reach = reportedStallCm + dist + Self.roomFollowReachSlackCm
        func centre(within r: Double?) -> (target: Point2, best: Point2?)? {
            var sw = 0.0, sx = 0.0, sy = 0.0
            var best: (w: Double, p: Point2)?
            for i in xs.indices {
                let p = Point2(xs[i], ys[i])
                guard g.roomIndex(at: p) == top, r.map({ p.distance(to: c) <= $0 }) ?? true else { continue }
                let wt = exp(logw[i] - mx)
                sw += wt; sx += wt * p.x; sy += wt * p.y
                if w.isWalkable(p), best.map({ wt > $0.w }) ?? true { best = (wt, p) }
            }
            return sw > 0 ? (Point2(sx / sw, sy / sw), best?.p) : nil
        }
        guard let near = config.roomFollowNearReach
            ? (centre(within: reach) ?? centre(within: nil).flatMap { $0.target.distance(to: c) <= Self.roomFollowFallbackMaxCm ? $0 : nil })
            : centre(within: nil) else { return false }
        let best = near.best
        var target = near.target
        if !(w.isWalkable(target) && g.roomIndex(at: target) == top) {
            guard let b = best else { return false }
            target = b
        }
        roomFollowStreak = 0
        reanchorAfterWallStall(at: target, reason: .wallStallSidestep)
        return true
    }

    private func reanchorAfterWallStall(at point: Point2, reason: MagneticPositionChange) {
        committed = point
        lastTrackedPosition = point
        lastCenter = point
        lastGoodFix = point
        sinceGoodCm = 0
        motionSinceUpdate = .zero
        sinceFixCm = 0
        lowStreak = 0
        switchStreak = 0
        holdingAgainstFar = false
        positionChange = reason
        clearWallStall()
        clearClusterEvidence()
    }

    private func finishMagneticUpdate() {
        updateCount += 1
        let neff = effectiveCount()
        lastEffectiveRatio = neff / Double(xs.count)
        // Preserve both sides while awaiting a second fresh magnetic window.
        if lastEffectiveRatio < config.resampleThreshold, wallProbe?.magneticWins != 1 { resample(to: xs.count) }
        if positionChange == .wallStallReanchor { stepPublication?.clusterGate = .wallReanchor; return }
        if coastDistanceCm != nil {
            stepPublication?.clusterGate = .coast
            confirmCoastReanchor()
            return
        }
        if coastHandoffSigmaCm != nil {
            guard magneticWindowHasFreshEvidence, lastMappedWeight > 0 else { stepPublication?.clusterGate = .coastHandoff; return }
            coastHandoffSigmaCm = nil
        }
        if usesSequenceHandoff && sequenceHandoffAvailable && !convergenceBlocked && !magOnlyColdStartSuppressed {
            offerSequenceParticles()
        }
        decideCluster()
        checkConvergence()
    }

    private func offerSequenceParticles() {
        let proposals = coldSequence.proposals(field: field, endpoints: mappedCells, walkable: walkable, rooms: roomGraph)
        guard let best = proposals.first else { return }

        // Mix pose proposals into the existing posterior once. Keep enough global particles
        // to preserve competing evidence, and evaluate later measurements through the usual model.
        let count = xs.count * 3 / 4
        let replacement = logw.indices.sorted { logw[$0] == logw[$1] ? $0 < $1 : logw[$0] < logw[$1] }.prefix(count)
        let retainedMass = log1p(-Double(count) / Double(xs.count))
        for index in replacement { logw[index] = -.infinity }
        normalize()
        for index in logw.indices { logw[index] += retainedMass }

        let strengths = proposals.map { exp(-(pow($0.candidate.errorUT, 2) - pow(best.candidate.errorUT, 2)) / 2) }
        let totalStrength = strengths.reduce(0, +)
        let step = totalStrength / Double(count)
        var mode = 0
        var cumulative = strengths[0]
        for (sample, index) in replacement.enumerated() {
            let target = (Double(sample) + 0.5) * step
            while target > cumulative && mode + 1 < proposals.count {
                mode += 1
                cumulative += strengths[mode]
            }
            let proposal = proposals[mode]
            let center = proposal.position
            let spread = min(field.cellCm / 2, 40)
            let perturbed = center + Point2(rng.normal() * spread, rng.normal() * spread)
            let valid = field.sample(at: perturbed) != nil
                && (walkable?.isSegmentClear(from: center, to: perturbed) ?? true)
                && !(roomGraph?.crossesWithoutDoor(from: center, to: perturbed) ?? false)
            let point = valid ? perturbed : center
            xs[index] = point.x
            ys[index] = point.y
            bias[index] = proposal.candidate.headingRad + rng.normal() * Double.pi / 24
            forgetWalkingOffset(at: index)
            scale[index] = min(max(proposal.candidate.scale + rng.normal() * 0.05, config.scaleRange.lowerBound),
                               config.scaleRange.upperBound)
            logw[index] = -log(Double(xs.count))
            forgetResidual(at: index)
            off0[index] = .nan; off1[index] = .nan; off2[index] = .nan
            ema0[index] = obsEma.map { $0.0 - proposal.offset.total } ?? .nan
            ema1[index] = obsEma.map { $0.1 - proposal.offset.vertical } ?? .nan
            ema2[index] = obsEma.map { $0.2 - proposal.offset.horizontal } ?? .nan
        }
        sequenceHandoffAvailable = false
        sequenceHandoffAtCm = coldSequence.currentDistanceCm
        sequenceHandoffOccurred = true
        sequenceHandoffMethod = coldSequence.retrievalMethod
        convergedStreak = 0
    }

    /// 稳健偏移估计：定到之后每次更新记一条残差（读数 − 认定位置的地图值），攒够 `offsetWarmupUpdates` 条再给偏移，
    /// 偏移取最近 `offsetMedianWindow` 条的逐分量中位数。没定到 / 丢了时清空（回到按起伏找）。
    private func updateRobustOffset(_ f: MagneticFeature) {
        guard hasConverged else { offsetResiduals.removeAll(); offsetEst = nil; return }
        guard let c = committed ?? lastCenter, let m = field.sample(at: c) else { return }
        offsetResiduals.append(f - m.mean)
        let win = max(config.offsetMedianWindow, config.offsetWarmupUpdates, 1)
        if offsetResiduals.count > win { offsetResiduals.removeFirst(offsetResiduals.count - win) }
        guard offsetResiduals.count >= config.offsetWarmupUpdates else { return }
        func med(_ k: KeyPath<MagneticFeature, Double>) -> Double {
            let v = offsetResiduals.map { $0[keyPath: k] }.sorted()
            return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
        }
        offsetEst = MagneticFeature(total: med(\.total), vertical: med(\.vertical), horizontal: med(\.horizontal))
    }

    /// 每个粒子自己估偏移（`particleOffsetFilter` / `particleOffsetFromMap`）：残差 r = 读数 − 粒子处地图，新息 ν = r − b̂，
    /// 似然 t4(ν² / S)（S = P + q + R + 格子方差，三个分量按 featureWeights 加权）× weight（已除温度）；再用 ν 更新 b̂。
    /// 单个分量的算法和地图标定共用（`ParticleOffsetModel`）。
    /// 还没有偏移估计的粒子（刚撒 / 注入的）：b̂ 取它自己的残差，这一次给其余粒子的平均似然（对它的偏移还一无所知，不奖不罚）。
    /// 没有地图数据的粒子 lls 留 nil（由调用方按原规则处理），b̂ 不动。
    /// 计算量：每个粒子每次更新多 3 次乘加和 3 个 Double 的状态（1500 粒子 = 36 KB），和原来的地图插值相比可以忽略。
    private func particleOffsetLikelihoods(_ f: MagneticFeature, weight: Double, lls: inout [Double?],
                                           sumLL: inout Double, sumW: inout Double) {
        let w = config.featureWeights
        let r = max(config.particleOffsetWhiteVarUT2, 1e-6)
        // 随机游走按这次更新实际走过的路折算（更新间隔 ≥ updateDistanceCm）
        let q = max(config.particleOffsetWalkVarUT2, 0) * max(travelledCm / max(config.updateDistanceCm, 1), 1)
        let prior = offP.map { ($0.0 + q, $0.1 + q, $0.2 + q) }
        let k = weight
        func comp(_ res: Double, _ b: inout Double, _ pm: Double, _ s: Double, _ wc: Double) -> Double {
            wc * ParticleOffsetModel.component(residual: res, offset: &b, priorVar: pm, whiteVar: r, cellSigma: s)
        }
        var fresh: [Int] = []
        for i in 0..<xs.count {
            guard let m = field.sample(at: Point2(xs[i], ys[i])) else { continue }
            let r0 = f.total - m.mean.total, r1 = f.vertical - m.mean.vertical, r2 = f.horizontal - m.mean.horizontal
            guard let pm = prior, !off0[i].isNaN else {
                off0[i] = r0; off1[i] = r1; off2[i] = r2
                fresh.append(i)
                continue
            }
            let ll = k * (comp(r0, &off0[i], pm.0, m.sigma.total, w.0) + comp(r1, &off1[i], pm.1, m.sigma.vertical, w.1)
                          + comp(r2, &off2[i], pm.2, m.sigma.horizontal, w.2))
            lls[i] = ll
            let pw = exp(logw[i])
            sumLL += pw * ll
            sumW += pw
        }
        let avg = sumW > 0 ? sumLL / sumW : 0
        for i in fresh {
            lls[i] = avg
            let pw = exp(logw[i])
            sumLL += pw * avg
            sumW += pw
        }
        // 共用方差：卡尔曼更新（只按 R，不含各粒子的格子方差）；第一次 = R（新粒子的偏移就是它自己的残差）
        offP = prior.map { (ParticleOffsetModel.posterior(priorVar: $0.0, whiteVar: r), ParticleOffsetModel.posterior(priorVar: $0.1, whiteVar: r),
                            ParticleOffsetModel.posterior(priorVar: $0.2, whiteVar: r)) } ?? (r, r, r)
    }

    /// 粒子偏移估计的加权平均（每个粒子自己估偏移时；`currentOffset`，以及换回原来的似然时接着用）
    private func weightedParticleOffset() -> MagneticFeature? {
        let mx = logw.max() ?? 0
        var sw = 0.0, s0 = 0.0, s1 = 0.0, s2 = 0.0
        for i in 0..<xs.count where i < off0.count && !off0[i].isNaN {
            let wi = exp(logw[i] - mx)
            sw += wi; s0 += wi * off0[i]; s1 += wi * off1[i]; s2 += wi * off2[i]
        }
        return sw > 0 ? MagneticFeature(total: s0 / sw, vertical: s1 / sw, horizontal: s2 / sw) : nil
    }

    /// 决定认定哪个簇：离当前认定位置近就直接跟；远的另一个簇要连续确认几次才切过去。
    private func decideCluster() {
        holdingAgainstFar = false
        let best = cluster(from: nil)
        stepPublication?.clusterGate = .accepted
        guard hasConverged, let c = committed else { committed = best.center; switchStreak = 0; return }
        stepPublication?.comparedBest = best.center
        if config.sustainedClusterEvidence {
            decideSustainedCluster(best: best, from: c, previous: lastTrackedPosition ?? c)
            return
        }
        if config.wallStallRecovery, best.center.distance(to: c) > config.jumpGateCm,
           let gate = wallSwitchGate(at: best.center) {
            stepPublication?.clusterGate = gate
            committed = cluster(from: c).center
            switchStreak = 0
            return
        }
        // 携带模式刚重撒：位置本来就在重新挑，不走远跳的 15 次确认（那是给稳定跟踪防「长得像」用的），
        // 但也不每次都跳到最重的簇（两团粒子势均力敌时估计会来回闪）：另一团明显更重才换过去
        if lostSuppressRemainingCm > 0 {
            switchStreak = 0
            if best.center.distance(to: c) <= config.jumpGateCm { commitCluster(best.center, from: c); return }
            let mine = cluster(from: c)
            if best.mass > max(1.5 * mine.mass, 0.4) || mine.mass < config.keepClusterMinMass {
                commitCluster(best.center, from: c)
            } else {
                stepPublication?.clusterGate = .mass
                committed = mine.center
            }
            return
        }
        if best.center.distance(to: c) <= config.jumpGateCm {
            commitCluster(best.center, from: c)
            switchStreak = 0
            return
        }
        let mine = cluster(from: c)
        // 跟踪策略：只有新簇离得近才「立刻切」，远处的簇照样要连续确认
        let near = !config.keepClusterRequiresNear || best.center.distance(to: c) <= 2 * config.jumpGateCm
        if mine.mass < config.keepClusterMinMass && near {
            commitCluster(best.center, from: c)      // 原来的簇已经快没了，不再坚持
            switchStreak = 0
            return
        }
        switchStreak += 1
        if switchStreak >= config.jumpConfirmUpdates {
            commitCluster(best.center, from: c)
            switchStreak = 0
        } else {
            stepPublication?.clusterGate = .confirmation
            committed = mine.center
            // 原来的簇已经很轻、远处的簇还在确认：这几次不算「走向丢失」，否则判丢后估计直接取远处的簇，绕过确认
            if config.keepClusterRequiresNear && mine.mass < config.keepClusterMinMass { holdingAgainstFar = true }
        }
    }

    private func wallSwitchGate(at point: Point2) -> ClusterGate? {
        if wallProbe != nil { return .wallProbe }
        if tryingWallLocally { return .wallRetry }
        return hasRelocationCoverage(at: point) ? nil : .coverage
    }

    private func commitCluster(_ point: Point2, from previous: Point2) {
        if let w = activeWallMotionMap, !wallMotionIsClear(w, from: lastTrackedPosition ?? previous, to: point) {
            stepPublication?.clusterGate = .path
            return
        }
        committed = point
        if previous.distance(to: point) > 300 { positionChange = .clusterSwitch }
    }

    private func isOrdinaryCorrectionClear(from a: Point2, to b: Point2) -> Bool {
        guard field.contains(b) else { return false }
        let large = a.distance(to: b) > 300
        guard let w = walkable else { return !large }
        if activeWallMotionMap != nil { return w.wallMotionIsClear(from: a, to: b) }
        let clear = large ? w.isRouteSegmentClear(from: a, to: b) : w.isSegmentClear(from: a, to: b)
        return clear && !(w.rooms?.crossesWithoutDoor(from: a, to: b) ?? false)
    }

    private func decideSustainedCluster(best: (center: Point2, mass: Double, unc: Double),
                                       from c: Point2, previous: Point2) {
        let threshold = min(config.jumpGateCm, 300)
        let distance = max(c.distance(to: best.center), previous.distance(to: best.center))
        if distance <= threshold {
            switchEvidence = ClusterEvidence()
            if isOrdinaryCorrectionClear(from: previous, to: best.center) { committed = best.center }
            else { stepPublication?.clusterGate = .path }
            return
        }
        let mine = cluster(from: c, refine: false)
        let clear = isOrdinaryCorrectionClear(from: c, to: best.center)
            && isOrdinaryCorrectionClear(from: previous, to: best.center)
        // Name the first rejecting gate, in the same short-circuit order as the switch decision.
        let rejection: ClusterGate?
        if !clear { rejection = .path }
        else if !magneticWindowHasFreshEvidence { rejection = .fresh }
        else if !(lastMappedWeight > 0) { rejection = .mapped }
        else if !(best.mass > max(1.5 * mine.mass, 0.4)) { rejection = .mass }
        else if config.wallStallRecovery { rejection = wallSwitchGate(at: best.center) }
        else { rejection = wallProbe == nil ? nil : .wallProbe }
        if let rejection {
            stepPublication?.clusterGate = rejection
            switchEvidence = ClusterEvidence()
        } else {
            // 走廊无墙不等于磁场能区分位置。超过近距门槛的切换即使旧簇很弱，也走完整的确认窗口。
            if switchEvidence.confirm(best.center, motion: motionSinceUpdate, pathCm: pathSinceResetCm,
                                      updates: max(4, config.jumpConfirmUpdates), minPathCm: 150) {
                commitCluster(best.center, from: previous)
                switchEvidence = ClusterEvidence()
                return
            }
            stepPublication?.clusterGate = .confirmation
        }
        // 暂不切到远簇，也可以用原锚点附近的后验做小幅校正。只推算而不重新居中，会让锚点
        // 逐步偏离粒子云，固定半径算出的置信度便可能误触判丢。校正不能越过近距门槛或穿墙。
        let local = cluster(from: c)
        let localConfidence = local.mass * (1 - local.unc / config.confidenceScaleCm)
        if max(c.distance(to: local.center), previous.distance(to: local.center)) <= threshold,
           localConfidence >= effectiveLostConfidence,
           isOrdinaryCorrectionClear(from: c, to: local.center),
           isOrdinaryCorrectionClear(from: previous, to: local.center) {
            committed = local.center
            return
        }
        // 没有符合条件的本地校正时，避免「旧簇太轻 → 判丢 → 同一远簇回捕」绕过远跳门。
        // #100 的独立挑战者仍在比较同段读数，可以纠正真的错锁。
        holdingAgainstFar = mine.mass < config.keepClusterMinMass && best.mass > 0.4
    }

    /// 收敛与丢失：
    /// - 没收敛：连续几次更新都落在一个小簇里就算收敛，冷启动时同时把粒子数缩到 `particleCount`；
    /// - 已收敛：置信度持续很低（走进没采过的地方、磁场对不上）就算丢失，`converged` 变回 false。
    private func checkConvergence() {
        let e = estimate(reportingUncertainty: false)
        // 簇中心应当按实际走的方向和距离移动；凑巧在别处匹配上的「簇」会忽东忽西，不算
        let evidenceMotion = motionSinceUpdate
        let consistent = lastCenter.map { ($0 + evidenceMotion).distance(to: e.position) <= 100 } ?? false
        lastCenter = e.position
        motionSinceUpdate = .zero
        let unc = e.clusterUncertaintyCm ?? e.uncertaintyCm
        var good = unc <= config.convergedUncertaintyCm && e.confidence >= config.convergedConfidence
            && !convergenceBlocked
        if good && coldStart && !hasConverged && !coldLockFitPasses(at: e.position) { good = false }
        if !hasConverged {
            if magOnlyColdStartSuppressed { convergedStreak = 0; coldEvidence = ClusterEvidence(); return }
            if usesSequenceHandoff, let distance = sequenceHandoffAtCm,
               !coldSequence.hasFreshConfirmation(since: distance) {
                convergedStreak = 0
                coldEvidence = ClusterEvidence()
                return
            }
            let gated = coldStartGateActive
            let gatePasses = good && (!gated || coldGatePasses(e))
            let pass = gatePasses && consistent && (!usesColdSequence
                || coldSequence.agrees(with: e.position, field: field, endpoints: mappedCells, walkable: walkable, rooms: roomGraph,
                                       allowUnavailable: config.coldSequenceVeto))
            convergedStreak = pass ? convergedStreak + 1 : 0
            var sustained = true
            if config.sustainedClusterEvidence && coldStart && !externalPriorApplied {
                // 首锁和失锁后的局部找回都要重新确认。已锁定的无图惯导续航不走这里。
                // 两边都能走的粒子求平均后可能在墙内。全图有观测也不能替代候选位置上的覆盖。
                // 从首个合格更新开始，再走 1 m，至少三个新鲜磁观测窗口。
                // 第一拍还没有上一簇时可启动计数；随后必须跟上同一个移动假设。
                if gatePasses, magneticWindowHasFreshEvidence, lastMappedWeight > 0,
                   walkable?.isWalkable(e.position) != false, field.sample(at: e.position) != nil,
                   (!usesColdSequence || pass), coldWinnerBeatsDistantAlternative(at: e.position) {
                    sustained = coldEvidence.confirm(e.position, motion: evidenceMotion, pathCm: pathSinceResetCm,
                                                     updates: 3, minPathCm: 100)
                } else {
                    coldEvidence = ClusterEvidence()
                    sustained = false
                }
            }
            if sustained && convergedStreak >= (gated ? max(config.coldMinStreak, 1) : 3) {
                if hasLockedSinceReset { positionChange = recoveringLocally ? .recoveryAfterLost : .reacquisition }
                hasLockedSinceReset = true
                hasConverged = true
                if config.sustainedClusterEvidence { committed = e.position }
                clearClusterEvidence()
                sequenceHandoffAvailable = false
                sequenceHandoffAtCm = nil
                lowStreak = 0
                sinceFixCm = 0
                if coldStart && xs.count > config.particleCount { resample(to: config.particleCount) }
                if coldStart && !trackingAfterCold && config.trackingAfterColdConvergence {
                    enterTrackingProfile()
                }
            }
            return
        }
        let pinnedByWall = !externalPriorApplied && coastDistanceCm == nil && wallAnchorBlockedThisStep
            && (reportedStallStart ?? lastTrackedPosition ?? e.position).distance(to: e.position) < 30
        if wallProbe != nil || pinnedByWall || tryingWallLocally { lowStreak = 0; return }
        if holdingAgainstFar { return }       // 远跳确认期间：丢失计数不动（远跳要么确认、要么原来的簇恢复）
        if lostSuppressRemainingCm > 0 { lowStreak = 0; return }   // 携带模式刚重撒：航向整圆撒开后置信度必然先掉，不算丢
        let bad = e.confidence < effectiveLostConfidence || unc > config.lostUncertaintyCm
        lowStreak = bad ? lowStreak + 1 : 0
        if lowStreak >= config.lostUpdates { loseTrack() }
    }

    /// 远簇中心默认相隔至少 5 m（且不小于两个簇半径）。整个远簇的权重不可能超过
    /// 分界线外的总权重；用此上界可覆盖多个远簇及跨格簇，不会漏掉分散的第二峰。
    private func coldWinnerBeatsDistantAlternative(at center: Point2) -> Bool {
        guard let mx = logw.max(), mx.isFinite else { return false }
        let radius = config.clusterRadiusCm
        let outside = max(config.coldModeSeparationCm, 2 * radius) - radius
        var winner = 0.0, alternatives = 0.0
        for i in xs.indices {
            let dx = xs[i] - center.x, dy = ys[i] - center.y
            let d2 = dx * dx + dy * dy
            let w = exp(logw[i] - mx)
            if d2 <= radius * radius { winner += w }
            if d2 > outside * outside { alternatives += w }
        }
        return winner > 0 && winner >= 1.5 * alternatives
    }

    /// 首锁前的唯一性 + 残差检查（`coldLockAlternativeRatio` / `coldLockMaxBiasUT`）。2026-12-07 办公室实测：
    /// 走 3～5 m 就锁，另外几处同样对得上（或者读数比地图里任何地方都强）也锁了，起点整体偏几米。
    func coldLockFitPasses(at center: Point2) -> Bool {
        let ratioGate = config.coldLockAlternativeRatio > 0
        let biasGate = config.coldLockMaxBiasUT > 0 && residuals.count == xs.count
        guard ratioGate || biasGate else { return true }
        let s = coldLockSupport(at: center)
        if ratioGate && !(s.winner > 0 && s.winner >= config.coldLockAlternativeRatio * s.alternatives) { return false }
        if biasGate {
            let limit = config.coldLockMaxBiasUT
            if !(abs(s.biasVertical) <= limit && abs(s.biasHorizontal) <= limit) { return false }
        }
        return true
    }

    /// 簇半径内的权重、`coldLockAlternativeSeparationCm` 以外的权重，以及簇内按权重平均的整体偏移估计（没有相关残差时为 0）
    func coldLockSupport(at center: Point2) -> (winner: Double, alternatives: Double, biasVertical: Double, biasHorizontal: Double) {
        guard let mx = logw.max(), mx.isFinite else { return (0, 0, 0, 0) }
        let radius = config.clusterRadiusCm
        let far = config.coldLockAlternativeSeparationCm
        let hasResiduals = residuals.count == xs.count
        var winner = 0.0, alternatives = 0.0, sv = 0.0, sh = 0.0
        for i in xs.indices {
            let dx = xs[i] - center.x, dy = ys[i] - center.y
            let d2 = dx * dx + dy * dy
            let w = exp(logw[i] - mx)
            if d2 <= radius * radius {
                winner += w
                if hasResiduals { sv += w * residuals[i].vertical.biasMean; sh += w * residuals[i].horizontal.biasMean }
            }
            if d2 > far * far { alternatives += w }
        }
        return (winner, alternatives, winner > 0 ? sv / winner : 0, winner > 0 ? sh / winner : 0)
    }

    /// 冷启动收敛门（只在 `coldStartGateActive` 时调用）：走够了路、粒子不是少数几个撑着、
    /// 最重的簇明显压过远处的第二个簇。
    private func coldGatePasses(_ e: MagneticEstimate) -> Bool {
        if searchPathCm < config.coldMinPathCm { return false }
        if lastEffectiveRatio < config.coldMinEffectiveRatio { return false }
        if config.coldModeRatio > 0 {
            let best = cluster(from: nil)
            let other = secondModeMass(awayFrom: best.center, separationCm: config.coldModeSeparationCm)
            if best.mass < config.coldModeRatio * other { return false }
        }
        return true
    }

    /// 离 `c` 超过 separationCm 的最重的 2 m 方块为种子做均值漂移，返回那个簇的权重占比（没有返回 0）。
    func secondModeMass(awayFrom c: Point2, separationCm: Double) -> Double {
        let n = xs.count
        let mx = logw.max() ?? 0
        var mass: [Int: Double] = [:], sumX: [Int: Double] = [:], sumY: [Int: Double] = [:]
        let bin = 200.0
        for i in 0..<n {
            let w = exp(logw[i] - mx)
            let k = Int(ys[i] / bin) * 100_000 + Int(xs[i] / bin)
            mass[k, default: 0] += w
            sumX[k, default: 0] += w * xs[i]
            sumY[k, default: 0] += w * ys[i]
        }
        // 按权重从大到小，取第一个中心离 c 够远的方块（权重相同时按键排序，结果不依赖字典顺序）
        let order = mass.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        for (k, m) in order where m > 0 {
            let p = Point2(sumX[k]! / m, sumY[k]! / m)
            if p.distance(to: c) > separationCm { return cluster(from: p).mass }
        }
        return 0
    }

    /// 自己判定丢了（置信度持续低）：退回没把握的状态；已知起点开始时保留最后一次可靠位置做局部找回。
    func loseTrack() {
        stepPublication?.comparedBest = nil
        clearWallStall()
        clearInertialCoast()
        clearMagneticWindow()
        clearClusterEvidence()
        lastTrackedPosition = nil
        if config.coldSequenceVeto || coldSequenceDiagnostics { coldSequence.reset() }
        if config.correlatedLikelihood != nil { resetResidualHistory() }
        searchPathCm = 0
        hasConverged = false
        convergedStreak = 0
        lowStreak = 0
        holdingAgainstFar = false
        lostCount += 1
        if config.coldSequenceValidation && !recoveringLocally { resetGlobalSequenceSearch() }
    }

    /// 测试用：每个粒子的航向偏差（rad）。
    func headingBiasesForTesting() -> [Double] { bias }

    /// 测试用：把权重最低的一部分粒子挪到 `center` 附近（航向偏差、步长比例不变），模拟远处长出一个簇。
    func moveParticlesForTesting(fraction: Double, to center: Point2, spreadCm: Double) {
        let m = Int(Double(xs.count) * min(max(fraction, 0), 1))
        let order = logw.indices.sorted { logw[$0] < logw[$1] }
        for k in order.prefix(m) {
            xs[k] = min(max(center.x + rng.normal() * spreadCm, 0), field.widthCm)
            ys[k] = min(max(center.y + rng.normal() * spreadCm, 0), field.heightCm)
        }
    }

    /// 模拟之前已经锁错，而不是让普通换簇门把正确锚点搬到错簇。
    func simulateWrongLockForTesting(at center: Point2, spreadCm: Double) {
        moveParticlesForTesting(fraction: 1, to: center, spreadCm: spreadCm)
        committed = center
        lastTrackedPosition = center
        lastCenter = center
        lastGoodFix = center
    }

    /// 以确定性的粒子后验测试证据门（不改锚点、收敛标志或累计证据）。
    func setParticleCloudForTesting(_ point: (Int) -> Point2) {
        let uniformWeight = -log(Double(xs.count))
        for i in xs.indices {
            let p = point(i)
            xs[i] = p.x
            ys[i] = p.y
            logw[i] = uniformWeight
        }
    }

    /// 累计丢失过几次。
    public private(set) var lostCount = 0

    // MARK: 冷启动挑战者（见 `MagneticConfig.coldChallenger`）

    /// 后台的冷启动搜索（只在打开了 coldChallenger、只靠地磁冷启动定到之后才有）
    private var challenger: MagneticLocalizer?

    struct ChallengerDuel {
        private(set) var updates = 0
        private(set) var logRatio = 0.0
        private var bestGain = 0.0
        /// 连续为正的窗口：至少要有多个一致的窗口支持，不能靠单个很有利的窗口接管
        private var positiveWindows = 0
        private var streakSum = 0.0, streakMax = 0.0
        /// 上一次记录时的候选点和主滤波器走过的路程：另一个远峰不能继承已有的胜窗
        var lastCandidate: Point2?
        var lastPathCm = 0.0

        @discardableResult
        mutating func record(gain: Double, comparable: Bool) -> Bool {
            guard comparable, gain.isFinite else { self = Self(); return false }
            logRatio += gain
            bestGain = max(bestGain, gain)
            if gain > 0 {
                positiveWindows += 1
                streakSum += gain
                streakMax = max(streakMax, gain)
            } else {
                positiveWindows = 0
                streakSum = 0
                streakMax = 0
            }
            updates += 1
            return true
        }

        func supportsRelocation(threshold: Double, corroborate: Bool) -> Bool {
            // 至少 3 个连续为正的窗口，并且去掉其中最好的一窗后仍过门限
            return positiveWindows >= 3 && streakSum - streakMax >= threshold
                && logRatio - (corroborate ? bestGain : 0) >= threshold
        }
    }
    private var duel = ChallengerDuel()
    /// 挑战者的随机种子（不动主滤波器自己的随机数序列：没换过时和不开挑战者的结果一样）
    private var challengerSeed: UInt64 = 0
    /// 换成挑战者的次数 / 比过证据的轮数（诊断、测试）
    public private(set) var challengerSwaps = 0
    public private(set) var challengerDuels = 0
    /// 挑战者正在后台搜
    public var challengerActive: Bool { challenger != nil }
    /// Latest mapped magnetic log evidence, or the correlated prior prediction in a map hole.
    /// With neither, the value is negative infinity.
    public private(set) var lastLogEvidence = -Double.infinity
    private var lastMappedWeight = 0.0

    /// 跳到远处至少要有一片可达的磁场网格支撑，单个孤立格或隔墙的格子不算。
    func hasRelocationCoverage(at p: Point2) -> Bool {
        guard field.sample(at: p) != nil else { return false }
        if let w = walkable, !w.isWalkable(p) { return false }
        let col = min(Int(p.x / field.cellCm), field.cols - 1)
        let row = min(Int(p.y / field.cellCm), field.rows - 1)
        var reachable = 0, mapped = 0
        for j in max(0, row - 1)...min(field.rows - 1, row + 1) {
            for i in max(0, col - 1)...min(field.cols - 1, col + 1) {
                let c = Point2((Double(i) + 0.5) * field.cellCm, (Double(j) + 0.5) * field.cellCm)
                guard field.contains(c) else { continue }
                if let w = walkable,
                   !w.isWalkable(c) || !w.isSegmentClear(from: p, to: c) || (roomGraph?.crossesWithoutDoor(from: p, to: c) ?? false) {
                    continue
                }
                reachable += 1
                let k = j * field.cols + i
                if field.cells[k] != nil && field.sigmas[k] != nil { mapped += 1 }
            }
        }
        return mapped >= 3 && 2 * mapped >= reachable
    }

    /// 挑战者该不该跑：冷启动、已定到、没用过外部位置先验
    private var challengerEligible: Bool {
        config.coldChallenger && coldStart && !startedFromPrior && hasConverged && !externalPriorApplied
    }

    /// 从零开始一轮后台搜索。观测更新的节拍对齐主滤波器（走过的路、攒的特征照抄），两边在同一时刻、同一段读数上更新
    private func spawnChallenger() {
        // 挑战者一直用冷启动档（跟踪策略不改似然，换位比证据时两边是同一套似然）
        var c = coldProfile ?? config
        c.trackingAfterColdConvergence = false
        c.inertialCoast = false
        c.coldSequenceValidation = false
        c.coldSequenceVeto = false
        c.coldSequenceHandoff = false
        c.coldSequenceGlobalResetControl = false
        c.coldSequenceLargeMapRetrieval = false
        c.coldChallenger = false
        c.wallStallRecovery = false
        c.wallTangentMotion = false
        c.wallCornerRecovery = false
        c.roomFollowReanchor = false
        c.wallDoorSeek = false
        c.furnitureDetour = false
        c.wallCornerPassMotion = false
        c.wallFlankProposals = false
        c.wallSupportedLaneMotion = false
        c.wallClearancePrior = false
        c.sustainedClusterEvidence = false     // 保持 #100 后台挑战者自己的搜索、竞争和纠错门不变
        if let n = config.coldChallengerParticleCount { c.coldStartParticleCount = n }
        challengerSeed &+= 0x9E37_79B9_7F4A_7C15
        let ch = challenger ?? MagneticLocalizer(field: field, walkable: walkable, config: c, seed: challengerSeed)
        ch.stableClusterTies = stableClusterTies
        ch.config = c
        ch.reset(start: nil, headingUnknown: true)
        ch.carryMode = carryMode
        ch.travelledCm = travelledCm
        ch.featureSum = featureSum
        ch.featureCount = featureCount
        ch.trustSum = trustSum
        ch.firstUpdateDone = true
        challenger = ch
        duel = ChallengerDuel()
    }

    /// 主滤波器这一步之后：挑战者走同一步；定到了就在同一段观测上和主滤波器比证据
    private func runChallenger(delta: Point2, feature: MagneticFeature?, trust: Double, mainUpdated: Bool,
                               mainWindowFresh: Bool, walkingDirection: WalkingDirectionMotion?) {
        guard challengerEligible else {
            challenger = nil
            duel = ChallengerDuel()
            return
        }
        guard let ch = challenger else { spawnChallenger(); return }
        let cu = ch.updateCount
        ch.step(delta: delta, feature: feature, trust: trust, walkingDirection: walkingDirection)
        guard ch.hasConverged, !tryingWallLocally else {
            if ch.hasConverged { stepPublication?.challengerGate = .wallRetry }
            duel = ChallengerDuel()
            return
        }
        let candidate = ch.estimate(reportingUncertainty: false).position
        stepPublication?.comparedChallenger = candidate
        if candidate.distance(to: estimate(reportingUncertainty: false).position) <= config.coldChallengerSeparationCm {
            stepPublication?.challengerGate = .near
            spawnChallenger()           // 印证了主滤波器：重新从零搜
            return
        }
        guard mainUpdated, ch.updateCount != cu else {
            stepPublication?.challengerGate = .window
            if coastDistanceCm != nil && ch.updateCount != cu {
                // 主滤波器没图就没有可比证据，不能自动判负；保留挑战者已经搜到的位置。
                duel = ChallengerDuel()
            }
            return
        }
        let corroborate = config.corroborateC1Challenger && config.correlatedLikelihood != nil
        let comparable = lastMappedWeight > 0 && ch.lastMappedWeight >= 0.5 && (!corroborate || mainWindowFresh)
        // 远处另一个峰不能继承已有的胜窗（只有连续指向同一片区域的窗口才累计）
        if let last = duel.lastCandidate, last.distance(to: candidate) > 100 + pathSinceResetCm - duel.lastPathCm {
            duel = ChallengerDuel()
        }
        guard duel.record(gain: ch.lastLogEvidence - lastLogEvidence, comparable: comparable) else {
            stepPublication?.challengerGate = .incomparable
            return
        }
        duel.lastCandidate = candidate
        duel.lastPathCm = pathSinceResetCm
        if duel.updates == 1 { challengerDuels += 1 }
        let supported = duel.supportsRelocation(threshold: config.coldChallengerLogBayesFactor, corroborate: corroborate)
        if supported && !stationaryFrozen {
            // 接管前检查：从上一个发布点到候选的线段必须是合法路径（不穿墙、不跨无门的房间）
            guard hasRelocationCoverage(at: candidate) else {
                stepPublication?.challengerGate = .coverage
                spawnChallenger()
                return
            }
            guard walkable?.wallMotionIsClear(from: lastTrackedPosition ?? candidate, to: candidate) ?? true else {
                stepPublication?.challengerGate = .path
                spawnChallenger()
                return
            }
            stepPublication?.challengerGate = .adopted
            adopt(ch, candidate: candidate)
            challengerSwaps += 1
            spawnChallenger()
        } else {
            stepPublication?.challengerGate = supported ? .frozen : .evidence
            if duel.logRatio <= -config.coldChallengerLogBayesFactor || duel.updates >= config.coldChallengerWindowUpdates {
                spawnChallenger()
            }
        }
    }

    /// 换成挑战者的粒子和匹配状态（仍是「冷启动后已定到」；携带模式、静止冻结、找回这些主滤波器自己的状态不动）
    private func adopt(_ o: MagneticLocalizer, candidate: Point2) {
        clearWallStall()
        clearInertialCoast()
        clearClusterEvidence()
        stepPublication?.comparedBest = nil
        positionChange = .challengerRelocation
        xs = o.xs; ys = o.ys; bias = o.bias; scale = o.scale; logw = o.logw
        walkingOffsets = o.walkingOffsets; walkingOffsetStep = o.walkingOffsetStep
        ema0 = o.ema0; ema1 = o.ema1; ema2 = o.ema2
        off0 = o.off0; off1 = o.off1; off2 = o.off2
        offP = o.offP
        residuals = o.residuals
        residualDistanceCm = o.residualDistanceCm
        particleOffsetWasActive = o.particleOffsetWasActive
        obsEma = o.obsEma
        offsetEst = o.offsetEst
        offsetResiduals = o.offsetResiduals
        // 需要固定发布锚点时，用的正是通过 #100 覆盖检验的候选点。
        committed = config.sustainedClusterEvidence ? candidate : o.committed
        lastCenter = o.lastCenter
        motionSinceUpdate = o.motionSinceUpdate
        meanMotion = o.meanMotion
        lastEffectiveRatio = o.lastEffectiveRatio
        recentTotals = o.recentTotals
        sinceFixCm = o.sinceFixCm
        switchStreak = 0
        holdingAgainstFar = false
        lowStreak = 0
        if trackingAfterCold { lastGoodFix = committed; sinceGoodCm = 0 }
    }

    /// 冷启动定到：打开跟踪策略（见 `MagneticConfig.applyTrackingStrategy`），从这里开始记最后可靠位置
    private func enterTrackingProfile() {
        coldProfile = config
        config.applyTrackingStrategy()
        trackingAfterCold = true
        lastGoodFix = committed
        sinceGoodCm = 0
    }

    /// 回到全图找：换回冷启动档（没换过时什么都不做）
    private func leaveTrackingProfile() {
        guard trackingAfterCold, let cold = coldProfile else { return }
        config = cold
        coldProfile = nil
        trackingAfterCold = false
    }

    /// 减去最大值再归一到 Σw = 1（对数域），防止下溢。
    /// 按场景算地磁权重（每 5 次观测更新一次）。找位置时用下面四项相乘，已经定到时基本全给（见函数末尾）：
    /// - 磁场图密度：粒子加权中心 4 m 内有数据的格子比例（< 20% 几乎不用地磁，≥ 70% 全用）；
    /// - 走过的路：冷启动后走得越长，磁场序列越有区分度（< 5 m 只给一半，20 m 后全给）；
    /// - 磁场起伏：最近约 20 次读数 |B| 的标准差（< 1 µT 很平、匹配不出东西 → 打折）；
    /// - 标签一致：当前位置落在几成强标签范围里（≤ 30% 只给三成）。
    private func updateMagWeight(_ f: MagneticFeature) {
        recentTotals.append(f.total)
        if recentTotals.count > 20 { recentTotals.removeFirst(recentTotals.count - 20) }
        weightUpdates += 1
        guard weightUpdates % 5 == 0 || magneticWeight == 1 && weightUpdates < 5 else { return }
        // 加权中心
        let mx = logw.max() ?? 0
        var sw = 0.0, cx = 0.0, cy = 0.0
        for i in xs.indices { let w = exp(logw[i] - mx); sw += w; cx += w * xs[i]; cy += w * ys[i] }
        let c = Point2(cx / max(sw, 1e-12), cy / max(sw, 1e-12))
        var n = 0, cov = 0
        for gx in stride(from: -400.0, through: 400, by: 100) {
            for gy in stride(from: -400.0, through: 400, by: 100) where gx * gx + gy * gy <= 160_000 {
                let p = Point2(c.x + gx, c.y + gy)
                if let w = walkable, !w.isWalkable(p) { continue }
                n += 1
                if field.sample(at: p) != nil { cov += 1 }
            }
        }
        let coverage = n > 0 ? Double(cov) / Double(n) : 0
        let fCov = min(max((coverage - 0.2) / 0.5, 0), 1)
        let fPath = min(1, 0.5 + pathSinceResetCm / 4000)
        var fInfo = 1.0
        if recentTotals.count >= 10 {
            let m = recentTotals.reduce(0, +) / Double(recentTotals.count)
            let sd = (recentTotals.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(recentTotals.count)).squareRoot()
            fInfo = min(1, 0.4 + sd / 2.5)
        }
        let fAgree = externalAgreement.map { min(max(($0 - 0.3) / 0.4, 0), 1) * 0.7 + 0.3 } ?? 1
        magWeightFactors = (fCov, fPath, fInfo, fAgree)
        if hasConverged {
            // 已经定到（跟踪）：地磁跟踪很准（实测 0.7～1.1 m），全权给地磁；只有和标签明显对不上才打折
            magneticWeight = max(0.5, fAgree)
        } else {
            // 找位置（冷启动 / 丢了）：地磁容易被长得像的地方带偏，按场景打折，让标签 / 通道 / 运动先把范围定下来
            magneticWeight = max(config.magWeightFloor, fCov * fPath * fInfo * fAgree)
        }
    }

    /// 返回归一化前的 log Σ w（上次归一化之后各项似然 / 扣分的对数证据）；权重全是 −∞ 时返回 −∞
    @discardableResult
    private func normalize() -> Double {
        guard let mx = logw.max(), mx.isFinite else {
            logw = [Double](repeating: 0, count: logw.count)
            return -.infinity
        }
        var sum = 0.0
        for v in logw { sum += exp(v - mx) }
        let shift = mx + log(sum)
        for i in 0..<logw.count { logw[i] -= shift }
        return shift
    }

    private func effectiveCount() -> Double {
        var s2 = 0.0
        for v in logw { let w = exp(v); s2 += w * w }
        return s2 > 0 ? 1 / s2 : 0
    }

    /// 系统重采样到 m 个粒子 + 位置抖动 + 少量随机粒子（跟丢后能重新找回）。
    private func resample(to m: Int) {
        let n = xs.count
        var cum = [Double](repeating: 0, count: n)
        var acc = 0.0
        for i in 0..<n { acc += exp(logw[i]); cum[i] = acc }
        let step = acc / Double(m)
        var u = rng.uniform() * step
        var nx = [Double](repeating: 0, count: m), ny = nx, nb = nx, ns = nx
        var e0 = [Double](repeating: .nan, count: m), e1 = e0, e2 = e0
        var o0 = e0, o1 = e0, o2 = e0
        var src = [Int](repeating: 0, count: m)  // 每个新粒子的重采样来源下标；注入粒子为 -1
        var anchor = [Point2?](repeating: nil, count: m)  // 注入粒子的可走锚点
        var j = 0
        for i in 0..<m {
            while j < n - 1 && cum[j] < u { j += 1 }
            nx[i] = xs[j] + rng.normal() * config.roughenCm
            ny[i] = ys[j] + rng.normal() * config.roughenCm
            nb[i] = bias[j]
            ns[i] = scale[j]
            if j < ema0.count { e0[i] = ema0[j]; e1[i] = ema1[j]; e2[i] = ema2[j] }
            if j < off0.count { o0[i] = off0[j]; o1[i] = off1[j]; o2[i] = off2[j] }
            src[i] = j
            u += step
        }
        let inject = coastDistanceCm == nil
            ? Int(Double(m) * (hasConverged ? config.randomInjectionConverged : config.randomInjection)) : 0
        // 局部找回：注入粒子只撒在最后一次可靠位置附近的圆里，不在全图找
        let localCenter = localRecoveryCenter, localR = localRecoveryRadiusCm ?? 0
        for k in 0..<inject {
            let i = m - 1 - k
            let pa: (point: Point2, anchor: Point2?)
            if let c = localCenter {
                let ang = rng.uniform() * 2 * Double.pi, r = localR * rng.uniform().squareRoot()
                let q = Point2(c.x + cos(ang) * r, c.y + sin(ang) * r)
                // 锚点只在落到不可走区域时才用：最近的可走点，找不到就退回中心
                let off = walkable.map { !$0.isWalkable(q) } ?? false
                pa = (q, off ? (walkable?.nearestWalkable(to: q, radiusCm: 300) ?? c) : c)
            } else {
                pa = randomPositionWithAnchor()
            }
            let p = pa.point, a = pa.anchor
            nx[i] = p.x
            ny[i] = p.y
            src[i] = -1
            anchor[i] = a
            let uniformYaw = headingUnknown && (config.uniformHeadingForInjection || config.compassFreeHeading
                || (config.coldSequenceValidation && usesColdSequence))
            nb[i] = uniformYaw ? (rng.uniform() * 2 - 1) * Double.pi : rng.normal() * config.initialHeadingBiasSigmaDeg * Double.pi / 180
            ns[i] = 1 + rng.normal() * config.initialScaleSigma
            e0[i] = .nan; e1[i] = .nan; e2[i] = .nan
            o0[i] = .nan; o1[i] = .nan; o2[i] = .nan
        }
        let wallMotion = activeWallMotionMap
        for i in 0..<m {
            var p = Point2(min(max(nx[i], 0), field.widthCm), min(max(ny[i], 0), field.heightCm))
            if let w = walkable, !w.isWalkable(p) {
                if src[i] >= 0 {
                    // 抖动后落到不可走区域：退回它的重采样来源粒子的位置（不是旧数组里同下标的无关粒子）
                    p = Point2(xs[src[i]], ys[src[i]])
                } else {
                    // 注入粒子的格内偏移落到通道外：退回选中的格子中心（或最近的可走点），
                    // 绝不退回重采样来源，否则会被拉进已收敛（可能锁错）的簇里
                    p = anchor[i] ?? w.nearestWalkable(to: p, radiusCm: 300) ?? p
                }
            }
            // 抖动跨了房间（没经过门）：同样退回来源粒子
            if src[i] >= 0 {
                let source = Point2(xs[src[i]], ys[src[i]])
                let clear = wallMotion.map { $0.wallMotionIsClear(from: source, to: p) }
                    ?? !(roomGraph?.crossesWithoutDoor(from: source, to: p) ?? false)
                if !clear { p = source }
            }
            nx[i] = p.x
            ny[i] = p.y
        }
        if let parameters = config.correlatedLikelihood {
            if inject > 0 { predictResiduals(parameters) }
            let fresh = ResidualPair(parameters)
            residuals = src.map { $0 >= 0 ? residuals[$0] : fresh }
        }
        if !walkingOffsets.isEmpty {
            let old = walkingOffsets
            walkingOffsets = src.map { $0 >= 0 ? old[$0] : drawWalkingOffset() }
        }
        xs = nx; ys = ny; bias = nb; scale = ns
        ema0 = e0; ema1 = e1; ema2 = e2
        off0 = o0; off1 = o1; off2 = o2
        logw = [Double](repeating: -log(Double(m)), count: m)
    }

    // MARK: 估计

    /// 从 `seed` 开始（nil = 从权重总和最大的 2 m 方块开始）做均值漂移，返回簇中心、权重占比、1σ 不确定度。
    private func cluster(from seed: Point2?, refine: Bool = true) -> (center: Point2, mass: Double, unc: Double) {
        let n = xs.count
        let mx = logw.max() ?? 0
        var w = [Double](repeating: 0, count: n)
        var total = 0.0
        for i in 0..<n { w[i] = exp(logw[i] - mx); total += w[i] }
        guard total > 0 else { return (Point2(field.widthCm / 2, field.heightCm / 2), 0, field.widthCm) }
        var cx: Double, cy: Double
        if let s = seed {
            cx = s.x; cy = s.y
        } else {
            // 不从「单个最重粒子」开始：权重很平的时候，单个最重粒子可能是刚注入的随机粒子，估计会满图跳
            var mass: [Int: Double] = [:], sumX: [Int: Double] = [:], sumY: [Int: Double] = [:]
            let bin = 200.0
            for i in 0..<n {
                let k = Int(ys[i] / bin) * 100_000 + Int(xs[i] / bin)
                mass[k, default: 0] += w[i]
                sumX[k, default: 0] += w[i] * xs[i]
                sumY[k, default: 0] += w[i] * ys[i]
            }
            let top = mass.max { lhs, rhs in
                if stableClusterTies && lhs.value == rhs.value { return lhs.key > rhs.key }
                return lhs.value < rhs.value
            }!
            cx = sumX[top.key]! / top.value
            cy = sumY[top.key]! / top.value
        }
        let r2 = config.clusterRadiusCm * config.clusterRadiusCm
        var m = 0.0
        for _ in 0..<(refine ? 3 : 0) {
            var sw = 0.0, sx = 0.0, sy = 0.0
            for i in 0..<n {
                let dx = xs[i] - cx, dy = ys[i] - cy
                if dx * dx + dy * dy <= r2 { sw += w[i]; sx += w[i] * xs[i]; sy += w[i] * ys[i] }
            }
            if sw > 0 { cx = sx / sw; cy = sy / sw }
            m = sw / total
        }
        var sw = 0.0, vx = 0.0, vy = 0.0
        for i in 0..<n {
            let dx = xs[i] - cx, dy = ys[i] - cy
            if dx * dx + dy * dy <= r2 { sw += w[i]; vx += w[i] * dx * dx; vy += w[i] * dy * dy }
        }
        let unc = sw > 0 ? ((vx + vy) / sw).squareRoot() : config.clusterRadiusCm
        return (Point2(cx, cy), refine ? m : sw / total, unc)
    }

    public func estimate() -> MagneticEstimate { publishedEstimate(recordDiagnostics: false) }

    private func publishedEstimate(recordDiagnostics: Bool) -> MagneticEstimate {
        publication(estimate(reportingUncertainty: true), recordDiagnostics: recordDiagnostics)
    }

    private func publication(_ estimate: MagneticEstimate, recordDiagnostics: Bool) -> MagneticEstimate {
        guard recordDiagnostics || (includeDisplayUncertainty && config.honestUncertainty), !xs.isEmpty else { return estimate }
        // In search the estimate already used the unseeded winner; in tracking it used the anchor.
        let best = hasConverged ? (stepPublication?.comparedBest ?? cluster(from: nil).center) : estimate.position
        guard let mx = logw.max(), mx.isFinite else { return estimate }
        var sw = 0.0, sx = 0.0, sy = 0.0, mass = 0.0, mapped = 0.0
        let r2 = config.clusterRadiusCm * config.clusterRadiusCm
        for i in xs.indices {
            let w = exp(logw[i] - mx), p = Point2(xs[i], ys[i])
            sw += w; sx += w * p.x; sy += w * p.y
            if recordDiagnostics {
                let dx = p.x - best.x, dy = p.y - best.y
                if dx * dx + dy * dy <= r2 {
                    mass += w
                    if field.sample(at: p) != nil { mapped += w }
                }
            }
        }
        guard sw > 0, sw.isFinite else { return estimate }
        var e = estimate
        let mean = Point2(sx / sw, sy / sw)
        if config.honestUncertainty {
            e.displayDisagreementCm = max(e.position.distance(to: mean), e.position.distance(to: best))
        }
        if recordDiagnostics, let trace = stepPublication {
            e.publicationEvidence = MagneticPublicationEvidence(anchor: e.position, cloudMean: mean,
                bestCenter: best, bestMass: mass / sw, bestMappedShare: mass > 0 ? mapped / mass : nil,
                clusterGate: trace.clusterGate.rawValue, challengerCenter: trace.comparedChallenger, challengerGate: trace.challengerGate?.rawValue)
        }
        return e
    }

    /// reportingUncertainty = false：内部只要位置 / 簇内散布（收敛判定、挑战者比较、房间兜底），不多扫一遍粒子算报的不确定度
    func estimate(reportingUncertainty: Bool) -> MagneticEstimate {
        let seed = hasConverged ? committed : nil
        // 不再在发布时悄悄移动锚点：大修正只能走 decideSustainedCluster 或独立的重定位分支。
        let c = cluster(from: seed, refine: !config.sustainedClusterEvidence || seed == nil)
        let coast = coastDistanceCm
        let p: Point2
        if coast != nil || coastHandoffSigmaCm != nil || positionChange == .wallStallSidestep {
            p = committed ?? c.center
        } else if let w = activeWallMotionMap, let seed,
                  !wallMotionIsClear(w, from: lastTrackedPosition ?? seed, to: c.center) {
            if let last = lastTrackedPosition, !wallMotionIsClear(w, from: last, to: seed) {
                p = last
            } else {
                p = seed
            }
        } else {
            p = c.center
        }
        var conf = max(0, min(1, c.mass * (1 - c.unc / config.confidenceScaleCm)))
        // 估计点本身落在没有磁场数据的地方：地磁说了不算，置信度归零
        // （跟踪配置档关掉：没采过的地方本来就该纯推算，不算丢）
        if let coast { conf *= exp(-coast / 2000) }
        else if config.zeroConfidenceOffMap && field.sample(at: p) == nil { conf = 0 }
        var unc = config.honestUncertainty && reportingUncertainty ? reportedUncertainty(at: p, clusterUnc: c.unc) : c.unc
        if config.sustainedClusterEvidence && reportingUncertainty && holdingAgainstFar {
            // 锚点还在推算，但本地簇已失去支持，不应让导航把它当成可靠定位。
            unc = max(unc, config.lostUncertaintyCm)
        }
        if reportingUncertainty, wallProbe != nil { unc = max(unc, Self.wallProbeRadiusCm) }
        var e = MagneticEstimate(position: p,
                                 uncertaintyCm: max(unc, coastSigmaCm, coastHandoffSigmaCm ?? 0),
                                 confidence: conf, effectiveRatio: lastEffectiveRatio, updates: updateCount, converged: hasConverged)
        e.inertialCoasting = coast != nil
        e.wallMotionConstrained = activeWallMotionMap != nil
        e.wallProbeActive = wallProbe != nil
        e.positionChange = positionChange
        e.clusterUncertaintyCm = c.unc
        // 后验航向只在对外报的时候算（内部的收敛 / 挑战者判定不需要，省一遍粒子）
        if reportingUncertainty, let hb = clusterHeadingBias(center: p) {
            e.headingBiasRad = hb.mean
            e.headingBiasSigmaRad = hb.sigma
            e.headingMultimodal = hb.multimodal
        }
        // 房间：所有房间的权重一次算完，报权重最多的房间（不是加权平均点所在的房间——粒子分在两个房间时，
        // 平均点可能落在中间的走廊或离错的房间更近，正好是房间级兜底要管的情况）
        if config.reportRoom, let g = walkable?.rooms {
            let m = roomMasses(in: g)
            let order = m.indices.filter { m[$0] > 0 }.sorted { m[$0] > m[$1] }
            if let r = order.first {
                e.roomId = g.rooms[r].id
                e.roomMass = m[r]
                e.roomOnly = e.roomMass < config.roomPointMassThreshold
                if order.count > 1 { e.roomRunnerUpId = g.rooms[order[1]].id; e.roomRunnerUpMass = m[order[1]] }
            }
        }
        return e
    }

    /// 主簇内（离 center ≤ clusterRadiusCm）粒子航向偏差的加权圆周统计（不能对角度做算术平均：±179° 平均成 0°）。
    /// 多峰：36 格（10°）直方图上 ±30° 窗口的最大权重为主峰，离主峰 ≥ 90° 的窗口里最大权重 ≥ 0.2 即多峰。
    func clusterHeadingBias(center: Point2) -> (mean: Double, sigma: Double, multimodal: Bool)? {
        guard !xs.isEmpty else { return nil }
        let mx = logw.max() ?? 0
        let r2 = config.clusterRadiusCm * config.clusterRadiusCm
        let nb = 36
        var hist = [Double](repeating: 0, count: nb)
        var sw = 0.0, sc = 0.0, ss = 0.0
        for i in xs.indices {
            let dx = xs[i] - center.x, dy = ys[i] - center.y
            guard dx * dx + dy * dy <= r2 else { continue }
            let w = exp(logw[i] - mx)
            let c = cos(bias[i]), s = sin(bias[i])
            sw += w; sc += w * c; ss += w * s
            var a = bias[i].truncatingRemainder(dividingBy: 2 * Double.pi)   // 规范到 [−π, π)
            if a < -Double.pi { a += 2 * Double.pi } else if a >= Double.pi { a -= 2 * Double.pi }
            hist[min(Int((a + Double.pi) / (2 * Double.pi) * Double(nb)), nb - 1)] += w
        }
        guard sw > 0, sw.isFinite else { return nil }
        let r = min(max((sc * sc + ss * ss).squareRoot() / sw, 1e-12), 1)
        let sigma = (-2 * log(r)).squareRoot()
        // ±30° 窗口（7 格）权重
        var win = [Double](repeating: 0, count: nb)
        for k in 0..<nb { for d in -3...3 { win[k] += hist[(k + d + nb) % nb] } }
        for k in 0..<nb { win[k] /= sw }
        let main = win.indices.max { win[$0] < win[$1] }!
        var second = 0.0
        for k in 0..<nb {
            let sep = min(abs(k - main), nb - abs(k - main))          // 格数，1 格 = 10°
            if sep >= 9 { second = max(second, win[k]) }
        }
        return (atan2(ss, sc), sigma, second >= 0.2)
    }

    /// 报的 1σ（cm，见 `ReportedUncertainty`）：√(全部粒子相对 p 的均方距离 + (步长散布缺口 · min(L, 地图边长))²)，不小于簇内散布
    func reportedUncertainty(at p: Point2, clusterUnc: Double) -> Double {
        guard !xs.isEmpty else { return clusterUnc }
        let mx = logw.max() ?? 0
        var sw = 0.0, s2 = 0.0, m1 = 0.0, m2 = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx)
            let dx = xs[i] - p.x, dy = ys[i] - p.y
            sw += w; s2 += w * (dx * dx + dy * dy); m1 += w * scale[i]; m2 += w * scale[i] * scale[i]
        }
        guard sw > 0, sw.isFinite else { return clusterUnc }
        let mean = m1 / sw
        let particleVar = max(m2 / sw - mean * mean, 0)
        let lever = min(sinceFixCm, (field.widthCm * field.heightCm).squareRoot())
        let model = max(config.reportScaleSigma * config.reportScaleSigma - particleVar, 0).squareRoot() * lever
        return max(clusterUnc, (s2 / sw + model * model).squareRoot())
    }

    /// 每个房间的粒子权重占比（下标 = 房间编号；不在任何房间的粒子不计入任何房间，但计入总权重）
    func roomMasses(in g: RoomGraph) -> [Double] {
        let mx = logw.max() ?? 0
        var m = [Double](repeating: 0, count: g.rooms.count)
        var tot = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx)
            tot += w
            if let r = g.roomIndex(at: Point2(xs[i], ys[i])) { m[r] += w }
        }
        return tot > 0 ? m.map { $0 / tot } : m
    }

    // MARK: 静止冻结

    /// 正在静止冻结（`freezeStationary` 之后、`releaseStationaryFreeze` 之前）：step 不推粒子
    public private(set) var stationaryFrozen = false
    /// 冻结期间收到的位移（时刻取最近一次 `noteStationaryTime`），解冻时按需补推
    private var frozenBuffer: [(t: Int64, d: Point2, walkingDirection: WalkingDirectionMotion?)] = []
    private var stationaryClockMs: Int64 = 0

    /// 静止够久（在房间里坐着 / 站着不动）：粒子向**各自房间**的加权中心收拢，加权散布不超过 `stationaryFreezeSpreadCm`，
    /// 之后 step 的位移不推粒子（坐着时口袋里的伪步），直到 `releaseStationaryFreeze`。
    /// 只在 `config.stationaryFreeze` 打开、已经收敛、（有房间图时）权重最多的房间占比 ≥ `stationaryFreezeMinRoomMass` 时生效；
    /// 返回是否冻结了。粒子不会被挪到别的房间（不穿墙、不把 60/40 的房间之争硬判成 100/0），也不会被收进墙 / 家具里。
    @discardableResult
    public func freezeStationary() -> Bool {
        guard config.stationaryFreeze, hasConverged, !stationaryFrozen, !xs.isEmpty else { return false }
        if let g = walkable?.rooms {
            guard let top = roomMasses(in: g).max(), top >= config.stationaryFreezeMinRoomMass else { return false }
        }
        let centers = roomCenters()
        let spread = weightedSpread(toCenters: centers)
        if spread > config.stationaryFreezeSpreadCm {
            rescaleParticles(centers: centers, factor: config.stationaryFreezeSpreadCm / spread)
        }
        stationaryFrozen = true
        straightHeadingMotion = StraightHeadingMotion()
        frozenBuffer.removeAll()
        return true
    }

    /// 起身（真的在走了）：解除冻结，粒子散布（相对各自房间的中心）放大 `stationaryReleaseSpreadFactor` 倍（走不过去的粒子不动）；
    /// `replaySinceMs` 给了时，把冻结期间这之后收到的位移补推一次（起身后头几步在判定「真的在走」之前就发生了，不能丢）。
    public func releaseStationaryFreeze(replaySinceMs: Int64? = nil) {
        guard stationaryFrozen else { return }
        stationaryFrozen = false
        rescaleParticles(centers: roomCenters(), factor: config.stationaryReleaseSpreadFactor)
        let buf = frozenBuffer
        frozenBuffer.removeAll()
        if let since = replaySinceMs {
            let recent = buf.filter { $0.t >= since }
            let d = recent.reduce(Point2.zero) { $0 + $1.d }
            let motion = recent.reduce(nil as WalkingDirectionMotion?) { accumulated, item in
                item.walkingDirection?.merging(accumulated) ?? accumulated
            }
            if d.length > 0 { step(delta: d, feature: nil, walkingDirection: motion) }
        }
    }

    /// 告诉定位「现在几点」（冻结期间的位移缓冲按它打时间戳；`feedStationary` 会调）
    public func noteStationaryTime(_ tMs: Int64) { stationaryClockMs = tMs }

    /// 每个粒子 → 它所在房间的加权中心（中心落在墙 / 家具里或别的房间时，取该房间里权重最大的粒子，保证能走）；
    /// 没有房间图时全部用估计点
    private func roomCenters() -> [Point2] {
        guard let g = walkable?.rooms else {
            let c = estimate(reportingUncertainty: false).position
            return [Point2](repeating: c, count: xs.count)
        }
        let none = g.rooms.count
        let mx = logw.max() ?? 0
        var sw = [Double](repeating: 0, count: none + 1)
        var sx = sw, sy = sw
        var best = [(w: Double, p: Point2)](repeating: (-1, .zero), count: none + 1)
        var rid = [Int](repeating: none, count: xs.count)
        for i in xs.indices {
            let p = Point2(xs[i], ys[i])
            let r = g.roomIndex(at: p) ?? none
            rid[i] = r
            let w = exp(logw[i] - mx)
            sw[r] += w; sx[r] += w * p.x; sy[r] += w * p.y
            if w > best[r].w { best[r] = (w, p) }
        }
        var cs = [Point2](repeating: .zero, count: none + 1)
        // 不在任何房间格里的粒子（门洞、墙缝）向估计点收拢
        cs[none] = estimate(reportingUncertainty: false).position
        for r in cs.indices where sw[r] > 0 && r != none {
            let c = Point2(sx[r] / sw[r], sy[r] / sw[r])
            let ok = (walkable?.isWalkable(c) ?? true) && (r == none || g.roomIndex(at: c) == r)
            cs[r] = ok ? c : best[r].p
        }
        return rid.map { cs[$0] }
    }

    private func weightedSpread(toCenters cs: [Point2]) -> Double {
        let mx = logw.max() ?? 0
        var sw = 0.0, s2 = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx)
            let dx = xs[i] - cs[i].x, dy = ys[i] - cs[i].y
            sw += w; s2 += w * (dx * dx + dy * dy)
        }
        return sw > 0 ? (s2 / sw).squareRoot() : 0
    }

    /// 粒子相对 c 的加权 RMS 距离（cm）
    public func weightedSpread(around c: Point2) -> Double {
        let mx = logw.max() ?? 0
        var sw = 0.0, s2 = 0.0
        for i in xs.indices {
            let w = exp(logw[i] - mx)
            let dx = xs[i] - c.x, dy = ys[i] - c.y
            sw += w; s2 += w * (dx * dx + dy * dy)
        }
        return sw > 0 ? (s2 / sw).squareRoot() : 0
    }

    /// 每个粒子到它自己那个中心的偏移乘 factor。新位置不可走或换了房间时：收拢就退到中心（中心能走、在同一房间），放大就留在原地
    private func rescaleParticles(centers cs: [Point2], factor: Double) {
        let g = walkable?.rooms
        for i in xs.indices {
            let old = Point2(xs[i], ys[i]), c = cs[i]
            var p = Point2(c.x + (old.x - c.x) * factor, c.y + (old.y - c.y) * factor)
            p = Point2(min(max(p.x, 0), field.widthCm), min(max(p.y, 0), field.heightCm))
            var ok = walkable?.isWalkable(p) ?? true
            if ok, let g, g.roomIndex(at: p) != g.roomIndex(at: old) { ok = false }
            if !ok { p = factor < 1 ? c : old }
            xs[i] = p.x
            ys[i] = p.y
        }
    }
}
