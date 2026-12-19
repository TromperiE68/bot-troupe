import {
  atom,
  Badge,
  Button,
  Card,
  EmptyState,
  Heading,
  List,
  ListItem,
  plugin,
  read,
  Row,
  Select,
  Separator,
  set,
  Spinner,
  Stack,
  Switch,
  Text,
  type PanelContext
} from 'orca'
import type { AppearanceScope, DockEdge, StagePanelSnapshot } from './protocol'

const snapshot = atom<StagePanelSnapshot | null>('orcaPetStageSnapshot', null)
const busy = atom<boolean>(false)
const notice = atom<string>('')

let noticeClearTimer: ReturnType<typeof setTimeout> | null = null

function showNotice(text: string, autoClearMs = 4000): void {
  if (noticeClearTimer) {
    clearTimeout(noticeClearTimer)
    noticeClearTimer = null
  }
  set(notice, text)
  if (text && autoClearMs > 0) {
    noticeClearTimer = setTimeout(() => {
      set(notice, '')
      noticeClearTimer = null
    }, autoClearMs)
  }
}

function isZhContext(): boolean {
  const cur = read(snapshot)
  if (cur) return cur.language === 'zh'
  try {
    const loc = Intl.DateTimeFormat().resolvedOptions().locale.toLowerCase()
    return loc.startsWith('zh')
  } catch {
    return false
  }
}

function phaseLabel(
  phase: string,
  zh: boolean
): { text: string; tone: 'neutral' | 'accent' | 'success' | 'warning' | 'danger' } {
  if (phase.startsWith('entering')) return { text: zh ? '进场' : 'Entering', tone: 'accent' }
  if (phase === 'working') return { text: zh ? '忙碌' : 'Working', tone: 'accent' }
  if (phase === 'waiting') return { text: zh ? '等待' : 'Waiting', tone: 'warning' }
  if (phase === 'failed') return { text: zh ? '异常' : 'Error', tone: 'danger' }
  if (phase === 'reviewing') return { text: zh ? '完成' : 'Done', tone: 'success' }
  if (phase === 'leaving') return { text: zh ? '离开' : 'Leaving', tone: 'neutral' }
  if (phase === 'roaming' || phase === 'duty') return { text: zh ? '待机' : 'Standby', tone: 'neutral' }
  return { text: zh ? '待机' : 'Standby', tone: 'neutral' }
}

function animationLabel(animation: string, zh: boolean): string {
  switch (animation) {
    case 'running':
      return zh ? '专注处理中' : 'Working calmly'
    case 'running-left':
    case 'running-right':
      return zh ? '散步移动中' : 'Strolling'
    case 'waiting':
      return zh ? '等你确认' : 'Waiting for you'
    case 'waving':
      return zh ? '向你打招呼' : 'Waving'
    case 'jumping':
      return zh ? '开心中' : 'Hopping'
    case 'failed':
      return zh ? '遇到异常' : 'Needs attention'
    case 'review':
      return zh ? '刚完成任务' : 'Task finished'
    default:
      return zh ? '安静待机中' : 'Resting quietly'
  }
}

function offlineHint(state: StagePanelSnapshot, zh: boolean): string {
  if (state.errorKind === 'auth_failed') {
    return zh ? '本地认证令牌不匹配，请重新运行 install.sh 后点刷新。' : 'Local auth token mismatch. Re-run install.sh and press Refresh.'
  }
  if (state.errorKind === 'port_conflict') {
    return zh ? '本地端口被其他程序占用，请检查 ORCA_PET_STAGE_PORT。' : 'Another service is using the stage port. Check ORCA_PET_STAGE_PORT.'
  }
  return zh ? '请启动本地桌宠服务后点刷新。' : 'Start the local OrcaPetStage service and press Refresh.'
}

async function initialLoad(): Promise<void> {
  set(busy, true)
  try {
    const next = await plugin.request('stage.status')
    set(snapshot, next)
    if (!next.stageOnline) {
      showNotice(offlineHint(next, next.language === 'zh'), 0)
    } else {
      showNotice('')
    }
  } catch {
    showNotice(isZhContext() ? '无法获取桌宠状态' : 'Unable to fetch stage status')
  } finally {
    set(busy, false)
  }
}

async function handleReload(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.reload')
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '刷新失败，请检查桌宠服务' : 'Reload failed')
  } finally {
    set(busy, false)
  }
}

async function handleToggle(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.toggle', { enabled: checked })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '切换显示失败' : 'Failed to toggle pets')
  } finally {
    set(busy, false)
  }
}

async function handleResetPositions(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.resetPositions')
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '重置位置失败' : 'Failed to reset positions')
  } finally {
    set(busy, false)
  }
}

async function handleTrackAllChange(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.setTrackAllWorkspaces', { trackAllWorkspaces: checked })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新工作区跟踪失败' : 'Failed to update workspace tracking')
  } finally {
    set(busy, false)
  }
}

async function handleShowAllChange(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.setShowDiscoveredBots', { showDiscoveredBots: checked })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新常驻模式失败' : 'Failed to update resident mode')
  } finally {
    set(busy, false)
  }
}

async function handleClickVoiceChange(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.setClickVoice', { ttsSpeakEnabled: checked })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新点击发声失败' : 'Failed to update click voice')
  } finally {
    set(busy, false)
  }
}

async function handlePrivacyDemoChange(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.setPrivacyDemoMode', { privacyDemoMode: checked })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新录屏演示模式失败' : 'Failed to update privacy demo mode')
  } finally {
    set(busy, false)
  }
}

async function handleAppearanceScopeChange(val: string): Promise<void> {
  const scope: AppearanceScope = val === 'focused' || val === 'all' ? val : 'engaged'
  set(busy, true)
  try {
    const res = await plugin.request('stage.setAppearanceScope', { appearanceScope: scope })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新出场范围失败' : 'Failed to update appearance scope')
  } finally {
    set(busy, false)
  }
}

async function handleDockEdgeChange(val: string): Promise<void> {
  const edge: DockEdge =
    val === 'bottom-left' || val === 'bottom-right' || val === 'above-composer' ? val : 'auto'
  set(busy, true)
  try {
    const res = await plugin.request('stage.setDockEdge', { dockEdge: edge })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新停靠位置失败' : 'Failed to update dock position')
  } finally {
    set(busy, false)
  }
}

async function handleBotPetChange(botId: string, val: string): Promise<void> {
  const petId: string | null = val === '__auto__' ? null : val
  set(busy, true)
  try {
    const res = await plugin.request('stage.setBotPet', { botId, petId })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '更新角色外观失败' : 'Failed to update pet skin')
  } finally {
    set(busy, false)
  }
}

async function handleUnhideBot(botId: string): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.unhideBot', { botId })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '恢复显示失败' : 'Failed to restore pet')
  } finally {
    set(busy, false)
  }
}

async function handleShowAllHidden(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.showAllHidden')
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '恢复隐藏角色失败' : 'Failed to restore hidden pets')
  } finally {
    set(busy, false)
  }
}

async function handleUnpinBot(botId: string): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.unpinBot', { botId })
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '取消固定失败' : 'Failed to unpin pet')
  } finally {
    set(busy, false)
  }
}

async function handleDemo(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.demo')
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '触发演示失败' : 'Failed to start demo')
  } finally {
    set(busy, false)
  }
}

async function handleClearBubbles(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.clear')
    set(snapshot, res.snapshot)
    showNotice(res.message)
  } catch {
    showNotice(isZhContext() ? '清空气泡失败' : 'Failed to clear bubbles')
  } finally {
    set(busy, false)
  }
}

export function setup(ctx: PanelContext): void {
  ctx.subscriptions.push(
    plugin.on('state.changed', (next) => {
      const prev = read(snapshot)
      set(snapshot, next)
      if (prev && !prev.stageOnline && next.stageOnline) {
        showNotice('')
      }
    }),
    {
      dispose() {
        if (noticeClearTimer) {
          clearTimeout(noticeClearTimer)
          noticeClearTimer = null
        }
      }
    }
  )
  void initialLoad()
}

export default function PetStagePanel() {
  const state = read(snapshot)
  const isBusy = read(busy)
  const message = read(notice)

  if (!state) {
    const zh = isZhContext()
    return (
      <Stack gap="md">
        <Row gap="xs" align="center">
          <Spinner label={zh ? '正在连接桌宠服务' : 'Connecting to OrcaPetStage'} />
          <Text muted size="sm">{zh ? '连接中…' : 'Connecting…'}</Text>
        </Row>
      </Stack>
    )
  }

  const zh = state.language === 'zh'
  const controlsDisabled = isBusy || !state.stageOnline || !state.enabled
  const scopeOptions = [
    { value: 'engaged', label: zh ? '仅最近互动' : 'Recent & Focused' },
    { value: 'focused', label: zh ? '仅当前窗口' : 'Focused Only' },
    { value: 'all', label: zh ? '全部后台' : 'All Activity' }
  ]
  const dockOptions = [
    { value: 'auto', label: zh ? '自动贴边' : 'Auto Edge' },
    { value: 'bottom-left', label: zh ? '左下角' : 'Bottom Left' },
    { value: 'bottom-right', label: zh ? '右下角' : 'Bottom Right' },
    { value: 'above-composer', label: zh ? '输入框上方' : 'Above Composer' }
  ]
  const petOptions = [
    { value: '__auto__', label: zh ? '自动匹配' : 'Auto' },
    ...state.discoveredPets.map((pet) => ({
      value: pet.id,
      label: pet.displayName
    })),
    { value: '__procedural__', label: zh ? '内置像素' : 'Built-in Pixel' }
  ]

  const visibleActiveBots = state.privacyDemoMode
    ? state.activeBots.filter((b) => b.simulated || b.bot === state.focusedBot)
    : state.activeBots

  return (
    <Stack gap="md">
      <Card title={zh ? '像素桌宠' : 'Orca Pet Stage'}>
        <Stack gap="sm">
          <Row gap="xs" align="center" wrap>
            <Badge tone={state.stageOnline ? 'success' : 'danger'}>
              {state.stageOnline ? (zh ? '已连接' : 'Online') : (zh ? '未连接' : 'Offline')}
            </Badge>
            <Badge tone={state.enabled ? 'accent' : 'neutral'}>
              {state.enabled
                ? (state.visible ? (zh ? '显示中' : 'Visible') : (zh ? '待机' : 'Standby'))
                : (zh ? '已关闭' : 'Off')}
            </Badge>
            <Badge tone={state.discoveredPetsCount > 0 ? 'success' : 'neutral'}>
              {state.discoveredPetsCount > 0
                ? `${state.discoveredPetsCount} .codex-pet`
                : (zh ? '内置像素' : 'Built-in Pixel')}
            </Badge>
            {state.hiddenBots.length > 0 ? (
              <Badge tone="warning">
                {zh ? `已隐藏 ${state.hiddenBots.length}` : `${state.hiddenBots.length} hidden`}
              </Badge>
            ) : null}
            {state.ttsConfigured ? (
              <Badge tone={state.ttsOnline ? 'success' : 'warning'}>
                {state.ttsOnline ? (zh ? '语音在线' : 'TTS Online') : (zh ? '语音离线' : 'TTS Offline')}
              </Badge>
            ) : null}
            {state.privacyDemoMode ? (
              <Badge tone="accent">
                {zh ? '录屏隐私中' : 'Privacy Demo'}
              </Badge>
            ) : null}
          </Row>

          <Switch
            label={zh ? '显示桌宠' : 'Show pets'}
            checked={state.enabled}
            disabled={isBusy || !state.stageOnline}
            onChange={handleToggle}
          />

          {state.stageOnline && !state.enabled ? (
            <Text muted size="xs">
              {zh ? '桌宠已关闭，开启上方开关即可恢复显示。' : 'Pets are off — turn on Show pets above to resume.'}
            </Text>
          ) : null}

          <Select
            label={zh ? '停靠位置' : 'Dock position'}
            value={state.dockEdge}
            options={dockOptions}
            disabled={controlsDisabled}
            onChange={(val) => {
              void handleDockEdgeChange(val)
            }}
          />

          <Select
            label={zh ? '出场范围' : 'Appearance scope'}
            value={state.appearanceScope}
            options={scopeOptions}
            disabled={controlsDisabled || state.showDiscoveredBots}
            onChange={(val) => {
              void handleAppearanceScopeChange(val)
            }}
          />
          {state.showDiscoveredBots ? (
            <Text muted size="xs">
              {zh ? '已开启全员常驻，出场范围暂不生效。' : 'Disabled while Keep all on stage is enabled.'}
            </Text>
          ) : null}

          <Switch
            label={zh ? '全员常驻' : 'Keep all on stage'}
            checked={state.showDiscoveredBots}
            disabled={controlsDisabled}
            onChange={handleShowAllChange}
          />

          <Switch
            label={zh ? '点击发声' : 'Click voice'}
            checked={state.ttsSpeakEnabled}
            disabled={controlsDisabled}
            onChange={handleClickVoiceChange}
          />

          <Switch
            label={zh ? '录屏演示模式' : 'Privacy demo mode'}
            checked={state.privacyDemoMode}
            disabled={controlsDisabled}
            onChange={handlePrivacyDemoChange}
          />

          <Switch
            label={zh ? '同时跟踪代码工作区' : 'Track code workspaces'}
            checked={state.trackAllWorkspaces}
            disabled={controlsDisabled}
            onChange={handleTrackAllChange}
          />

          <Row gap="xs" wrap>
            <Button
              variant="solid"
              tone="accent"
              icon="play"
              disabled={controlsDisabled}
              onPress={handleDemo}
            >
              {zh ? '演示' : 'Demo'}
            </Button>
            <Button
              variant="outline"
              tone="neutral"
              icon="stop"
              disabled={controlsDisabled}
              onPress={handleClearBubbles}
            >
              {zh ? '清空气泡' : 'Clear Bubbles'}
            </Button>
            <Button
              variant="outline"
              tone="neutral"
              icon="refresh"
              disabled={controlsDisabled}
              onPress={handleResetPositions}
            >
              {zh ? '重置位置' : 'Reset Positions'}
            </Button>
            <Button
              variant="ghost"
              icon="refresh"
              disabled={isBusy}
              onPress={handleReload}
            >
              {zh ? '刷新' : 'Refresh'}
            </Button>
          </Row>

          {state.hiddenBots.length > 0 && state.stageOnline ? (
            <Row gap="xs" align="center">
              <Button
                variant="ghost"
                disabled={isBusy}
                onPress={handleShowAllHidden}
              >
                {zh ? `恢复全部隐藏 (${state.hiddenBots.length})` : `Show all hidden (${state.hiddenBots.length})`}
              </Button>
            </Row>
          ) : null}

          {message ? (
            <Text muted size="xs">{message}</Text>
          ) : null}

          <Text muted size="xs">
            {zh ? '轻点互动 · 拖动安家 · 右键菜单' : 'Click to interact · Drag to pin · Right-click menu'}
          </Text>
        </Stack>
      </Card>

      <Separator />

      <Stack gap="xs">
        <Heading level={3}>
          {zh ? `场上角色 (${visibleActiveBots.length})` : `Active Pets (${visibleActiveBots.length})`}
        </Heading>
        {!state.stageOnline ? (
          <EmptyState
            icon="warning"
            title={zh ? '未连接到本地桌宠' : 'Cannot reach OrcaPetStage'}
            description={offlineHint(state, zh)}
          />
        ) : visibleActiveBots.length === 0 ? (
          <Stack gap="xs">
            <EmptyState
              icon="bot"
              title={zh ? '当前空闲' : 'Stage is clear'}
              description={zh ? '有角色开始工作或发言时会自动跑出来。' : 'Active pets appear automatically when working or speaking.'}
            />
            {state.enabled ? (
              <Row gap="xs">
                <Button
                  variant="solid"
                  tone="accent"
                  icon="play"
                  disabled={isBusy}
                  onPress={handleDemo}
                >
                  {zh ? '立刻体验演示' : 'Try Demo Now'}
                </Button>
              </Row>
            ) : null}
          </Stack>
        ) : (
          <List label={zh ? '场上角色' : 'Active pets'}>
            {visibleActiveBots.map((entry) => {
              const tag = phaseLabel(entry.phase, zh)
              const desc = state.privacyDemoMode && !entry.simulated
                ? (zh ? '录屏隐私保护中' : 'Hidden in privacy demo mode')
                : entry.bubbleText
                  ? `${entry.bubbleFromTTS ? (zh ? '[语音] ' : '[Voice] ') : ''}${entry.bubbleText}`
                  : animationLabel(entry.animation, zh)
              return (
                <ListItem
                  key={entry.bot}
                  icon="bot"
                  title={entry.displayName}
                  description={desc}
                  current={state.focusedBot === entry.bot}
                >
                  <Row gap="xs" align="center">
                    <Badge tone={tag.tone}>{tag.text}</Badge>
                    {entry.anchored ? (
                      <Button
                        variant="ghost"
                        disabled={isBusy}
                        onPress={() => {
                          void handleUnpinBot(entry.bot)
                        }}
                      >
                        {zh ? '取消固定' : 'Unpin'}
                      </Button>
                    ) : null}
                  </Row>
                </ListItem>
              )
            })}
          </List>
        )}
      </Stack>

      {state.stageOnline && state.discoveredBots.length > 0 && !state.privacyDemoMode ? (
        <>
          <Separator />
          <Stack gap="xs">
            <Heading level={3}>
              {zh ? `角色外观 (${state.discoveredBots.length})` : `Pet Skins (${state.discoveredBots.length})`}
            </Heading>
            <Stack gap="sm">
              {state.discoveredBots.map((bot) => (
                <Stack key={bot.id} gap="xs">
                  <Select
                    label={bot.hidden ? `${bot.displayName} (${zh ? '已隐藏' : 'Hidden'})` : bot.displayName}
                    value={bot.explicitPetId ?? '__auto__'}
                    options={petOptions}
                    disabled={isBusy}
                    onChange={(val) => {
                      void handleBotPetChange(bot.id, val)
                    }}
                  />
                  {bot.hidden ? (
                    <Row gap="xs">
                      <Button
                        variant="outline"
                        disabled={isBusy}
                        onPress={() => {
                          void handleUnhideBot(bot.id)
                        }}
                      >
                        {zh ? `显示 ${bot.displayName}` : `Show ${bot.displayName}`}
                      </Button>
                    </Row>
                  ) : null}
                </Stack>
              ))}
            </Stack>
          </Stack>
        </>
      ) : null}
    </Stack>
  )
}
