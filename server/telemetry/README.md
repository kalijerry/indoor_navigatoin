# 定位云端后台（Cloudflare Worker）

App 实时发日志和定位 / 采集状态（WebSocket），采集会话和地图上传到 R2；浏览器打开就是看板：地图上看每台手机的实时位置和轨迹、滚动日志、下载会话、看评估报告。

## 部署（第一次，大约 10 分钟）

需要一个 Cloudflare 账号（免费版够用；Durable Objects 用的是 SQLite 存储，免费版可用）。

```bash
cd server/telemetry
npm install
npx wrangler login                       # 浏览器里登录 Cloudflare 授权
npx wrangler r2 bucket create hpass-data # 存会话、地图、日志、报告
npx wrangler secret put TOKEN            # 输入一个足够长的口令（App 和看板都用它）
npx wrangler deploy                      # 输出 https://hpass-telemetry.<你的子域>.workers.dev
```

## 自动部署

main 上 `server/telemetry` 有改动时，GitHub Actions「Deploy telemetry worker」自动 `wrangler deploy`（也可以在 Actions 页手动跑）。
要先在仓库 Settings → Secrets and variables → Actions 里加 `CLOUDFLARE`（API 令牌）（Cloudflare 后台 My Profile → API Tokens，「Edit Cloudflare Workers」模板）；账号不止一个时再加 `CLOUDFLARE_ACCOUNT_ID`。

**重建地图按钮 / 采集上传后自动重建**：再加一个 Actions 密钥 `MAP_BUILD_TOKEN`：GitHub → Settings → Developer settings → Fine-grained tokens → Generate，
Repository access 只选本仓库，Permissions → Actions 选 Read and write。加好后手动跑一次「Deploy telemetry worker」，它会写成 Worker secret `GH_TOKEN`。
之后 App「地图库 → 让云端重新生成当前地图」、后台「会话」页的「强制重建全部地图」都能用；建图采集传上来也会自动触发重建。

## App 里

「场地数据 → 云端后台」：填上面的地址（不带 https:// 也行）和口令，打开「连接后台」。
- 日志、定位 / 采集状态实时上去（每秒最多 2 次状态；断网时攒着，连上补发）；
- 「采集结束自动上传会话」默认开，也可以在「导出给电脑建图」里手动上传；
- 连上时自动上传当前地图（看板画地图用），切换地图会重新上传。

## 前台看板和后台

两个页面用同一个口令（浏览器记住一次，两边都能用）：

- **前台** `/`：日常看。左边设备列表（只显示在线或 7 天内上过线的），中间地图（滚轮缩放、拖动），右边日志 / 下载。
- **后台** `/admin`：管理。
  - 「会话」：按上传日期列出全部会话，标出数据集清单里的 dev / holdout；可以勾选「隐藏」/「恢复」，或一键隐藏 14 天前的。
    隐藏只是看板不显示（名单存在 R2 `config/archive.json`），会话文件不删，云端建图、定位实验室、数据集照常用；
    `GET /api/sessions` 还是返回全部会话，隐藏的多一个 `archived: true`。「强制重建全部地图」也在这里。
  - 「设备」：所有记得的设备和最后上线时间；「删除记录」只删看板记住的设备信息和最后位置，R2 里的日志、会话不动，设备再连上会重新出现。
  - 「评估」：评估报告和定位实验室趋势。
  - 建图路线页 `/routes` 从后台进。
  - 实测分析报告 `/report`（白底、手机优先）：默认打开最新一次实时定位会话（mag_…），在浏览器里解析会话 zip + 地图 + 地图包磁场 + 当时的日志，
    给出首锁 / 跳变 / 卡墙 / 穿墙 / 走向 / 步长 / 磁场范围等规则推测；有 review.csv 时用 ARKit 轨迹把视觉真值往前接到首锁。App 导航页（连着后台时）和视觉复核页有入口，口令放在 `#token=`。

「下载」只放签名（Ad Hoc）安装包：GitHub Actions 的「iOS Ad Hoc (signed)」跑完自动传上来，用 iPhone 的 Safari 打开看板点「安装到 iPhone」即可（手机要先在开发者网站登记）。未签名包后台不收，只在 CI 运行的 Artifacts 里（见 `docs/sideload.md`）。

## 评估报告

建图会话和测试会话分开（App 采集页打开「这次是测试会话」），在电脑上：

```bash
cd ios/HPASSKit
swift run -c release hpass-eval --map map.json --build 会话1,会话2 --test 测试会话1 --json report.json
curl -X PUT -H "Authorization: Bearer $TOKEN" --data-binary @report.json \
  https://hpass-telemetry.<你的子域>.workers.dev/api/reports/$(date +%Y%m%d_%H%M).json
```

会话 zip 从后台「会话」里下载、解压就是 hpass-eval 要的目录。

## 本地调试

```bash
printf 'TOKEN=test\n' > .dev.vars
npx wrangler dev        # http://localhost:8787
```

## 接口

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/` | 前台看板 |
| GET | `/admin` | 后台（会话隐藏 / 恢复、设备记录、评估） |
| PUT/GET | `/api/config/archive` | 后台隐藏的会话名（JSON 数组，不带 .zip），只影响看板显示 |
| GET | `/api/devices`、DELETE `/api/devices/<名字>` | 看板记住的设备（hello / 最新状态 / 在线）；删除一台的记录（日志、会话不动） |
| GET | `/ws?role=device&device=名字&token=…` | App 连这里，发 JSON（单条或数组）：`hello` / `log` / `state` |
| GET | `/ws?role=viewer&token=…` | 看板连这里，先收 `snapshot`，之后实时收设备消息和 `online` |
| PUT/GET | `/api/sessions/<名字>.zip`、GET `/api/sessions` | 会话上传 / 下载 / 列表 |
| PUT/GET | `/api/maps/<地图编号>` | 地图 JSON |
| PUT/GET | `/api/reports/<名字>.json`、GET `/api/reports` | 评估报告 |
| GET | `/api/logs?day=YYYY-MM-DD`、`/api/logs/<key>` | 日志分块（NDJSON，每 200 条或 30 秒一块） |
| POST | `/api/rebuild` | 触发云端建图（map-build.yml），JSON `{"map_id": "...", "force": true}`，map_id 省略 = 全部；要 Worker secret `GH_TOKEN` |
| PUT/GET | `/api/config/exclude` | 云端建图不用的会话名（JSON 数组），cloud_build.py 每次合并进 EXCLUDE |
| GET | `/report` | 实测分析报告（手机看，?s=<会话名> 指定会话，不填 = 最新一次） |
| GET | `/routes` | 建图路线页：每遍采集按拐弯切成段，拖动 / 旋转 / 删除，按磁场一致性着色（见 docs/survey-route-consistency.md） |
| PUT/GET | `/api/segments/<地图>` | 云端建图导出的路线分段和着色（cloud_build.py 传，路线页读） |
| PUT/GET | `/api/config/segments/<地图>` | 路线页手动改过的段 `{"edits":[{session,t0Ms,t1Ms,dx,dy,rotDeg,pivotX,pivotY,deleted}]}`，cloud_build.py 传给 hpass-build `--edits` |
| GET | `/api/packages` | 云端地图包列表（名字、类型、版本、大小、磁场格数、蓝牙标签数） |
| PUT/GET | `/api/packages/<地图编号>` | 地图包（App 打包：地图 + 磁场 + 蓝牙 + 视觉特征地图，zlib 压缩）；上传头 `X-Map-Name`（URL 编码）、`X-Map-Kind`、`X-Map-Version`（毫秒），比云端旧的版本返回 409 |

所有接口都要口令：`Authorization: Bearer <TOKEN>`，WebSocket 用 `?token=`。没配 TOKEN 时全部拒绝。

### 只读口令（给外部工具 / agent）

可以另加只读口令：Worker secret 名字是 `READ_TOKEN_<名字>`（比如 `READ_TOKEN_AGENT`），每个 secret 一个口令，至少 16 个字符。
只读口令只能 `GET`/`HEAD` `/api/…` 下的数据（会话、地图、地图包、报告、分段、配置、日志）；不能写、不能连 WebSocket、不能看 `/api/builds` 安装包，其余返回 403。
主口令 `TOKEN` 不受影响。部署（`wrangler deploy`）不会动这些 secret。

```bash
openssl rand -hex 32                              # 在自己电脑上生成口令，别发到聊天里
npx wrangler secret put READ_TOKEN_AGENT          # 粘贴进去；或 Cloudflare 后台 Workers → hpass-telemetry → Settings → Variables and Secrets → Add（类型 Secret）
npx wrangler secret delete READ_TOKEN_AGENT       # 吊销：只影响这一个
```

### 开发集口令（只给外部 agent 看开发数据）

`wrangler.toml` 的 `DEV_ONLY_READ_TOKENS`（逗号分隔，现在是 `AGENT`）里列出的只读口令是「开发集口令」：
只能 `GET` `/api/sessions`（只列开发集会话）、`/api/sessions/<开发集会话>`、`/api/maps/<id>`（平面图）和 `/api/datasets`，
其余（地图包、分段、日志、报告、配置、构建、封存会话）一律 403。

开发集 / 封存集清单存在 R2 `config/datasets.json`，仓库里的副本是 `docs/datasets/office-v1.json`：

```bash
curl -X PUT -H "Authorization: Bearer $TOKEN" --data-binary @docs/datasets/office-v1.json https://hpass-telemetry.kalijerry.workers.dev/api/datasets
```

没上传清单时开发集口令一个会话都拿不到。开发集口令拿 `/api/datasets` 时，封存集只给数量、不给会话名。

