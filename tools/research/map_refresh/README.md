# 地磁地图刷新实验（离线，不改包）

本目录回答“多个会话是否指向同一格的持续偏移”，不判定用户位置正确，也不发布地图。Python 标准库即可；不需要 Swift、云端地图包或写权限。产品发布所需的设备独立性、空间佐证和盲测见[设计文档](../../../docs/map-auto-refresh-design.md)。

## 给聚合器喂什么

一次调用只处理一个父包、一个几何/网格/磁场表示和一个时间窗。残差的符号是**实测减父图**，单位 µT。以下例子是人造数据，在本目录运行：

```python
from aggregator import aggregate, package_cells

field = {"rows": 1, "cols": 1, "cells": [[50, -40, 30]], "sigma": [[1, 1, 1]], "counts": [20]}
records = [dict(cell_id=0, session_id=s, residual_ut=(-3.9, 5, 0),
                confidence=.9, device_bias=False) for s in ("a", "b", "c")]
result = aggregate(package_cells(field), records, frame="invariant_features")
print(result["counts"]["candidate_cells"])  # 1；输入地图未变
```

`package_cells` 接收**已解码**的 `magField` 对象；行主序格号 = 行 × 列数 + 列，通道依次为总强度、垂直分量、水平强度。有 counts 时排除不足 5 个参考样本的格；没有 counts 时无法识别插值，生产必须另有实测掩码。真正的地图系三轴侧表请显式传 `frame="map_xyz"`，先完成偏置校准、航向旋转与配准；两种模式不能混用。调用方负责校验父版本并提取独立会话、提供可信格归属；`device_bias=True` 隔离整个会话，而不是帮助它估偏置。

默认门槛：置信度 ≥0.8，每个会话每格先取中位数，一趟走 100 帧仍只算一票。跨会话中位数估偏移、1.4826 × MAD 估离散度；同时满足 ≥3 µT 和 ≥2 倍噪声（含地图 σ、MAD 和 1 µT 下限）才考虑更新。不变量模式要求**同一通道**过两门；三轴模式按偏移方向估噪声。还须至少 3 个一致会话且占比 ≥2/3。`stats` 给每个有票格的判定和统计，`candidates` 给建议均值及排序分（**不是概率**），`counts` 给拒收原因和评估分母。实际写图、衰减、多设备门与回滚不在本函数内。

从仓库根目录跑无网单测：

```sh
python -m unittest discover -s tools/tests -p "test_map_refresh*.py" -v
```

## 复现实验

在仓库根目录运行（Windows 可将 `python` 换成 `py -3`）：

```sh
python tools/research/map_refresh/simulate.py --source synthetic
python tools/research/map_refresh/simulate.py --source office
```

第一条无需数据或网络。第二条只从环境读取 `HPASS_URL`、`HPASS_KEY`，精确 GET 已批准清单中的 7 个开发集 survey ZIP，只在内存读取；无授权时停止，不回退到别的数据。也可追加 `--zip-dir PRIVATE_DIR` 使用仓库外已有的同名 ZIP，不列举、不解包、不写文件。

按时序前 3 条建 1 m 格基线，后 4 条检测；每格 ≥5 帧才建图，每趟 ≥3 帧才能投一票。选三票覆盖最多的 2 × 2 格窗口（并列按行主序），**只按覆盖选，不看磁场或报警结果**，所以这是有覆盖区的条件实验，不代表随机走廊。用同一批读数跑未注入、注入两臂；注入只将窗口内垂直分量增加 12 µT，水平强度不变，重算总强度。输出 JSON 只含计数、统计量及输入指纹。`blank` 是未注入时的报警率，不是经现场核实的自然漂移率；`injected` 的误报分母只取可判定的非注入格，没票的格不算真阴性。

这是**已知格归属**的实验。参考位置由注册 survey 提供，置信度 0.95 是代理值，不是手机的实测置信度；底图不是现网 HPMP，也没有另留一组轨迹测定位精度。实测结果与限制见[本次实验记录](../../../docs/map-auto-refresh-design.md#本次离线实测)。
