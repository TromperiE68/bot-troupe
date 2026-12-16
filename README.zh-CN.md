# Orca Pet Stage

[English](./README.md) | 简体中文

一套面向 [Orca](https://github.com/stablyai/orca) 桌面端的原生 macOS 透明 16-bit 像素宠物悬浮舞台 + Orca v2 桥接插件，让你的**任意** Orca Bot 沿着 Orca 窗口底边活灵活现地同台互动。

**零外部素材即可开箱即用**（内置纯 CoreGraphics 实时绘制的 16-bit 像素精灵），并会自动发现你导入 Orca 或放入 `~/.config/orca-pet-stage/pets` 目录中的所有 `.codex-pet` 桌宠资源包。

> **独立社区开源项目**：本仓库为面向 [Orca](https://github.com/stablyai/orca) 桌面端开发的第三方开源伴侣舞台与插件，独立维护发布，与 Orca 官方主仓库无从属关系。

---

## 核心特性

- **多 Bot 同台互动舞台**：多个活跃的 Orca Bot 会从最近的窗口边缘慢跑登场，自动分配互不重叠的站位槽，随 `working` / `waiting` / `failed` / `review` 状态切换动画，任务结束后干净退场。
- **贴边吸附与点击穿透**：基于非激活无边框 `NSPanel`（`LSUIElement = true`，不占 Dock 栏与 Cmd+Tab），贴合 Orca 主窗口底边并开启 `ignoresMouseEvents = true`；Orca 退居后台或被遮挡时自动隐藏，全员空闲时清场休眠（**~0% CPU 占用**）。
- **动态 Bot 发现**：零硬编码角色列表，自动扫描 `~/.orca/bots/*/bot.json` 识别任意新建 Bot，也支持按需开启追踪普通代码工作区（`trackAllWorkspaces: true`）。
- **自动发现 `.codex-pet` + 内置像素回退**：
  1. 扫描 `config.petsDirs`（默认 `~/.config/orca-pet-stage/pets`）
  2. 自动扫描 Orca 原生自定义侧伴目录（`~/Library/Application Support/orca/sidekicks/custom`）
  3. 扫描可选环境变量 `ORCA_PET_ASSETS_DIR`（冒号分隔的多个路径）
  4. 按优先级匹配桌宠：显式 `botPets` 绑定（可在 Orca 侧边面板实时调整）→ 智能名称匹配 → 确定性分配 → **内置 CoreGraphics 16-bit 像素精灵**（按各 Bot 专属配色完整支持全部 9 组动作帧）。
- **复古 16-bit 对话气泡与开放 `/bubble` 接口**：任意外部脚本、MCP 工具或语音播报服务都可通过 `POST http://127.0.0.1:19882/bubble` 推送对话气泡，或按需配置 `ttsStatusUrl` 轮询。

---

## 系统架构

```mermaid
flowchart LR
    Orca["Orca IDE (v2 插件: orca-pet-stage)"] -->|"工作区与 Agent 状态事件<br/>POST /event, /config, /simulate"| HTTP["LocalHTTPServer<br/>127.0.0.1:19882"]
    External["外部脚本 / MCP / TTS"] -->|"POST /bubble"| HTTP
    TTS["可选 TTS 状态轮询地址"] -.->|"GET (仅在配置后请求)"| Core
    HTTP --> Core["OrcaPetStageCore<br/>BotRegistry · PetResolver<br/>StageStateMachine · SlotAllocator"]
    Assets[".codex-pet 资源包<br/>~/.config/orca-pet-stage/pets<br/>Orca sidekicks/custom"] --> Core
    Core --> Overlay["macOS 原生悬浮层 (NSPanel)<br/>最邻近像素精灵 + 16-bit 气泡"]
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
  "language": "zh",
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
  "trackAllWorkspaces": false
}
```

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `enabled` | `true` | 显示或隐藏悬浮舞台层。 |
| `dutyBot` | `null` | 可选值班 Bot ID：全员空闲时留在台上待机/挥手（设为 `null` 时全员退场以保持 ~0% CPU）。 |
| `spriteScale` | `1.0` | 像素精灵缩放比例（`0.5` – `2.0`）。 |
| `bubbleDurationSec` | `7.0` | 完成状态气泡显示时长，单位秒（`3.0` – `15.0`）。 |
| `language` | `"en"` | 气泡默认标签与回退文案语言（`"en"` 或 `"zh"`）。 |
| `petsDirs` | `["~/.config/orca-pet-stage/pets"]` | 额外递归扫描（深度 1–2）`pet.json` 的目录列表。 |
| `botPets` | `{}` | 显式绑定映射：`botId -> petPackId \| 目录名 \| 绝对路径 \| "__procedural__"`。 |
| `botColors` | `{}` | 可选为单个 Bot 覆写 `#RRGGBB` 主题强调色。 |
| `statusMessages` | `{}` | 可选自定义 `done`、`waiting`、`failed` 状态的回退气泡文案池。 |
| `ttsStatusUrl` | `null` | 可选外部 TTS JSON 状态轮询地址（设为 `null` 时零轮询请求）。 |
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
| `GET /health` | 存活检查、PID、已发现 Bot/桌宠数量、渲染休眠状态及当前生效配置。 |
| `GET /state` | 完整状态快照：窗口坐标、已发现 Bot 与桌宠、台上活跃 Bot 与气泡列表。 |
| `POST /event` | 推送 `agent.status`、`workspace.changed` 或 `sync` 事件。 |
| `POST /bubble` | 立即在指定 Bot 头顶弹出复古对话气泡（若 Bot 不在台上则自动唤出）。 |
| `POST /config` | 热更新并持久化 `config.json` 字段（如 `enabled`、`dutyBot`、`botPets` 等）。 |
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
