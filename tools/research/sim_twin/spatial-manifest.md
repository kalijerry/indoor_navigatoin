# 空间清单 v1：读旧文件，不另存一份权威地图

从仓库根运行。两个命令都只用标准库。第一个只在**新目录**生成完全虚构的两室一门样例；第二个只读，输出各层类型与元素/非空格数。样例中的 `manifest.json` 就是完整可执行的格式示例。

```powershell
$toy = Join-Path $env:TEMP ("toy-site-" + [guid]::NewGuid().ToString("N"))
py -3 tools/research/sim_twin/toy_manifest.py $toy
py -3 tools/research/sim_twin/spatial_manifest.py check "$toy/manifest.json" --synthetic
py -3 -m unittest discover -s tools/tests -p test_spatial_manifest.py -v
```

### 清单和坐标

- `site-manifest/1` 固定 `siteId, revision, frame, levels, layers, sources`。同一场地的 `frame.id` 不能随扫描重置；单位是 m，右手 X 图右、Y 图上、Z 向上，不指代真北。每层的 `id, ordinal, zM, xyYawRad, xyOffsetM` 描述从楼层局部到场地的变换；若旧图有 `frameId`，把它填入该层 `legacyFrameId`，不要求它等于场地 frame ID。
- 旧图 `(x_cm,y_cm,h_m)` 先变为 `(x/100,-y/100,h)`，再绕 Z 旋转、加平移与标高。方向/磁矢量只换基，不加平移，不改变物理单位。每层 `controls` 至少给三个独立的 `{mapCm:[x,y],heightM,siteM:[x,y,z]}`；前两点不同，至少一个后续点不在其连线上。用已知点，不用待验变换自产标定值；任何残差 ≥1 cm 则拒绝。**这是坐标契约的容差，不是手机定位精度**。
- `scan_to_site` 和 `site_to_scan` 接受段的 AR 米坐标 (x,up,z)、实测地面 AR 高度、段原始 `arAlign` 和注册表 `toMap`。两次二维变换的参考点单位都是 cm，phi 是 rad；按正向顺序组合，逆向反序。合成图已包含裁边平移，不能再加一次。旧图只列扫描代号、不含段变换时，保留出处，不能凭空恢复注册。
- 每个 layer 有稳定 `id`、正整数 `version`、视图 `schema`、`frame, levelId, kind, uri, sha256, sources`。URI 是清单所在私域内的相对路径。source 至少有 `id,kind,builder,inputDigest`；采集时间窗、匿名设备及审批记录有据才补，不从文件名推断。`read_manifest(path, only="G")` 返回元数据及所需视图，不打开无关磁包。
- `geometry/1` 的 URI **就是原 map JSON**（可带 data 信封）；另用 `bindings:{uri,sha256}` 固定身份表。`spatial_manifest.py ids MAP SITE LEVEL NEW_BINDINGS` 只用于首次导入。表中 `mapSha256` 绑定原字节，源指针只解释该快照，公开的 feature ID 是持久 UUID。**快照重扫或重新排序**时另建表，只把经人工确认的旧 UUID 映射到新指针；新增、拆并分配新 ID，旧表留作沿革，不重发 ID 给无关物件。第二个消费者读取同一张表，不重新分配。
- `features` 均为楼层局部米。区分地板、带类别的单元、障碍面、墙、窗、门、开口与左上角旋转的家具。保留扫描注册信息；不自动填门墙关系。`reviewedDoors[门UUID] = {wallRef,connects:[空间UUID,空间UUID或"exterior"]}` 用于人工确认的门；两端须在对应墙段上。旧图无门关系或无跨层目标时返回 null，不据此开放通行。连接体只导入本层占地及中心，不推断楼梯的另一端。此读者不是行走规划器。
- `magnetic/1` 的 URI **就是原 HPMP v1**；`requires` 唯一项固定几何层 `id,sha256,bindingsSha256`。除格尺寸外还比对包内完整几何；同尺寸的另一张图也拒绝。稀疏格为行主序，列向 +X、行向 −Y；只返回有值格的 [总强度, 垂直分量, 水平强度] 和 σ（µT）。不推导 XYZ、实测票数或插值掩码。`state=unknown` 指来源不明，不代表数值为零。
- **磁层升级/回退**：保留只读的 G1、身份表、M1 和旧清单，写新文件 M2、其来源、增加磁层 version 与清单 revision，再验证新清单。回退读旧清单；不覆盖老包。当前只读工具不安装/发布地图。

### 私域构建与收据

**不要运行云端调度器。** `cloud_build.py` 会联网并调用 `hpass-build`；`magmap.py` 写的是磁格 JSON，不是 HPMP。正式编码依赖 [MapPackage.swift](../../../ios/HPASSKit/Sources/HPASSKit/Models/MapPackage.swift) 的 Darwin Foundation 压缩分支。在 **Mac + Swift** 上，用相同代码版本、仓库同级的私有 `hpass-data`，把七个已批准的原名 ZIP 放在同一目录。另给清单对应的独立平面图（不是地图包）。不要解封别的会话。

```sh
python3 tools/research/sim_twin/office_receipt.py --zip-dir "$PRIVATE_DEV_ZIPS" --map "$PRIVATE_OFFICE_MAP"
```

包装器先从 approved office-v1 的 dev 成员精确选同图、已配准、非配件日的 survey；不递归找输入。校核 ZIP 内会话名、meta、质量，使用干净的 Swift 包源码构建离线 CLI。仅向它传入这些 survey，不给 test/live、旧包、视觉地图或网络地址。验证报告和新包后才在 `hpass-data/twin/office-dev-<UTC>/` 留下 `bundle.hpmp, map.json, report.json, receipt.json`；失败不签发收据。

收据 `office-build-receipt/1` 是 UTF-8 JSON（**实例只留私域**）：

| 字段 | 可复核含义 |
|---|---|
| `dataset, map_id, source, sessions` | 和既有 PoC 一致。sessions 是全部实际提交给构建器的输入 ID；是否最终入图另看报告的 quality、magExcluded，不把所有输入都算成贡献。 |
| `inputs_sha256` | 每个输入 ID → 原始 ZIP 完整字节的 SHA-256。不是解压后文件的拼接摘要。 |
| `builder, parameters, built_at` | 工具名、Swift 源 git commit、实际可执行文件 SHA-256、在独立临时目录执行的完整相对参数列表、带时区的完成时间。 |
| `map_sha256, package_sha256, report_sha256` | 输入平面图、本地新建 HPMP、质量报告的完整字节。 |

构建端从最终文件重新读取并输出 **receipt 本身的 SHA-256**。经独立可信渠道交付此 pin；不能从一个已有的不明包倒签收据。磁层的 survey-set source 填 `mapId, receiptUri, inputDigest=收据SHA`；用 `check ... --receipt-pin PIN` 查验。只有纯虚构夹具可显式用 `--synthetic`。所有真实几何、包、收据、会话和身份表均不入仓。
