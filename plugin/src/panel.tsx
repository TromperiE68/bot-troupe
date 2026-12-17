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
import type { AppearanceScope, StagePanelSnapshot } from './protocol'

const snapshot = atom<StagePanelSnapshot | null>('orcaPetStageSnapshot', null)
const busy = atom<boolean>(false)
const notice = atom<string>('')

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
  if (phase === 'roaming' || phase === 'duty') return { text: zh ? '待机' : 'Idle', tone: 'neutral' }
  return { text: phase, tone: 'neutral' }
}

async function refresh(): Promise<void> {
  set(busy, true)
  try {
    const next = await plugin.request('stage.status')
    set(snapshot, next)
    const zh = next.language === 'zh'
    set(notice, next.stageOnline ? '' : (zh ? '本地桌宠服务未运行 (127.0.0.1:19882)' : 'OrcaPetStage daemon (127.0.0.1:19882) is offline'))
  } catch {
    set(notice, 'Failed to fetch stage status')
  } finally {
    set(busy, false)
  }
}

async function handleToggle(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.toggle', { enabled: checked })
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to toggle pets')
  } finally {
    set(busy, false)
  }
}

async function handleResetPositions(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.resetPositions')
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to reset positions')
  } finally {
    set(busy, false)
  }
}

async function handleTrackAllChange(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.setTrackAllWorkspaces', { trackAllWorkspaces: checked })
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to update workspace tracking')
  } finally {
    set(busy, false)
  }
}

async function handleShowAllChange(checked: boolean): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.setShowDiscoveredBots', { showDiscoveredBots: checked })
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to update display mode')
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
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to update appearance scope')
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
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to update pet')
  } finally {
    set(busy, false)
  }
}

async function handleDemo(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.demo')
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to trigger demo')
  } finally {
    set(busy, false)
  }
}

async function handleClear(): Promise<void> {
  set(busy, true)
  try {
    const res = await plugin.request('stage.clear')
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to clear stage')
  } finally {
    set(busy, false)
  }
}

export function setup(ctx: PanelContext): void {
  ctx.subscriptions.push(
    plugin.on('state.changed', (next) => {
      set(snapshot, next)
    })
  )
  void refresh()
}

export default function PetStagePanel() {
  const state = read(snapshot)
  const isBusy = read(busy)
  const message = read(notice)

  if (!state) {
    return (
      <Stack gap="md">
        <Row gap="xs" align="center">
          <Spinner label="Connecting to OrcaPetStage" />
          <Text muted size="sm">Connecting…</Text>
        </Row>
      </Stack>
    )
  }

  const zh = state.language === 'zh'
  const scopeOptions = [
    { value: 'engaged', label: zh ? '仅最近互动' : 'Recent & Focused' },
    { value: 'focused', label: zh ? '仅当前窗口' : 'Focused Only' },
    { value: 'all', label: zh ? '全部后台' : 'All Activity' }
  ]
  const petOptions = [
    { value: '__auto__', label: zh ? '自动匹配' : 'Auto' },
    ...state.discoveredPets.map((pet) => ({
      value: pet.id,
      label: pet.displayName
    })),
    { value: '__procedural__', label: zh ? '内置像素' : 'Built-in Pixel' }
  ]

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
                : (zh ? '已关闭' : 'Hidden')}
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
          </Row>

          <Switch
            label={zh ? '显示桌宠' : 'Show pets'}
            checked={state.enabled}
            disabled={isBusy || !state.stageOnline}
            onChange={handleToggle}
          />

          <Select
            label={zh ? '出场范围' : 'Appearance scope'}
            value={state.appearanceScope}
            options={scopeOptions}
            disabled={isBusy || !state.stageOnline}
            onChange={(val) => {
              void handleAppearanceScopeChange(val)
            }}
          />

          <Switch
            label={zh ? '全员常驻' : 'Keep all on stage'}
            checked={state.showDiscoveredBots}
            disabled={isBusy || !state.stageOnline}
            onChange={handleShowAllChange}
          />

          <Switch
            label={zh ? '同时跟踪代码工作区' : 'Track code workspaces'}
            checked={state.trackAllWorkspaces}
            disabled={isBusy || !state.stageOnline}
            onChange={handleTrackAllChange}
          />

          <Row gap="xs" wrap>
            <Button
              variant="solid"
              tone="accent"
              icon="refresh"
              disabled={isBusy || !state.stageOnline}
              onPress={handleResetPositions}
            >
              {zh ? '重置位置' : 'Reset Positions'}
            </Button>
            <Button
              variant="outline"
              tone="neutral"
              icon="play"
              disabled={isBusy || !state.stageOnline}
              onPress={handleDemo}
            >
              {zh ? '演示' : 'Demo'}
            </Button>
            <Button
              variant="outline"
              tone="neutral"
              icon="stop"
              disabled={isBusy || !state.stageOnline}
              onPress={handleClear}
            >
              {zh ? '清空' : 'Clear'}
            </Button>
            <Button
              variant="ghost"
              icon="refresh"
              disabled={isBusy}
              onPress={refresh}
            >
              {zh ? '刷新' : 'Refresh'}
            </Button>
          </Row>

          {message ? (
            <Text muted size="xs">{message}</Text>
          ) : null}
        </Stack>
      </Card>

      <Separator />

      <Stack gap="xs">
        <Heading level={3}>{zh ? `场上角色 (${state.activeCount})` : `Active Pets (${state.activeCount})`}</Heading>
        {!state.stageOnline ? (
          <EmptyState
            icon="warning"
            title={zh ? '未连接到本地桌宠' : 'Cannot reach OrcaPetStage'}
            description={zh ? '请启动本地桌宠服务 (127.0.0.1:19882) 后点刷新。' : 'Start OrcaPetStage (127.0.0.1:19882) and press Refresh.'}
          />
        ) : state.activeBots.length === 0 ? (
          <EmptyState
            icon="bot"
            title={zh ? '当前空闲' : 'Stage is clear'}
            description={zh ? '有角色开始工作或发言时会自动跑出来。' : 'Active pets appear automatically when working or speaking.'}
          />
        ) : (
          <List label={zh ? '场上角色' : 'Active pets'}>
            {state.activeBots.map((entry) => {
              const tag = phaseLabel(entry.phase, zh)
              const desc = entry.bubbleText
                ? `${entry.bubbleFromTTS ? (zh ? '[语音] ' : '[Voice] ') : ''}${entry.bubbleText}`
                : `${entry.animation}`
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
                    {entry.anchored ? <Badge tone="neutral">{zh ? '已定位' : 'Pinned'}</Badge> : null}
                  </Row>
                </ListItem>
              )
            })}
          </List>
        )}
      </Stack>

      {state.stageOnline && state.discoveredBots.length > 0 ? (
        <>
          <Separator />
          <Stack gap="xs">
            <Heading level={3}>{zh ? `角色外观 (${state.discoveredBots.length})` : `Pet Skins (${state.discoveredBots.length})`}</Heading>
            <Stack gap="sm">
              {state.discoveredBots.map((bot) => (
                <Select
                  key={bot.id}
                  label={bot.hidden ? `${bot.displayName} (${zh ? '已隐藏' : 'Hidden'})` : `${bot.displayName} (${bot.id})`}
                  value={bot.explicitPetId ?? '__auto__'}
                  options={petOptions}
                  disabled={isBusy}
                  onChange={(val) => {
                    void handleBotPetChange(bot.id, val)
                  }}
                />
              ))}
            </Stack>
          </Stack>
        </>
      ) : null}
    </Stack>
  )
}
