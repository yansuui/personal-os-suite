# P2-B 目标与任务变更草案契约

冻结日期：2026-11-27（Asia/Shanghai）。基于用户已真机验收的 P2-A 发布提交 ba367fd5fd81892ef8bc6e4e80d78fc363d10a52 做兼容增量。用户于本日明确反馈“我验收通过了你继续”。该反馈覆盖会话中的核心真机场景，不补造逐条设备日志或额外验收结果。

## 范围与交互

聊天保留普通发送；新增显式“生成草案”操作，发送时冻结文字、会话和目标关联。无关联目标时提出新目标及初始任务；关联 active 目标时可修改目标字段、新增任务或修改现有任务文本。结果为待确认草案，必须完整预览并由用户点击确认后一次性保存。普通聊天和目标问答永不自动生成可执行写入。

本轮不提出任务状态变化、历史进展改写、目标完成/归档/重开、删除、工具调用、脚本、桌面执行或每日计划。这些操作继续使用 P2-A 的明确手动入口。新增任务始终 todo。草案不可局部执行或静默修改；用户可放弃后重新描述并生成。新目标的标题和成功标准等由模型按请求提出，界面不得内置示例记录。

## 能力与 run 意图

- `GET /v2/capabilities` 新增 `goalProposalsVersion:0|1`。仅在配置 `POS_GOAL_PROPOSALS_ENABLED=1` 时启用，缺省 0，非法配置启动失败。不改变其他 capability。
- `Run.kind?:"goal_proposal"|null`。旧 run/cache 省略等同普通/目标问答既有行为；非空新 marker 必须持久保存，不能仅以 goalId 判断。
- worker lease body 新增 `goalProposalsVersion:1`。无此声明的 worker 必须跳过所有草案 run，包括 goalId=null 的新目标草案。带目标草案还要求 worker 支持目标问答快照。
- `POST /v2/conversations/:id/goal-proposals`（client only）：`{clientRequestId,text,goalId?:string|null}` -> P2-A `{message,run,created}`，首次 201，重放 200。gate 关闭返回 409 `goal_proposals_disabled`，不创建数据；手机不得改走普通消息或目标问答入口。
- 新消息/run/意图/绑定目标快照同事务创建。会话内 requestId 重放必须同时匹配草案意图、原文本、goalId；跨入口或不同载荷 409 `goal_proposal_conflict`，普通入口也不得重放草案意图。
- 关联目标须存在且 active；快照沿用 GoalQuestionContext。生成时绑定完整的 goal viewRevision；任务更新也会使其过期。模型仅可修改快照里实际纳入且未截断的任务/字段；不能猜测被省略任务 ID 或用裁切文本覆盖原文。需要修改但资料不完整时明确失败，用户可手动编辑。

## 模型输出和持久草案

模型通过现有 provider 文本通道输出单一 JSON 对象，不使用工具调用。worker 和服务端都独立验证；拒绝 Markdown 围栏、前后杂文、未知字段/动作、空变更、非法日期、超限、重复 taskId 和越目标 taskId。不通过则 run failed，不保存半份草案或业务数据。整份模型 JSON <= 16000 字符、summary 1..500 字符、tasks 最多 10 条，字段限额和自然日校验沿用 P2-A。

`GoalProposalDocument={summary,goal:GoalProposalFields|null,tasks:GoalProposalTask[]}`

- `GoalProposalFields={title:string,description:string|null,successCriteria:string|null,targetDate:string|null}`。四字段全部必须存在；新目标必须非 null；既有目标为 null 表示目标正文不变，非 null 表示预览后完整替换这四字段。
- `GoalProposalTask={action:"create",title:string,description:string|null,dueDate:string|null}|{action:"update",taskId:string,title:string,description:string|null,dueDate:string|null}`。字段全部必须存在，禁止混入 status/actor/owner/commandId。新目标只接受 create。现有 completed/canceled 任务按 P2-A 既有编辑约束处理，不得隐式恢复。
- `CompleteRunInput` 兼容新增 `proposal?:GoalProposalDocument`。成功草案 run 必须携带有效 proposal；普通/目标问答 run 禁止携带。已有租约、取消、租约恢复语义保持；草案、run 终态和 assistant 消息同事务保存，每 run 至多一份草案。服务端生成明确“草案尚未保存，请预览后确认”的回复，不把模型 JSON 原样当普通聊天正文。
- `GoalProposal={id,runId,conversationId,goalId:string|null,baseViewRevision:number|null,document:GoalProposalDocument,status:"pending"|"applied"|"dismissed",appliedGoalId:string|null,createdAt,updatedAt}`。身份、ID、版本和时间均由服务端决定。草案 document 不可更新。
- `GET /v2/runs/:id/goal-proposal`（client/agent authenticated）-> `{proposal:GoalProposal|null}`。run 不存在 404；运行尚未成功或非草案 run 返回 null；已完成草案缺记录是明确错误，不能伪装成无草案。

## 用户确认与一致性

- `POST /v2/goal-proposals/:id/commands`（client only）：`{commandId,action:"apply"|"dismiss"}` -> `{proposal:GoalProposal,goalView:GoalView|null,created:boolean}`。apply 返回本次已保存后的目标视图；dismiss 返回 null。created 只表示首次执行，不表示新目标与否。
- 先检查当前设备 commandId 回执；相同载荷返回首次完整结果，即使目标之后又改变。不同载荷/操作复用同键 409 `command_id_conflict`。
- apply 必须草案 pending 且来源 run 成功。现有目标必须仍 active 且 viewRevision 等于生成时快照；不符 409 `proposal_stale`（目标不存在 404）。新建目标、目标正文修改、所有任务写入、任务历史、视图版本、草案 applied、回执必须在单一事务中成功，否则全部回滚。禁止在事务内调用另一个开事务的 public store 方法。
- 超过每目标 100 任务上限拒绝整份 apply，不保留前半部分。任务校验和字段约束与 P2-A 相同；不允许跨目标编辑。
- 已应用草案不会再次执行；同 action 的另一 commandId 或设备返回持久保存的首次应用结果（包括当时 goalView），created=false 且无业务副作用。created 专指首次草案转态，不能以新增回执作为首次应用；对已放弃草案 apply 或已应用草案 dismiss 返回 409 `proposal_not_pending`。重复 dismiss 返回既有结果且无业务副作用。
- agent 可以运行模型和提交候选 JSON，不能确认/放弃草案、创建或修改任何业务实体。新增接口保留原有认证/角色边界。

## 手机持久化和显示

- PendingMessage 和 RunRecord 兼容新增草案意图；旧缓存正常解码。重试严格沿用原请求 ID/文字/目标/意图，不能随当前选择改变。
- 预览展示目标新值和每项任务动作、原值及新值（字段可能清空时须明确），显示“尚未保存”。关联目标时显示持久 context.asOf 的资料时间；无关联目标不伪造资料快照时间，仅显示 createdAt 的草案生成时间。关联快照未读到时不能首次确认，但已落盘命令的回执重试不受影响。不隐藏操作，不把模型宣称保存当事实。拒绝未知 document 动作/字段的可执行确认。
- apply/dismiss 的 commandId、action 和原草案 ID 必须先按服务器/设备身份隔离原子落盘，再发网。失败保留；超时或强退恢复后仅能重试同命令，不创建另一份。pending 操作状态禁用另一动作和重复点击。
- 版本冲突保留原草案并提示“目标或任务已更新，请重新生成”，不能本地换版本后重发旧内容。明确的服务端拒绝可保留错误供刷新或放弃；结果不确定时不能放弃原命令。
- 切服务器/身份、后台恢复、会话切换沿用现有 generation/identity 校验；迟到响应不能污染当前界面或缓存。离线可查看缓存草案，确认不假装成功。保存成功后刷新目标，聊天历史保留原始草案内容及最终状态。

## 验证与交付

至少覆盖严格模型JSON、结构/限额/自然日、跨意图幂等、旧 worker 隔离、无确认不写入、agent 写入403、原子失败回滚、新目标+任务、现有目标更新、任务变化导致 stale、应用/放弃与重放、两设备并发、取消和失效租约、旧缓存与意图恢复、身份迟到、确认超时重启和普通聊天回归。Windows 只声称已运行的云端/静态校验；Swift 真实结果须由 macOS XCTest/Release CI 证明。不得修改 P2-A 真机通过记录为 P2-B 已验收。

仓库改动仅在本独立工作树。根代理拥有 packages/contracts、docs、iPhone 与集成；云端实现代理拥有 apps/cloud。生产部署和真实数据写入不作为本地开发的隐含动作。
