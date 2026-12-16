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
import type { StagePanelSnapshot } from './protocol'

const snapshot = atom<StagePanelSnapshot | null>('orcaPetStageSnapshot', null)
const busy = atom<boolean>(false)
const notice = atom<string>('')

function phaseLabel(phase: string): { text: string; tone: 'neutral' | 'accent' | 'success' | 'warning' | 'danger' } {
  if (phase.startsWith('entering')) return { text: 'Entering', tone: 'accent' }
  if (phase === 'working') return { text: 'Working', tone: 'accent' }
  if (phase === 'waiting') return { text: 'Waiting', tone: 'warning' }
  if (phase === 'failed') return { text: 'Error', tone: 'danger' }
  if (phase === 'reviewing') return { text: 'Done', tone: 'success' }
  if (phase === 'leaving') return { text: 'Leaving', tone: 'neutral' }
  if (phase === 'duty') return { text: 'On Duty', tone: 'neutral' }
  return { text: phase, tone: 'neutral' }
}

async function refresh(): Promise<void> {
  set(busy, true)
  try {
    const next = await plugin.request('stage.status')
    set(snapshot, next)
    set(notice, next.stageOnline ? '' : 'OrcaPetStage daemon (127.0.0.1:19882) is offline')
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
    set(notice, 'Failed to toggle pixel pet stage')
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

async function handleDutyChange(val: string): Promise<void> {
  const dutyBot: string | null = val === '__none__' ? null : val
  set(busy, true)
  try {
    const res = await plugin.request('stage.setDutyBot', { dutyBot })
    set(snapshot, res.snapshot)
    set(notice, res.message)
  } catch {
    set(notice, 'Failed to update idle duty bot')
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
    set(notice, 'Failed to update pet assignment')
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
    set(notice, 'Failed to trigger stage demo')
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
          <Text muted size="sm">Connecting to local pixel pet stage…</Text>
        </Row>
      </Stack>
    )
  }

  const dutyOptions = [
    { value: '__none__', label: 'Clear stage when idle (0% CPU)' },
    ...state.discoveredBots.map((bot) => ({
      value: bot.id,
      label: `${bot.displayName} (${bot.id})`
    }))
  ]

  const petOptions = [
    { value: '__auto__', label: 'Auto (smart match / fallback)' },
    ...state.discoveredPets.map((pet) => ({
      value: pet.id,
      label: pet.displayName
    })),
    { value: '__procedural__', label: 'Built-in Pixel Sprite' }
  ]

  return (
    <Stack gap="md">
      <Card title="Orca Pet Stage">
        <Stack gap="sm">
          <Row gap="xs" align="center" wrap>
            <Badge tone={state.stageOnline ? 'success' : 'danger'}>
              {state.stageOnline ? 'Stage Online' : 'Stage Offline'}
            </Badge>
            <Badge tone={state.enabled ? 'accent' : 'neutral'}>
              {state.enabled ? (state.visible ? 'Visible' : 'Idle Standby') : 'Hidden'}
            </Badge>
            <Badge tone={state.discoveredPetsCount > 0 ? 'success' : 'neutral'}>
              {state.discoveredPetsCount > 0
                ? `${state.discoveredPetsCount} .codex-pet`
                : 'Built-in Pixel Fallback'}
            </Badge>
            {state.ttsConfigured ? (
              <Badge tone={state.ttsOnline ? 'success' : 'warning'}>
                {state.ttsOnline ? 'TTS Online' : 'TTS Offline'}
              </Badge>
            ) : null}
          </Row>

          <Switch
            label="Enable floating pixel pet stage"
            checked={state.enabled}
            disabled={isBusy || !state.stageOnline}
            onChange={handleToggle}
          />

          <Switch
            label="Track non-bot code workspaces too"
            checked={state.trackAllWorkspaces}
            disabled={isBusy || !state.stageOnline}
            onChange={handleTrackAllChange}
          />

          <Select
            label="Idle Duty Bot"
            value={state.dutyBot ?? '__none__'}
            options={dutyOptions}
            disabled={isBusy || !state.stageOnline}
            onChange={handleDutyChange}
          />

          <Row gap="xs" wrap>
            <Button
              variant="solid"
              tone="accent"
              icon="play"
              disabled={isBusy || !state.stageOnline}
              onPress={handleDemo}
            >
              Demo Multi-Bot
            </Button>
            <Button
              variant="outline"
              tone="neutral"
              icon="stop"
              disabled={isBusy || !state.stageOnline}
              onPress={handleClear}
            >
              Clear Stage
            </Button>
            <Button
              variant="ghost"
              icon="refresh"
              disabled={isBusy}
              onPress={refresh}
            >
              Refresh
            </Button>
          </Row>

          {message ? (
            <Text muted size="xs">{message}</Text>
          ) : null}
        </Stack>
      </Card>

      <Separator />

      <Stack gap="xs">
        <Heading level={3}>{`Active Bots (${state.activeCount})`}</Heading>
        {!state.stageOnline ? (
          <EmptyState
            icon="warning"
            title="Cannot reach OrcaPetStage"
            description="Start the local OrcaPetStage daemon (127.0.0.1:19882) and press Refresh."
          />
        ) : state.activeBots.length === 0 ? (
          <EmptyState
            icon="bot"
            title="Stage is clear"
            description="Active bots jog in from the Orca window edge, show pixel speech bubbles on completion, and leave automatically."
          />
        ) : (
          <List label="Active bots on stage">
            {state.activeBots.map((entry) => {
              const tag = phaseLabel(entry.phase)
              const desc = entry.bubbleText
                ? `${entry.bubbleFromTTS ? '[Voice] ' : ''}${entry.bubbleText}`
                : `Animation: ${entry.animation}`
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
                    {entry.bubbleFromTTS ? <Badge tone="accent">Bubble</Badge> : null}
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
            <Heading level={3}>{`Bot Pet Assignments (${state.discoveredBots.length})`}</Heading>
            <Stack gap="sm">
              {state.discoveredBots.map((bot) => (
                <Select
                  key={bot.id}
                  label={`${bot.displayName} (${bot.id})`}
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
