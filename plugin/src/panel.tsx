import {
  atom,
  Badge,
  Button,
  Card,
  plugin,
  read,
  Row,
  Separator,
  set,
  Spinner,
  Stack,
  Switch,
  Text,
  type PanelContext,
  type Tone
} from 'orca'
import type { StageActionResult, StagePanelSnapshot } from './protocol'

const snapshot = atom<StagePanelSnapshot | null>('orcaPetStageSnapshotV2', null)
const busy = atom<boolean>(false)
const actionError = atom<string>('')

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

function diagnosticHint(state: StagePanelSnapshot, zh: boolean): string | null {
  if (state.stageOnline) return null
  if (state.errorKind === 'auth_failed') {
    return zh
      ? '本地鉴权失败，请重启 AI Pet Stage 或检查本地令牌文件。'
      : 'Auth token rejected. Restart AI Pet Stage or check the local token file.'
  }
  if (state.errorKind === 'port_conflict') {
    return zh
      ? '本地端口被其他程序占用或响应异常。'
      : 'Local port is occupied by another service or returned an unexpected response.'
  }
  if (state.errorKind === 'incompatible') {
    return zh
      ? '协议版本不匹配，请更新 AI Pet Stage。'
      : 'Protocol version mismatch. Update AI Pet Stage.'
  }
  return zh ? 'AI Pet Stage 未运行。' : 'AI Pet Stage is not running.'
}

function statusDisplay(state: StagePanelSnapshot, zh: boolean): { label: string; tone: Tone } {
  if (!state.stageOnline) {
    if (state.errorKind === 'auth_failed') {
      return { label: zh ? '鉴权失败' : 'Auth Failed', tone: 'danger' }
    }
    if (state.errorKind === 'port_conflict') {
      return { label: zh ? '端口冲突' : 'Port Conflict', tone: 'warning' }
    }
    if (state.errorKind === 'incompatible') {
      return { label: zh ? '版本不匹配' : 'Incompatible', tone: 'warning' }
    }
    return { label: zh ? '未运行' : 'Offline', tone: 'warning' }
  }
  if (state.runtimeState === 'paused') {
    return { label: zh ? '已暂停' : 'Paused', tone: 'warning' }
  }
  if (state.runtimeState === 'disabled') {
    return { label: zh ? '未启用' : 'Disabled', tone: 'neutral' }
  }
  return { label: zh ? '运行中' : 'Running', tone: state.hasAnyAsking ? 'warning' : 'success' }
}

function countsSummary(state: StagePanelSnapshot, zh: boolean): string {
  if (zh) {
    return `已连接 ${state.connectedHarnessCount} · 活跃会话 ${state.totalActiveSessions}`
  }
  const sessionWord = state.totalActiveSessions === 1 ? 'active session' : 'active sessions'
  return `${state.connectedHarnessCount} connected · ${state.totalActiveSessions} ${sessionWord}`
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
      set(actionError, '')
    } else {
      set(actionError, res.message || (res.snapshot.language === 'zh' ? fallbackErrorZh : fallbackErrorEn))
    }
  } catch {
    set(actionError, isZhContext() ? fallbackErrorZh : fallbackErrorEn)
  } finally {
    set(busy, false)
  }
}

async function initialLoad(): Promise<void> {
  set(busy, true)
  try {
    const next = await plugin.request('stage.status')
    set(snapshot, next)
    if (next.stageOnline && next.errorKind === null) {
      set(actionError, '')
    }
  } catch {
    set(actionError, isZhContext() ? '无法连接本地桥接服务。' : 'Unable to reach the local bridge.')
  } finally {
    set(busy, false)
  }
}

async function handleOpenSettings(): Promise<void> {
  await runAction(
    () => plugin.request('stage.openSettings'),
    '打开宠物设置失败。',
    'Failed to open pet settings.'
  )
}

async function handleSetOrcaPresentation(orcaSplitNamedBots: boolean): Promise<void> {
  await runAction(
    () => plugin.request('stage.setOrcaPresentation', { orcaSplitNamedBots }),
    '更新 Orca Bot 显示方式失败。',
    'Failed to update Orca bot display.'
  )
}

export function setup(ctx: PanelContext): void {
  ctx.subscriptions.push(
    plugin.on('state.changed', (next) => {
      const prev = read(snapshot)
      set(snapshot, next)
      if (prev && !prev.stageOnline && next.stageOnline && next.errorKind === null) {
        set(actionError, '')
      }
    })
  )
  void initialLoad()
}

export default function PetStagePanel() {
  const state = read(snapshot)
  const isBusy = read(busy)
  const err = read(actionError)

  if (!state) {
    const zh = isZhContext()
    if (err) {
      return (
        <Stack gap="sm">
          <Card title="AI Pet Stage">
            <Text tone="danger" size="xs">{err}</Text>
          </Card>
        </Stack>
      )
    }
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
  const status = statusDisplay(state, zh)
  const offlineDiagnostic = diagnosticHint(state, zh)
  const controlsDisabled = isBusy || !state.stageOnline

  return (
    <Stack gap="sm">
      <Card title="AI Pet Stage">
        <Stack gap="sm">
          <Row align="center" justify="between" gap="sm" wrap>
            <Badge tone={status.tone}>{status.label}</Badge>
            <Text muted size="xs">{countsSummary(state, zh)}</Text>
          </Row>

          {err ? (
            <Text tone="danger" size="xs">{err}</Text>
          ) : offlineDiagnostic ? (
            <Text tone={state.errorKind === 'auth_failed' ? 'danger' : 'warning'} size="xs">
              {offlineDiagnostic}
            </Text>
          ) : null}

          <Separator />

          <Stack gap="xs">
            <Switch
              label={zh ? '分开显示 Orca Bot' : 'Split Orca bots'}
              checked={state.orcaSplitNamedBots}
              disabled={controlsDisabled}
              onChange={(checked) => {
                void handleSetOrcaPresentation(checked)
              }}
            />
            <Text muted size="xs">
              {zh
                ? '关闭后将具名 Orca Bot 合并为一只宠物。'
                : 'Off merges named Orca bots into one pet.'}
            </Text>
          </Stack>

          <Button
            variant="outline"
            size="sm"
            icon="settings"
            disabled={controlsDisabled}
            onPress={() => {
              void handleOpenSettings()
            }}
          >
            {zh ? '打开宠物设置' : 'Open Pet Settings'}
          </Button>
        </Stack>
      </Card>
    </Stack>
  )
}
