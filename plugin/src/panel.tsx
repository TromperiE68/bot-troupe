import {
  atom,
  Button,
  Heading,
  IconButton,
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
import type {
  AppearanceScope,
  DockEdge,
  HostMode,
  StageActionResult,
  StageConfigPatch,
  StagePanelSnapshot
} from './protocol'

const snapshot = atom<StagePanelSnapshot | null>('orcaPetStageSnapshot', null)
const busy = atom<boolean>(false)
const errorNotice = atom<string>('')
const showAdvanced = atom<boolean>(false)

let errorClearTimer: ReturnType<typeof setTimeout> | null = null

function clearError(): void {
  if (errorClearTimer) {
    clearTimeout(errorClearTimer)
    errorClearTimer = null
  }
  set(errorNotice, '')
}

function showError(text: string): void {
  if (errorClearTimer) {
    clearTimeout(errorClearTimer)
    errorClearTimer = null
  }
  set(errorNotice, text)
  if (text) {
    errorClearTimer = setTimeout(() => {
      set(errorNotice, '')
      errorClearTimer = null
    }, 4500)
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

function offlineHint(state: StagePanelSnapshot, zh: boolean): string {
  if (state.errorKind === 'auth_failed') {
    return zh ? '认证失效，请重装后刷新。' : 'Auth mismatch. Reinstall and refresh.'
  }
  if (state.errorKind === 'port_conflict') {
    return zh ? '端口被占用，请检查端口配置。' : 'Port in use. Check port configuration.'
  }
  return zh ? '请启动 OrcaPetStage 后点刷新。' : 'Start OrcaPetStage and refresh.'
}

async function runAction(
  action: () => Promise<StageActionResult>,
  fallbackErrorZh: string,
  fallbackErrorEn: string
): Promise<void> {
  set(busy, true)
  try {
    const res = await action()
    set(snapshot, res.snapshot)
    if (res.ok) {
      clearError()
    } else {
      showError(res.message || (res.snapshot.language === 'zh' ? fallbackErrorZh : fallbackErrorEn))
    }
  } catch {
    showError(isZhContext() ? fallbackErrorZh : fallbackErrorEn)
  } finally {
    set(busy, false)
  }
}

async function initialLoad(): Promise<void> {
  set(busy, true)
  try {
    const next = await plugin.request('stage.status')
    set(snapshot, next)
    clearError()
  } catch {
    showError(isZhContext() ? '无法连接服务' : 'Unable to reach service')
  } finally {
    set(busy, false)
  }
}

async function handleReload(): Promise<void> {
  await runAction(() => plugin.request('stage.reload'), '刷新失败', 'Refresh failed')
}

async function handleToggle(checked: boolean): Promise<void> {
  await runAction(() => plugin.request('stage.toggle', { enabled: checked }), '切换失败', 'Toggle failed')
}

async function handleDemo(): Promise<void> {
  await runAction(() => plugin.request('stage.demo'), '演示失败', 'Demo failed')
}

async function handleResetPositions(): Promise<void> {
  await runAction(() => plugin.request('stage.resetPositions'), '重置失败', 'Reset failed')
}

async function handleHostModeChange(val: string): Promise<void> {
  const mode: HostMode = val === 'orca' || val === 'standalone' ? val : 'hosts'
  await runAction(
    () => plugin.request('stage.setHostMode', { hostMode: mode }),
    '更新宿主失败',
    'Failed to update host mode'
  )
}

async function handleDockEdgeChange(val: string): Promise<void> {
  const edge: DockEdge =
    val === 'bottom-left' || val === 'bottom-right' || val === 'above-composer' ? val : 'auto'
  await runAction(() => plugin.request('stage.setDockEdge', { dockEdge: edge }), '更新停靠失败', 'Failed to update dock')
}

async function handleAppearanceScopeChange(val: string): Promise<void> {
  const scope: AppearanceScope = val === 'engaged' || val === 'focused' ? val : 'all'
  await runAction(
    () => plugin.request('stage.setAppearanceScope', { appearanceScope: scope }),
    '更新触发失败',
    'Failed to update trigger'
  )
}

async function handleClickVoiceChange(checked: boolean): Promise<void> {
  await runAction(
    () => plugin.request('stage.setClickVoice', { ttsSpeakEnabled: checked }),
    '更新失败',
    'Update failed'
  )
}

async function handleShowAllChange(checked: boolean): Promise<void> {
  await runAction(
    () => plugin.request('stage.setShowDiscoveredBots', { showDiscoveredBots: checked }),
    '更新失败',
    'Update failed'
  )
}

async function handleTrackAllChange(checked: boolean): Promise<void> {
  await runAction(
    () => plugin.request('stage.setTrackAllWorkspaces', { trackAllWorkspaces: checked }),
    '更新失败',
    'Update failed'
  )
}

async function handleConfigPatch(patch: StageConfigPatch): Promise<void> {
  await runAction(() => plugin.request('stage.setConfig', patch), '更新失败', 'Update failed')
}

async function handleBotPetChange(botId: string, val: string): Promise<void> {
  const petId: string | null = val === '__auto__' ? null : val
  await runAction(
    () => plugin.request('stage.setBotPet', { botId, petId }),
    '更新外观失败',
    'Failed to update skin'
  )
}

async function handleUnhideBot(botId: string): Promise<void> {
  await runAction(() => plugin.request('stage.unhideBot', { botId }), '显示失败', 'Failed to show')
}

async function handleUnpinBot(botId: string): Promise<void> {
  await runAction(() => plugin.request('stage.unpinBot', { botId }), '归位失败', 'Failed to unpin')
}

export function setup(ctx: PanelContext): void {
  ctx.subscriptions.push(
    plugin.on('state.changed', (next) => {
      const prev = read(snapshot)
      set(snapshot, next)
      if (prev && !prev.stageOnline && next.stageOnline) {
        clearError()
      }
    }),
    {
      dispose() {
        if (errorClearTimer) {
          clearTimeout(errorClearTimer)
          errorClearTimer = null
        }
      }
    }
  )
  void initialLoad()
}

export default function PetStagePanel() {
  const state = read(snapshot)
  const isBusy = read(busy)
  const err = read(errorNotice)
  const advancedOpen = read(showAdvanced)

  if (!state) {
    const zh = isZhContext()
    return (
      <Stack gap="sm">
        <Row gap="xs" align="center">
          <Spinner label={zh ? '连接中' : 'Connecting'} />
          <Text muted size="sm">{zh ? '连接中…' : 'Connecting…'}</Text>
        </Row>
      </Stack>
    )
  }

  const zh = state.language === 'zh'
  const controlsDisabled = isBusy || !state.stageOnline || !state.enabled
  const hasAnchoredOrHidden =
    state.hiddenBots.length > 0 ||
    state.discoveredBots.some((b) => b.anchored) ||
    state.activeBots.some((b) => b.anchored)

  const hostModeOptions = [
    { value: 'hosts', label: zh ? '主流桌面端' : 'Desktop Agents' },
    { value: 'orca', label: zh ? '仅 Orca' : 'Orca Only' },
    { value: 'standalone', label: zh ? '独立停靠' : 'Standalone' }
  ]

  const dockOptions = [
    { value: 'auto', label: zh ? '自动' : 'Auto' },
    { value: 'bottom-left', label: zh ? '左下' : 'Bottom Left' },
    { value: 'bottom-right', label: zh ? '右下' : 'Bottom Right' },
    { value: 'above-composer', label: zh ? '输入框上方' : 'Above Input' }
  ]

  const scopeOptions = [
    { value: 'all', label: zh ? '全部工作' : 'All Activity' },
    { value: 'engaged', label: zh ? '近期互动' : 'Recent' },
    { value: 'focused', label: zh ? '仅当前窗口' : 'Focused Only' }
  ]

  const petOptions = [
    { value: '__auto__', label: zh ? '自动' : 'Auto' },
    ...state.discoveredPets.map((pet) => ({
      value: pet.id,
      label: pet.displayName
    })),
    { value: '__procedural__', label: zh ? '内置像素' : 'Built-in Pixel' }
  ]

  return (
    <Stack gap="md">
      <Stack gap="xs">
        <Row justify="between" align="center" gap="sm">
          <Row align="center" gap="sm">
            <Text
              size="xs"
              tone={state.stageOnline ? 'success' : undefined}
              muted={!state.stageOnline}
            >
              {state.stageOnline ? (zh ? '● 运行中' : '● Running') : (zh ? '○ 未运行' : '○ Offline')}
            </Text>
            <Switch
              label={zh ? '启用' : 'Enabled'}
              checked={state.enabled}
              disabled={isBusy || !state.stageOnline}
              onChange={handleToggle}
            />
          </Row>
          <Row align="center" gap="xs">
            <Button
              variant="outline"
              size="sm"
              disabled={controlsDisabled}
              onPress={handleDemo}
            >
              {zh ? '演示' : 'Demo'}
            </Button>
            <IconButton
              icon="refresh"
              label={zh ? '刷新' : 'Refresh'}
              variant="ghost"
              size="sm"
              disabled={isBusy}
              onPress={handleReload}
            />
          </Row>
        </Row>

        {!state.stageOnline ? (
          <Text muted size="xs">{offlineHint(state, zh)}</Text>
        ) : null}

        {err ? (
          <Text tone="danger" size="xs">{err}</Text>
        ) : null}
      </Stack>

      <Separator />

      <Stack gap="sm">
        <Select
          label={zh ? '宿主模式' : 'Host Mode'}
          value={state.hostMode}
          options={hostModeOptions}
          disabled={controlsDisabled}
          onChange={(val) => {
            void handleHostModeChange(val)
          }}
        />

        <Select
          label={zh ? '停靠' : 'Dock'}
          value={state.dockEdge}
          options={dockOptions}
          disabled={controlsDisabled}
          onChange={(val) => {
            void handleDockEdgeChange(val)
          }}
        />

        <Select
          label={zh ? '触发' : 'Trigger'}
          value={state.appearanceScope}
          options={scopeOptions}
          disabled={controlsDisabled || state.showDiscoveredBots}
          onChange={(val) => {
            void handleAppearanceScopeChange(val)
          }}
        />

        <Switch
          label={zh ? '点击发声' : 'Click Voice'}
          checked={state.ttsSpeakEnabled}
          disabled={controlsDisabled}
          onChange={handleClickVoiceChange}
        />

        <Switch
          label={zh ? '全员常驻' : 'Keep All'}
          checked={state.showDiscoveredBots}
          disabled={controlsDisabled}
          onChange={handleShowAllChange}
        />

        {advancedOpen ? (
          <Stack gap="sm">
            <Switch
              label={zh ? '提示音' : 'Sound'}
              checked={state.askingSoundEnabled}
              disabled={controlsDisabled}
              onChange={(checked) => {
                void handleConfigPatch({ askingSoundEnabled: checked })
              }}
            />
            <Switch
              label={zh ? '贴边探头' : 'Edge Peek'}
              checked={state.edgePeekEnabled}
              disabled={controlsDisabled}
              onChange={(checked) => {
                void handleConfigPatch({ edgePeekEnabled: checked })
              }}
            />
            <Switch
              label={zh ? '协作互动' : 'Collab'}
              checked={state.interactionEffectsEnabled}
              disabled={controlsDisabled}
              onChange={(checked) => {
                void handleConfigPatch({ interactionEffectsEnabled: checked })
              }}
            />
            <Switch
              label={zh ? '全屏隐藏' : 'Fullscreen Hide'}
              checked={state.hideInFullscreen}
              disabled={controlsDisabled}
              onChange={(checked) => {
                void handleConfigPatch({ hideInFullscreen: checked })
              }}
            />
            <Switch
              label={zh ? 'Option 穿透' : 'Option Click-Through'}
              checked={state.optionPassthroughEnabled}
              disabled={controlsDisabled}
              onChange={(checked) => {
                void handleConfigPatch({ optionPassthroughEnabled: checked })
              }}
            />
            <Switch
              label={zh ? '代码工作区' : 'Code Workspaces'}
              checked={state.trackAllWorkspaces}
              disabled={controlsDisabled}
              onChange={handleTrackAllChange}
            />
          </Stack>
        ) : null}

        <Row justify="between" align="center" gap="sm">
          <Button
            variant="ghost"
            size="sm"
            disabled={controlsDisabled || !hasAnchoredOrHidden}
            onPress={handleResetPositions}
          >
            {zh ? '重置位置' : 'Reset Positions'}
          </Button>
          <Button
            variant="ghost"
            size="sm"
            icon={advancedOpen ? 'collapse' : 'expand'}
            disabled={controlsDisabled}
            onPress={() => {
              set(showAdvanced, !advancedOpen)
            }}
          >
            {zh ? '高级' : 'Advanced'}
          </Button>
        </Row>
      </Stack>

      {state.stageOnline && state.discoveredBots.length > 0 ? (
        <>
          <Separator />
          <Stack gap="sm">
            <Heading level={3}>{zh ? '角色外观' : 'Skins'}</Heading>
            <Stack gap="xs">
              {state.discoveredBots.map((bot) => (
                <Row key={bot.id} justify="between" align="center" gap="xs">
                  <Text size="sm" truncate>{bot.displayName}</Text>
                  <Row align="center" gap="xs">
                    <Select
                      label={bot.displayName}
                      labelHidden
                      value={bot.explicitPetId ?? '__auto__'}
                      options={petOptions}
                      disabled={isBusy}
                      onChange={(val) => {
                        void handleBotPetChange(bot.id, val)
                      }}
                    />
                    {bot.hidden ? (
                      <Button
                        variant="ghost"
                        size="sm"
                        disabled={isBusy}
                        onPress={() => {
                          void handleUnhideBot(bot.id)
                        }}
                      >
                        {zh ? '显示' : 'Show'}
                      </Button>
                    ) : null}
                    {bot.anchored ? (
                      <Button
                        variant="ghost"
                        size="sm"
                        disabled={isBusy}
                        onPress={() => {
                          void handleUnpinBot(bot.id)
                        }}
                      >
                        {zh ? '归位' : 'Unpin'}
                      </Button>
                    ) : null}
                  </Row>
                </Row>
              ))}
            </Stack>
          </Stack>
        </>
      ) : null}
    </Stack>
  )
}
