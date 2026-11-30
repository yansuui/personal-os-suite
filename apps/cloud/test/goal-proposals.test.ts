import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { basename, dirname, join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Worker } from 'node:worker_threads'
import { ChatWorker } from '../src/worker/index.ts'
import { test } from 'node:test'
import type { TestContext } from 'node:test'
import { hashToken } from '../src/auth.ts'
import { createV2Server } from '../src/server.ts'
import { CloudStore } from '../src/store.ts'

const START = Date.parse('2026-11-27T08:00:00.000Z')
const newDocument = () => ({
  summary: '建立目标并拆分任务',
  goal: { title: '交付草案', description: null, successCriteria: '完成确认闭环', targetDate: '2026-12-01' },
  tasks: [{ action: 'create', title: '实现保存', description: null, dueDate: null }],
})

async function fixture(t: TestContext, enabled = true) {
  const directory = mkdtempSync(join(tmpdir(), 'personal-os-proposals-'))
  const dbPath = join(directory, 'cloud.sqlite')
  let timestamp = START
  const now = () => new Date(timestamp)
  const store = new CloudStore(dbPath, now)
  const clientToken = randomUUID()
  const agentToken = randomUUID()
  const otherToken = randomUUID()
  const client = store.pairDevice({ name: 'phone', role: 'client', tokenHash: hashToken(clientToken) })
  store.pairDevice({ name: 'worker', role: 'agent', tokenHash: hashToken(agentToken) })
  const other = store.pairDevice({ name: 'other phone', role: 'client', tokenHash: hashToken(otherToken) })
  const server = createV2Server({ store, adminSecret: randomUUID(), now, goalQuestionsEnabled: true, goalProposalsEnabled: enabled })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const address = server.address()
  assert.ok(address && typeof address === 'object')
  const base = `http://127.0.0.1:${address.port}`
  t.after(async () => {
    const closed = new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()))
    server.closeAllConnections()
    await closed
    store.close()
    assert.equal(dirname(directory), tmpdir())
    assert.ok(basename(directory).startsWith('personal-os-proposals-'))
    rmSync(directory, { recursive: true, force: true })
  })
  async function call(path: string, body?: unknown, token: string | null = clientToken) {
    const response = await fetch(`${base}${path}`, {
      method: body === undefined ? 'GET' : 'POST',
      headers: { ...(token === null ? {} : { authorization: `Bearer ${token}` }),
        ...(body === undefined ? {} : { 'content-type': 'application/json' }) },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(5_000),
    })
    return { status: response.status, data: await response.json() as Record<string, any> }
  }
  const conversation = store.createConversation({})
  const generate = (text = '请生成目标草案', goalId?: string, clientRequestId: string = randomUUID()) =>
    call(`/v2/conversations/${conversation.id}/goal-proposals`, { clientRequestId, text, ...(goalId === undefined ? {} : { goalId }) })
  async function finish(runId: string, document: unknown = newDocument()) {
    const lease = await call('/v2/runs/lease', { leaseMs: 10_000, goalQuestionsVersion: 1, goalProposalsVersion: 1 }, agentToken)
    assert.equal(lease.status, 200)
    assert.equal(lease.data.run.id, runId)
    const completed = await call(`/v2/runs/${runId}/complete`, {
      leaseToken: lease.data.leaseToken, status: 'completed', proposal: document,
    }, agentToken)
    return { ...completed, leaseToken: lease.data.leaseToken as string }
  }
  const proposal = async (runId: string) => (await call(`/v2/runs/${runId}/goal-proposal`)).data.proposal
  const command = (id: string, action: 'apply' | 'dismiss', commandId: string = randomUUID(), token = clientToken) =>
    call(`/v2/goal-proposals/${id}/commands`, { commandId, action }, token)
  const createGoal = () => store.createGoal({ deviceId: client.id, commandId: randomUUID(), title: '现有目标', description: '原说明' }).value
  return { store, dbPath, base, call, conversation, generate, finish, proposal, command, createGoal, client, other,
    clientToken, agentToken, otherToken, advance: (ms: number) => { timestamp += ms } }
}

function errorIs(result: { status: number; data: Record<string, any> }, status: number, code: string) {
  assert.equal(result.status, status)
  assert.equal(result.data.error.code, code)
}

test('proposal capability, explicit creation gate, authentication and role restrictions', async t => {
  const f = await fixture(t, false)
  assert.equal((await f.call('/v2/capabilities')).data.goalProposalsVersion, 0)
  errorIs(await f.generate(), 409, 'goal_proposals_disabled')
  assert.deepEqual(f.store.listMessages(f.conversation.id, 0), [])
  errorIs(await f.call(`/v2/conversations/${f.conversation.id}/goal-proposals`, { clientRequestId: 'unauthorized', text: 'x' }, null), 401, 'unauthorized')
  errorIs(await f.call(`/v2/conversations/${f.conversation.id}/goal-proposals`, { clientRequestId: 'agent', text: 'x' }, f.agentToken), 403, 'forbidden')
})

test('proposal intent is durable, frozen on replay, and cannot cross message/question entry points', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const sent = await f.generate('原请求', goal.id, 'same-key')
  assert.equal(sent.status, 201)
  assert.equal(sent.data.run.kind, 'goal_proposal')
  const context = f.store.goalContextForRun(sent.data.run.id)!
  f.store.updateGoal(goal.id, { deviceId: f.client.id, commandId: 'later-edit', expectedRevision: 1, action: 'update', title: '后来修改' })
  const replay = await f.generate('原请求', goal.id, 'same-key')
  assert.equal(replay.status, 200)
  assert.equal(replay.data.run.id, sent.data.run.id)
  assert.equal(replay.data.created, false)
  assert.deepEqual(f.store.goalContextForRun(sent.data.run.id), context)
  errorIs(await f.generate('改请求', goal.id, 'same-key'), 409, 'goal_proposal_conflict')
  errorIs(await f.generate('原请求', undefined, 'same-key'), 409, 'goal_proposal_conflict')
  errorIs(await f.call(`/v2/conversations/${f.conversation.id}/messages`, { clientRequestId: 'same-key', text: '原请求' }), 409, 'goal_proposal_conflict')
  errorIs(await f.call(`/v2/goals/${goal.id}/questions`, { conversationId: f.conversation.id, clientRequestId: 'same-key', text: '原请求' }), 409, 'goal_proposal_conflict')
  const ordinary = await f.call(`/v2/conversations/${f.conversation.id}/messages`, { clientRequestId: 'chat-key', text: '聊天' })
  assert.equal(ordinary.status, 201)
  errorIs(await f.generate('聊天', undefined, 'chat-key'), 409, 'goal_proposal_conflict')
  const second = new CloudStore(f.dbPath)
  try { assert.equal(second.getRun(sent.data.run.id)?.kind, 'goal_proposal') } finally { second.close() }
})

test('old workers skip both new-goal and linked proposal runs and linked proposals require both capabilities', async t => {
  const f = await fixture(t)
  const fresh = await f.generate()
  assert.equal(fresh.status, 201)
  assert.equal(f.store.leaseRun({ leaseMs: 1_000 }), null)
  assert.equal(f.store.leaseRun({ leaseMs: 1_000, goalQuestionsVersion: 1 }), null)
  const freshLease = f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1 })!
  assert.equal(freshLease.run.id, fresh.data.run.id)
  f.store.cancelRun(freshLease.run.id)
  const goal = f.createGoal()
  const linked = await f.generate('拆分已有目标', goal.id)
  assert.equal(f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1 }), null)
  assert.equal(f.store.leaseRun({ leaseMs: 1_000, goalQuestionsVersion: 1 }), null)
  assert.equal(f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1, goalQuestionsVersion: 1 })?.run.id, linked.data.run.id)
})

test('new proposal generation writes no business data; confirmation and persisted cross-device replay execute once', async t => {
  const f = await fixture(t)
  const sent = await f.generate()
  assert.equal(sent.status, 201)
  assert.equal(await f.proposal(sent.data.run.id), null)
  const finished = await f.finish(sent.data.run.id)
  assert.equal(finished.status, 200)
  const pending = await f.proposal(sent.data.run.id)
  assert.equal(pending.goalId, null)
  assert.equal(pending.baseViewRevision, null)
  assert.equal(pending.appliedGoalId, null)
  assert.equal(pending.status, 'pending')
  assert.deepEqual(pending.document, newDocument())
  assert.equal(f.store.listGoals().goals.length, 0)
  const reply = f.store.listMessages(f.conversation.id, 0)[1]
  assert.match(reply.text, /草案.*尚未保存/)
  assert.ok(!reply.text.includes('"tasks"'))
  errorIs(await f.command(pending.id, 'apply', 'agent-apply', f.agentToken), 403, 'forbidden')
  errorIs(await f.command(pending.id, 'dismiss', 'agent-dismiss', f.agentToken), 403, 'forbidden')
  const applied = await f.command(pending.id, 'apply', 'apply-once')
  assert.equal(applied.status, 200)
  assert.equal(applied.data.created, true)
  assert.equal(applied.data.proposal.status, 'applied')
  assert.equal(applied.data.proposal.goalId, null)
  const view = applied.data.goalView
  assert.equal(view.goal.title, '交付草案')
  assert.equal(view.tasks.length, 1)
  assert.equal(view.tasks[0].status, 'todo')
  assert.equal(f.store.getTask(view.tasks[0].id)!.progressEntries[0].actorDeviceId, f.client.id)
  f.store.updateGoal(view.goal.id, { deviceId: f.client.id, commandId: 'after-apply', expectedRevision: view.goal.revision, action: 'update', title: '再次编辑' })
  const replay = await f.command(pending.id, 'apply', 'apply-once')
  assert.deepEqual(replay.data, { ...applied.data, created: false })
  const other = await f.command(pending.id, 'apply', 'another-device-command', f.otherToken)
  assert.deepEqual(other.data, { ...applied.data, created: false })
  errorIs(await f.command(pending.id, 'dismiss', 'apply-once'), 409, 'command_id_conflict')
  errorIs(await f.command(pending.id, 'dismiss'), 409, 'proposal_not_pending')
  assert.equal(f.store.listGoals().goals.length, 1)
  assert.equal(f.store.getTask(view.tasks[0].id)!.progressEntries.length, 1)
  const reopened = new CloudStore(f.dbPath)
  try {
    const persisted = reopened.commandGoalProposal(pending.id, { deviceId: f.other.id, commandId: 'after-restart', action: 'apply' })!
    assert.deepEqual(persisted.value.goalView, view)
    assert.equal(persisted.created, false)
  } finally { reopened.close() }
})

test('existing goal and task text apply atomically, preserving task status and detecting stale whole-view revisions', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const task = f.store.createTask(goal.id, { deviceId: f.client.id, commandId: 'task', title: '旧任务', description: '旧描述' })!.value
  f.store.updateTask(task.id, { deviceId: f.client.id, commandId: 'complete-task', expectedRevision: 1, action: 'set_status', status: 'completed' })
  const sent = await f.generate('调整目标和任务', goal.id)
  const document = {
    summary: '完善说明', goal: { title: '新目标', description: null, successCriteria: null, targetDate: null },
    tasks: [{ action: 'update', taskId: task.id, title: '新任务', description: null, dueDate: '2026-12-02' },
      { action: 'create', title: '补充任务', description: null, dueDate: null }],
  }
  assert.equal((await f.finish(sent.data.run.id, document)).status, 200)
  const proposal = await f.proposal(sent.data.run.id)
  const applied = await f.command(proposal.id, 'apply')
  assert.equal(applied.status, 200)
  assert.equal(applied.data.goalView.goal.title, '新目标')
  assert.equal(applied.data.goalView.tasks.find((item: any) => item.id === task.id).status, 'completed')
  assert.equal(f.store.getTask(task.id)!.progressEntries.length, 2)
  const staleRun = await f.generate('新建任务草案', goal.id)
  assert.equal((await f.finish(staleRun.data.run.id, { summary: '补充', goal: null, tasks: [{ action: 'create', title: '待新增', description: null, dueDate: null }] })).status, 200)
  const stale = await f.proposal(staleRun.data.run.id)
  const currentTask = f.store.getTask(task.id)!.task
  f.store.updateTask(task.id, { deviceId: f.client.id, commandId: 'progress-later', expectedRevision: currentTask.revision, action: 'progress', note: '任务已变化' })
  errorIs(await f.command(stale.id, 'apply'), 409, 'proposal_stale')
  assert.equal((await f.proposal(staleRun.data.run.id)).status, 'pending')
  assert.equal(f.store.getGoalView(goal.id)!.tasks.length, 2)
})

test('dismiss is terminal and idempotent across devices without any business writes', async t => {
  const f = await fixture(t)
  const sent = await f.generate()
  assert.equal((await f.finish(sent.data.run.id)).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  const first = await f.command(pending.id, 'dismiss', 'dismiss-once')
  assert.equal(first.status, 200)
  assert.equal(first.data.created, true)
  assert.equal(first.data.goalView, null)
  const second = await f.command(pending.id, 'dismiss', 'dismiss-other', f.otherToken)
  assert.deepEqual(second.data, { ...first.data, created: false })
  errorIs(await f.command(pending.id, 'apply'), 409, 'proposal_not_pending')
  assert.equal(f.store.listGoals().goals.length, 0)
})

test('invalid proposal documents and wrong run intents never publish or save a partial proposal', async t => {
  const f = await fixture(t)
  const badDocuments: unknown[] = [
    null, [], {}, { ...newDocument(), extra: true },
    { ...newDocument(), summary: '' }, { ...newDocument(), summary: 'x'.repeat(501) },
    { ...newDocument(), goal: null }, { ...newDocument(), tasks: Array.from({ length: 11 }, () => newDocument().tasks[0]) },
    { ...newDocument(), goal: { ...newDocument().goal, targetDate: '2026-02-30' } },
    { ...newDocument(), goal: { title: '缺字段' } },
    { ...newDocument(), tasks: [{ ...newDocument().tasks[0], status: 'completed' }] },
    { ...newDocument(), tasks: [{ action: 'delete', taskId: 'task' }] },
    { ...newDocument(), tasks: [{ action: 'update', taskId: 'task', title: '不应修改', description: null, dueDate: null }] },
    { ...newDocument(), summary: 'x'.repeat(16_001) },
  ]
  for (const [index, document] of badDocuments.entries()) {
    const sent = await f.generate(`坏文档${index}`)
    assert.equal(sent.status, 201)
    const completed = await f.finish(sent.data.run.id, document)
    assert.equal(completed.status, 400, `invalid document ${index}`)
    assert.equal(await f.proposal(sent.data.run.id), null)
    assert.equal(f.store.getRun(sent.data.run.id)!.status, 'failed')
    assert.equal(f.store.getRun(sent.data.run.id)!.leaseToken, null)
    assert.equal(f.store.getRun(sent.data.run.id)!.resultText, null)
  }
  assert.equal(f.store.listMessages(f.conversation.id, 0).filter(item => item.role === 'assistant').length, 0)
  assert.equal(f.store.listGoals().goals.length, 0)
  const ordinary = await f.call(`/v2/conversations/${f.conversation.id}/messages`, { clientRequestId: 'ordinary', text: '普通' })
  const lease = f.store.leaseRun({ leaseMs: 1_000 })!
  assert.equal(lease.run.id, ordinary.data.run.id)
  errorIs(await f.call(`/v2/runs/${lease.run.id}/complete`, { leaseToken: lease.leaseToken, status: 'completed', proposal: newDocument() }, f.agentToken), 400, 'invalid_request')
})

test('linked proposals reject omitted, truncated, duplicate, unchanged and cross-goal task edits', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const task = f.store.createTask(goal.id, { deviceId: f.client.id, commandId: 'long-task', title: 'x'.repeat(401) })!.value
  const otherGoal = f.createGoal()
  const foreign = f.store.createTask(otherGoal.id, { deviceId: f.client.id, commandId: 'foreign-task', title: '别的目标' })!.value
  const edit = { action: 'update', taskId: task.id, title: '修改', description: null, dueDate: null }
  for (const tasks of [[edit], [{ ...edit, taskId: foreign.id }], [edit, edit]]) {
    const sent = await f.generate('修改', goal.id)
    assert.equal((await f.finish(sent.data.run.id, { summary: '改任务', goal: null, tasks })).status, 400)
    f.store.cancelRun(sent.data.run.id)
  }
  const sent = await f.generate('空变更', goal.id)
  assert.equal((await f.finish(sent.data.run.id, { summary: '没有变化', goal: null, tasks: [] })).status, 400)
})

test('cancelled and expired leases cannot save proposals and a failed publication rolls back run, draft and message', async t => {
  const f = await fixture(t)
  const canceled = await f.generate()
  const lease = f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1 })!
  f.store.cancelRun(canceled.data.run.id)
  errorIs(await f.call(`/v2/runs/${lease.run.id}/complete`, { leaseToken: lease.leaseToken, status: 'completed', proposal: newDocument() }, f.agentToken), 409, 'conflict')
  const expired = await f.generate()
  const old = f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1 })!
  f.advance(1_000)
  errorIs(await f.call(`/v2/runs/${old.run.id}/complete`, { leaseToken: old.leaseToken, status: 'completed', proposal: newDocument() }, f.agentToken), 409, 'conflict')
  f.store.cancelRun(expired.data.run.id)
  const sent = await f.generate()
  const inspection = new DatabaseSync(f.dbPath)
  try {
    inspection.exec(`CREATE TRIGGER reject_proposal_message BEFORE UPDATE OF updated_at ON conversations
      BEGIN SELECT RAISE(ABORT, 'forced publication failure'); END;`)
    const result = await f.finish(sent.data.run.id)
    assert.equal(result.status, 500)
    assert.equal(f.store.getRun(sent.data.run.id)!.status, 'running')
    assert.equal(await f.proposal(sent.data.run.id), null)
    assert.equal(f.store.listMessages(f.conversation.id, 0).filter(item => item.role === 'assistant').length, 0)
    inspection.exec('DROP TRIGGER reject_proposal_message')
  } finally { inspection.close() }
})

test('apply rollback covers all entities, progress, proposal state and receipt; retry then succeeds exactly once', async t => {
  const f = await fixture(t)
  const sent = await f.generate()
  const document = newDocument()
  document.tasks.push({ action: 'create', title: '第二项', description: null, dueDate: null })
  assert.equal((await f.finish(sent.data.run.id, document)).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  const inspection = new DatabaseSync(f.dbPath)
  try {
    inspection.exec(`CREATE TRIGGER reject_second_proposal_task BEFORE INSERT ON tasks WHEN NEW.title = '第二项'
      BEGIN SELECT RAISE(ABORT, 'forced task failure'); END;`)
    assert.equal((await f.command(pending.id, 'apply', 'atomic-apply')).status, 500)
    assert.equal(f.store.listGoals().goals.length, 0)
    assert.equal((await f.proposal(sent.data.run.id)).status, 'pending')
    assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM progress_entries').get()!.count, 0)
    assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM command_receipts WHERE command_id = ?').get('atomic-apply')!.count, 0)
    inspection.exec('DROP TRIGGER reject_second_proposal_task')
    const retry = await f.command(pending.id, 'apply', 'atomic-apply')
    assert.equal(retry.status, 200)
    assert.equal(retry.data.goalView.tasks.length, 2)
  } finally { inspection.close() }
})

test('task limits reject the whole apply and two pending proposals at one base cannot both mutate', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  for (let index = 0; index < 99; index += 1) {
    f.store.createTask(goal.id, { deviceId: f.client.id, commandId: `seed-${index}`, title: `任务${index}` })
  }
  const tooMany = await f.generate('新增两项', goal.id)
  assert.equal((await f.finish(tooMany.data.run.id, { summary: '两项', goal: null, tasks: [newDocument().tasks[0], { ...newDocument().tasks[0], title: '第二项' }] })).status, 200)
  const pending = await f.proposal(tooMany.data.run.id)
  errorIs(await f.command(pending.id, 'apply'), 409, 'task_limit')
  assert.equal(f.store.getGoalView(goal.id)!.tasks.length, 99)
  const first = await f.generate('新增一项', goal.id)
  assert.equal((await f.finish(first.data.run.id, { summary: '一项', goal: null, tasks: [newDocument().tasks[0]] })).status, 200)
  const second = await f.generate('另新增一项', goal.id)
  assert.equal((await f.finish(second.data.run.id, { summary: '另一项', goal: null, tasks: [newDocument().tasks[0]] })).status, 200)
  const firstProposal = await f.proposal(first.data.run.id)
  const secondProposal = await f.proposal(second.data.run.id)
  const results = await Promise.all([f.command(firstProposal.id, 'apply'), f.command(secondProposal.id, 'apply', 'other-apply', f.otherToken)])
  assert.deepEqual(results.map(result => result.status).sort(), [200, 409])
  assert.equal(results.find(result => result.status === 409)!.data.error.code, 'proposal_stale')
  assert.equal(f.store.getGoalView(goal.id)!.tasks.length, 100)
})

test('same pending proposal concurrently applied by two devices changes business data exactly once', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const task = f.store.createTask(goal.id, { deviceId: f.client.id, commandId: 'seed-concurrent', title: '旧任务' })!.value
  const sent = await f.generate('同时确认', goal.id)
  const document = { summary: '一次应用', goal: { ...newDocument().goal, title: '同时确认后的目标' }, tasks: [
    { action: 'update', taskId: task.id, title: '只修改一次', description: null, dueDate: null },
    newDocument().tasks[0],
  ] }
  assert.equal((await f.finish(sent.data.run.id, document)).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  const baseline = f.store.getGoalView(goal.id)!
  const results = await Promise.all([
    f.command(pending.id, 'apply', 'race-first'),
    f.command(pending.id, 'apply', 'race-second', f.otherToken),
  ])
  assert.deepEqual(results.map(item => item.status), [200, 200])
  assert.deepEqual(results.map(item => item.data.created).sort(), [false, true])
  assert.deepEqual(results[0].data.goalView, results[1].data.goalView)
  assert.deepEqual(results[0].data.proposal, results[1].data.proposal)
  const after = f.store.getGoalView(goal.id)!
  assert.equal(after.tasks.length, 2)
  assert.equal(after.goal.revision, baseline.goal.revision + 1)
  assert.equal(f.store.getTask(task.id)!.task.revision, 2)
  assert.equal(f.store.getTask(task.id)!.progressEntries.length, 1)
  const inspection = new DatabaseSync(f.dbPath)
  try {
    assert.equal(inspection.prepare("SELECT COUNT(*) AS count FROM command_receipts WHERE command_id IN ('race-first', 'race-second')").get()!.count, 2)
    assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM progress_entries').get()!.count, 2)
  } finally { inspection.close() }
})

test('existing-goal mid-apply failure rolls back goal, all tasks, history, versions, proposal and receipt', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const task = f.store.createTask(goal.id, { deviceId: f.client.id, commandId: 'seed-existing', title: '原任务', description: '原描述' })!.value
  const sent = await f.generate('完整回滚', goal.id)
  const document = { summary: '调整全部', goal: { ...newDocument().goal, title: '不能半份保存' }, tasks: [
    { action: 'update', taskId: task.id, title: '先修改', description: null, dueDate: null },
    newDocument().tasks[0], { ...newDocument().tasks[0], title: '故障任务' },
  ] }
  assert.equal((await f.finish(sent.data.run.id, document)).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  const baselineView = f.store.getGoalView(goal.id)
  const baselineTask = f.store.getTask(task.id)
  const inspection = new DatabaseSync(f.dbPath)
  try {
    inspection.exec(`CREATE TRIGGER reject_existing_apply BEFORE INSERT ON tasks WHEN NEW.title = '故障任务'
      BEGIN SELECT RAISE(ABORT, 'forced existing apply failure'); END;`)
    assert.equal((await f.command(pending.id, 'apply', 'existing-atomic')).status, 500)
    assert.deepEqual(f.store.getGoalView(goal.id), baselineView)
    assert.deepEqual(f.store.getTask(task.id), baselineTask)
    assert.deepEqual(await f.proposal(sent.data.run.id), pending)
    assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM progress_entries').get()!.count, 1)
    assert.equal(inspection.prepare("SELECT COUNT(*) AS count FROM command_receipts WHERE command_id = 'existing-atomic'").get()!.count, 0)
    inspection.exec('DROP TRIGGER reject_existing_apply')
    const applied = await f.command(pending.id, 'apply', 'existing-atomic')
    assert.equal(applied.status, 200)
    assert.equal(applied.data.created, true)
    assert.equal(applied.data.goalView.tasks.length, 3)
    assert.equal(f.store.getTask(task.id)!.task.revision, 2)
    assert.equal(f.store.getTask(task.id)!.progressEntries.length, 1)
  } finally { inspection.close() }
})

test('completed and canceled task text replacement preserves state, result and historical progress', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const tasks = (['completed', 'canceled'] as const).map(status => {
    const task = f.store.createTask(goal.id, { deviceId: f.client.id, commandId: `seed-${status}`, title: status })!.value
    return f.store.updateTask(task.id, { deviceId: f.client.id, commandId: `status-${status}`, expectedRevision: 1,
      action: 'set_status', status, ...(status === 'completed' ? { resultNote: '已有完成结果' } : {}) })!.value
  })
  const histories = tasks.map(task => f.store.getTask(task.id)!.progressEntries)
  const sent = await f.generate('只改文字', goal.id)
  const document = { summary: '保留终态', goal: null, tasks: tasks.map(task => ({ action: 'update', taskId: task.id,
    title: `${task.title} 新标题`, description: '', dueDate: '2026-12-02' })) }
  assert.equal((await f.finish(sent.data.run.id, document)).status, 200)
  const result = await f.command((await f.proposal(sent.data.run.id)).id, 'apply')
  assert.equal(result.status, 200)
  tasks.forEach((task, index) => {
    const after = f.store.getTask(task.id)!
    assert.equal(after.task.status, task.status)
    assert.equal(after.task.resultNote, task.resultNote)
    assert.equal(after.task.blockedReason, task.blockedReason)
    assert.equal(after.task.revision, task.revision + 1)
    assert.deepEqual(after.progressEntries, histories[index])
  })
})

test('proposal generation rolls back message, run and snapshot on snapshot failure, and unknown goals return 404', async t => {
  const f = await fixture(t)
  errorIs(await f.generate('不存在', 'unknown_goal'), 404, 'not_found')
  const goal = f.createGoal()
  const inspection = new DatabaseSync(f.dbPath)
  try {
    inspection.exec(`CREATE TRIGGER reject_snapshot BEFORE INSERT ON goal_contexts
      BEGIN SELECT RAISE(ABORT, 'forced snapshot failure'); END;`)
    assert.equal((await f.generate('事务失败', goal.id, 'retry-snapshot')).status, 500)
    assert.deepEqual(f.store.listMessages(f.conversation.id, 0), [])
    assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM runs').get()!.count, 0)
    assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM goal_contexts').get()!.count, 0)
    inspection.exec('DROP TRIGGER reject_snapshot')
    assert.equal((await f.generate('事务失败', goal.id, 'retry-snapshot')).status, 201)
  } finally { inspection.close() }
})

test('dismiss and apply roll back status and business mutations if writing their command receipts fails', async t => {
  const f = await fixture(t)
  for (const action of ['dismiss', 'apply'] as const) {
    const sent = await f.generate(action)
    assert.equal((await f.finish(sent.data.run.id)).status, 200)
    const pending = await f.proposal(sent.data.run.id)
    const inspection = new DatabaseSync(f.dbPath)
    try {
      inspection.exec(`CREATE TRIGGER reject_receipt BEFORE INSERT ON command_receipts
        BEGIN SELECT RAISE(ABORT, 'forced receipt failure'); END;`)
      assert.equal((await f.command(pending.id, action, `receipt-${action}`)).status, 500)
      assert.deepEqual(await f.proposal(sent.data.run.id), pending)
      assert.equal(f.store.listGoals().goals.length, 0)
      assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM tasks').get()!.count, 0)
      assert.equal(inspection.prepare('SELECT COUNT(*) AS count FROM progress_entries').get()!.count, 0)
      inspection.exec('DROP TRIGGER reject_receipt')
      const retry = await f.command(pending.id, action, `receipt-${action}`)
      assert.equal(retry.status, 200)
      assert.equal(retry.data.created, true)
    } finally { inspection.close() }
  }
})

test('stale status, missing goals and missing completed proposal records fail explicitly without mutations', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const sent = await f.generate('目标过期', goal.id)
  assert.equal((await f.finish(sent.data.run.id, { summary: '新增', goal: null, tasks: newDocument().tasks })).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  f.store.updateGoal(goal.id, { deviceId: f.client.id, commandId: 'archive-later', expectedRevision: 1, action: 'archive' })
  errorIs(await f.command(pending.id, 'apply'), 409, 'proposal_stale')
  const inspection = new DatabaseSync(f.dbPath)
  try {
    inspection.exec(`PRAGMA foreign_keys = OFF; DELETE FROM goals WHERE id = '${goal.id}';`)
    errorIs(await f.command(pending.id, 'apply'), 404, 'not_found')
    assert.equal((await f.proposal(sent.data.run.id)).status, 'pending')
    inspection.prepare('DELETE FROM goal_proposals WHERE id = ?').run(pending.id)
    errorIs(await f.call(`/v2/runs/${sent.data.run.id}/goal-proposal`), 409, 'goal_proposal_missing')
  } finally { inspection.close() }
})

test('independent SQLite connections serialize simultaneous new-goal apply and persist one original result', async t => {
  const f = await fixture(t)
  const sent = await f.generate()
  assert.equal((await f.finish(sent.data.run.id)).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  const runners = [f.client.id, f.other.id].map((deviceId, index) => new Worker(`
    const { parentPort, workerData } = require('node:worker_threads');
    import(workerData.module).then(({ CloudStore }) => {
      const store = new CloudStore(workerData.dbPath);
      parentPort.postMessage({ ready: true });
      parentPort.once('message', () => {
        try { parentPort.postMessage({ result: store.commandGoalProposal(workerData.id, workerData.input) }); }
        catch (error) { parentPort.postMessage({ error: String(error) }); }
        finally { store.close(); }
      });
    }).catch(error => { throw error; });
  `, { eval: true, workerData: { module: new URL('../src/store.ts', import.meta.url).href, dbPath: f.dbPath,
    id: pending.id, input: { deviceId, commandId: `thread-${index}`, action: 'apply' } } }))
  t.after(async () => { await Promise.all(runners.map(worker => worker.terminate())) })
  const exits = runners.map(worker => once(worker, 'exit'))
  const ready = await Promise.all(runners.map(worker => once(worker, 'message')))
  assert.deepEqual(ready, [[{ ready: true }], [{ ready: true }]])
  const finished = runners.map(worker => once(worker, 'message'))
  runners.forEach(worker => worker.postMessage('apply'))
  const results = (await Promise.all(finished)).map(([value]) => value)
  assert.deepEqual(await Promise.all(exits), [[0], [0]])
  results.forEach(value => assert.equal(value.error, undefined))
  assert.deepEqual(results.map(value => value.result.created).sort(), [false, true])
  assert.deepEqual(results[0].result.value, results[1].result.value)
  const inspection = new DatabaseSync(f.dbPath)
  try {
    for (const table of ['goals', 'tasks', 'progress_entries']) {
      assert.equal(inspection.prepare(`SELECT COUNT(*) AS count FROM ${table}`).get()!.count, 1, table)
    }
    assert.equal(inspection.prepare("SELECT COUNT(*) AS count FROM command_receipts WHERE command_id IN ('thread-0', 'thread-1')").get()!.count, 2)
  } finally { inspection.close() }
})

test('real worker plus HTTP/SQLite only publishes validated drafts and leaves business writes to confirmation', async t => {
  const f = await fixture(t)
  let output = JSON.stringify(newDocument())
  let modelCalls = 0
  const worker = new ChatWorker({ apiBaseUrl: f.base, agentToken: f.agentToken,
    modelEndpoint: 'http://localhost:43130/v1/chat/completions', model: 'isolated-test', leaseMs: 15_000,
    requestTimeoutMs: 1_000, modelTimeoutMs: 2_000, cancelPollMs: 30_000, pollIntervalMs: 25,
    maxContextMessages: 50, maxContextChars: 32_000, maxOutputTokens: 1_024,
  }, { fetchImpl: async (input, init) => {
    if (new URL(String(input)).port === '43130') {
      modelCalls += 1
      return Response.json({ choices: [{ message: { content: output } }] })
    }
    assert.equal(new URL(String(input)).origin, f.base)
    return fetch(input, init)
  } })
  const good = await f.generate('真实协议草案')
  assert.equal((await worker.processNextRun()).status, 'completed')
  const pending = await f.proposal(good.data.run.id)
  assert.equal(pending.status, 'pending')
  assert.equal(f.store.listGoals().goals.length, 0)
  assert.match(f.store.listMessages(f.conversation.id, 0)[1].text, /尚未保存/)
  for (const malformed of ['{broken', `解释${JSON.stringify(newDocument())}`, `${JSON.stringify(newDocument())}后文`]) {
    output = malformed
    const bad = await f.generate('不能发布坏输出')
    assert.equal((await worker.processNextRun()).status, 'failed')
    assert.equal(f.store.getRun(bad.data.run.id)!.status, 'failed')
    assert.equal(await f.proposal(bad.data.run.id), null)
    assert.equal(f.store.listGoals().goals.length, 0)
  }
  assert.equal(modelCalls, 4)
  assert.equal(f.store.listMessages(f.conversation.id, 0).filter(item => item.role === 'assistant').length, 1)
  const applied = await f.command(pending.id, 'apply')
  assert.equal(applied.data.created, true)
  assert.equal(applied.data.goalView.tasks.length, 1)
})

test('server rejects invalid candidates without valid lease and never poisons another worker or cancelled run', async t => {
  const f = await fixture(t)
  const sent = await f.generate()
  const lease = f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1 })!
  errorIs(await f.call(`/v2/runs/${sent.data.run.id}/complete`, {
    leaseToken: 'wrong_lease_token', status: 'completed', proposal: { invalid: true },
  }, f.agentToken), 409, 'conflict')
  assert.equal(f.store.getRun(sent.data.run.id)!.status, 'running')
  f.store.cancelRun(sent.data.run.id)
  errorIs(await f.call(`/v2/runs/${sent.data.run.id}/complete`, {
    leaseToken: lease.leaseToken, status: 'completed', proposal: { invalid: true },
  }, f.agentToken), 409, 'conflict')
  assert.equal(f.store.getRun(sent.data.run.id)!.status, 'canceled')
  const missing = await f.generate('缺少候选')
  const missingLease = f.store.leaseRun({ leaseMs: 1_000, goalProposalsVersion: 1 })!
  errorIs(await f.call(`/v2/runs/${missing.data.run.id}/complete`, {
    leaseToken: missingLease.leaseToken, status: 'completed', resultText: '模型宣称已保存',
  }, f.agentToken), 400, 'invalid_request')
  assert.equal(f.store.getRun(missing.data.run.id)!.status, 'failed')
  assert.equal(await f.proposal(missing.data.run.id), null)
  assert.equal(f.store.listMessages(f.conversation.id, 0).filter(item => item.role === 'assistant').length, 0)
  assert.equal(f.store.listGoals().goals.length, 0)
})

test('proposal lease recovery preserves intent and original snapshot, fences old completion and remains stale after later edits', async t => {
  const f = await fixture(t)
  const goal = f.createGoal()
  const sent = await f.generate('恢复后仍用旧快照', goal.id)
  const context = f.store.goalContextForRun(sent.data.run.id)!
  const old = f.store.leaseRun({ leaseMs: 1_000, goalQuestionsVersion: 1, goalProposalsVersion: 1 })!
  f.advance(1_000)
  f.store.updateGoal(goal.id, { deviceId: f.client.id, commandId: 'edit-during-model', expectedRevision: 1, action: 'update', title: '模型期间被修改' })
  assert.equal(f.store.leaseRun({ leaseMs: 1_000, goalQuestionsVersion: 1 }), null)
  const recovered = f.store.leaseRun({ leaseMs: 1_000, goalQuestionsVersion: 1, goalProposalsVersion: 1 })!
  assert.equal(recovered.run.id, old.run.id)
  assert.equal(recovered.run.kind, 'goal_proposal')
  assert.notEqual(recovered.leaseToken, old.leaseToken)
  assert.deepEqual(f.store.goalContextForRun(sent.data.run.id), context)
  const candidate = { summary: '增加任务', goal: null, tasks: newDocument().tasks }
  errorIs(await f.call(`/v2/runs/${sent.data.run.id}/complete`, {
    leaseToken: old.leaseToken, status: 'completed', proposal: candidate,
  }, f.agentToken), 409, 'conflict')
  assert.equal(await f.proposal(sent.data.run.id), null)
  assert.equal((await f.call(`/v2/runs/${sent.data.run.id}/complete`, {
    leaseToken: recovered.leaseToken, status: 'completed', proposal: candidate,
  }, f.agentToken)).status, 200)
  const pending = await f.proposal(sent.data.run.id)
  assert.equal(pending.baseViewRevision, context.viewRevision)
  errorIs(await f.command(pending.id, 'apply'), 409, 'proposal_stale')
  assert.equal(f.store.getGoalView(goal.id)!.tasks.length, 0)
  assert.equal((await f.command(pending.id, 'dismiss')).data.created, true)
})
