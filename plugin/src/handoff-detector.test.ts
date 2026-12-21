import { assert, test } from 'orca/testing'
import {
  detectInteractionFromCommand,
  extractFirstSentence,
  extractOrchestrationReferencesFromOutput,
  extractOrchestrationReferencesFromPrompt,
  MAX_EVENT_SUMMARY_LEN,
  MAX_INTERACTION_SUMMARY_LEN,
  sanitizeEventSummary,
  sanitizeInteractionSummary
} from './handoff-detector'

test('detectInteractionFromCommand supports send, reply, worker-start, and ask without --to', () => {
  const resolvers = {
    resolveMessageSender: (id: string) => (id === 'msg_abc' ? 'relay' : null),
    resolveCoordinator: ({ dispatchId, fromSession }: { dispatchId?: string | null; fromSession?: string | null }) => {
      if (dispatchId === 'ctx_1') return 'alpha'
      if (fromSession?.includes('worker-99')) return 'gamma'
      return null
    },
    resolveWorkerTarget: ({ worktree }: { worktree?: string | null }) => (worktree === 'delta' ? 'delta' : null)
  }

  assert.deepEqual(
    detectInteractionFromCommand({
      command: 'orca orchestration worker-start --worktree delta --spec "Build parser. Then test."',
      senderBot: 'alpha',
      ...resolvers
    }),
    { fromBot: 'alpha', toBot: 'delta', kind: 'dispatch', summary: 'Build parser' }
  )

  assert.deepEqual(
    detectInteractionFromCommand({
      command: 'orca orchestration reply --id msg_abc --body "Shipped cleanly. Ready for review."',
      senderBot: 'alpha',
      ...resolvers
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'reply', summary: 'Shipped cleanly' }
  )

  assert.deepEqual(
    detectInteractionFromCommand({
      command: 'orca orchestration send --type worker_done --dispatch-id ctx_1 --subject "All checks green"',
      senderBot: 'relay',
      ...resolvers
    }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'worker_done', summary: 'All checks green' }
  )

  assert.deepEqual(
    detectInteractionFromCommand({
      command: 'orca orchestration send --type escalation --dispatch-id ctx_1 --body "Need approval on migration."',
      senderBot: 'relay',
      ...resolvers
    }),
    { fromBot: 'relay', toBot: 'alpha', kind: 'question', summary: 'Need approval on migration' }
  )

  assert.deepEqual(
    detectInteractionFromCommand({
      command: 'orca orchestration ask --from orca_session_id:worker-99 --question "Keep default timeout? Or bump it."',
      senderBot: 'relay',
      ...resolvers
    }),
    { fromBot: 'relay', toBot: 'gamma', kind: 'question', summary: 'Keep default timeout?' }
  )
})

test('summary priority is --subject > --question > --body/--spec and secret/--*-file flags are ignored', () => {
  assert.deepEqual(
    detectInteractionFromCommand({
      command:
        'orca orchestration send --to bot:relay --type handoff --token sk-secret123456789012 --body-file /Users/alice/secret.txt --spec-file /tmp/spec.txt --subject "Subject wins" --question "Question loses?" --body "Body loses."',
      senderBot: 'alpha'
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'handoff', summary: 'Subject wins' }
  )

  assert.deepEqual(
    detectInteractionFromCommand({
      command:
        'orca orchestration send --to bot:relay --type question --question "Question wins?" --body "Body loses."',
      senderBot: 'alpha'
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'question', summary: 'Question wins?' }
  )

  assert.deepEqual(
    detectInteractionFromCommand({
      command:
        'orca orchestration send --to bot:relay --type handoff --body-file /tmp/file.txt --secret supersecret --spec "Spec fallback."',
      senderBot: 'alpha'
    }),
    { fromBot: 'alpha', toBot: 'relay', kind: 'handoff', summary: 'Spec fallback' }
  )

  assert.equal(
    detectInteractionFromCommand({
      command: 'orca orchestration send --to bot:relay --type handoff --body-file /tmp/secret.txt --token-file /tmp/tok',
      senderBot: 'alpha'
    })?.summary,
    undefined
  )
})

test('sanitizers enforce 36/40 Unicode caps with ellipsis and strip secrets, paths, markdown, code, and bidi chars', () => {
  assert.equal(MAX_INTERACTION_SUMMARY_LEN, 36)
  assert.equal(MAX_EVENT_SUMMARY_LEN, 40)

  const longInteraction = sanitizeInteractionSummary('这是一段超过三十六个字符限制用于测试自动截断和省略号行为的非常长的交接短句内容')
  assert.ok(longInteraction)
  assert.equal(Array.from(longInteraction).length, 36)
  assert.equal(longInteraction.endsWith('…'), true)

  const longEvent = sanitizeEventSummary('这是一段超过四十个字符限制用于测试状态气泡自动截断和省略号行为的非常长的提示短句内容')
  assert.ok(longEvent)
  assert.equal(Array.from(longEvent).length, 40)
  assert.equal(longEvent.endsWith('…'), true)

  assert.equal(sanitizeInteractionSummary('## **Fix** `const x = 1` bug'), 'Fix bug')
  assert.equal(sanitizeInteractionSummary('const fn = (a, b) => { return a; }'), undefined)
  assert.equal(sanitizeEventSummary('Check /Users/alice/repo please'), undefined)
  assert.equal(sanitizeEventSummary('Update src/worker.ts next'), undefined)
  assert.equal(sanitizeEventSummary('token=abc12345 ready'), undefined)
  assert.equal(sanitizeEventSummary('`rm -rf /`'), undefined)
  assert.equal(sanitizeEventSummary('```ts\nconst a = 1\n```'), undefined)
  assert.equal(sanitizeEventSummary('确认继续\u202e发布吗？'), '确认继续发布吗？')
  assert.equal(extractFirstSentence('第一句。第二句。'), '第一句')
})

test('extracts orchestration IDs from prompt headers/footers/payloads and CLI output', () => {
  const promptRefs = extractOrchestrationReferencesFromPrompt([
    "Your coordinator's Orca session ID is: orca_session_id:coord-1234",
    'Your task ID is: task_abc123',
    'Your Orca session ID is: orca_session_id:worker-5678',
    '[Payload: {"dispatchId":"ctx_99","botRequest":{"from":"Alpha","type":"dispatch"}}]',
    '[Reply: orca orchestration reply --id msg_reply_77 --dispatch-id ctx_99 --body ok]'
  ].join('\n'))
  assert.equal(promptRefs.coordinatorSessionId, 'coord-1234')
  assert.deepEqual(promptRefs.taskIds, ['task_abc123'])
  assert.deepEqual(promptRefs.workerSessionIds, ['worker-5678'])
  assert.deepEqual(promptRefs.dispatchIds, ['ctx_99'])
  assert.deepEqual(promptRefs.messageIds, ['msg_reply_77'])
  assert.equal(promptRefs.isDispatch, true)

  const kvRefs = extractOrchestrationReferencesFromOutput('messageId=msg_481e324703e2\ndispatchId=ctx_42\n')
  assert.deepEqual(kvRefs.messageIds, ['msg_481e324703e2'])
  assert.deepEqual(kvRefs.dispatchIds, ['ctx_42'])

  const jsonRefs = extractOrchestrationReferencesFromOutput(
    JSON.stringify({ message_id: 'msg_j1', dispatch_id: 'ctx_j2', task_id: 'task_j3', workerSessionId: 'orca_session_id:sess-j400' })
  )
  assert.deepEqual(jsonRefs.messageIds, ['msg_j1'])
  assert.deepEqual(jsonRefs.dispatchIds, ['ctx_j2'])
  assert.deepEqual(jsonRefs.taskIds, ['task_j3'])
  assert.deepEqual(jsonRefs.workerSessionIds, ['sess-j400'])
})
