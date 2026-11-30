import type { GoalProposalDocument, GoalQuestionContext, GoalView } from './types.ts'

export class ProposalValidationError extends Error {
  constructor(message: string) { super(message); this.name = 'ProposalValidationError' }
}

function fail(message: string): never { throw new ProposalValidationError(message) }
function record(value: unknown, name: string): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) fail(`${name} must be an object.`)
  return value as Record<string, unknown>
}
function exactKeys(value: Record<string, unknown>, required: string[], name: string): void {
  const keys = Object.keys(value)
  if (keys.length !== required.length || required.some(key => !Object.hasOwn(value, key))) fail(`${name} contains missing or unknown fields.`)
}
function text(value: unknown, name: string, max = Number.MAX_SAFE_INTEGER, nullable = false): string | null {
  if (nullable && value === null) return null
  if (typeof value !== 'string' || value.length > max || (!nullable && !value.trim())) fail(`${name} is invalid.`)
  return value
}
function date(value: unknown, name: string): string | null {
  if (value === null) return null
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) fail(`${name} must be a natural date.`)
  const parsed = new Date(`${value}T00:00:00.000Z`)
  if (Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== value) fail(`${name} must be a natural date.`)
  return value
}
function same(a: unknown, b: unknown): boolean { return a === b }

/** Server-side validation is independent of the worker parser and binds edits to the frozen snapshot. */
export function validateGoalProposalDocument(
  raw: unknown,
  goalId: string | null,
  context: GoalQuestionContext | null,
  currentView: GoalView | null,
): GoalProposalDocument {
  const root = record(raw, 'proposal')
  exactKeys(root, ['summary', 'goal', 'tasks'], 'proposal')
  const summary = text(root.summary, 'summary', 500) as string
  if (JSON.stringify(raw).length > 16_000) fail('proposal exceeds the serialized size limit.')
  if (!Array.isArray(root.tasks) || root.tasks.length > 10) fail('tasks must contain no more than ten items.')

  let goal: GoalProposalDocument['goal']
  if (root.goal === null) goal = null
  else {
    const source = record(root.goal, 'goal')
    exactKeys(source, ['title', 'description', 'successCriteria', 'targetDate'], 'goal')
    goal = {
      title: text(source.title, 'goal.title') as string,
      description: text(source.description, 'goal.description', undefined, true),
      successCriteria: text(source.successCriteria, 'goal.successCriteria', undefined, true),
      targetDate: date(source.targetDate, 'goal.targetDate'),
    }
  }
  if (goalId === null && goal === null) fail('A new goal proposal must include goal fields.')
  if (goalId !== null && (!context || context.goalId !== goalId || !currentView || currentView.goal.id !== goalId)) {
    fail('The bound goal snapshot is unavailable.')
  }
  let changed = goal !== null && goalId === null
  if (goal !== null && goalId !== null) {
    const truncated = new Set(context!.omissions.truncatedFields)
    if (['title', 'description', 'successCriteria'].some(field => truncated.has(`goal.${field}`))) {
      fail('The goal snapshot contains truncated fields and cannot be replaced safely.')
    }
    const baseline = context!.goal
    changed = goal.title !== baseline.title || goal.description !== baseline.description ||
      goal.successCriteria !== baseline.successCriteria || goal.targetDate !== baseline.targetDate
  }

  const seen = new Set<string>()
  const tasks = root.tasks.map((value, index) => {
    const source = record(value, `tasks[${index}]`)
    const action = source.action
    if (action === 'create') {
      exactKeys(source, ['action', 'title', 'description', 'dueDate'], `tasks[${index}]`)
      if (goalId === null && goal === null) fail('A task requires a new goal.')
      changed = true
      return {
        action: 'create' as const,
        title: text(source.title, `tasks[${index}].title`) as string,
        description: text(source.description, `tasks[${index}].description`, undefined, true),
        dueDate: date(source.dueDate, `tasks[${index}].dueDate`),
      }
    }
    if (action !== 'update' || goalId === null) fail('Task action is invalid for this goal proposal.')
    exactKeys(source, ['action', 'taskId', 'title', 'description', 'dueDate'], `tasks[${index}]`)
    const taskId = text(source.taskId, `tasks[${index}].taskId`, 200) as string
    if (seen.has(taskId)) fail('Task identifiers must be unique.')
    seen.add(taskId)
    const included = context!.includedTasks.find(item => item.task.id === taskId)
    const current = currentView!.tasks.find(item => item.id === taskId)
    if (!included || !current || included.task.goalId !== goalId || current.goalId !== goalId) {
      fail('Task is not present in the bound goal snapshot.')
    }
    if (['title', 'description', 'dueDate'].some(field => context!.omissions.truncatedFields.includes(`tasks.${taskId}.${field}`))) {
      fail('The task snapshot contains truncated fields and cannot be replaced safely.')
    }
    const title = text(source.title, `tasks[${index}].title`) as string
    const description = text(source.description, `tasks[${index}].description`, undefined, true)
    const dueDate = date(source.dueDate, `tasks[${index}].dueDate`)
    if (same(title, included.task.title) && same(description, included.task.description) && same(dueDate, included.task.dueDate)) {
      fail('Task update contains no changes.')
    }
    changed = true
    return { action: 'update' as const, taskId, title, description, dueDate }
  })
  if (!changed) fail('Proposal contains no changes.')
  return { summary, goal, tasks }
}
