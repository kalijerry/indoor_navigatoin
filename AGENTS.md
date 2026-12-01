# AGENTS.md：给 AI 编码助手的项目说明

本文件给 Codex / ChatGPT 等 AI 助手看（Codex 会自动读取仓库根目录的 AGENTS.md）。
Claude 和 GPT 会在同一个仓库里并行开发，请严格遵守下面的分支和数据规则。

## 1. 项目是什么

HPASS：只用手机、不装硬件的室内定位与导航。地磁地图 + 行人惯导（PDR）+ 平面图墙体约束，用粒子滤波融合。
蓝牙标签和摄像头（ARKit）只是可选增强。详细介绍见 [README.md](README.md)。

## 2. 目录结构

| 路径 | 内容 |
|---|---|
| `ios/HPASSKit` | 核心定位导航库（Swift Package，只依赖 Foundation）和命令行工具 `hpass-replay`、`hpass-eval`、`hpass-build`。算法改动基本都在这里 |
| `ios/HPASSApp` | iOS 采集 + 定位 App（SwiftUI，iOS 16+，XcodeGen 生成工程，不提交 .xcodeproj） |
| `android` | Android 蓝牙标签采集 App（Kotlin） |
| `server/telemetry` | 云端后端：Cloudflare Worker + R2，存会话、地图、报告，带网页后台和路线编辑器 |
| `tools/` | Python 离线工具：建图（`cloud_build*.py`、`magmap.py`）、质检、品牌名检查 `brand_check.py` |
| `tools/lab`、`tools/bench` | Lab 回放评测和公开数据集基准 |
| `tools/research` | 研究报告背后的脚本 |
| `docs/` | 设计文档、数据格式（`data-format.md`）、研究报告（`reports/`）、数据集说明（`datasets/`） |

开工前建议先读：`docs/localization-core-design.md`（核心算法设计，C1/C2/C3）、`docs/flat-field-localization.md`、
`docs/algorithm-improvement-plan.md`、`docs/lab-ci.md`、`docs/datasets/README.md`。

## 3. 构建和测试

```bash
# 核心库（macOS；Linux 装了 Swift 工具链也能跑）
cd ios/HPASSKit && swift test
# Python 工具
python -m unittest discover -s tools/tests -v
# 品牌名检查（CI 必过）
python3 tools/brand_check.py
# 后端
cd server/telemetry && npm ci && node --check src/hub.js && node --test test/*.test.mjs
# iOS App（需要 Mac + Xcode）
cd ios/HPASSApp && xcodegen generate
# Android
cd android && ./gradlew :app:assembleDebug
```

CI（`.github/workflows/ci.yml`）按改动的目录只跑相关的 job。`lab` 检查只用来跟踪改进，**红了不阻塞合并**，不要为了让它变绿去改基线。

## 4. 分支和 PR 规范（必须遵守）

- **永远不要直接推 `main`**，也不要 force-push 别人的分支。
- 每个任务开自己的分支，GPT 用 `codex/<简短描述>` 前缀（Claude 用 `claude/...`），避免撞名。
- 开工前先 `git fetch origin main` 并基于最新 main 建分支；开 PR 前再合一次 main。
- 一个 PR 只做一件事。PR 描述用中文，写清楚改了什么、怎么验证的（贴测试或回放结果）。
- **合并到 main 会触发发布**：iOS Ad Hoc 包自动构建，`server/telemetry` 有改动时后端自动部署到线上。所以 PR 由 Jerry 决定是否合并，AI 不要自己合并。
- 改动开始前看一下 open PR 列表，别和正在进行的 PR 改同一块代码；有冲突先说明。

## 5. 数据访问

- 原始会话和地图都在云端后端，不在仓库里。数据使用说明见项目文件 `datasets/agent-message.md`（Jerry 会单独给你）和仓库里的 `docs/datasets/README.md`、`docs/datasets/office-v1.json`。
- 你拿到的是**只读口令**（后端 Worker secret `READ_TOKEN_AGENT`），只能 GET，只能看到办公室数据集 office-v1 的**开发集**会话。
- **封存集（holdout）不能用于开发或调参**，只在冻结版本时由 Jerry 评测一次。
- 建图只用开发集里 kind = survey 的会话，不要用 `/api/packages` 的云端地图包（里面混了封存会话）。
- 11/9 的会话全部排除（采集时手机带了磁性配件）。
- 后端地址和口令只从环境变量读：`HPASS_URL`（后端根地址）、`HPASS_KEY`（只读口令，请求头 `Authorization: Bearer $HPASS_KEY`）。本机已在 Codex 配置里设好；如果读不到，停下来问 Jerry，不要猜地址。
- **口令和服务器地址不要写进仓库里的任何文件、提交、PR、日志或聊天**，也不要打印出来。仓库里也不能出现原始会话、地图包；下载的数据放到仓库外面或 `.gitignore` 忽略的目录。

## 6. 产品约束（所有方案都要满足）

- **冷启动必须能从店内任意位置开始**。真实顾客从来不会点选起点，也可能在店里任何地方打开 App。**不要提“让用户点一下起点”这类方案**，也**不要用入口先验**。目标：从任意起点 10 m 内唯一定位，然后米级跟踪。
- **不做 WiFi 指纹**（iOS 不能扫描 WiFi）。仓库里的 WiFi 代码只用于回放公开数据集。
- **摄像头可关，且默认关**。视觉重定位（ARKit）是可开关的增强，**精度一律在摄像头关闭的情况下评估**。ARKit 在采集时只当真值用。
- 蓝牙是可选项。办公室和测试门店都没有蓝牙标签。
- 地磁方向：在平坦磁场里单点读数几乎没信息，方向是**地图坐标系三轴矢量 + 序列匹配**，而不是逐步匹配 |B|。
- 每个算法改动都要能在固定数据上回放验证，文档里的结论要注明来自哪次回放。

## 7. 命名和保密

- **仓库、文档、提交信息、PR 标题、文件名里不能出现真实商场、超市、品牌名**。测试门店统一叫「门店 A」（英文 Test store）。CI 的 Brand names 检查（`tools/brand_check.py`）会拦截。自己的品牌 HPASS 可以用；iOS、ARKit、GitHub、Cloudflare 这类平台名不受限。
- **竞品（室内定位友商）的公司名、产品名也不能出现**，一律写「友商」（英文 competitor）；同一篇里要区分几家时用「友商 A / 友商 B」。Lab 档位叫「对标友商」。`tools/brand_check.py` 同样会拦截。
- 本项目是闭源专有软件（见 [LICENSE](LICENSE)，版权人 Dawei Zhang），之后仓库会转为私有。不要把代码或数据贴到公开的地方，不要引入许可证要求开源的依赖（GPL 等）。
- 不要引入第三方定位 SDK；算法都按公开文献自己实现。

## 8. 当前进展（2026-11-30）

- 两个实测场地：办公室（走廊覆盖约 100%，房间约 22%）和门店 A（磁场很平，需要重采）。
- 核心算法方案（C1 分段似然、C2 三轴矢量、C3 多假设冷启动）写在 `docs/localization-core-design.md`，第一步是 Phase 0 评测框架（unique10 / wrong20 等指标）。动手前先和 Jerry 确认要做哪一项。
- 进行中的工作以 GitHub 上 open 的 PR 为准。
