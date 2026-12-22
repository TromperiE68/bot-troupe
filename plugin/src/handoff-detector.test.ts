import { assert, test } from 'orca/testing'
import {
  MAX_EVENT_SUMMARY_LEN,
  sanitizeEventSummary,
} from './handoff-detector'

test('event summaries enforce 40 Unicode caps with ellipsis and strip secrets, paths, markdown, code, and bidi chars', () => {
  assert.equal(MAX_EVENT_SUMMARY_LEN, 40)

  const longEvent = sanitizeEventSummary('这是一段超过四十个字符限制用于测试状态气泡自动截断和省略号行为的非常长的提示短句内容')
  assert.ok(longEvent)
  assert.equal(Array.from(longEvent).length, 40)
  assert.equal(longEvent.endsWith('…'), true)

  assert.equal(sanitizeEventSummary('Check /Users/alice/repo please'), undefined)
  assert.equal(sanitizeEventSummary('Update src/worker.ts next'), undefined)
  assert.equal(sanitizeEventSummary('token=abc12345 ready'), undefined)
  assert.equal(sanitizeEventSummary('`rm -rf /`'), undefined)
  assert.equal(sanitizeEventSummary('```ts\nconst a = 1\n```'), undefined)
  assert.equal(sanitizeEventSummary('确认继续\u202e发布吗？'), '确认继续发布吗？')
})

test('technical summaries survive while credentials suppress the whole line', () => {
  for (const text of ['已核对 token count', 'Basic checks passed', 'Review bearer authentication', 'Bearer token parsing']) {
    assert.equal(sanitizeEventSummary(text), text)
  }
  for (const text of ['Info Authorization: Bearer tiny', 'info bearer tiny', 'API key: tiny', 'token=abc']) {
    assert.equal(sanitizeEventSummary(text), undefined)
  }
})
