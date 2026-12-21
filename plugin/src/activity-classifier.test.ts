import { assert, test } from 'orca/testing'
import { classifyToolActivity, isNoiseTool, normalizeActivityKind } from './activity-classifier'

test('normalizes dotted, colon, and dunder tool namespaces identically to Swift contract', () => {
  assert.equal(classifyToolActivity('functions.exec_command')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('functions.shell_command')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('functions.apply_patch')?.activity, 'coding')
  assert.equal(classifyToolActivity('functions.request_user_input')?.activity, 'asking')
  assert.equal(classifyToolActivity('default_api:functions.exec_command')?.activity, 'running_cmd')
  assert.equal(classifyToolActivity('default_api:read')?.activity, 'reading')
  assert.equal(classifyToolActivity('mcp__orca__ask')?.activity, 'asking')
  assert.equal(classifyToolActivity('mcp__orca__question')?.activity, 'asking')
  assert.equal(classifyToolActivity('functions.permission')?.activity, 'asking')
  assert.equal(classifyToolActivity('browser.open')?.activity, 'searching')
})

test('classifies full v1.1 tool matrix including running vs running_cmd and notify_user as asking', () => {
  for (const tool of ['find', 'codebase_search', 'search_files', 'code_search', 'read', 'grep', 'glob', 'list_dir']) {
    assert.equal(classifyToolActivity(tool)?.activity, 'reading', `expected reading for ${tool}`)
  }

  for (const tool of ['codemode', 'batch', 'execute_script', 'run_script', 'run_tests', 'build', 'compile']) {
    assert.equal(classifyToolActivity(tool)?.activity, 'running', `expected running for ${tool}`)
  }

  for (const tool of ['bash', 'shell', 'shell_command', 'shell_exec', 'exec_command', 'run_command', 'run_shell_command', 'write_stdin', 'powershell', 'cmd', 'terminal']) {
    assert.equal(classifyToolActivity(tool)?.activity, 'running_cmd', `expected running_cmd for ${tool}`)
  }

  for (const tool of ['notify_user', 'question', 'permission', 'ask_user_question', 'request_user_input', 'clarify', 'exit_plan_mode', 'elicitation', 'request_approval', 'request_permission']) {
    assert.equal(classifyToolActivity(tool)?.activity, 'asking', `expected asking for ${tool}`)
    assert.equal(isNoiseTool(tool), false, `${tool} must not be ignored`)
  }

  assert.equal(classifyToolActivity('generate_image')?.activity, 'coding')
  assert.equal(isNoiseTool('update_steps'), true)
  assert.equal(isNoiseTool('task_boundary'), true)
  assert.equal(isNoiseTool('manage_task'), true)
})

test('fuzzy activity normalization separates running from running_cmd', () => {
  assert.equal(normalizeActivityKind('running'), 'running')
  assert.equal(normalizeActivityKind('batch'), 'running')
  assert.equal(normalizeActivityKind('executing'), 'running')
  assert.equal(normalizeActivityKind('codemode'), 'running')
  assert.equal(normalizeActivityKind('processing'), 'running')

  assert.equal(normalizeActivityKind('running_cmd'), 'running_cmd')
  assert.equal(normalizeActivityKind('running-cmd'), 'running_cmd')
  assert.equal(normalizeActivityKind('run'), 'running_cmd')
  assert.equal(normalizeActivityKind('bash'), 'running_cmd')
  assert.equal(normalizeActivityKind('shell'), 'running_cmd')
  assert.equal(normalizeActivityKind('exec'), 'running_cmd')
  assert.equal(normalizeActivityKind('command'), 'running_cmd')
  assert.equal(normalizeActivityKind('terminal'), 'running_cmd')
})
