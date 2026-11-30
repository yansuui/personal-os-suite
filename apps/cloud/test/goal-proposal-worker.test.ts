import assert from 'node:assert/strict'
import { test } from 'node:test'
import { ChatWorker, parseGoalProposalOutput, WorkerError } from '../src/worker/index.ts'
import { ProposalValidationError, validateGoalProposalDocument } from '../src/proposal-validation.ts'
import type { WorkerConfig } from '../src/worker/index.ts'
import type { GoalProposalDocument, GoalQuestionContext, GoalView, TaskStatus } from '../src/types.ts'

const document = (): GoalProposalDocument => ({
  summary: '建立目标',
  goal: { title: '目标', description: null, successCriteria: null, targetDate: '2028-02-29' },
  tasks: [{ action: 'create', title: '任务', description: null, dueDate: '2026-12-01' }],
})
function bound(status: TaskStatus = 'todo') {
  const at = '2026-11-27T08:00:00.000Z'
  const goal = { id: 'goal_1', ownerId: 'default', title: '原目标', description: null, successCriteria: null,
    targetDate: null, status: 'active' as const, archivedFromStatus: null, revision: 1, createdAt: at, updatedAt: at }
  const task = { id: 'task_1', ownerId: 'default', goalId: goal.id, title: '原任务', description: null, dueDate: null,
    status, blockedReason: null, resultNote: status === 'completed' ? '保留结果' : null, revision: 1, createdAt: at, updatedAt: at }
  const summary = { completedTasks: 0, todoTasks: 1, inProgressTasks: 0, activeTasks: 1, blockedTasks: 0,
    canceledTasks: 0, completionPercent: 0, latestUpdatedAt: at }
  const view: GoalView = { goal, tasks: [task], summary, viewRevision: 1, asOf: at }
  const context: GoalQuestionContext = { runId: 'run_1', goalId: goal.id, goal, summary, viewRevision: 1, asOf: at,
    includedTasks: [{ task, progressEntries: [] }], omissions: { taskCount: 0, progressEntryCount: 0, truncatedFields: [], reasons: [] } }
  const update: GoalProposalDocument = { summary: '调整文本', goal: null,
    tasks: [{ action: 'update', taskId: task.id, title: '新任务', description: '', dueDate: '2026-12-01' }] }
  return { view, context, update }
}

test('worker and server independently accept valid natural dates, P2-A text boundaries and terminal task text edits', () => {
  const valid = document()
  valid.goal!.title = 'x'.repeat(900)
  valid.goal!.description = ''
  valid.goal!.successCriteria = ' '
  valid.tasks[0].description = 'y'.repeat(1_200)
  assert.deepEqual(parseGoalProposalOutput(JSON.stringify(valid), null, null), valid)
  assert.deepEqual(validateGoalProposalDocument(valid, null, null, null), valid)
  for (const status of ['todo', 'in_progress', 'blocked', 'completed', 'canceled'] as const) {
    const { context, view, update } = bound(status)
    assert.deepEqual(parseGoalProposalOutput(JSON.stringify(update), context.goalId, context), update)
    assert.deepEqual(validateGoalProposalDocument(update, context.goalId, context, view), update)
  }
})

test('both validators reject structural, date, size, action and exact-field violations', () => {
  const valid = document()
  const invalid: unknown[] = [null, [], {}, { ...valid, summary: '' }, { ...valid, summary: ' ' },
    { ...valid, summary: 'x'.repeat(501) }, { ...valid, extra: true }, { ...valid, goal: null },
    { ...valid, goal: { ...valid.goal, title: ' ' } }, { ...valid, goal: { ...valid.goal, targetDate: '2026-02-29' } },
    { ...valid, goal: { ...valid.goal, targetDate: '2026-2-01' } },
    { ...valid, goal: { ...valid.goal, targetDate: '2026-04-31' } },
    { ...valid, goal: { title: 'missing' } }, { ...valid, tasks: {} },
    { ...valid, tasks: Array.from({ length: 11 }, () => valid.tasks[0]) },
    { ...valid, goal: { ...valid.goal, description: 'x'.repeat(16_000) } },
    { ...valid, tasks: [{ ...valid.tasks[0], dueDate: '2026-13-01' }] },
    { ...valid, tasks: [{ ...valid.tasks[0], status: 'completed' }] },
    { ...valid, tasks: [{ ...valid.tasks[0], owner: 'attacker' }] },
    { ...valid, tasks: [{ ...valid.tasks[0], commandId: 'execute' }] },
    { ...valid, tasks: [{ ...valid.tasks[0], action: 'delete' }] },
    { ...valid, tasks: [{ ...valid.tasks[0], action: 'update', taskId: 'task_1' }] },
  ]
  for (const [index, value] of invalid.entries()) {
    assert.throws(() => parseGoalProposalOutput(JSON.stringify(value), null, null), WorkerError, `worker ${index}`)
    assert.throws(() => validateGoalProposalDocument(value, null, null, null), ProposalValidationError, `server ${index}`)
  }
})

test('both validators bind updates to full included snapshot and reject no-op goal or task documents', () => {
  const { context, view, update } = bound()
  const task = context.includedTasks[0].task
  const invalid: GoalProposalDocument[] = [
    { summary: 'empty', goal: null, tasks: [] },
    { summary: 'unchanged goal', goal: { title: context.goal.title, description: null, successCriteria: null, targetDate: null }, tasks: [] },
    { ...update, tasks: [{ action: 'update', taskId: task.id, title: task.title, description: task.description, dueDate: task.dueDate }] },
    { ...update, tasks: [update.tasks[0], update.tasks[0]] },
    { ...update, tasks: [{ ...update.tasks[0], action: 'update', taskId: 'omitted_or_foreign' }] },
  ]
  for (const [index, value] of invalid.entries()) {
    assert.throws(() => parseGoalProposalOutput(JSON.stringify(value), context.goalId, context), WorkerError, `worker ${index}`)
    assert.throws(() => validateGoalProposalDocument(value, context.goalId, context, view), ProposalValidationError, `server ${index}`)
  }
  for (const field of ['title', 'description', 'dueDate']) {
    const truncated = { ...context, omissions: { ...context.omissions, truncatedFields: [`tasks.${task.id}.${field}`] } }
    assert.throws(() => parseGoalProposalOutput(JSON.stringify(update), context.goalId, truncated), WorkerError)
    assert.throws(() => validateGoalProposalDocument(update, context.goalId, truncated, view), ProposalValidationError)
  }
  const changedGoal = { ...update, goal: { ...document().goal!, title: '新目标' }, tasks: [] }
  for (const field of ['title', 'description', 'successCriteria']) {
    const truncated = { ...context, omissions: { ...context.omissions, truncatedFields: [`goal.${field}`] } }
    assert.throws(() => parseGoalProposalOutput(JSON.stringify(changedGoal), context.goalId, truncated), WorkerError)
    assert.throws(() => validateGoalProposalDocument(changedGoal, context.goalId, truncated, view), ProposalValidationError)
  }
})

test('validators accept inclusive JSON, summary and task count limits and reject the next character', () => {
  const maximum = document()
  maximum.summary = 's'.repeat(500)
  maximum.tasks = Array.from({ length: 10 }, (_, index) => ({ action: 'create', title: `task ${index}`, description: null, dueDate: null }))
  maximum.goal!.description = ''
  maximum.goal!.description = 'x'.repeat(16_000 - JSON.stringify(maximum).length)
  const content = JSON.stringify(maximum)
  assert.equal(content.length, 16_000)
  assert.deepEqual(parseGoalProposalOutput(content, null, null), maximum)
  assert.deepEqual(validateGoalProposalDocument(maximum, null, null, null), maximum)
  maximum.goal!.description += 'x'
  assert.throws(() => parseGoalProposalOutput(JSON.stringify(maximum), null, null), WorkerError)
  assert.throws(() => validateGoalProposalDocument(maximum, null, null, null), ProposalValidationError)
  assert.deepEqual(parseGoalProposalOutput(` \n${JSON.stringify(document())}\t`, null, null), document())
})

const config: WorkerConfig = {
  apiBaseUrl: 'http://127.0.0.1:43129', agentToken: 'isolated-agent', modelEndpoint: 'http://localhost:43130/v1/chat/completions',
  model: 'local-test-model', leaseMs: 15_000, requestTimeoutMs: 1_000, modelTimeoutMs: 2_000,
  cancelPollMs: 30_000, pollIntervalMs: 25, maxContextMessages: 50, maxContextChars: 32_000, maxOutputTokens: 1_024,
}
function response(value: unknown): Response { return Response.json(value) }
async function processOutput(content: string, options: { goal?: boolean; modelResponse?: unknown; kind?: string | null;
  modelApi?: 'chat-completions' | 'responses'; taskStatus?: TaskStatus } = {}) {
  const { context } = bound(options.taskStatus)
  const requests: { path: string; body?: any }[] = []
  const run = { id: 'run_1', conversationId: 'conv_1', messageId: 'message_1', kind: options.kind === undefined ? 'goal_proposal' : options.kind,
    goalId: options.goal ? context.goalId : null, status: 'running', leaseToken: 'lease_token',
    leasedUntil: new Date(Date.now() + config.leaseMs).toISOString() }
  const worker = new ChatWorker({ ...config, modelApi: options.modelApi }, { fetchImpl: async (input, init = {}) => {
    const path = new URL(String(input)).pathname
    const body = typeof init.body === 'string' ? JSON.parse(init.body) : undefined
    requests.push({ path, body })
    if (path === '/v2/health') return response({ ok: true, service: 'personal-os-cloud', protocolVersion: 2 })
    if (path === '/v2/me') return response({ device: { id: 'agent_1', role: 'agent' } })
    if (path === '/v2/runs/lease') return response({ run, leaseToken: run.leaseToken })
    if (path === '/v2/runs/run_1') return response({ run })
    if (path === '/v2/runs/run_1/goal-context') return response({ goalContext: context })
    if (path.endsWith('/messages')) return response({ messages: [{ id: 'message_1', conversationId: 'conv_1', role: 'user', text: '生成草案', seq: 1 }], nextCursor: 1 })
    if (path === '/v1/chat/completions') return response(options.modelResponse ?? { choices: [{ message: { content } }] })
    if (path.endsWith('/complete')) return response({ run: { ...run, status: body.status } })
    throw new Error(`unexpected path: ${path}`)
  } })
  const result = await worker.processNextRun()
  return { result, requests, completion: requests.find(item => item.path.endsWith('/complete'))?.body }
}

test('worker submits only validated proposal JSON with explicit schema guidance and both lease capabilities', async () => {
  const valid = document()
  const { result, requests, completion } = await processOutput(JSON.stringify(valid))
  assert.equal(result.status, 'completed')
  assert.deepEqual(completion, { leaseToken: 'lease_token', status: 'completed', proposal: valid })
  assert.deepEqual(requests.find(item => item.path.endsWith('/lease'))!.body,
    { leaseMs: config.leaseMs, goalQuestionsVersion: 1, goalProposalsVersion: 1 })
  const prompt = requests.find(item => item.path === '/v1/chat/completions')!.body.messages[0].content
  for (const field of ['successCriteria', 'targetDate', 'dueDate', 'taskId', 'create', 'update']) assert.ok(prompt.includes(field), field)
})

test('worker bad JSON, fences, preamble, trailing text, invalid structures and tool calls fail without candidate publication', async () => {
  const valid = JSON.stringify(document())
  const outputs = ['{broken', `\`\`\`json\n${valid}\n\`\`\``, `说明：${valid}`, `${valid}\n已保存`, `${valid}${valid}`,
    '[]', JSON.stringify({ ...document(), tasks: [{ ...document().tasks[0], status: 'completed' }] })]
  for (const output of outputs) {
    const { result, completion } = await processOutput(output)
    assert.equal(result.status, 'failed', output)
    assert.equal(completion.status, 'failed')
    assert.equal(typeof completion.error, 'string')
    assert.equal(Object.hasOwn(completion, 'proposal'), false)
    assert.equal(Object.hasOwn(completion, 'resultText'), false)
    assert.ok(!completion.error.includes(output))
  }
  const { result, completion } = await processOutput(valid, { modelResponse: {
    choices: [{ message: { content: valid, tool_calls: [{ type: 'function', function: { name: 'write_goal', arguments: '{}' } }] } }],
  } })
  assert.equal(result.status, 'failed')
  assert.equal(completion.status, 'failed')
  assert.equal(completion.proposal, undefined)
})

test('worker accepts terminal task text updates and rejects unknown durable run kinds before model execution', async () => {
  const { update } = bound('completed')
  const linked = await processOutput(JSON.stringify(update), { goal: true, taskStatus: 'completed' })
  assert.equal(linked.result.status, 'completed')
  assert.deepEqual(linked.completion.proposal, update)
  await assert.rejects(() => processOutput(JSON.stringify(document()), { kind: 'future_mutation' }),
    (error: unknown) => error instanceof WorkerError && error.code === 'invalid_run')
})

test('Responses proposal output uses the same strict parser and rejects model tool output', async () => {
  const valid = document()
  const message = { type: 'message', role: 'assistant', status: 'completed', content: [{ type: 'output_text', text: JSON.stringify(valid) }] }
  const success = await processOutput('', { modelApi: 'responses',
    modelResponse: { status: 'completed', output: [{ type: 'reasoning' }, message] } })
  assert.equal(success.result.status, 'completed')
  assert.deepEqual(success.completion.proposal, valid)
  const request = success.requests.find(item => item.path === '/v1/chat/completions')!.body
  assert.ok(Array.isArray(request.input))
  assert.equal(request.tools, undefined)
  for (const output of [[{ type: 'function_call', name: 'write_goal' }, message],
    [{ ...message, content: [{ type: 'output_text', text: `before ${JSON.stringify(valid)}` }] }]]) {
    const failure = await processOutput('', { modelApi: 'responses', modelResponse: { status: 'completed', output } })
    assert.equal(failure.result.status, 'failed')
    assert.equal(failure.completion.status, 'failed')
    assert.equal(failure.completion.proposal, undefined)
    assert.equal(failure.completion.resultText, undefined)
  }
})
