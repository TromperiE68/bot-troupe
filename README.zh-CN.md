# Bot Troupe

[English](./README.md) | 简体中文

**可视化多 Bot 协作的像素桌面舞台——让多个具名 Bot 的分工、委派、飞信与状态在桌面上实时演出。**

**Bot Troupe**（`OrcaPetStage.app`）是一款原生 macOS 像素桌面舞台应用，核心聚焦多个具名 Bot 的实时协作演出，而非单纯的桌面电子宠物。当前已通过可选桥接插件接通 **Orca**，包含可选的 Phase 1 **Paseo** 服务端适配器，也可无需安装 Orca 独立接入 7 个本地 AI 编程工具；后续计划扩展 **Paseo（`paseo-bots`）**、**OpenBot** 等多 Bot 协作平台（Windows 移植在其后）。

> 兼容说明：原名 **AI Pet Stage**（仓库已由 `TromperiE68/orca-pet-stage` 改名为 `TromperiE68/bot-troupe`，旧链接由 GitHub 自动重定向）。应用包名（`OrcaPetStage.app`）、Bundle ID（`com.local.orca-pet-stage`）、配置目录（`~/.config/orca-pet-stage/`）和数据目录（`~/.local/share/orca-pet-stage/`）保持不变，避免影响已有安装。

当前开源版本：**v1.1.0**（见 [CHANGELOG.md](./CHANGELOG.md)）。

## 快速开始

环境要求：macOS 13+（Apple Silicon 或 Intel）。源码编译需要 Xcode Command Line Tools（`swift` 5.9+；跑 `swift test` 需 Swift 6 / Xcode 16+）。使用预编译包 `--app-bundle <path>` 安装时无需 Command Line Tools。**不依赖 Orca**。

```bash
# 独立编译并安装 Bot Troupe（默认不装 Orca 插件）
./orca-pet-stage/scripts/install.sh

# 或直接从预编译 .app 包安装
./orca-pet-stage/scripts/install.sh --app-bundle /path/to/OrcaPetStage.app

# 预览并给已检测到的 AI 工具写入 Hook（可选 CLI 路径）
python3 ./orca-pet-stage/scripts/integrate-tools.py status
python3 ./orca-pet-stage/scripts/integrate-tools.py install all --dry-run
python3 ./orca-pet-stage/scripts/integrate-tools.py install all
```

也可以在原生宠物设置窗口（`⌘,` 或点击菜单栏图标 → 设置… → 宠物）里操作接入。写入 Hook 前会先展示脱敏 diff 并保存 `0600` 私有备份。

生产 Hook 统一指向稳定安装路径：

```text
~/.local/share/orca-pet-stage/bin/notify-stage.sh
```

`StageHelper` 与其同目录安装，不指向 git 克隆目录。移动或删除源码目录不会影响正在运行的应用和已安装的 Hook。

可选 Orca 桥接：如果本机使用 Orca（`>= 1.4.300`），显式开启即可：

```bash
./orca-pet-stage/scripts/install.sh --with-orca-plugin
```

`install.sh` 默认不安装、不启用也不批准 Orca 插件。即使加上 `--with-orca-plugin`，也不会自动批准权限指纹，需要在 Orca 内由用户手动审批。

卸载：

```bash
# 先撤销受管 Hook（及已安装的可选 Orca 插件），再移除程序文件。
# 默认保留 config.json、state.json 和备份。
./orca-pet-stage/scripts/uninstall.sh

# 连同配置、状态、令牌、日志和备份一并删除
./orca-pet-stage/scripts/uninstall.sh --purge
```

## Stage v1.1 更新亮点

- **31 行动作与状态规范**：主图 19 行 / 113 帧，并可选追加第二张图最多 12 行（合计 31 行 / 167 帧）；拆出独立 `waiting` 与 `running` 语义，由皮肤真实逐帧时长（`frameDurationsMs`）驱动，扩展动作缺失时逐级降级兼容。
- **无需 TTS 的内建人格气泡**：`StageHelper say`、`notify-stage.sh --say` 与零依赖 stdio MCP 工具 `stage_say`（`StageHelper mcp`）是 Bot 独立输出简短摘要/人设气泡的唯一标准接口，直连本机舞台且零外部依赖。语音播报（TTS）是完全可选的独立外挂（默认关闭）；离线、未安装或报错对气泡与全部核心功能零影响。`done`/`failed` 到达后才起算气泡停留（`max(bubbleDurationSec, 8s)`）与退场时间，不会覆盖人格台词。
- **26 枚原创内嵌舞台 VFX**：星露谷风格透明表情气泡、工作道具、移动尘土、命中爆散，以及 4 枚跨 Bot 协作主道具（火漆信笺、丝带卷轴、翡翠印章、黄金公会勋章）。跨 Bot 演出为双向流程：发送方起手、道具飞行、68% 命中双段星芒爆散与接收方 `reply` 回应。
- **行为设置**：新增 **舞台特效（`Stage Effects`）**（全局特效开关，遵循系统减弱动态效果）与 **动画活跃度（`Animation Activity`）**（`关闭静止` / `低` / `中` / `高`）。

## 支持的 AI 工具与宿主应用

应用内部区分两套独立注册表：7 个一等 AI 工具（Harness）负责上报会话状态，11 个内建桌面宿主预设用于窗口跟随与双击激活。

### 7 个一等 AI 工具（Harness）

定义于 `HarnessID.sevenTools`（`StageContracts.swift`），由 `HookInstaller` 与 `scripts/integrate-tools.py` 维护。

| 工具 | ID / 安装键 | 配置文件 | 事件与说明 |
| --- | --- | --- | --- |
| Codex | `codex` / `codex` | `~/.codex/hooks.json` | `UserPromptSubmit`、`PreToolUse`、`PostToolUse`、`Stop`、`Interrupt`。不修改 `config.toml`；新增后需在 Codex 内运行 `/hooks` 信任才会触发事件。 |
| Claude Code | `claude-code` / `claude` | `~/.claude/settings.json` | `PreToolUse`、`PostToolUse`、`Stop`、`StopFailure`、`PreCompact`、`Notification`（超时 `5s`）。 |
| DeepSeek Harness | `deepseek-harness` / `dsh` | `~/.dsh/hooks.json` | `UserPromptSubmit`、`PreToolUse`、`PostToolUse`、`PermissionRequest`、`PreCompact`、`Notification`、`Stop`、`Interrupt`。需配合 Hook 桥接插件（如 `@deepseek-ai/dsh-hooks-codex`）加载 `hooks.json`；本工具不会自动安装该桥接插件。 |
| Antigravity | `antigravity` / `antigravity` | `~/.gemini/config/hooks.json` | 仅操作顶层 `"orca-pet-stage"` 键：`PreInvocation`、`PostToolUse`、`Stop`（无 `PreToolUse`）。固定输出 `{}` 且 fail-open，与 Gemini CLI 分开。 |
| Cursor | `cursor` / `cursor` | `~/.cursor/hooks.json` | `version: 1`、`failClosed: false`、超时 `2s`；事件：`beforeSubmitPrompt`（输出 `{"continue": true}`）、`postToolUse`、`postToolUseFailure`、`preCompact`、`stop`。 |
| Gemini CLI | `gemini-cli` / `gemini` | `~/.gemini/settings.json` | `BeforeAgent`、`BeforeTool`、`AfterTool`、`AfterAgent`、`PreCompress`、`Notification`（超时 `5000ms`），固定输出 `{}`，与 Antigravity 分开。 |
| OpenCode | `opencode` / `opencode` | `~/.config/opencode/plugins/orca-pet-stage.js` | 非阻塞 ESM 插件，直接通过参数数组调用稳定助手（无 shell），转发会话、工具、授权、提问与文件编辑事件。 |

Orca（`orca`）不计入上述 7 个工具，而是仅通过 `--with-orca-plugin` 安装的可选多 Bot 桥接扩展。Paseo（`paseo`）同样作为可选的 Phase 1 纯服务端后端适配器支持（不依赖 Orca，Phase 1 投影为单一聚合 Paseo 舞台实体，并对未认证重叠采取保守优先独立 CLI 策略，详见 [docs/paseo.md](./docs/paseo.md)）。未知或自定义来源隔离在 `external` 命名空间。

### 11 个内建桌面宿主预设

定义于 `WindowTrackerCore.defaultHostPresets`（涵盖 13 个 Bundle ID），另有 13 个额外候选终端/编辑器 Bundle ID（合计 `26` 个受信任 Bundle ID）。

| 分组 | 预设 | Bundle ID | 状态 |
| --- | --- | --- | --- |
| AI / 工作台应用（6） | Orca | `com.stablyai.orca` | 已核验（`Info.plist`） |
| AI / 工作台应用（6） | Codex | `com.openai.codex` | 已核验（`Info.plist`） |
| AI / 工作台应用（6） | Claude | `com.anthropic.claudefordesktop` | 候选 |
| AI / 工作台应用（6） | DeepSeek Harness | `com.deepseek.dsh` | 已核验（`Info.plist`） |
| AI / 工作台应用（6） | Cursor | `com.todesktop.230313mzl4w4u92` | 候选 |
| AI / 工作台应用（6） | Antigravity | `com.google.antigravity` | 已核验（`Info.plist`） |
| 终端 / 编辑器（5） | Terminal | `com.apple.Terminal` | 已核验（`Info.plist`） |
| 终端 / 编辑器（5） | iTerm2 | `com.googlecode.iterm2` | 候选 |
| 终端 / 编辑器（5） | Ghostty | `com.mitchellh.ghostty` | 候选 |
| 终端 / 编辑器（5） | Warp | `dev.warp.Warp-Stable`, `dev.warp.Warp-Preview` | 候选 |
| 终端 / 编辑器（5） | VS Code | `com.microsoft.VSCode`, `com.microsoft.VSCodeInsiders` | 候选 |

另外 13 个受信任的候选终端/编辑器 Bundle ID：`org.alacritty`、`net.kovidgoyal.kitty`、`com.github.wez.wezterm`、`co.zeit.hyper`、`org.tabby`、`com.exafunction.windsurf`、`dev.zed.Zed`、`com.jetbrains.intellij`、`com.jetbrains.pycharm`、`com.jetbrains.WebStorm`、`com.jetbrains.goland`、`com.jetbrains.CLion`、`com.jetbrains.RustRover`。

在终端或编辑器里运行的 CLI（如 Gemini CLI、OpenCode 或终端版 Claude Code）会通过祖先进程元数据绑定到实际宿主机应用（`host_bundle`、`host_pid`、`host_started_at`）。处于 SSH、tmux、screen 或 Zellij 时会抑制宿主绑定，活跃宠物会临时显示并提示「未识别终端」，不会猜测跳转到 Orca。

双击宠物激活前会核验目标进程的 UID、顶层常规 `.app` 路径、`Info.plist` Bundle ID 以及 `(host_pid, host_started_at)` 启动时间戳。不启动未运行的应用，也不按应用名猜测，不保证切到具体标签页。如需额外宿主，可在本地 `config.json` 的 `customHostApps` 中填写反向 DNS Bundle ID。

## 产品形态与功能

- 顶部菜单栏常驻图标与统一菜单：macOS 菜单栏常驻 16×16（2× 下 `32×32`）像素图标。平时与暂停时为单色模板图标，任意会话进入 `asking` 时变为琥珀色并带 `!` 角标（附无障碍计数）。菜单栏菜单与宠物右键菜单共用同一模型：每个工具最多展示 5 条会话（超出跳转设置页）、换装、固定/隐藏/取消贴边、跳到应用、暂停 1 小时 / 恢复、叫回全部宠物、设置…（`⌘,`）与退出（`⌘Q`）。
- 原生 3 页签设置窗：没有本地 Web 管理页，原生 App 是 `config.json` 唯一写入者（`⌘1`/`⌘2`/`⌘3` 切换页签，`⌘W` 仅隐藏窗口不退出，`Esc` 关闭弹层，`orcapet://settings` 可重新唤起）：
  - 宠物：按能力自适应展示——检测到 Orca 或存在本地 Orca Bot 时，顶部默认展开动态全量 Orca Bot 名册（含未开过聊天的 Bot，支持每 Bot 独立纯视觉换装与桌面即时短暂试穿、确认保存/取消恢复），下方展示 7 张 AI 工具卡片；无 Orca 的独立或单工具用户仅看到干净的 7 工具网格（已检测/已验证靠前；仅在收到真实鉴权 v2 事件握手后变绿，未到达前保持琥珀色等待状态），接入前预览脱敏 diff 并保存 `0600` 备份，支持换装与可逆的 Orca Bot 代演。
  - 行为：
    1. 显示位置：跟着对应的 AI 应用（默认）/ 一直在桌面上。
    2. 出场与停留：全局同时可见唯一桌宠上限（`1–20`，默认 `3`）、工作时出场方式（默认按需出场，可选工作时持续显示）以及任务结束后停留时长（`0–300` 秒，支持 `0` 秒立即退场与小数秒，默认 `6` 秒）；每个 Bot 与工具均可在行内弹层中单独覆盖或恢复「跟随全局」。
    3. 提示音：需要我时提醒（默认开）/ 完成时也提醒（默认关）。`44.1kHz` 16-bit 单声道 PCM 在内存中合成，不带外部音频文件。
    4. 语音：关（默认）/ 系统语音（`AVSpeechSynthesizer`）/ 自定义…（本机回环 HTTP URL 或需本地确认的无 shell 直传参数命令）。TTS 为完全可选的独立外挂，离线、未安装或报错对气泡与所有核心功能零影响。
    5. 动画活跃度：`关闭静止` / `低` / `中`（默认）/ `高`，按档位缩放漫步间隔、微动幅度、帧时长与特效节拍；关闭静止会冻结位移与帧动画并暂停全部舞台特效。
    6. 舞台特效：全局开关（默认开），控制星露谷风格状态气泡、工作道具与协作星光特效；系统减弱动态效果时自动停用，动画活跃度为关闭静止时临时暂停并保留原开关状态。
    7. 登录时启动：macOS 13+ `SMAppService.mainApp`。
    - 桌宠对话气泡统一采用暖橙像素气泡样式（覆盖全部 Bot 与工具，兼容明暗外观并保留 `待答`、红框 `出错`、`协作`、`语音` 状态区分；旧版 `config.json` 中的 `bubbleStyle` 字段保持兼容并统一解析为暖橙）。
  - 高级（5 行）：打开 `config.json`（附内建 v2 字段说明）、打开素材目录、复制脱敏诊断信息、卸载全部 Hook、重置状态。
- 多会话聚合与 TTL 看门狗：
  - 在 App 内严格按 `(harness, session_id)` 聚合，`notify-stage.sh` 与 `StageHelper` 保持无状态；仅 Orca 支持具名 Bot 命名空间（`orca:<slug>`），并只读追踪由 Bot 派出的活跃结构化 worker，将其归属到稳定的派工 Bot（主聊天结束后只要 worker 仍在运行就保持在场、多 worker 合并显示一只并折叠底层工具、最后一个任务结束后再按停留时长退场）。
  - 优先级仲裁：`asking > failed > working > done > idle`，其后按最新 `occurred_at_ms`、`event_id`、规范会话键排序。
  - 并发角标 `×N` 仅统计 `asking` 与 `working`，且在 `count >= 2` 时显示（上限 `×99+`，有 `asking` 时呈琥珀色）。
  - 气泡只显示经清理的目录 `basename`（最多 24 字符，剥离斜杠、控制字符与双向控制符），不显示完整路径。
  - 独立 TTL 看门狗基于休眠期间继续走时的单调时钟：`asking` `600s`、`working` `180s`、`failed` `12s`、`done` `6s`、`idle` `0s`。活跃会话上限 `512`（满表时拒绝新会话，不会淘汰 `asking`）。
- 8 种行为态：`thinking`、`reading`、`coding`、`running_cmd`、`searching`、`compacting`、`asking`、`proud`。`asking` 在解决前保持高亮并阻止低优先级气泡与语音覆盖；原地 `working` 姿态与水平走动精灵严格分离。
- 桌面交互：拖动固定（`Esc` 取消），或拖到屏幕左右外缘收起半身探头（忽略多屏接壤边）。悬停时按住 `⌥ Option` 临时穿透点击到底层窗口。全屏非宿主应用时自动隐藏。单实例锁防止重复启动，退出后不会自动拉起（`KeepAlive=false`）。

## 皮肤与素材体系

皮肤只改变外观，与工具身份严格解耦。不会重命名工具、不按名字自动绑定皮肤，也不推测工具背后使用的模型。

- 内建程序像素宠物：代码内 CoreGraphics 生成 7 款抽象剪影，无需任何外部素材。
- 用户自定义 `.codex-pet` 素材包：自动扫描 `~/.config/orca-pet-stage/pets`（以及本地 `petsDirs` 和已有的 Orca 自定义 sidekick 目录）。禁止用户包冒用保留 Harness ID 或覆盖预装包。
- 独立可选 `model-pets` 共享皮肤：运行时动态扫描 `OrcaPetStage.app/Contents/Resources/model-pets/<asset-id>/`（上限 `128` 项），读取 `pet.json` 与静态无损 `spritesheet.webp`（主图 `19` 行 / `113` 帧，逻辑尺寸 `64×70`、`3×` 缩放即 `192×210` 物理像素）。可选的 `spritesheet_extra.webp` 可再提供最多 12 行动画（合计 31 行 / 167 帧），并支持逐帧 `frameDurationsMs` 真实时长驱动。任意工具均可通过 `model:<asset-id>` 选用同一套皮肤。
- 内嵌舞台特效：26 枚原创透明 PNG（表情气泡、协作主道具、高亮/睡眠、尘土/爆散/星芒与工作道具）同时随 SwiftPM 资源与二进制内嵌载荷分发，即使只复制可执行文件也能正常渲染。

正式打包脚本 `scripts/package-release.sh` 对 `assets/model-pets/manifest.json` 执行 fail-closed 校验（核对 SHA-256、approved/public/未撤回状态与非 NC 许可）。缺少素材包时默认回退到内建程序像素形象；传入 `--require-model-pets` 时直接报错退出。

## 可选 Orca 桥接插件

`plugin/` 提供可选插件 `local.bot-pet-stage`（要求 Orca `>= 1.4.300`）：

- 仅声明只读权限（`workspace:read`、`agent:read`）和 4 个 `onError: "pass"` 透传钩子（`agent.tool.before`、`agent.tool.after`、`agent.prompt.before`、`terminal.send`）。
- 右侧栏面板仅保留：运行状态卡（已连接工具数、活跃会话数、持久错误提示）、打开宠物设置（`POST /ui/open-settings`，空请求体）与分开显示 Orca Bot 开关（`POST /orca/presentation`，仅提交布尔意图）。
- 不会自行安装、自动批准权限、写 `config.json` 或跨会话聚合状态。
- 传给 `POST /event` 的 `summary` 字段仅透传经过脱敏裁剪的任务标题（不含聊天正文或语音输出）。Bot 独立输出简短摘要/人设气泡统一走 `StageHelper say` / stdio MCP `stage_say`，不依赖任何 TTS 服务。

## 命令行与直接调用

```bash
# 查看 Hook 状态（支持 --json）
python3 ./orca-pet-stage/scripts/integrate-tools.py status

# 为单个或全部已检测到的工具安装/卸载 Hook
python3 ./orca-pet-stage/scripts/integrate-tools.py install claude
python3 ./orca-pet-stage/scripts/integrate-tools.py uninstall all

# 通过稳定安装路径手动上报状态、气泡或交接互动
~/.local/share/orca-pet-stage/bin/notify-stage.sh --bot my-agent --state working --activity coding --cwd-basename my-repo
~/.local/share/orca-pet-stage/bin/notify-stage.sh --bot my-agent --bubble "等待查看" --duration 6
~/.local/share/orca-pet-stage/bin/notify-stage.sh --handoff agent-a agent-b handoff "移交检查"

# 内建人格气泡（无需 TTS）与零依赖 stdio MCP 服务
~/.local/share/orca-pet-stage/bin/StageHelper say --text "收到，这就去处理。" --bot my-agent --session sess-01
~/.local/share/orca-pet-stage/bin/notify-stage.sh --say "收到，这就去处理。"
~/.local/share/orca-pet-stage/bin/StageHelper mcp   # JSON-RPC 2.0 stdio，提供 stage_say 工具
```

交接摘要截断至 `80` 字符以内并剥离控制字符。手动 CLI 调用不能触发 Hook 握手验证。

## 安全与隐私边界

- 零辅助功能权限、零录屏权限：使用非激活透明 `NSPanel` 窗口与标准 macOS 进程/窗口元数据。
- 仅 `127.0.0.1:19882` 监听：严格绑定 IPv4 回环地址，除公开的最小 `GET /health` 外所有接口均要求 `0600` Bearer token（`~/.local/share/orca-pet-stage/auth.token`，经请求头/文件描述符读取，不暴露在命令行参数中，未鉴权返回 `401`），校验 `Host`、`Origin` 与 `Sec-Fetch-Site`，写接口强制 `Content-Type: application/json`（空请求体的 `POST /ui/open-settings` 除外），请求体上限 `256 KiB`，空闲超时 `5s`，最大并发连接 `32`。
- HTTP 配置写保护：App 进程本身是 `config.json` 唯一写入源。`* /config` 一律返回 `403 config_write_forbidden`（未鉴权返回 `401`），不解析也不修改配置。完整路由矩阵见 [docs/security.md](./docs/security.md)。
- 外部事件与 TTS 隔离：外部事件不能修改配置，也不能执行本地 TTS 命令。自定义语音 URL 默认仅限回环地址且禁用重定向；自定义命令直接按可执行文件路径 + 参数数组执行（禁止 shell 与解释器包装），必须通过 `~/.local/share/orca-pet-stage/state/tts-command-trust.json`（`0600`）中的本地版本绑定确认，不自动信任 `config.json` 中自报的哈希。
- 最小化数据与脱敏：v2 `POST /event` 拒绝敏感字段（`prompt`、`message`、`last_assistant_message`、`last-assistant-message`、`transcript`、`tool_input`、`tool_output`、`args`、`arguments`、`stdout`、`stderr`、`cwd`、`full_path`、`env`、`command`、`token`、`authorization`、`api_key`、`secret`）；不记录 token、原始载荷、`session_id`、完整目录路径或 prompt。Hook 配置、状态与备份使用 `0700`/`0600` 原子写入并拒绝符号链接与硬链接。
- 不随包分发受限外部素材：仓库不包含受限第三方立绘或音频文件。

## 校验与文档

```bash
# 离线单测、release 编译、Orca 插件校验、Hook 测试与可选 shellcheck/tsc
./orca-pet-stage/scripts/check.sh

# 7 工具 Hook 安装器与 StageHelper 隔离测试（临时假 HOME + 本机回环监听）
bash ./orca-pet-stage/scripts/test-tools.sh

# README 与 Swift 源码注册表一致性门禁
bash ./orca-pet-stage/scripts/test-docs.sh

# 独立只读运行检查（不依赖 Orca；仅发送 GET /health 与 GET /state）
./orca-pet-stage/scripts/smoke.sh
```

| 文档 | 内容 |
| --- | --- |
| [docs/connect.md](./docs/connect.md) | Hook 安装、备份、回滚与 `--connection-id` 握手 |
| [docs/events.md](./docs/events.md) | `POST /event` v2 协议与敏感字段禁表 |
| [docs/sessions.md](./docs/sessions.md) | `(harness, session_id)` 聚合、TTL 与 `SessionStore` |
| [docs/hosts.md](./docs/hosts.md) | 宿主预设、进程核验与双击激活 |
| [docs/pets.md](./docs/pets.md) | 皮肤发现、`model-pets` 规范与安全校验 |
| [docs/settings.md](./docs/settings.md) | 原生 3 页签设置窗与 TTS 信任确认 |
| [docs/stage-v1.1.md](./docs/stage-v1.1.md) | Stage v1.1 31 行规范、人格气泡/MCP、26 枚 VFX、协作演出与设置 |
| [docs/stage060-optimization.md](./docs/stage060-optimization.md) | v0.6 可回收皮肤包废纸篓事务、可折叠设置列表、基准数据、验证证据与 GitHub 调研记录 |
| [docs/menu.md](./docs/menu.md) | 菜单栏图标、统一菜单、单实例与登录项 |
| [docs/stage.md](./docs/stage.md) | 舞台投影、行走与静止姿态分离、叫回恢复 |
| [docs/orca.md](./docs/orca.md) | 可选 Orca 桥接插件协议与错误诊断 |
| [docs/paseo.md](./docs/paseo.md) | 可选 Paseo Phase 1 后端适配器、租约契约、重叠策略与限制 |
| [docs/config.md](./docs/config.md) | `config.json` / `state.json` v2 结构与 v1 迁移 |
| [docs/adapters.md](./docs/adapters.md) | `StageHelper` 钩子归一化与回环传输 |
| [docs/release.md](./docs/release.md) | 独立安装、卸载、`model-pets` 清单与打包 |
| [docs/security.md](./docs/security.md) | 安全架构、HTTP 路由矩阵与审计清单 |
| [docs/acceptance.md](./docs/acceptance.md) | 离线门禁、独立与 Orca 验收矩阵及缺口登记规范 |
| [docs/decisions-orca-pet-stage.md](./docs/decisions-orca-pet-stage.md) | v0.5.0 开源通用改进决策、三路契约、变更清单与通用验收方案 |

## 致谢

行为态分类、跨工具 Hook 集成思路及程序化 PCM 提示音波形参数参考了 MIT 开源项目 [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet)。本仓库不包含任何 CrossPet 立绘或美术资源。
