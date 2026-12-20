import { afterEach, assert, mockHost, mount, test, type TestPanel } from 'orca/testing'
import * as panel from './panel'
import type { StagePanelSnapshot } from './protocol'

let view: TestPanel | undefined
afterEach(() => view?.unmount())

function createSnapshot(partial?: Partial<StagePanelSnapshot>): StagePanelSnapshot {
  return {
    stageOnline: true,
    errorKind: null,
    runtimeState: 'running',
    language: 'en',
    connectedHarnessCount: 3,
    totalActiveSessions: 2,
    hasAnyAsking: false,
    orcaSplitNamedBots: true,
    orcaConnectionState: 'connected',
    ...partial
  }
}

test('renders single minimal status card without removed engineering controls and wires openSettings + Orca split switch', async () => {
  let state = createSnapshot()
  const calls: Array<string> = []

  const host = mockHost({
    requests: {
      'stage.status': () => state,
      'stage.openSettings': () => {
        calls.push('stage.openSettings')
        return { ok: true, message: '', snapshot: state }
      },
      'stage.setOrcaPresentation': ({ orcaSplitNamedBots }) => {
        calls.push(`stage.setOrcaPresentation:${String(orcaSplitNamedBots)}`)
        state = createSnapshot({ orcaSplitNamedBots })
        return { ok: true, message: '', snapshot: state }
      }
    }
  })

  view = await mount(panel, { host })

  assert.ok(view.find({ type: 'Card', label: 'AI Pet Stage' }))
  assert.ok(view.find({ text: 'Running' }))
  assert.ok(view.find({ text: '3 connected · 2 active sessions' }))
  assert.ok(view.find({ label: 'Split Orca bots' }))
  assert.ok(view.find({ text: 'Off merges named Orca bots into one pet.' }))
  assert.ok(view.find({ text: 'Open Pet Settings' }))

  // All removed v0.4.0 general management & engineering controls must NOT exist.
  for (const label of [
    'Enabled',
    'Host Mode',
    'Dock',
    'Trigger',
    'Click Voice',
    'Keep All',
    'Sound',
    'Edge Peek',
    'Collab',
    'Fullscreen Hide',
    'Option Click-Through',
    'Code Workspaces',
    'Refresh'
  ]) {
    assert.equal(view.find({ label }), null, `unexpected control label: ${label}`)
  }
  for (const text of ['Demo', 'Reset Positions', 'Advanced', 'Skins', 'Unpin', 'Show']) {
    assert.equal(view.find({ text }), null, `unexpected control text: ${text}`)
  }

  await view.toggle({ label: 'Split Orca bots' })
  assert.equal(view.valueOf({ label: 'Split Orca bots' }), false)
  await view.press({ text: 'Open Pet Settings' })

  assert.deepEqual(calls, ['stage.setOrcaPresentation:false', 'stage.openSettings'])
  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('keeps paused stage interactive and displays Chinese status card accurately', async () => {
  const state = createSnapshot({
    runtimeState: 'paused',
    language: 'zh',
    connectedHarnessCount: 2,
    totalActiveSessions: 1,
    orcaSplitNamedBots: false
  })

  const host = mockHost({
    requests: {
      'stage.status': () => state
    }
  })

  view = await mount(panel, { host })

  assert.ok(view.find({ text: '已暂停' }))
  assert.ok(view.find({ text: '已连接 2 · 活跃会话 1' }))
  assert.equal(view.find({ label: '分开显示 Orca Bot' })?.props.disabled, false)
  assert.equal(view.find({ text: '打开宠物设置' })?.props.disabled, false)

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})

test('persists offline, auth, port conflict, and action errors until recovery', async () => {
  let state = createSnapshot()
  let openShouldFail = true

  const host = mockHost({
    requests: {
      'stage.status': () => state,
      'stage.openSettings': () => {
        if (openShouldFail) {
          return { ok: false, message: 'Settings window unavailable.', snapshot: state }
        }
        return { ok: true, message: '', snapshot: state }
      }
    }
  })

  view = await mount(panel, { host })
  await view.press({ text: 'Open Pet Settings' })
  assert.ok(view.find({ text: 'Settings window unavailable.' }))

  // Online state.changed poll does NOT erase the persistent action error.
  await view.post('state.changed', createSnapshot({ totalActiveSessions: 3 }))
  assert.ok(view.find({ text: 'Settings window unavailable.' }))

  // Confirm no auto-dismiss timer clears the error.
  await new Promise((resolve) => setTimeout(resolve, 25))
  assert.ok(view.find({ text: 'Settings window unavailable.' }))

  // Successful retry clears the error.
  openShouldFail = false
  await view.press({ text: 'Open Pet Settings' })
  assert.equal(view.find({ text: 'Settings window unavailable.' }), null)

  // Distinct persistent diagnostics for auth_failed, port_conflict, incompatible, and unreachable.
  state = createSnapshot({ stageOnline: false, errorKind: 'auth_failed', orcaConnectionState: 'error' })
  await view.post('state.changed', state)
  assert.ok(view.find({ text: 'Auth Failed' }))
  assert.ok(view.find({ text: /Restart AI Pet Stage/ }))
  assert.equal(view.find({ text: 'Open Pet Settings' })?.props.disabled, true)
  assert.equal(view.find({ label: 'Split Orca bots' })?.props.disabled, true)

  state = createSnapshot({ stageOnline: false, errorKind: 'port_conflict' })
  await view.post('state.changed', state)
  assert.ok(view.find({ text: 'Port Conflict' }))
  assert.ok(view.find({ text: /occupied by another service/ }))

  state = createSnapshot({ stageOnline: false, errorKind: 'incompatible' })
  await view.post('state.changed', state)
  assert.ok(view.find({ text: 'Incompatible' }))
  assert.ok(view.find({ text: /Update AI Pet Stage/ }))

  state = createSnapshot({ stageOnline: false, errorKind: 'unreachable' })
  await view.post('state.changed', state)
  assert.ok(view.find({ text: 'Offline' }))
  assert.ok(view.find({ text: /AI Pet Stage is not running/ }))

  // Recovery clears offline state and restores controls.
  state = createSnapshot({ stageOnline: true, errorKind: null })
  await view.post('state.changed', state)
  assert.ok(view.find({ text: 'Running' }))
  assert.equal(view.find({ text: /not running/ }), null)
  assert.equal(view.find({ text: 'Open Pet Settings' })?.props.disabled, false)

  assert.deepEqual(view.errors, [])
  assert.deepEqual(view.warnings, [])
  assert.deepEqual(view.refusals, [])
})
