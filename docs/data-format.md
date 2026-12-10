# 会话数据格式

iOS 和 Android 采集端输出完全相同的格式，`tools/calibrate.py` 直接读取。

每次录制生成一个会话目录，命名为 `<平台>_<设备标签>_<yyyyMMdd_HHmmss>/`，目录内容如下：

| 文件 | 内容 |
|---|---|
| `meta.json` | 平台、机型、系统版本、App 版本、开始/结束时间、设备标签 |
| `ble.csv` | 每条广播一行 |
| `wifi.csv` | 每次 Wi-Fi 扫描里每个 AP 一行（可选，只有 Android 能扫） |
| `imu.csv` | 约 50 Hz，每个样本一行 |
| `marks.csv` | 每次打点一行 |

所有时间戳 `t_ms` 都是 **Unix 毫秒**（UTC）。

## ble.csv

```
t_ms,point_id,esl_id,rssi,src,mfg_hex
```

- `point_id`：录制这条广播时正在进行的打点编号，不在打点期间为空。
- `esl_id`：标签 ID。解析规则：
  1. 取公司 ID = 13（0x000D）的厂商数据（目标标签广播的厂商 ID）；
  2. 去掉公司 ID 后，payload 长度必须 ≥4 且 <8；
  3. 取前 4 字节，转成大写十六进制，用 `-` 连接，例如 `1A-2B-3C-4D`。

  非标签广播的 `esl_id` 为空。只有关闭「仅标签」开关时才会记录这类广播。
- `rssi`：dBm。iOS 上 RSSI 返回 127 表示不可用，这类记录直接丢弃。
- `src`：发出广播的设备标识。Android 记录 MAC 地址；iOS 拿不到 MAC，记录 CoreBluetooth 分配的 peripheral UUID。
- `mfg_hex`：完整的厂商数据，**包含** 2 字节公司 ID（小端序）。

## wifi.csv

```
t_ms,bssid,rssi,freq
```

可选文件。iOS 第三方 App 拿不到 Wi-Fi 扫描结果，只有 Android 采集端（和公开数据集转换脚本 `tools/bench/ilc_convert.py`）会写；
定位只在评估加 `--wifi` 时用（`public/pdr/cold-wifi` 场景）。

- `t_ms`：这一轮扫描结果上报的时刻。同一轮扫描的各个 AP 用同一个 `t_ms`，读取时按 `t_ms` 分组成一次扫描。
- `bssid`：AP 的 MAC 地址，小写，冒号分隔，例如 `a8:0c:ca:03:9d:d7`。
- `rssi`：dBm。
- `freq`：信道中心频率（MHz），例如 2437、5180。

系统会把之前缓存的旧结果混进新一轮扫描里：AP「最后一次被看到」的时刻比上报时刻早 5 秒以上的不写进来。

## imu.csv

```
t_ms,ax,ay,az,gx,gy,gz,mx,my,mz,mag_acc,qw,qx,qy,qz,heading_deg
```

数值统一换算成 **Android 传感器约定**，两个平台的数据可以用同一套算法处理：

| 列 | 单位 | 约定 |
|---|---|---|
| ax..az | m/s²，含重力 | 手机屏幕朝上平放时 az ≈ **+9.81** |
| gx..gz | rad/s | 右手系，逆时针为正 |
| mx..mz | µT | 已校准的磁场 |
| mag_acc | — | 磁场精度。iOS 取 -1 到 2（`CMMagneticFieldCalibrationAccuracy`）；Android 取 0 到 3（`SENSOR_STATUS_*`） |
| q* | — | 姿态四元数，只作参考 |
| heading_deg | ° | 系统给出的航向。不可用时为 -1 |

iOS 端的换算方法：
- 加速度：`a_android = -(userAcceleration + gravity) × 9.80665`。CoreMotion 用的单位是 g，而且符号与 Android 相反。
- 陀螺仪和磁场：坐标轴定义与 Android 相同（x 向右，y 指向手机顶部，z 垂直屏幕向外），不需要换算。

## marks.csv

```
point_id,x_cm,y_cm,t_start_ms,t_end_ms,note
```

- `x_cm`、`y_cm` 是场地地图坐标，单位 cm，可以不填。
- 做标定时，**两台手机要并排同时打点，并使用相同的 point_id**。

---

# 格式 v2：地磁可行性实验的附加文件（仅 iOS）

`meta.json` 里 `format_version` 为 2 时，会话目录除上述文件外还有下列文件。v1 的四个文件不变，`calibrate.py` 不受影响。
`meta.json` 另有 `setup_note`（保护壳 / MagSafe / 手持姿态备注）和 `sensors_available`（本次各传感器是否可用）。

| 文件 | 列 | 频率 | 说明 |
|---|---|---|---|
| `mag_raw.csv` | `t_ms,mx,my,mz` | ≈100 Hz | 原始磁力计，µT，设备坐标系，**未做偏置校正**。与 `imu.csv` 里已校准的 `mx..mz` 相减即系统当前估计的偏置，用来检测校准跳变 |
| `baro.csv` | `t_ms,rel_alt_m,pressure_kpa` | ≈1 Hz | 相对高度（起点为 0）与气压 |
| `heading.csv` | `t_ms,magnetic_deg,true_deg,accuracy_deg,x,y,z` | 事件 | CLHeading；`true_deg` 无定位授权时为 -1 |
| `pedometer.csv` | `t_ms,steps,distance_m,cadence_hz,pace_s_per_m` | 事件 | CMPedometer 累计值，缺项为空 |
| `device.csv` | `t_ms,battery,battery_state,thermal,low_power,brightness` | 1 Hz | `thermal`：0 正常 1 偏热 2 严重 3 危急 |

尚未包含：ARKit 位姿（阶段 1 后续，建图真值用）。

---

# 格式 v3：建图采集会话（仅 iOS，`meta.json` 里 `survey: true`）

在 v2 的基础上多两个文件。`meta.json` 另有 `map_width_cm`、`map_height_cm`、`arkit: true`。

`meta.json` 还可以有（扫描段合成之后的地图，见 [scan-and-map-management.md](scan-and-map-management.md)；老会话没有，按 `[0, 0]` 处理）：

| 键 | 说明 |
|---|---|
| `map_origin_offset_cm` | 录制时地图的累计原点偏移 `[x, y]`（cm）。地图后来因为接着扫往 −x / −y 扩展而整体平移过时，读会话的一方（`SurveySessionLoader` / `LiveRunLoader`，hpass-build、`SessionEvaluator` 走同一入口）把 `anchors.csv` / `track.csv` 里的地图坐标加上「地图现在的 `originOffsetCm` − 这个值」；ARKit 坐标不动。会话文件本身不改写 |
| `map_geometry_version` | 录制时地图的几何版本（扫描段注册表每次几何改动递增），只作记录 |
| `map_frame_id` | 录制时地图的基准 AR 坐标系身份（`frameId`），只作记录 |
| `quality_score` / `quality_grade` / `quality_kept` / `quality_reason` | 采集时质量打分的结果（详见 `quality.json`）。`quality_kept = false` 的会话整个不用 |

| 文件 | 列 | 频率 | 说明 |
|---|---|---|---|
| `arkit_pose.csv` | `t_ms,x_m,y_m,z_m,qx,qy,qz,qw,tracking,limited_reason` | ≈30 Hz | ARKit 世界跟踪位姿。世界系重力对齐，x 右、y 上、z 朝向观察者；俯视时 (x, z) 与地图 (x, y) 手性相同。`tracking`：0 不可用、1 受限、2 正常；`limited_reason`：1 初始化、2 运动过快、3 特征不足、4 重定位、9 其他 |
| `anchors.csv` | `t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note` | 事件 | 操作者在 App 里长按地图记下的已知位置。`kind`：`start` 起点；`reanchor` 走动中的修正；`heading` 设朝向（记的是当时的估计位置，**不是真值**）；`end` 结束时的估计位置（**不是真值**）。`checkpoint` 精度实验的过点打卡（地图坐标 = 长按的已知点，**是真值**，但**不参与对齐**；`note` 里有当时 App 估计的位置「估计 x y 偏 N cm」；`meta.json` 里 `checkpoint_mode: true`）。`ar_*` 是同一时刻 ARKit 的 (x, z)，单位 cm |

| `quality.json` | `CollectionQualityMonitor.Summary` | 结束时 | 采集时质量打分（10 秒一段，和云端 `SessionQualityGate` 同一套阈值）：`score` 0～100、`grade` 好 / 一般 / 差、`kept`、`reason`、`droppedSpansMs`（差段连同前后各一段，绝对毫秒）、`autoStopped` / `stopReason`、`windowList`（每段的分数和问题）。读会话（`SurveySessionLoader`，手机建图和 hpass-build 同一入口）时 `droppedSpansMs` 里的磁场和蓝牙样本不用；`kept = false` 的会话 App 不上传、手机建图不列出、`cloud_build.py` / hpass-build 跳过。没有这个文件（旧会话）= 全部照用 |

离线建图时只把 `start` 和 `reanchor` 当真值：相邻两个锚点之间，用它们拟合「旋转 + 平移」把 ARKit 轨迹对到地图上，终点残差按时间线性摊回去；最后一个锚点之后沿用上一段的旋转，且最多信任 30 m。

---

# 格式 v4：imu.csv 加重力列、四元数写真值（`meta.json` 里 `format_version: 4`）

`imu.csv` 在 v1 的 16 列后面再加三列，老的读取方（只看前 10 列）不受影响：

```
t_ms,ax,ay,az,gx,gy,gz,mx,my,mz,mag_acc,qw,qx,qy,qz,heading_deg,gvx,gvy,gvz
```

| 列 | 单位 | 约定 |
|---|---|---|
| qw..qz | — | **真的**姿态四元数（设备系 → 参考系，参考系 z 朝上）。v3 及以前实时定位页写的是占位 1,0,0,0，不能用；不可用时全 0 |
| gvx..gvz | m/s² | 设备系里的「向上」× g，**Android `TYPE_GRAVITY` 约定**：屏幕朝上平放 ≈ (0, 0, **+9.81**)，和 ax..az 同号。iOS 的 `CMDeviceMotion.gravity` 平放是 (0, 0, −1) g，写入时要 **× −9.81**，否则 Bz 直接反号。不可用时留空 |

读取端（`IMUSample.fromCSV`）按列数判断：≥ 19 列视为 v4，重力列模长在 5～15 m/s² 之间才用、四元数模长接近 1 才用；
老文件照旧只读前 10 列，姿态和地磁特征退回加速度低通，行为不变。

为什么要这几列：摆臂时手的离心加速度会把「加速度低通」估的向上方向带偏几十度，Bz 差 10～20 µT；CoreMotion 的 gravity 是陀螺辅助的，
不受影响。iOS 端的参考系要用 **不含磁力计** 的 `.xArbitraryZVertical`（`.xArbitraryCorrectedZVertical` 仍用磁力计改善偏航），
偏航只靠陀螺 + 重力，磁场由我们自己处理；换参考系后 `CMDeviceMotion.magneticField` 可能不可用，偏置估计要走原始磁力计那条路（待真机核对）。
四元数目前只在没有重力列时用来推向上方向，**偏航不用**（iOS 四元数到这个约定的换算还没在真机上核对）。

公开数据转换器（`tools/bench/ilc_convert.py`）写 `format_version: 4` + `imu_quat_frame`；iOS App 写 `imu_format: 4` + `attitude_frame`（下表）。
读取端两种都认，只按列数判断格式。

`meta.json` 的 `imu_quat_frame` 说明四元数的参考系（公开数据）：

- `x_arbitrary_z_vertical`：iOS `CMAttitudeReferenceFrame.xArbitraryZVertical`（偏航任意，只用陀螺 + 重力，**不用磁力计**）。
  注意 `.xArbitraryCorrectedZVertical` 会用磁力计改善偏航，不是我们要的；
- `android_rotation_vector`：Android `TYPE_ROTATION_VECTOR`（东北天，偏航参考磁北；公开 ILC 数据集转换时用它）；
- 没有这个键或为 null：四元数不可用。

`meta.json` 相关字段：

| 字段 | 说明 |
|---|---|
| `imu_format` | 4 |
| `attitude_frame` | 实时定位 / 盲测：本机有没过期（30 天，占位）的硬铁偏置存档时 `xArbitraryZVertical`（姿态不用磁力计），否则 `xArbitraryCorrectedZVertical`（iOS 照常给校准后磁场；定位不用 CoreMotion 的姿态 / 偏航，所以不受磁力计参与姿态的影响）；建图 / 采集：`xMagneticNorthZVertical`（要 iOS 校准后磁场和系统航向） |
| `mag_calibration` | 当前状态（最终 meta 为结束状态）。`ios`：mx..mz 是 iOS 校准后磁场；`app_hard_iron:<来源>`：App 自行扣偏置。来源有 `learned`（本机存档，含手动校准）、`sphere_fit`（现场球拟合）、`auto_learned`（独立验证通过的自动偏置）、`none`、`estimating`、`rejected`。后两者隔离磁观测，mx..mz 为 0、mag_acc = -1。 |
| `mag_bias_ut` | 用到的偏置 [x, y, z] µT（有时才写） |
| `mag_calibration_device` | iOS 建图会话可选。每部手机、每张地图独立生成的随机标识（64 位十六进制字符），用于同机跨会话磁场偏置估计。标识只保存在本机 Keychain，随会话写入该地图的元数据。历史会话可以没有此字段。设备标签可编辑，不能作为物理设备身份。 |
| `mag_pollution` | true = 当前因偏置不可用而隔离磁观测；恢复后为 false，不表示整场都可信。 |
| `mag_saved_check` | 启动时核对存档：`median_ut` 为原强度中位数，`turn_count` 为有效短转动数（0～4），满 4 段才有 `turn_score_ut`（µT）。不足 4 段不是校准通过的证据。该记录本身不代表切换偏置；转动分数触发重估时另记 start，reason 为 `saved_rotation_residual`，samples 为 4。 |
| `mag_calibration_events` | 自动校准时才有，按发生顺序记录 `kind`、`t_ms`、`reason`、`samples`。start 记旧偏置、存档时间 / 来源、允许范围；estimate 记拟合样本数与候选；accepted / rejected 记独立验证样本数、`median_ut`、`rms_ut`、`bias_ut`。accepted 另记旧值在同批样本上的分数（若有）、`store_action`（replace / refresh / keep）、实际是否写入 `persisted`；timeout 记有效配对总数。 |
| `attitude_frame_segments` | 自动校准会话各参考系首条 IMU 的 `t_ms` 和 `frame`；中途切换时顶层 `attitude_frame = mixed`，不要跨段直接比较四元数偏航。 |

自动校准期间，`mag_calibration_pairs.csv` 保存估计器的原始输入（`t_ms,raw_ms,ios_mx,ios_my,ios_mz,ios_acc`；按 raw_ms 连接 mag_raw.csv，低精度、超时差、重复样本仍须过滤）。不要用 imu.csv 里的全零或 App 已扣偏置的结果反推 iOS 校准读数。
按事件时间区分旧偏置、隔离段与新偏置；发生恢复的会话不再给整场写单个 `mag_bias_ut`，accepted 事件的 `bias_ut` 才是从该时刻起生效的偏置。`mag_bias_fit_rms_ut` 在自动恢复时是验证集三轴配对差的 RMS（µT），不是球面半径残差。

`mag_acc`：`ios` 时同 v1；`app_hard_iron` 时 2 = 存档偏置、1 = 现场拟合或本次新学偏置、-1 = 没有可用偏置。
mx..mz = 0,0,0 的行（没有偏置时）不是校准值：离线估偏置（`SurveyMapBuilder` / `RawBiasTracker`）和出特征都跳过它们。

## 实时定位 / 盲测会话（`mag-tracks/<时间>_files/`，`meta.json` 里 `live: true`）

不开摄像头也录。文件：`imu.csv`（v4）、`mag_raw.csv`、`ble.csv`、`signs.csv`、`track.csv`（结束时拷入）、`ui.csv`、`meta.json`；
开了「视觉增强」且摄像头打开过时另有 `arkit_pose.csv` 等（`arkit: true`）。盲测会话另有 `acc_raw.csv`。

`track.csv`：

```
t_ms,x_cm,y_cm,unc_cm,conf,pdr_x,pdr_y,heading_deg,steps,b_total,b_vert,b_horiz,check,src,trust,posture,lat_left_cm,lat_right_cm,room_id,carry_mode,room_mass,carry_auto,frozen,mag_updates,mean_x_cm,mean_y_cm,best_x_cm,best_y_cm,anchor_mean_cm,anchor_best_cm,mean_best_cm,best_mass,best_mapped_share,cluster_gate,ch_x_cm,ch_y_cm,challenger_gate,wall_probe,sidestep
```

- `src`：终端用户定位里恒为 `pdr`（计步永远推粒子）。旧版本出现的 `visual` / `vio` / `vio-raw` 不再产生。
- `check`：`视觉观测` 表示这一刻用了一次视觉重定位当位置观测（σ 50 cm，只在「视觉增强」开着、手机竖持时）。
- `room_id` / `room_mass`：地图有房间单元时，粒子权重最多的房间和它的权重占比（< 0.7 时界面只报房间级）；没有房间图时为空。
- `carry_mode`：盲测会话声明的携带方式（中途切换后跟着变），普通定位为空。
- `carry_auto`：惯导引擎自动判的携带方式（texting / upright / calling / swinging / pocket / bag / still / unknown；「按携带方式调整」关着时恒为 unknown）。
- `frozen`：1 = 静止冻结中（房间图地图上坐着不动够久，粒子不随伪步移动）。

以下为追加的诊断列（旧文件没有；无粒子滤波估计时留空），不另起文件。每个发布节拍一行，按 `t_ms` 与 UI 对齐：

- `mag_updates` 是已完成的磁更新数，不是发布行号。原有 `x_cm,y_cm` 是滤波器本拍发布的位置（下称锚点），不是 PDR、全云均值或屏幕平滑后的点；搜索中只是候选。
- `mean_x_cm,mean_y_cm` 是全云后验加权均值；`best_x_cm,best_y_cm` 是不以锚点为种子、从最重网格开始找出的簇中心。`anchor_mean_cm,anchor_best_cm,mean_best_cm` 分别是三对点的直线距离。均为地图系 cm。
- `unc_cm`：实时档保留原簇内散布、全云 RMS 与步长误差模型，以及试探/续航等下限；另外不小于 `max(anchor_mean_cm, anchor_best_cm)`。这是显示值（`MagneticEstimate.reportedUncertaintyCm`），不替换供导航质量和回放评测使用的原 1σ（`uncertaintyCm`）。没录制时蓝点也用同一下限；若云与锚点一致地走错，它们的分歧仍可以很小。
- `best_mass` 是该中心一个簇半径内的粒子权重占全云的比例；`best_mapped_share` 是其中能采样到磁图的权重占**该簇**的比例（0–1；簇权重为零时留空）。衡量地图覆盖，不代表这一拍有新读数或匹配正确。
- `cluster_gate` 记本拍主滤波器普通换簇的结果，不猜挑战者的原因。`accepted`＝选中，`no_update`＝没有比较；`path/fresh/mapped/mass` 分别表示路径不合法、缺新鲜磁证据、磁更新没有有图权重、候选优势不足；`wall_probe/wall_retry/coverage` 是局部试探、沿墙重试、候选附近覆盖不足；`confirmation` 是连续确认尚不足。若走了其他分支而未做普通比较，磁更新记 `coast/coast_handoff/wall_reanchor`。即使远簇被拒，本地小幅校正仍可能发生。
- 独立挑战者只在原比较分支实际取了候选时记录 `ch_x_cm,ch_y_cm`；`challenger_gate` 空表示本拍无已收敛挑战者参与。已收敛但局部试墙暂停比较时只记 `wall_retry`，不补算坐标。`near/window/incomparable/evidence/frozen/coverage/path` 依次表示与主点太近、未同步磁更新、证据不可比、胜窗不足、已赢但冻结、候选覆盖不足、路径不通；`adopted` 表示接管。门名来自本拍决策，均值与最重簇来自最终发布时的主云（含接管或试探撒点）。
- `wall_probe` 为本拍末是否在试探；`sidestep` 为本拍是否发布了 `wall_stall_sidestep` 重锚（均为 0/1，可同时为 1）；静止冻结仍读原有 `frozen`。三者独立，不用跳点阈值推断。

`ui.csv`（随会话目录导出、上传；旧会话可能没有）：

```csv
t_ms,x_cm,y_cm,converged,loc_state,unc_cm,jump_reason,wall_recovery
```

- 普通发布和 `track.csv` 共用传感器时间戳，坐标是平滑后实际送去绘制的蓝点，不是候选坐标。开始搜索、手动修正、直接视觉定点等即时事件用事件时刻，未必有对应的 `track.csv` 行。
- `unc_cm` 与蓝点显示的不确定度相同。没有蓝点时坐标和 `unc_cm` 留空；丢失时保留最后画出的点和它的不确定度。距离及不确定度单位均为 cm；`converged` 为 0/1；`loc_state` 为 `searching`、`tracking`、`lost` 或 `coasting`。
- 只有蓝点比上一次可见位置移动 **>3 m** 时才写 `jump_reason`，中间无点也保留比较基准；首次出现不是跳点。原因码：`cluster_switch`、`challenger_relocation`、`recovery_after_lost`（局部找回或旧版回捕兜底）、`reacquisition`（全局重获）、`manual_fix`、`coast_reanchor`、`visual_fix`、`unknown`。
- `wall_recovery`（旧会话没有）：`probing` 是局部粒子试探；`wall_stall_sidestep` 是同侧绕墙端的有界重锚，`wall_stall_reanchor` 是磁证据支持的换侧。没有事件或试探时为空；此列不受 3 m 阈值限制。
- `review.csv` 仍专供视觉真值复核，可能只有表头；缺少 `ui.csv` 不能解读为零跳点。

`acc_raw.csv`（盲测机 / 伴随真值机，对时用）：`t_ms,ax,ay,az`，≈100 Hz 原始加速度计（`CMAccelerometerData`），
m/s²，Android 约定（含重力，平放 az ≈ +9.81）。

盲测会话 `meta.json` 另有：`purpose: "blind_test"`、`protocol: "office-carry-v1"`、`camera: false`、`carry_mode`、
`route`、`pair_id`（伴随机广播的 8 位十六进制配对编号）、`pair_source`（`ble` / `manual` / 空）、`bumps_ms`（在线检测到的敲击时刻，只作核对，
离线以 `acc_raw.csv` 互相关为准）、`mode_switches`（`[{t_ms, mode}]`）、`map_id`、`map_version`、`model`、`battery_start/end`、
`thermal_start/end`、`proximity_monitoring`。所有实时定位会话还写 `carry_motion`（「按携带方式调整」开没开）、`room_constraints`、
`ble_background: false`（蓝牙只在前台扫）、`mag_pollution`。新会话还写 `walking_direction_pdr_requested`（本次开始时的设置）、
`walking_direction_pdr`（实际生效）、`turn_aware_pdr`、`magnetic_heading`、`depth_mode`、`magnetic_localizer`。
装有粒子滤波器时再写 `wall_tangent_motion`、`wall_corner_recovery`、`inertial_coast`、`stationary_freeze`；这些是配置开关，不代表整段都满足运行条件。
结束时用当前引擎配置更新。旧会话缺字段表示未知，不等于关。

伴随真值机用建图采集的测试会话（`survey: true`、`purpose: "test"`，格式 v3），`meta.json` 另有 `role: "gt_companion"`、
`pair_id`、`lever_arm_cm`、`bumps_ms`、`mode_switch_marks_ms`；地贴处的长按修正记在 `anchors.csv`（`kind = reanchor`）。

## 单设备复走会话（开发者模式 → 一键复走）

每趟独立启停。底图、证据仍是原有的 `survey: true` 会话；盲评是 `live: true, survey: false, purpose: "blind_test"`，不是建图采集，也不是下面的双机协议。复走目录名在时间戳后加 `_rewalk_<本次随机 UUID>`（实时目录再加 `_files`）；同一秒重试也不覆盖失败的记录。

`meta.json` 的可选 `rewalk` 对象如下，普通会话没有这个键：

| 键 | 含义 |
|---|---|
| `plan_id`, `walk_id`, `walk_kind` | 计划、趟次 UUID；用途预先指定为 `base`（底图）、`evidence`（跨时段证据）或 `blind`（互斥盲评） |
| `route`, `segment`, `direction` | 现场约定的路线、路段和方向（`forward` / `reverse`） |
| `ar_role`, `time_zone` | 相机用于真值（`truth_only`）；开始时的本地时区。精确时间取顶层 `start_ms`、`end_ms` |
| `bias_saved_ms`, `bias_source` | 出发前体检通过的有效偏置存档的保存时间和来源；不是补记时间 |
| `annotation_saved` | 启动时为 false。结束后提交补记，原子写回成功才变为 true |
| `session_id`, `local_day`, `day_part` | 补记时按真实会话目录、**开始**时间及时区填写；本地日期为 YYYY-MM-DD，时段为 `morning` / `afternoon`（当地中午为界） |
| `tags`, `note` | 现场变化标签数组与自由备注（例：人多、家具移动；无变化可单标） |
| `normal_ar_recorded`, `recording_issue`, `capture_error` | 前者据落盘正常跟踪行填写，不是“已打开相机”的推测。后两项仅在录制检查不通过、相机中断等情况下出现；能正常收尾的异常会话也可保存备注，但不计计划进度 |

**采集**沿用已知点标记、设方向和途中修正；不以地磁估计代替已知点。**盲评**从任意位置自动冷启动，定位器不使用摄像头或蓝牙。另一个只写文件的 AR 会话记录 `arkit_pose.csv`；经过已知点时站定，在专用地图上长按，只写 `anchors.csv` 的 `start` / `reanchor`，不传给定位器。第一个标记可以在启动后作；前两个标记须相距至少 5 m，且地图距离与 AR 位移比须在 0.9～1.1，供离线对齐。盲评结束时顶层 `camera`、`arkit` 表示真值相机是否建立日志，并非定位开了视觉增强。回放使用 IMU 计步，禁用视觉和 BLE 观测；AR 与已知点只用作评分参考。

三个用途的会话**仅存本机**，不进普通建图候选，不执行自动上传、中途存档上传或补传。需要研究数据时在「数据管理」按会话编号导出。未正常收尾、没有所需实录传感器行或已知点锚、或采集质量未通过，均不计完成。盲评结束时 `mag_pollution: true` 或中途有 `mag_calibration_events.kind` 为 `start` / `rejected` / `timeout`，也只保留补记，不计作整趟；随后自动恢复不能追认之前的观测。完成清单仅表示走完录制计划，不证明真值质量、共同覆盖或定位效果；离线仍须逐段检查。

## 盲测 / 真值伴随会话（办公室双机协议，`tools/lab/office_carry.py`）

| `meta.json` 键 | 盲测机 A | 伴随机 B | 说明 |
|---|---|---|---|
| `purpose` / `role` | `purpose: blind_test` | `role: gt_companion`（App 写的；建图测试会话 `purpose: test`），或 `purpose: ground_truth` | |
| `camera` | `false`（必须） | — | 有摄像头的盲测会话不收 |
| `pair_id` | 必须 | 必须，和 A 相同 | 配对用 |
| `carry_mode` | `texting` / `pocket_front` / `hand_swing` / `calling` / `bag` / `mixed` … | — | `texting` 等手持看屏的方式已知起点时给真值起步朝向，其余整圆 |
| `lever_arm_cm` | — | 默认 25 | 盲测机在伴随机后面多远（沿行进方向） |
| `map_id` | 必须 | 可选（没有就跟着配对的盲测会话） | |

两机开始、结束各叠在一起敲三下（间隔约 0.5 s）；对时优先用两机的 `acc_raw.csv`（100 Hz），没有时用 `imu.csv`；B 要么是带 `arkit_pose.csv` + `anchors.csv` 的建图式会话，要么已经有导出的 `truth.csv`。

## 位置真值导出（`tools/magmap.py --truth-dir`）

`<会话名>.csv`，列 `t_ms,x_cm,y_cm`，约 10 Hz，是对齐后的地图坐标。给 `hpass-replay` 离线回放用。

## 磁场图（`magmap.json`）

`tools/magmap.py` 的输出，也是 App「地磁定位」页导入的格式：

```json
{ "width": 2000, "height": 1000, "mapElementList": [], "markPoints": [{"id":"1","x":100,"y":200}],
  "magField": { "cellCm": 50, "cols": 40, "rows": 20,
                "cells": [[|B|, Bz, Bh] 或 null, …], "sigma": [[…] 或 null, …], "counts": [n, …] } }
```

数组按行优先，下标 = row × cols + col；单位 µT。`counts` 是每格真实样本数（补齐的格子为 0），只用于质检。

## AR 复采证据快照 v1（离线，不随会话上传）

`tools/ar_survey_summaries.py` 是[引导采集设计 §3、§7](ar-guided-survey-design.md) 的第二步。它不建磁图、不读云端地图包，也不从涂色推测走过的次数。输入固定为已批准的 `office-v1.json → sets.dev` 中未排除、非 11/9 的 survey。按白名单精确读文件，不扫描其他 zip。每条只读 `meta.json / quality.json / arkit_pose.csv / anchors.csv`。平面图是单独的 `map_<map_id>.json`；目前仅支持办公室房间图。

```sh
python tools/ar_survey_summaries.py --sessions "$DEV_SURVEY_DIR" --map "$FLOOR_PLAN" \
  --now-ms 1794528000000 --max-age-ms 86400000 --out "$OUTSIDE_REPO"
```

会话目录放 `<会话名>.zip` 或解压的 `<会话名>/`；不需要 Swift 或联网。输出 `survey-path-snapshot.json` 用临时文件原子替换。缺少白名单原包、平面图无效、整批无法核验任何 AR 分母时不发布；命令失败不能把上次文件当本次结果。完整快照、编辑、复核件与轨迹只留仓库外。普通 CI 只用合成数据。

### 哪些证据才给票

1. **会话与时钟。** 已结束的 `purpose=build` survey，非 live、test 或 blind；复走记录还须检查 `rewalk.walk_kind / annotation_saved / recording_issue`。采集时间取 `start_ms`，不是文件日期。先从原始 AR 位姿行数得出整趟 `tracking == 2 / total`（不是清单四舍五入的比例）；分母不能核验只留审计记录。AR 时间只加一次清单的 `arkit_time_shift_s`；锚点、质检窗和配准窗已经是录制时钟的 epoch ms。
2. **目标格。** 1 m 方格，从地图局部 (0,0) 起，`k = row * ceil(widthCm/100) + col`。分母为格心在地板多边形内、且不在障碍多边形、墙或家具矩形内的全部目标格，不是“有磁图的格”。这是复采掩码，不是导航图：不扩门洞，也不做刷子膨胀。墙绕中心转；货架绕左上角转。实际点自身也必须可走，且到格心的线段不得跨墙、家具或房间边界。`gridID` 绑定完整平面图摘要、地图/楼层、frame、几何版本、原点偏移、格宽、布局和目标格集合。录制几何、frame、原点任一不符就拒绝；v1 不尝试挽救旧图。仅凭长宽相等不能平移复用。
3. **先有复核，再取点。** 可选 `--reviews DIR`，从中按白名单读 `<会话名>.json`。这是受信的**开发集独立构建及偏置复核**，不是由生成器给自己签的通过单。先运行一次取得本次的 `sourceID/gridID`；负责复核的人需查原始报告、编辑状态和偏置记录。没有证据就不提供复核件，不能把“没写坏窗”解释成“全程有效”。

   | 复核件字段 | 含义 |
   |---|---|
   | `walkID, sourceID, gridID`（字符串） | 精确匹配会话名、原始输入及清单行摘要、本次格系；源字节或编辑改变，旧复核件失效 |
   | `buildID, kept, excluded, independentAnchors` | 可追查的开发集构建报告标识、构建接纳、人工排除、用于投影的锚点是否有独立位置依据。只有明确的 true / false / true 才可计票；端上拒收单独生效 |
   | `retainedMs` | 最终构建有有效样本且配准审定的时间段正清单；线下拒收、未验证的尾段、失锁等切在清单之外。不能直接拿整次录制起止代替 |
   | `biasEvidenceID, biasValidMs` | 可追溯的偏置核验记录标识及其有效时间段正清单。作废与重新核验之间留空；缺存档、仅有静态偏置向量或曾通过采前门均不算 |

   两个正清单和 `quality.droppedSpansMs` 均为 `[[起点,终点], ...]`，单位绝对 ms，两端包含。端上已扩展的丢弃窗优先。清单里的最终配准片段按 `[t0Ms,t1Ms)` 取样，共用端点只属后段。用 `magmap.build_segments/to_map` 的地图锚 + AR XZ（cm）解算基础位置，再绕清单 pivot 旋转、加 dx/dy，**只做一次**。不接纳自动对齐、红/黄、已删或 likelyWrong；灰/flat 只有独立配准时可作走过的证据。
4. **只保留实测点。** 实际 AR 帧同时在接纳和偏置有效段内、跟踪 normal、命中目标格才入片段；不插值补格。遇到被裁帧、正清单边界、跨墙、换格、换锚或超过 200 ms 的间断就断线。相邻位姿跳变超过 1 m 时，要求跳变后有新锚和新的复核区间才恢复；这是保守的断线规则，不是定位精度指标。

### 格式与读法

- 顶层：`schemaVersion=1`、`datasetID/manifestID`、`grid={mapID,geometryVersion,gridID}`、`layout`、排序后的 `targetCells`、固定 `nowMs/maxAgeMs`、`thresholds`、`summaries`、`audit`、诊断用 `coverage`。摘要标识（ID）使用 SHA-256，对象哈希使用 UTF-8、排序键、紧凑 JSON；输入成员按原字节取哈希。
- `summaries[]` 对应 `SurveyPathScreening.Summary`：`walkID, grid, capturedAtMs, score, normalShare, kept, excluded, coveredCells, supersedes`。未知保留 null，格号去重。v1 不推断替代关系，`supersedes=[]`。复走计划和会话不是同一个 ID。按同一格系与计划目标格相交，不从路线名猜格。
- `audit[]` 每个白名单会话一项，即使没出票。以 `sourceID/editID/reviewID` 定位输入、清单编辑和复核件；记录整趟 normal 分子分母、时间修正、拒绝原因，以及实际用到的构建和偏置凭据。可用时保留复走 plan/walk ID 与方向。每条 `fragments[]` 含稳定的 `segmentID=会话名@配准起点ms`、清单 `segmentIndex`（从 0 数）、`anchorMs`、`cell`、`firstPoseRow`（首条数据行为 0）和连续实测的 `points=[[录制ms,地图x_cm,地图y_cm],...]`。整段留存不等于获选；显示时仍须取代表线的获选格，**片段之间不连线**。
- Swift 用 `JSONDecoder().decode(SurveyPathSnapshot.self, from: data)`，再 `try snapshot.evaluate(for: expectedGrid)`；传计划绑定的格系，不是把收到的格系当成当前格系。覆盖由原筛选器重新计算，不信任文件的诊断计数。v1 门槛固定：分数 ≥80、整趟 normal ≥0.80、年龄含端点；每格 0 票未覆盖，1–2 个会话薄，≥3 个会话覆盖好。

**开发集复算（2026-12-10）**：按上例固定到 2026-11-13 00:00 UTC、回看 24 小时，仅用于涵盖采集日，不是上线时窗。使用办公室平面图几何版本 `1794504416847`，8 条批准 survey，整趟正常帧 **12,947 / 13,214**。7 条有清单配准，另 1 条建图拒收；8 条录制几何版本都是 `1794233379011`，也没有对应当前格系的独立构建和逐段偏置复核件。结果：**209 个目标格中，未覆盖 209、薄 0、覆盖好 0**。这是“当前快照没有可计票证据”，不是没人走过，也不是磁场无法定位。
