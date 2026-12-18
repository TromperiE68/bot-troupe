# Orca Pet Stage

[English](./README.md) | 简体中文

一套面向 [Orca](https://github.com/stablyai/orca) 桌面端的原生 macOS 可交互 16-bit 像素桌宠悬浮舞台 + Orca v2 桥接插件，让你的**任意** Orca Bot 在 Orca 窗口周边活灵活现地同台互动。

**零外部素材即可开箱即用**（内置纯 CoreGraphics 实时绘制的 16-bit 像素精灵），并会自动发现你导入 Orca 或放入 `~/.config/orca-pet-stage/pets` 目录中的所有 `.codex-pet` 桌宠资源包。

> **独立社区开源项目**：本仓库为面向 [Orca](https://github.com/stablyai/orca) 桌面端开发的第三方开源伴侣舞台与插件，独立维护发布，与 Orca 官方主仓库无从属关系。

---

## 核心特性

- **每只宠物独立非激活浮窗**：每只活跃桌宠拥有各自贴合精灵边界的无边框非激活 `NSPanel`（`LSUIElement = true`、`canBecomeKey = false`、`canBecomeMain = false`，不占 Dock 栏与 Cmd+Tab）。屏幕空白区域零遮挡，点击、滚轮与框选原生直达 Orca，拖拽或点击桌宠也绝不抢夺 Orca 输入框键盘焦点。
- **自由拖拽、落点小范围溜达与底部避让**：
  - 左键拖拽（超过 5 pt 阈值）可拎起任意桌宠跨屏放置，附带悬空晃动反馈。
  - 松手后桌宠会在落点附近小范围溜达（`±roamRadiusPt`，默认 `75 pt`），自动限制在当前屏幕可见区域内，并将锚点持久化至 `~/.local/share/orca-pet-stage/state.json`。
  - 未固定位置的桌宠默认沿抬高基准线巡游（`bottomSafeInset`，默认 `86 pt`），避开 Orca 底部聊天输入框。
- **左键点击互动与可选本地 TTS 发声**：左键轻点桌宠会触发开心跳跃动画与复古气泡；若配置了 `ttsSpeakUrl`（本地 HTTP JSON POST）或 `ttsSpeakCommand` 命令模板，还会联动本地 TTS 语音回应，内置单宠冷却（`clickCooldownSec`，默认 `3.5s`）与未配置时的静默优雅降级。
- **精简右键菜单（自动中/英切换）**：
  - `自由走动` / `Free Roam`（仅在拖拽落点固定状态时显示）
  - `隐藏这只` / `Hide`
  - `重置位置` / `Reset Positions`
  - `关闭` / `Close`（与 Orca 状态栏开关及侧边面板同步，随时可重新开启）
- **默认按需免打扰出场 + 可选常驻**：
  - 默认（`showDiscoveredBots: false`、`appearanceScope: "engaged"`）仅允许当前聚焦、最近互动过（`engagedWindowSec` 窗口内，默认 `600s` = 10 分钟）或显式置顶（`dutyBot`）的 Bot 从最近窗口边缘慢跑登场——该作用域会统一覆盖 Agent 事件、TTS 轮询、外部 `/bubble` 推送与启动同步，避免静默后台巡检、定时任务或未访问工作区刷屏。可随时在侧边面板一键切换 `仅最近互动`（`engaged`）、`仅当前窗口`（`focused`）与 `全部后台`（`all`）。
  - 严格的生命周期防重放门禁（活跃会话追踪、3 秒启动静默期、终态 outcome 与时间戳新鲜度过滤、`group-*` 群目录过滤，以及 Swift 侧禁止无前置工作态的孤立 `done` 唤出）可防止 Orca 重启或插件重载时出现群宠扎堆弹窗，同时保留真实 `working → done` 的默认完成气泡。
  - 可配置同屏上限 `maxConcurrentPets`（默认 `3`，开启 `showDiscoveredBots: true` 时不限制），按“当前聚焦 > 正在交互/说话 > 先入场”的优先级防拥挤；交互期间暂缓退场、记住拖拽锚点，全员空闲后干净清场（**~0% CPU 占用**）。如需常驻桌面，可开启 `showDiscoveredBots: true` 或指定 `dutyBot`。
- **防冻结复古 16-bit 气泡与开放 `/bubble` 接口**：气泡渲染在宠物上方独立的点击穿透浮窗中，支持通过 `POST http://127.0.0.1:19882/bubble` 推送或配置 `ttsStatusUrl` 轮询，并内置**硬超时看门狗（最长 `14s`）**与 TTS 断线自愈，杜绝气泡卡死冻结。
- **动态 Bot 发现与 `.codex-pet` 自动回退**：
  1. 零硬编码角色列表——自动扫描 `~/.orca/bots/*/bot.json`，并支持按需开启追踪普通代码工作区（`trackAllWorkspaces: true`）。
  2. 自动扫描 `config.petsDirs`（`~/.config/orca-pet-stage/pets`）、Orca 原生自定义侧伴目录（`~/Library/Application Support/orca/sidekicks/custom`）、`~/.orca/bots/stamps/pets`、`~/.orca/bots/*/*.codex-pet` 以及环境变量 `ORCA_PET_ASSETS_DIR`。
  3. 按优先级匹配桌宠：显式 `botPets` 绑定（可在 Orca 侧边面板实时调整）→ 智能名称匹配 → 确定性分配 → **内置 CoreGraphics 16-bit 像素精灵**（按各 Bot 专属配色完整支持全部 9 组动作帧）。

---

## 系统架构

```mermaid
flowchart LR
    Orca["Orca IDE (v2 插件: orca-pet-stage)"] -->|"工作区与 Agent 状态事件<br/>POST /event, /config, /reset-positions"| HTTP["LocalHTTPServer<br/>127.0.0.1:19882"]
    External["外部脚本 / MCP / TTS"] -->|"POST /bubble"| HTTP
    TTS["可选本地 TTS<br/>ttsStatusUrl / ttsSpeakUrl"] <-.->|"状态轮询与点击发声<br/>(仅在配置后请求)"| Core
    HTTP --> Core["OrcaPetStageCore<br/>BotRegistry · PetResolver · InteractionCore<br/>StageStateMachine · PetPersistence"]
    Assets[".codex-pet 资源包<br/>~/.config/orca-pet-stage/pets<br/>Orca sidekicks/custom"] --> Core
    Core --> Overlay["每宠独立悬浮 NSPanel<br/>拖拽 · 落点溜达 · 点击/右键菜单<br/>+ 点击穿透 16-bit 气泡浮窗"]
```

---

## 运行环境要求

- **macOS 13 (Ventura) 及以上版本**
- **Swift 5.9+ / Xcode Command Line Tools**（`xcode-select --install`）
- **[Orca](https://github.com/stablyai/orca) >= 1.4.300**（且 `PATH` 中包含 `orca` CLI）

---

## 快速开始

### 安装

```bash
git clone https://github.com/TromperiE68/orca-pet-stage.git
cd orca-pet-stage
./scripts/install.sh
```

脚本会自动以 Release 模式编译 `OrcaPetStage`、打包至 `~/.local/share/orca-pet-stage/OrcaPetStage.app`，安装并启动监听在 `127.0.0.1:19882` 的 LaunchAgent `com.local.orca-pet-stage`，同时安装并启用 Orca 插件 `local.orca-pet-stage`。

### 校验

```bash
# 运行离线单元测试、Release 编译与 Orca 插件检查
./scripts/check.sh

# 只读运行时健康检查
./scripts/smoke.sh
```

### 卸载

```bash
./scripts/uninstall.sh          # 保留 ~/.config/orca-pet-stage/config.json 配置
./scripts/uninstall.sh --purge  # 一并清理配置文件与日志
```

---

## 添加自定义 `.codex-pet` 桌宠包

支持任意标准 `.codex-pet` 目录（包含 `pet.json` 与 `.webp` 或 `.png` 图集）：

- 直接在 Orca 的自定义侧伴设置中导入（存入 `~/Library/Application Support/orca/sidekicks/custom`），**或者**
- 将 `.codex-pet` 文件夹放入 `~/.config/orca-pet-stage/pets/`，随后在面板点击 **Refresh** 或调用 `POST /reload`。

你可以在 Orca 的 **Pet Stage** 侧边面板里随时为每个 Bot 指定已发现的 `.codex-pet` 桌宠包（或切回内置像素精灵）。

### 配套桌宠资源推荐

如果想直接配齐一套现成的 16-bit 复古像素桌宠，欢迎搭配姊妹仓库使用：

- **[mygo-mujica-daily-pets](https://github.com/TromperiE68/mygo-mujica-daily-pets)** —— 收录 *BanG Dream! It's MyGO!!!!!* 与 *Ave Mujica* 共 9 位成员日常私服风 16-bit 像素桌宠合集（`.codex-pet` 格式、完整 9 组动作帧，放入 `~/.config/orca-pet-stage/pets/` 或直接导入 Orca 即可使用；同人素材采用 CC BY-NC 4.0 非商业授权）。

---

## 配置说明（`~/.config/orca-pet-stage/config.json`）

所有配置项均为可选，并支持通过 `POST /config` 热更新：

```json
{
  "enabled": true,
  "dutyBot": null,
  "spriteScale": 1.0,
  "bubbleDurationSec": 7.0,
  "language": "auto",
  "showDiscoveredBots": false,
  "appearanceScope": "engaged",
  "engagedWindowSec": 600,
  "maxConcurrentPets": 3,
  "bottomSafeInset": 86.0,
  "roamRadiusPt": 75.0,
  "petsDirs": [
    "~/.config/orca-pet-stage/pets"
  ],
  "botPets": {
    "code-reviewer": "fox-pixel"
  },
  "botColors": {
    "code-reviewer": "#6C9BD2"
  },
  "statusMessages": {
    "done": ["搞定啦！", "已全部完成。"],
    "waiting": ["等你拍板中"],
    "failed": ["这里需要看一下"]
  },
  "ttsStatusUrl": null,
  "ttsSpeakUrl": null,
  "ttsSpeakCommand": null,
  "ttsSpeakEnabled": true,
  "ttsSpeakEmotion": "neutral",
  "clickCooldownSec": 3.5,
  "clickPhrases": null,
  "botClickPhrases": {},
  "trackAllWorkspaces": false
}
```

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `enabled` | `true` | 显示或隐藏悬浮桌宠（与右键 `关闭` 及 Orca 状态栏开关同步）。 |
| `dutyBot` | `null` | 可选值班 Bot ID：全员空闲时留在台上待机/挥手（设为 `null` 时全员退场以保持 ~0% CPU）。 |
| `spriteScale` | `1.0` | 像素精灵缩放比例（`0.5` – `2.0`）。 |
| `bubbleDurationSec` | `7.0` | 完成状态气泡显示时长，单位秒（`3.0` – `15.0`）。 |
| `language` | `"auto"` | 右键菜单、气泡标签与回退文案语言（`"auto"`、`"en"` 或 `"zh"`）。 |
| `showDiscoveredBots` | `false` | `false` = 默认按需出场（仅活跃或说话中的 Bot 现身）；`true` = 全部已发现 Bot 常驻桌面。 |
| `appearanceScope` | `"engaged"` | 按需出场过滤范围：`"engaged"`（当前聚焦 + `engagedWindowSec` 内互动过的 Bot）、`"focused"`（仅当前窗口）或 `"all"`（全部后台活动）。 |
| `engagedWindowSec` | `600` | `appearanceScope: "engaged"` 使用的近期互动时间窗，单位秒（`60` – `7200`）。 |
| `maxConcurrentPets` | `3` | 同屏活跃桌宠数量上限（`1` – `12`，`showDiscoveredBots: true` 时跳过），按聚焦、交互/说话、先入场排序。 |
| `bottomSafeInset` | `86.0` | 未固定位置桌宠距 Orca 窗口底边的抬高留白（单位 pt），避免遮挡底部输入框。 |
| `roamRadiusPt` | `75.0` | 桌宠拖拽落点后的小范围溜达半径（单位 pt）。 |
| `petsDirs` | `["~/.config/orca-pet-stage/pets"]` | 额外递归扫描（深度 1–2）`pet.json` 的目录列表。 |
| `botPets` | `{}` | 显式绑定映射：`botId -> petPackId \| 目录名 \| 绝对路径 \| "__procedural__"`。 |
| `botColors` | `{}` | 可选为单个 Bot 覆写 `#RRGGBB` 主题强调色。 |
| `statusMessages` | `{}` | 可选自定义 `done`、`waiting`、`failed` 状态的回退气泡文案池。 |
| `ttsStatusUrl` | `null` | 可选外部 TTS JSON 状态轮询地址（设为 `null` 时零轮询请求）。 |
| `ttsSpeakUrl` | `null` | 可选点击发声本地 HTTP POST 接口（如本地 TTS 队列 `/enqueue`）。 |
| `ttsSpeakCommand` | `null` | 可选点击发声命令行模板（在未配置 `ttsSpeakUrl` 时生效）。 |
| `ttsSpeakEnabled` | `true` | 控制是否启用点击发声，不改动已填的 `ttsSpeakUrl` / `ttsSpeakCommand`。 |
| `ttsSpeakEmotion` | `"neutral"` | 点击发声请求中携带的默认情绪标签。 |
| `clickCooldownSec` | `3.5` | 单只桌宠左键点击触发 TTS 的冷却时长（秒）。 |
| `clickPhrases` | `null` | 可选自定义默认左键点击互动台词列表。 |
| `botClickPhrases` | `{}` | 可选为单个 Bot 定制左键点击台词列表（`botId -> string[]`）。 |
| `trackAllWorkspaces` | `false` | 设为 `true` 时，普通代码工作区（`~/.orca/bots/*` 之外）也会出现在舞台上。 |

### 环境变量

| 变量名 | 说明 |
|---|---|
| `ORCA_PET_STAGE_PORT` | 覆写本地回环 HTTP 端口（默认 `19882`）。 |
| `ORCA_PET_STAGE_CONFIG_PATH` | 覆写 `config.json` 路径。 |
| `ORCA_BOTS_DIR` | 覆写 Orca Bot 目录路径（默认 `~/.orca/bots`）。 |
| `ORCA_PET_ASSETS_DIR` | 冒号分隔的额外 `.codex-pet` 搜索目录。 |
| `ORCA_PET_STAGE_TTS_URL` | 运行时覆写 `ttsStatusUrl`。 |

---

## 本地 HTTP 接口（`127.0.0.1:19882`）

服务端严格绑定在 IPv4 本地回环地址（`127.0.0.1`）。

| 方法与路径 | 用途 |
|---|---|
| `GET /health` | 存活检查、PID、已发现 Bot/桌宠数量、已打开浮窗数、TTS 状态及渲染休眠状态。 |
| `GET /state` | 完整状态快照：窗口坐标、已发现 Bot 与桌宠、活跃桌宠、拖拽锚点、隐藏列表与气泡列表。 |
| `POST /event` | 推送 `agent.status`、`workspace.changed` 或 `sync` 事件。 |
| `POST /bubble` | 立即在指定 Bot 头顶弹出复古对话气泡（若 Bot 不在台上则自动唤出，并受硬超时看门狗保护）。 |
| `POST /config` | 热更新并持久化 `config.json` 字段（如 `enabled`、`showDiscoveredBots`、`dutyBot`、`botPets` 等）。 |
| `POST /reset-positions` | 清空自定义拖拽锚点并恢复已隐藏的桌宠。 |
| `POST /pet/action` | 触发单只桌宠动作（`free_roam`、`hide`、`show`、`click`）。 |
| `POST /simulate` | 运行舞台模拟：`{"action":"demo"}`、`{"action":"clear"}` 或 `{"action":"set","bots":[...]}`。 |
| `POST /reload` | 重新扫描 `~/.orca/bots` 与 `.codex-pet` 目录。 |

### 推送自定义对话气泡（`POST /bubble`）

```bash
curl -sS -X POST http://127.0.0.1:19882/bubble \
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

### 可选外部 TTS 状态轮询（`ttsStatusUrl`）

配置 `ttsStatusUrl`（或 `ORCA_PET_STAGE_TTS_URL`）后，`OrcaPetStage` 会按如下 JSON 结构轮询播报状态：

```json
{
  "status": "ok",
  "playing": true,
  "synthesizing": false,
  "current": {
    "bot": "my-bot",
    "text": "部署已顺利完成。",
    "source": "tts",
    "group_id": "utt-42",
    "at": 1735000000.0
  },
  "recent": []
}
```

当 `ttsStatusUrl` 为 `null`（默认值）时，不会发起任何后台轮询或外部网络请求。

---

## 开源协议

[MIT](./LICENSE) © 2026 TromperiE68
