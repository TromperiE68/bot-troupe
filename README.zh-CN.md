# Orca Pet Stage

[English](./README.md) | 简体中文

原生 macOS 16-bit 像素互动桌宠舞台（`OrcaPetStage`）+ Orca v2 桥接插件（`local.orca-pet-stage`）。

- **零辅助功能权限 · 零录屏权限 · 100% 本地运行**：独立透明非激活 `NSPanel` 渲染，不截屏、不抢焦点、默认零外部网络请求。
- **智能边缘停靠**：默认 `dockEdge: "auto"` 按宿主窗口宽度自动避让（`>= 1280pt` 右下、`760–1279pt` 左下、`< 760pt` 输入框上方）。
- **多宿主桌面端追踪 + 独立停靠**：默认支持 Orca、Codex、Claude Desktop 与 DeepSeek Harness，也可切换为仅 Orca 或常驻屏幕安全区的独立停靠模式。

## 快速开始

```bash
git clone https://github.com/TromperiE68/orca-pet-stage.git
cd orca-pet-stage

# 1. 编译并安装 OrcaPetStage.app + LaunchAgent + Orca 插件
./scripts/install.sh

# 2. 只读检查健康状态、鉴权守卫、/state 字段、特权键拒绝与内存占用
./scripts/smoke.sh
```

在 Orca 右侧栏打开 **Pet Stage**，确认状态为 **运行中**，点击 **演示** 即可试玩；左键点击互动、按住拖动固定（`Esc` 取消，拖到屏幕左右边缘自动贴边半身探头）、右键或 `Ctrl+Click` 打开菜单。

## v0.4.0 新能力

- **8 种细粒度行为态与大活皇冠**：支持 `thinking`、`reading`、`coding`、`running_cmd`、`searching`、`compacting`、`asking`（琥珀高亮提醒，解决前不变淡）与 `proud`（单轮工具调用 `>= 8` 次且成功结束时庆祝约 5s）。轮次计数保存在 `0700` 权限临时目录（`$TMPDIR/orca-pet-stage-turns` 或 `~/.local/share/orca-pet-stage/turns`），按 `(host, session)` 隔离并按调用 ID 去重，新轮次/失败/中断/结束后清零。
- **跨 Bot 交接互动与 `POST /interaction`**：别名 `POST /handoff`，支持 `handoff`、`question`、`reply`、`dispatch`、`worker_done`、`collab`，以像素虚线与飞行图标连接两个 Bot；脚本直发：`./scripts/notify-stage.sh --handoff <fromBot> <toBot> [kind] [summary]`（摘要截断 `<= 80` 字符并清理控制字符）。
- **桌面体验增强**：
  - **`⌥ Option` 悬停穿透**（`optionPassthroughEnabled`）：悬停在宠物上按住 `Option` 临时半透明并穿透点击到底层窗口。
  - **贴边探头**（`edgePeekEnabled`）：拖到屏幕左右外缘（多屏接壤边不吸附）自动半身收纳，悬停探头。
  - **全屏隐藏**（`hideInFullscreen`）：全屏视频/演示时自动隐身，白名单 AI 宿主豁免。
  - **原生程序化提示音**（`askingSoundEnabled` 默认 `true`，`doneSoundEnabled` 默认 `false`）：内存合成 44.1kHz 16-bit 单声道 PCM（零外部音频文件），完成音默认关闭以免抢 TTS。
- **可选只读 `/tmp/crosspet` 桥接**：通过本地 `config.json` 开启 `crosspet_bridge_enabled` 并指定 `crosspet_state_dir`（默认 `"/tmp/crosspet"`，拒绝符号链接目录，限制文件大小 `<= 65536B`、mtime `<= 600s`、ts 偏差 `<= 30s`）。该两项属于特权键，HTTP `POST /config` 写入返回 `403 forbidden_config_fields`。

## 7 家 AI 工具一键接入（`scripts/integrate-tools.py`）

纯 Python 3 标准库实现，零外部依赖。写入前自动生成保留原权限的 `.bak.<timestamp>` 备份，可重复幂等执行，卸载时仅移除 `orca-pet-stage` 条目并保留用户原有配置。

```bash
# 查看 7 家工具检测与接入状态（支持 --json）
python3 ./scripts/integrate-tools.py status

# 仅预览变更，不写入文件
python3 ./scripts/integrate-tools.py install all --dry-run

# 安装全部已检测到的工具，或指定单个工具
python3 ./scripts/integrate-tools.py install all
python3 ./scripts/integrate-tools.py install claude

# 仅移除 orca-pet-stage 条目
python3 ./scripts/integrate-tools.py uninstall all
```

| 工具 | 配置文件 | 事件与注意事项 |
| --- | --- | --- |
| `claude` | `~/.claude/settings.json` | `PreToolUse`、`PostToolUse`、`Stop`、`StopFailure`、`PreCompact`、`Notification`（超时 `5s`）。 |
| `codex` | `~/.codex/hooks.json` | `UserPromptSubmit`、`PreToolUse`、`PostToolUse`、`Stop`、`Interrupt`。新增后需在 Codex 内运行 `/hooks` 信任；兼容旧版顶层 `notify = [..., "--codex-notify"]`。 |
| `antigravity` | `~/.gemini/config/hooks.json` | 仅操作顶层键 `"orca-pet-stage"`，挂 `PreInvocation`、`PostToolUse`、`Stop`（不挂 `PreToolUse`），stdout 严格输出 `{}`。 |
| `cursor` | `~/.cursor/hooks.json` | `version: 1`、`failClosed: false`、超时 `2s`；事件：`beforeSubmitPrompt`（输出 `{"continue": true}`）、`postToolUse`、`postToolUseFailure`、`preCompact`、`stop`。 |
| `gemini` | `~/.gemini/settings.json` | `BeforeAgent`、`BeforeTool`、`AfterTool`、`AfterAgent`、`PreCompress`、`Notification`（超时 `5000ms`），输出 `{}`。 |
| `dsh` | `~/.dsh/hooks.json` | `install all` 仅在 `~/.dsh` 存在时写入；需配合 DSH hook 桥接插件（如 `@deepseek-ai/dsh-hooks-codex`）加载。 |
| `opencode` | `~/.config/opencode/plugins/orca-pet-stage.js` | 非阻塞 ESM 转发插件，监听会话/工具/授权事件；卸载时仅删除带 `orca-pet-stage` 标记的脚本。 |

### 手动调用（`scripts/notify-stage.sh`）

```bash
./scripts/notify-stage.sh --bot my-agent --state working --activity coding --tool edit_file --tool-count 3 --host-app orca
./scripts/notify-stage.sh --bot my-agent --state done --big-task --message "构建完成"
./scripts/notify-stage.sh --bot my-agent --bubble "等待确认" --duration 6
./scripts/notify-stage.sh --handoff agent-a agent-b handoff "移交基线检查"
```

所有 Hook 调用均读取 `~/.local/share/orca-pet-stage/auth.token` 走 `127.0.0.1:19882` Bearer 鉴权（不回退无鉴权通道，token 不出现在命令行参数），并对 stdin 做超时与体积限制、对 curl 使用 `--connect-timeout 0.5 --max-time 1.2`，不会拖慢或挂死宿主。

## 多宿主模式与外部事件隔离

| `hostMode` | 行为 |
| --- | --- |
| `"hosts"`（默认） | 跟随前台匹配的桌面端 Agent 主窗（Orca `com.stablyai.orca`、Codex `com.openai.codex`、Claude Desktop `com.anthropic.claudefordesktop`、DeepSeek Harness `com.deepseek.dsh`），切到无关应用时隐藏。 |
| `"orca"` | 仅追踪 Orca。 |
| `"standalone"` | 不依赖 Orca，停靠在当前屏幕 `visibleFrame` 安全区；空闲或隐藏时保持零渲染 CPU 休眠。 |

外部事件（未标 `"source": "orca"`）与 Orca 10 秒 `sync` 隔离，自带 20 分钟防僵尸 TTL；发送 `done` / `failed` / `idle` 可立即退场。

## 本地配置与安全边界

配置文件：`~/.config/orca-pet-stage/config.json`（修改后点侧栏 **刷新** 热生效）。

| 字段 | 默认值 | HTTP `POST /config` | 说明 |
| --- | --- | --- | --- |
| `hostMode` | `"hosts"` | 可写 | `"hosts"` / `"orca"` / `"standalone"` |
| `dockEdge` | `"auto"` | 可写 | `"auto"` / `"bottom-left"` / `"bottom-right"` / `"above-composer"` |
| `bottomSafeInset` | `156.0` | 可写 | `above-composer` / 窄屏距底抬高（`0–320pt`） |
| `spriteScale` | `1.0` | 可写 | 缩放比例（`0.5–2.0`） |
| `bubbleDurationSec` | `7.0` | 可写 | 气泡停留时长（`3–15s`） |
| `appearanceScope` | `"all"` | 可写 | `"all"` / `"engaged"` / `"focused"`（仅作用于 Orca 来源） |
| `edgePeekEnabled` / `edge_peek_enabled` | `true` | 可写 | 贴边探头 |
| `hideInFullscreen` / `hide_in_fullscreen` | `true` | 可写 | 全屏隐藏 |
| `optionPassthroughEnabled` / `option_passthrough_enabled` | `true` | 可写 | `⌥ Option` 悬停穿透 |
| `askingSoundEnabled` / `asking_sound_enabled` | `true` | 可写 | `asking` 提示音 |
| `doneSoundEnabled` / `done_sound_enabled` | `false` | 可写 | 完成提示音（默认关） |
| `interactionEffectsEnabled` / `interaction_effects_enabled` | `true` | 可写 | 协作互动连线与图标 |
| `crosspetBridgeEnabled` / `crosspet_bridge_enabled` | `false` | **403 拒绝** | 可选只读 CrossPet 状态目录桥接 |
| `crosspetStateDir` / `crosspet_state_dir` | `"/tmp/crosspet"` | **403 拒绝** | CrossPet 状态目录（拒绝符号链接） |
| `customHostApps` / `ttsStatusUrl` / `ttsSpeakUrl` / `ttsSpeakCommand` / `petsDirs` / `allowNonLoopbackTts` | — | **403 拒绝** | 仅限本地 `config.json` 或环境变量配置 |

## 常用校验命令

```bash
./scripts/check.sh
bash ./scripts/test-tools.sh
./scripts/smoke.sh
./scripts/uninstall.sh
```

## 许可证与致谢

本项目采用 [MIT 许可证](./LICENSE) 开源，为 [Orca](https://github.com/stablyai/orca) 独立社区项目，与上游 Orca 仓库无隶属关系。

行为态分类、跨工具 Hook 集成思路及程序化提示音波形参数参考了 MIT 开源项目 [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet)。本仓库**不包含**任何 CrossPet 立绘或美术资源。
