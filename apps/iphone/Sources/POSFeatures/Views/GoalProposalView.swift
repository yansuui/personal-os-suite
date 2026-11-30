import SwiftUI
import POSCore

/// 展示同一 run 的不可变候选；唯一写入口是用户明确确认后的服务端事务。
struct GoalProposalView: View {
    @ObservedObject var model: AppModel
    let runID: String
    @State private var openedIdentity: String?

    private var proposal: GoalProposal? { model.goalProposals[runID] }
    private var context: GoalQuestionContext? { model.goalContexts[runID] }
    private var identityMatches: Bool { openedIdentity == model.cacheIdentityKey }

    var body: some View {
        List {
            if !identityMatches {
                Text("身份已变化，请返回当前会话重新打开草案。")
                    .foregroundStyle(POSTheme.warning)
            } else if let proposal {
                overview(proposal)
                if let fields = proposal.document.goal {
                    Section(proposal.goalId == nil ? "新建目标" : "修改目标") {
                        field("标题", before: context?.goal.title, after: fields.title, isNew: proposal.goalId == nil)
                        field("说明", before: context?.goal.description, after: fields.description, isNew: proposal.goalId == nil)
                        field("成功标准", before: context?.goal.successCriteria, after: fields.successCriteria, isNew: proposal.goalId == nil)
                        field("目标日期", before: context?.goal.targetDate, after: fields.targetDate, isNew: proposal.goalId == nil)
                    }
                }
                ForEach(Array(proposal.document.tasks.enumerated()), id: \.offset) { index, task in
                    Section("\(index + 1). \(task.action == .create ? "新增任务" : "修改任务")") {
                        let old = context?.includedTasks.first { $0.task.id == task.taskId }?.task
                        field("标题", before: old?.title, after: task.title, isNew: task.action == .create)
                        field("说明", before: old?.description, after: task.description, isNew: task.action == .create)
                        field("截止日", before: old?.dueDate, after: task.dueDate, isNew: task.action == .create)
                        if task.action == .create {
                            Text("保存后为待做任务").font(.footnote).foregroundStyle(POSTheme.secondaryText)
                        } else {
                            Text("任务状态保持不变").font(.footnote).foregroundStyle(POSTheme.secondaryText)
                        }
                    }
                }
                actions(proposal)
            } else if model.loadingGoalProposalIDs.contains(runID) {
                ProgressView("正在读取草案…")
            } else {
                Text("本次草案尚未读到，请刷新重试。")
            }
            if identityMatches, let error = model.goalProposalErrors[runID] {
                Section { Text(error).font(.footnote).foregroundStyle(POSTheme.warning) }
            }
            if identityMatches, let error = model.goalDraftStorageError {
                Section("本机保存状态") {
                    Text(error).font(.footnote).foregroundStyle(POSTheme.warning)
                    Button("重试保存到本机") { model.persistGoalDraftsLocally(identity: openedIdentity ?? "") }
                }
            }
            if identityMatches {
                Section {
                    Button("刷新草案与目标") { Task { await refresh(force: true) } }
                        .disabled(model.loadingGoalProposalIDs.contains(runID))
                }
            }
        }
        .navigationTitle("变更草案")
        .navigationBarTitleDisplayMode(.inline)
        .textSelection(.enabled)
        .task(id: runID) {
            if openedIdentity == nil { openedIdentity = model.cacheIdentityKey }
            await refresh(force: false)
        }
        .refreshable { await refresh(force: true) }
    }

    private func overview(_ proposal: GoalProposal) -> some View {
        Section {
            Label(statusTitle(proposal), systemImage: proposal.status == .applied ? "checkmark.circle" : "doc.text")
                .font(.headline)
            Text(proposal.document.summary)
            Text("生成时间：\(POSDate.shortStamp(proposal.createdAt))")
                .font(.footnote).foregroundStyle(POSTheme.secondaryText)
            if proposal.goalId != nil {
                if let context {
                    Text("资料时间：\(POSDate.shortStamp(context.asOf))")
                        .font(.footnote).foregroundStyle(POSTheme.secondaryText)
                    NavigationLink { GoalContextView(model: model, runID: runID) } label: {
                        Label("查看生成时的目标资料", systemImage: "doc.text.magnifyingglass")
                    }
                } else {
                    Text(model.goalContextErrors[runID] ?? "正在读取原目标资料，读到后才能首次确认。")
                        .font(.footnote).foregroundStyle(POSTheme.warning)
                }
            }
            if proposal.status == .pending {
                Text("以下变更尚未保存。确认后将一次性保存全部内容；任务状态和历史进展保持原样。")
                    .font(.footnote).foregroundStyle(POSTheme.secondaryText)
            }
        }
    }

    private func field(_ label: String, before: String?, after: String?, isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: POSTheme.Spacing.xs) {
            Text(label).font(.caption).foregroundStyle(POSTheme.secondaryText)
            if !isNew {
                Text("原值：\(context == nil ? "尚未读到" : display(before))")
                    .font(.footnote).foregroundStyle(POSTheme.secondaryText)
            }
            Text("\(isNew ? "" : "新值：")\(after == nil && !isNew ? "清空（未填写）" : display(after))")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func actions(_ proposal: GoalProposal) -> some View {
        if let pending = model.proposalCommands[proposal.id], pending.state != .rejected {
            Section("原操作待确认") {
                Text(pending.error ?? "正在保存原操作；不会创建第二次提交。")
                    .font(.footnote).foregroundStyle(POSTheme.warning)
                Button(pending.command.action == .apply ? "恢复原确认操作" : "恢复原放弃操作") {
                    submit(pending.command.action)
                }
                .disabled(model.savingGoalProposalIDs.contains(proposal.id) || !model.connection.isOnline)
            }
        } else if proposal.status == .pending {
            Section("确认变更") {
                if let pending = model.proposalCommands[proposal.id], let error = pending.error {
                    Text(error).font(.footnote).foregroundStyle(POSTheme.warning)
                    Text("原草案不可换版本重试。请放弃后回到聊天，依据最新目标重新生成。")
                        .font(.footnote).foregroundStyle(POSTheme.secondaryText)
                } else if model.proposalIsStale(proposal) {
                    Text("目标或任务已更新，请放弃这份草案并重新生成。")
                        .font(.footnote).foregroundStyle(POSTheme.warning)
                }
                Button("确认保存全部变更") { submit(.apply) }
                    .disabled(!model.canConfirmGoalProposal(proposal))
                Button("放弃草案", role: .destructive) { submit(.dismiss) }
                    .disabled(model.savingGoalProposalIDs.contains(proposal.id) || !model.connection.isOnline)
            }
        } else if proposal.status == .applied, let goalID = proposal.appliedGoalId {
            Section {
                NavigationLink { GoalDetailView(model: model, goalID: goalID) } label: {
                    Label("查看已保存的目标", systemImage: "target")
                }
            }
        }
    }

    private func submit(_ action: GoalProposalAction) {
        guard let identity = openedIdentity else { return }
        Task { await model.submitGoalProposal(runID, action: action, identity: identity) }
    }

    private func refresh(force: Bool) async {
        guard identityMatches else { return }
        let identity = model.cacheIdentityKey
        await model.loadGoalProposal(runID, force: force)
        guard identity == model.cacheIdentityKey else { return }
        if let goalID = proposal?.goalId {
            await model.loadGoalContext(runID)
            guard identity == model.cacheIdentityKey else { return }
            await model.loadGoal(goalID, force: true)
        }
    }

    private func display(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "未填写" }
        return value
    }

    private func statusTitle(_ proposal: GoalProposal) -> String {
        switch proposal.status {
        case .pending: return "待确认 · 尚未保存"
        case .applied: return "已确认保存"
        case .dismissed: return "已放弃 · 未保存"
        }
    }
}
