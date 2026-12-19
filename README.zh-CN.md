# Orca Pet Stage

[English](./README.md) | 简体中文

**为 [Orca](https://github.com/stablyai/orca) 桌面端打造的原生 macOS 16-bit 像素互动桌宠舞台** —— 纯 Swift/AppKit 原生实现（零第三方运行时依赖）+ Orca v2 桥接插件（`local.orca-pet-stage`）。

- **零辅助功能权限 · 零录屏权限 · 100% 纯本地运行**：每只桌宠独立贴边非激活 `NSPanel` 渲染，不截屏、不抢输入框焦点、默认零外部网络请求。
- **智能边缘停靠，绝不遮挡输入框**：默认 `dockEdge: "auto"` 随 Orca 窗口宽度自动切换停靠区——宽屏（`>= 1280pt`）停靠右下角留白槽，中屏（`760–1279pt`）停靠左下角侧栏底部，窄屏自动抬高至输入框上方。
- **零外部素材开箱即用**：内置纯 CoreGraphics 实时绘制的 16-bit 像素伙伴（4 种像素头饰 + 复古配色），同时自动发现你导入 Orca 或放入 `~/.config/orca-pet-stage/pets` 的所有 `.codex-pet` 桌宠资源包。

> **演示与视频占位位（B 站首映）**
> - _[演示图 / GIF：宽屏右下角智能停靠 + 暗色防撞 16-bit 气泡同屏效果]_
> - _[B 站实机视频：3 分钟一键安装、自由拖拽置顶与语音声画同步演示]_

> **独立社区开源项目**：本仓库为面向 [Orca](https://github.com/stablyai/orca) 桌面端开发的第三方开源伴侣舞台与插件，独立维护发布，与 Orca 官方主仓库无从属关系。

---

## 3 步快速安装与“首映验证”

### 运行环境要求

- **macOS 13 (Ventura) 及以上版本**（支持 Apple Silicon 与 Intel）
- **Xcode Command Line Tools**（`xcode-select --install`）—— 构建安装需 **Swift 5.9+**；运行完整单元测试（`swift test`）需 **Swift 6 / Xcode 16+**（使用 Swift Testing 框架）
- **[Orca](https://github.com/stablyai/orca) >= 1.4.300**（且 `PATH` 中包含 `orca` CLI）

### 一键安装

```bash
git clone https://github.com/TromperiE68/orca-pet-stage.git
cd orca-pet-stage
./scripts/install.sh
```

脚本会自动以 Release 模式编译 `OrcaPetStage`、打包至 `~/.local/share/orca-pet-stage/OrcaPetStage.app`，启动监听在 `127.0.0.1:19882` 的 LaunchAgent `com.local.orca-pet-stage`，并安装启用 Orca 插件 `local.orca-pet-stage`。

### 3 步首映验证（在 Orca 内完成）

1. **打开侧边面板**：点击 Orca 右侧栏 **Pet Stage** 图标，确认状态显示 **Running / 运行中**。
2. **一键召唤演示**：点击面板里的 **Demo / 演示**，3 只不同造型的像素桌宠会顺滑入场至边缘停靠槽，不遮挡底部输入框。
3. **上手互动**：**左键点击**看跳跃气泡回应、**按住拖拽**到任意位置固定（拖动中按 `Esc` 取消）、**右键或 `Ctrl+Click`** 呼出精简菜单。

```bash
# 运行离线全检（Swift 单测、Release 构建、Orca 插件校验/单测/面板渲染检查）
./scripts/check.sh

# 运行只读现网健康、鉴权守卫与内存占用检查
./scripts/smoke.sh

# 卸载（默认保留 config.json 与 state.json；加 --purge 彻底清理）
./scripts/uninstall.sh
```

---

## v0.3.0 核心特性与视觉打磨

- **智能边缘停靠（`dockEdge: auto`）与相对窗口锚点**：
  - 支持 `auto`（默认）、`bottom-left`、`bottom-right` 与 `above-composer` 四种停靠策略，不挡底部聊天输入框。
  - 拖拽固定的桌宠会记录**相对 Orca 窗口的锚点坐标**，移动/缩放窗口或插拔外接显示器后依旧贴合原位；拖拽附带速度阻尼倾斜与 0.18s 落地挤压回弹。
  - 核心躯干命中判定（`60% × 84%`）确保透明留白区域绝不误吞点击事件。
- **暗色适配与多气泡防撞（16-bit 复古气泡）**：
  - 独立点击穿透浮窗渲染，自动跟随 macOS 深/浅色模式切换配色，贴近屏幕顶部时自动向下翻转，多只桌宠同时发言时自动防碰撞排布，并带有 150ms 弹性弹出动画。
  - 内置硬超时看门狗（最长 `14s`）、流式播报后短暂留屏与多段 `chunk_index` 追踪，长回复声画同步且绝不卡死。
- **60fps 丝滑动画与低功耗休眠**：
  - 移动、入场与拖拽时以 60fps 渲染，站立待机自动降频至 ~9Hz，隐藏或清场后进入 **0% 渲染 CPU 休眠**；自动尊重 macOS **减弱动态效果（Reduce Motion）** 与 **低电量模式（Low Power Mode）**。
- **跨 Bot 协作自然现身与极简原生侧边栏**：
  - 默认 `appearanceScope: "all"` 让跨 Bot 后台协作或语音播报中的桌宠都能自然现身（同时保持 `maxConcurrentPets: 3` 上限、冷启动/历史重放防误触，以及可选的 `"engaged"` / `"focused"` 安静模式）。
  - 右侧边栏采用极简原生设置面板设计，聚焦常用操作（启用开关、**Demo / 演示**、`POST /reload` 真刷新、**重置位置**、触发范围、全部常驻、**皮肤**、单只**显示/取消固定**及折叠**高级设置**），去除冗余调试噪声。
  - 支持单只隐藏与单只恢复显示（`Show / 显示`），点击 **Reset Positions** 仅重置拖拽位置，不会静默拉回已隐藏的桌宠。
  - 完整支持 Mac 触控板 **`Ctrl+Click`**，与右键弹出同一套自动中/英菜单（`自由走动`、`隐藏这只`、`重置位置`、`关闭`）。
- **本地安全加固（`127.0.0.1:19882` + `auth.token`）**：
  - 严格仅绑定 `127.0.0.1:19882` 回环地址，强制校验 `Host` / `Origin` / `Sec-Fetch-Site`（防 DNS Rebinding 与 CSRF）、`Content-Type: application/json`、256KB 包体上限，并启用 32 字节随机 Bearer Token（`~/.local/share/orca-pet-stage/auth.token`，权限 `0600`）。
  - 敏感配置项（`ttsStatusUrl`、`ttsSpeakUrl`、`ttsSpeakCommand`、`petsDirs`、`allowNonLoopbackTts` 以及 `botPets` 任意绝对路径）**仅允许通过本地 `config.json` 或环境变量配置**，HTTP `POST /config` 无法篡改。
  - `GET /health` 不回显明文配置；`GET /state` 自动脱敏本机用户目录路径且不导出历史私有对话文本。

---

## 解耦架构设计（原生舞台引擎 + 轻量 HTTP 适配器）

Orca Pet Stage 采用「**macOS 原生透明舞台引擎**（`OrcaPetStage.app` + 本地回环 HTTP 服务）+ **轻量本地事件适配器**（当前为 `local.orca-pet-stage` Orca v2 插件）」的解耦架构。舞台端只消费标准化的本地 JSON 事件（`/event`、`/bubble`、`/config`），现阶段专注打磨 Orca 深度体验，未来也可低成本扩展对接 Claude Code 等其他 Agent Harness。

```mermaid
flowchart LR
    Adapter["Harness 适配器<br/>(Orca v2 插件: local.orca-pet-stage)"] -->|"Bearer Token · POST /event, /config, /reload"| HTTP["LocalHTTPServer<br/>127.0.0.1:19882"]
    External["可选 TTS / 外部脚本"] -->|"Bearer Token · POST /bubble"| HTTP
    TTS["可选本地 / 云端 TTS 桥接<br/>ttsStatusUrl / ttsSpeakUrl / ttsSpeakCommand"] <-.->|"轮询与点击发声<br/>(未配置时零请求)"| Core
    HTTP --> Core["OrcaPetStageCore<br/>SecurityCore · BotCatalog · PetAssetLoader<br/>SlotAllocator · StageStateMachine"]
    Assets[".codex-pet 资源包<br/>~/.config/orca-pet-stage/pets<br/>Orca sidekicks/custom"] --> Core
    Core --> Overlay["每宠独立透明 NSPanel<br/>智能边缘停靠 · 拖拽 · Ctrl+Click 菜单<br/>+ 深浅色防撞 16-bit 气泡浮窗"]
```

---

## 多宿主桌面端追踪与独立停靠

在 `~/.config/orca-pet-stage/config.json` 或 Orca 侧边栏 **宿主模式** 中切换：

| `hostMode` | 行为 |
|---|---|
| `"hosts"`（默认） | 自动跟随前台匹配的桌面端 Agent 主窗，切到普通浏览器/Finder 时隐藏（兼容 `"multi-host"` / `"auto"`）。 |
| `"orca"` | 仅追踪 Orca（`com.stablyai.orca`），与旧版严格等价。 |
| `"standalone"` | 不要求 Orca 运行或在前台，以当前屏幕 `visibleFrame`（避开 Dock 与菜单栏）为安全区常驻停靠；空闲或隐藏时保持零渲染 CPU 休眠（兼容 `"desktop"`）。 |

内置桌面端宿主（均已核对真实 macOS `Info.plist` 或官方企业文档）：

| 宿主 | Bundle ID | 应用名匹配 |
|---|---|---|
| Orca | `com.stablyai.orca` | `Orca` |
| Codex（ChatGPT 桌面端） | `com.openai.codex` | `Codex` |
| Claude Desktop | `com.anthropic.claudefordesktop` | `Claude` |
| DeepSeek Harness | `com.deepseek.dsh` | `DeepSeek Harness` |

可在本地 `config.json` 中通过 `customHostApps` 补充自定义桌面端 Bundle ID 或应用名（**仅限本地配置**，HTTP `POST /config` 写入返回 `403`）：

```json
{
  "hostMode": "hosts",
  "customHostApps": ["com.example.myagent", "My Agent"]
}
```

### 外部 Agent / Bot 事件隔离与接入示例

- Orca 插件上报的 `agent.status` 与每 10 秒的 `sync` 均携带 `"source": "orca"`。
- 外部调用 `POST /event`（未标 `"source": "orca"`，或显式传 `"codex"` / `"claude-code"` / `"deepseek-harness"` / `"external"`）标记为 `.external`：**不会被 Orca 10 秒 `sync` 踢下台**，并自带 20 分钟防僵尸 TTL（后续状态/气泡刷新；发 `done`/`failed`/`idle` 立即退场）。
- 处于 `standalone` 模式，或当前前台活跃宿主不是 Orca 时，Orca 的 `focused` / `engaged` 触发过滤**不会静默拦截**外部 `POST /event` 与 `POST /bubble`。

**通用通知脚本（`scripts/notify-stage.sh`）**：

```bash
./scripts/notify-stage.sh --bot my-agent --state working
./scripts/notify-stage.sh --bot my-agent --state done --message "构建完成"
./scripts/notify-stage.sh --bot my-agent --bubble "等待确认" --duration 6
```

**Codex（`~/.codex/config.toml` 顶层 `notify`）** — 回合结束时将 `agent-turn-complete` JSON 作为最后一个命令行参数传给脚本：

```toml
notify = ["/path/to/orca-pet-stage/scripts/notify-stage.sh", "--codex-notify"]
```

**Claude Code（`~/.claude/settings.json` `hooks`）** — 通过 `stdin` 传入 Hook JSON：

```json
{
  "hooks": {
    "PreToolUse": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "/path/to/orca-pet-stage/scripts/notify-stage.sh --claude-hook working" }] }],
    "Notification": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "/path/to/orca-pet-stage/scripts/notify-stage.sh --claude-hook waiting" }] }],
    "Stop": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "/path/to/orca-pet-stage/scripts/notify-stage.sh --claude-hook done" }] }]
  }
}
```

**原生 `curl`（DeepSeek Harness 插件 / 任意脚本）**：

```bash
TOKEN="$(tr -d '\r\n' < ~/.local/share/orca-pet-stage/auth.token)"
curl -sS -X POST http://127.0.0.1:19882/event \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d '{"type":"agent.status","bot":"deepseek-harness","source":"deepseek-harness","state":"working"}'
```

> **真实边界说明**：Codex 顶层 `notify` 仅在回合完成（`agent-turn-complete`）时触发，因此外部 `done` / `failed` 允许在没有前置 `working` 时直接出场提醒。DeepSeek Harness（`com.deepseek.dsh`）采用插件化架构，通过任意通知插件或脚本调用 `notify-stage.sh` 或 `POST /event` 即可联动。

---

## 语音接入指南：GPT-SoVITS（本地自建）与 Fish Audio（云端免部署）

桌宠默认静音开箱即用；如果你想让桌宠在任务完成或左键互动时开口说话，推荐以下两套核心方案（若仅想零门槛试听，也可在本地 `config.json` 填一行 macOS 原生命令 `"ttsSpeakCommand": "/usr/bin/say {text}"`）：

### 方案一：本地自建 — GPT-SoVITS（有独显、零 API 费用）

适合已经在本机或局域网 GPU 主机部署了 [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS) 推理服务与轻量本地播放队列的用户：
- 零按量 API 费用、完全离线隐私、支持自定义微调角色声线；
- 在 `~/.config/orca-pet-stage/config.json` 中指向你的本地播放队列状态与入队端点，即可实现**长回复声画逐段同步**：

```json
{
  "ttsStatusUrl": "http://127.0.0.1:18080/status",
  "ttsSpeakUrl": "http://127.0.0.1:18080/enqueue",
  "ttsSpeakEnabled": true
}
```

### 方案二：云端免部署 — Fish Audio（无显卡、几分钟配齐声线）

适合没有本地独立显卡、希望几分钟内为每个角色配上高表现力中/日/英声线的用户：
- [Fish Audio](https://fish.audio/) 提供丰富的社区音色库、即时声音克隆与低延迟 TTS API，无需本地部署模型；
- 编写一个极简本地播放脚本（例如 `~/.config/orca-pet-stage/fish_say.py`，从环境变量读取 `FISH_API_KEY` 与 `ORCA_PET_BOT` / `ORCA_PET_TEXT`，按角色映射 `reference_id` 请求 `https://api.fish.audio/v1/tts` 后调用 macOS 原生 `afplay` 播放），再在本地 `config.json` 配置：

```json
{
  "ttsSpeakCommand": "/usr/bin/python3 ~/.config/orca-pet-stage/fish_say.py",
  "ttsSpeakEnabled": true
}
```

> **合规与安全提示**：使用社区或克隆角色音色时，请务必遵守平台服务条款、角色声音版权及个人非商用边界；切勿将 API Key 或 Token 写入受版本控制的配置文件。

---

## 添加自定义 `.codex-pet` 桌宠包

支持任意标准 `.codex-pet` 目录（包含 `pet.json` 与 `.webp` 或 `.png` 图集）：

- 直接在 Orca 的自定义侧伴设置中导入（存入 `~/Library/Application Support/orca/sidekicks/custom`），**或者**
- 将 `.codex-pet` 文件夹放入 `~/.config/orca-pet-stage/pets/`，然后在侧边面板点击 **Refresh / 刷新** 即可热加载。

### 配套桌宠资源推荐

如果想直接配齐一套现成的 16-bit 复古像素桌宠，欢迎搭配姊妹仓库使用：

- **[mygo-mujica-daily-pets](https://github.com/TromperiE68/mygo-mujica-daily-pets)** —— 收录 *BanG Dream! It's MyGO!!!!!* 与 *Ave Mujica* 共 9 位成员日常私服风 16-bit 像素桌宠合集（`.codex-pet` 格式、完整 9 组动作帧，放入 `~/.config/orca-pet-stage/pets/` 或直接导入 Orca 即可使用；同人素材采用 CC BY-NC 4.0 非商业授权）。

---

## 本地配置说明（`~/.config/orca-pet-stage/config.json`）

所有配置项均为可选；修改本地 `config.json` 后点击面板 **Refresh / 刷新**（`POST /reload`）即可热生效：

```json
{
  "enabled": true,
  "hostMode": "hosts",
  "customHostApps": [],
  "dutyBot": null,
  "language": "auto",
  "spriteScale": 1.0,
  "bubbleDurationSec": 7.0,
  "dockEdge": "auto",
  "bottomSafeInset": 156.0,
  "roamRadiusPt": 75.0,
  "showDiscoveredBots": false,
  "appearanceScope": "all",
  "engagedWindowSec": 600,
  "maxConcurrentPets": 3,
  "petsDirs": [
    "~/.config/orca-pet-stage/pets"
  ],
  "botPets": {
    "code-reviewer": "fox-pixel"
  },
  "botColors": {
    "code-reviewer": "#6C9BD2"
  },
  "ttsStatusUrl": null,
  "ttsSpeakUrl": null,
  "ttsSpeakCommand": null,
  "allowNonLoopbackTts": false,
  "ttsSpeakEnabled": true,
  "ttsSpeakEmotion": "neutral",
  "clickCooldownSec": 3.5,
  "clickPhrases": null,
  "botClickPhrases": {},
  "trackAllWorkspaces": false
}
```

| 配置项 | 默认值 | 取值范围 | 说明 |
|---|---|---|---|
| `hostMode` | `"hosts"` | `"hosts"` / `"orca"` / `"standalone"` | `"hosts"`（别名 `"multi-host"` / `"auto"`）追踪内置及自定义桌面端 Agent；`"orca"` 仅追踪 Orca；`"standalone"`（别名 `"desktop"`）常驻当前屏幕 `visibleFrame`。 |
| `customHostApps` | `[]` | Bundle ID 或应用名数组 | **仅限本地配置。** HTTP `POST /config` 写入返回 `403`，忽略大小写匹配。 |
| `dockEdge` | `"auto"` | `"auto"` / `"bottom-left"` / `"bottom-right"` / `"above-composer"` | 随当前宿主窗口宽度自适应停靠（`>= 1280` 右下、`760–1279` 左下、`< 760` 输入框上方）。 |
| `bottomSafeInset` | `156.0` | `0.0 – 320.0` pt | `above-composer` 或窄屏模式下距窗口底边的抬高留白。 |
| `roamRadiusPt` | `75.0` | `0.0 – 300.0` pt | 拖拽固定落点后的小范围溜达半径。 |
| `spriteScale` | `1.0` | `0.5 – 2.0` | 像素精灵与浮窗边界的等比缩放系数。 |
| `bubbleDurationSec` | `7.0` | `3.0 – 15.0` s | 完成态与固定时长气泡的默认显示时长。 |
| `language` | `"auto"` | `"auto"` / `"en"` / `"zh"` | 菜单、气泡标签与默认文案语言。 |
| `showDiscoveredBots` | `false` | 布尔值 | `false` = 按需出场；`true` = 全部已发现 Bot 常驻桌面。 |
| `appearanceScope` | `"all"` | `"all"` / `"engaged"` / `"focused"` | 自动出场过滤范围（开启 `showDiscoveredBots: true` 时跳过）。 |
| `engagedWindowSec` | `600` | `60 – 7200` s | `appearanceScope: "engaged"` 近期互动时间窗。 |
| `maxConcurrentPets` | `3` | `1 – 12` | 同屏活跃桌宠上限（优先保留当前聚焦、交互/说话与先入场桌宠）。 |
| `ttsStatusUrl` / `ttsSpeakUrl` | `null` | 回环 `http(s)://127.0.0.1` / `localhost` / `[::1]` | **仅限本地配置。** 禁用重定向；如需指向局域网/远端，须在本地显式设置 `allowNonLoopbackTts: true`。 |
| `ttsSpeakCommand` | `null` | 空格分隔的命令参数模板 | **仅限本地配置。** 由 `Process` 直接执行（**不经过 Shell**），支持 `{bot}`、`{text}`、`{lang}`、`{emotion}` 占位符及 `ORCA_PET_*` 环境变量。 |
| `clickCooldownSec` | `3.5` | 秒 | 单只桌宠点击触发发声的冷却时间。 |

### 环境变量

| 变量名 | 说明 |
|---|---|
| `ORCA_PET_STAGE_PORT` | 覆写本地回环 HTTP 端口（默认 `19882`）。 |
| `ORCA_PET_STAGE_CONFIG_PATH` | 覆写 `config.json` 路径。 |
| `ORCA_PET_STAGE_TOKEN_PATH` | 覆写 `auth.token` 路径（默认 `~/.local/share/orca-pet-stage/auth.token`）。 |
| `ORCA_BOTS_DIR` | 覆写 Orca Bot 目录路径（默认 `~/.orca/bots`）。 |
| `ORCA_PET_ASSETS_DIR` | 冒号分隔的额外 `.codex-pet` 搜索目录。 |
| `ORCA_PET_STAGE_TTS_URL` | 运行时覆写 `ttsStatusUrl`。 |

---

## 本地 HTTP 接口（`127.0.0.1:19882`）

`GET /health` 无需鉴权且不回显明文配置；所有写操作 `POST` 接口均需携带 `Authorization: Bearer <token>`（读取自 `~/.local/share/orca-pet-stage/auth.token`）以及 `Content-Type: application/json`。

| 方法与路径 | 用途 |
|---|---|
| `GET /health` | 存活状态、版本号、PID、Bot/桌宠数量、解析后的停靠模式、TTS 在线状态与渲染休眠状态。 |
| `GET /state` | 脱敏状态快照（窗口坐标、活跃/隐藏/固定桌宠、当前气泡；不含原始主目录路径与历史对话文本）。 |
| `POST /event` | 推送 `agent.status`、`workspace.changed` 或 `sync` 事件。 |
| `POST /bubble` | 立即在指定 Bot 头顶弹出复古气泡（遵守出场范围与硬超时看门狗）。 |
| `POST /config` | 热更新非特权配置项（`enabled`、`dockEdge`、`appearanceScope`、`botPets` 资源包 ID 等）。 |
| `POST /reset-positions` | 清空拖拽锚点（保留手动单只隐藏状态）。 |
| `POST /pet/action` | 单只桌宠动作（`free_roam`、`hide`、`show`、`click`）。 |
| `POST /simulate` | 运行舞台模拟：`{"action":"demo"}`、`{"action":"clear"}` 或 `{"action":"set","bots":[...]}`。 |
| `POST /reload` | 真刷新：热重载本地 `config.json`、Bot 列表与 `.codex-pet` 资源包。 |

### 示例：推送自定义气泡（`POST /bubble`）

```bash
TOKEN="$(tr -d '\r\n' < ~/.local/share/orca-pet-stage/auth.token)"
curl -sS -X POST http://127.0.0.1:19882/bubble \
  -H "Authorization: Bearer ${TOKEN}" \
  -H 'Content-Type: application/json' \
  -d '{
    "bot": "my-bot",
    "displayName": "My Bot",
    "text": "构建完成，测试全部通过啦！",
    "source": "tts",
    "playing": false,
    "durationSec": 7
  }'
```

---

## 开源协议

[MIT](./LICENSE) © 2026 TromperiE68
