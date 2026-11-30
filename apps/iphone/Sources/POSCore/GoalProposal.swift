import Foundation

public struct GoalProposalRequest: Sendable, Codable, Equatable {
    public let clientRequestId: String
    public let text: String
    public let goalId: String?

    private enum CodingKeys: String, CodingKey { case clientRequestId, text, goalId }

    public init(clientRequestId: String, text: String, goalId: String? = nil) {
        self.clientRequestId = clientRequestId
        self.text = text
        self.goalId = goalId
    }

    public init(from decoder: Decoder) throws {
        try ProposalCoding.requireAllowedKeys(decoder, required: ["clientRequestId", "text"], optional: ["goalId"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        clientRequestId = try values.decode(String.self, forKey: .clientRequestId)
        text = try values.decode(String.self, forKey: .text)
        goalId = try values.decodeIfPresent(String.self, forKey: .goalId)
        try ProposalCoding.requireCommandID(clientRequestId)
        try ProposalCoding.requireText(text)
        if let goalId { try ProposalCoding.requireID(goalId) }
    }

    public func encode(to encoder: Encoder) throws {
        try ProposalCoding.requireCommandID(clientRequestId)
        try ProposalCoding.requireText(text)
        if let goalId { try ProposalCoding.requireID(goalId) }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(clientRequestId, forKey: .clientRequestId)
        try values.encode(text, forKey: .text)
        try values.encodeIfPresent(goalId, forKey: .goalId)
    }
}

public enum GoalProposalStatus: String, Sendable, Codable { case pending, applied, dismissed }
public enum GoalProposalAction: String, Sendable, Codable { case apply, dismiss }
public enum GoalProposalTaskAction: String, Sendable, Codable { case create, update }

/// 模型字段必须完整出现；null 是明确清空，不能按 P2-A 的局部更新解释为省略。
public struct GoalProposalFields: Sendable, Codable, Equatable {
    public let title: String
    public let description: String?
    public let successCriteria: String?
    public let targetDate: String?

    private enum CodingKeys: String, CodingKey { case title, description, successCriteria, targetDate }

    public init(from decoder: Decoder) throws {
        try ProposalCoding.requireKeys(decoder, ["title", "description", "successCriteria", "targetDate"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        description = try values.decodeIfPresent(String.self, forKey: .description)
        successCriteria = try values.decodeIfPresent(String.self, forKey: .successCriteria)
        targetDate = try values.decodeIfPresent(String.self, forKey: .targetDate)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(title, forKey: .title)
        try values.encode(description, forKey: .description)
        try values.encode(successCriteria, forKey: .successCriteria)
        try values.encode(targetDate, forKey: .targetDate)
    }

    private func validate() throws {
        try ProposalCoding.requireText(title)
        try ProposalCoding.requireDate(targetDate)
    }
}

public struct GoalProposalTask: Sendable, Codable, Equatable {
    public let action: GoalProposalTaskAction
    public let taskId: String?
    public let title: String
    public let description: String?
    public let dueDate: String?

    private enum CodingKeys: String, CodingKey { case action, taskId, title, description, dueDate }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        action = try values.decode(GoalProposalTaskAction.self, forKey: .action)
        var keys = ["action", "title", "description", "dueDate"]
        if action == .update { keys.append("taskId") }
        try ProposalCoding.requireKeys(decoder, keys)
        taskId = action == .update ? try values.decode(String.self, forKey: .taskId) : nil
        title = try values.decode(String.self, forKey: .title)
        description = try values.decodeIfPresent(String.self, forKey: .description)
        dueDate = try values.decodeIfPresent(String.self, forKey: .dueDate)
        try ProposalCoding.requireText(title)
        try ProposalCoding.requireDate(dueDate)
        if let taskId { try ProposalCoding.requireID(taskId) }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(action, forKey: .action)
        if action == .update { try values.encode(taskId, forKey: .taskId) }
        try values.encode(title, forKey: .title)
        try values.encode(description, forKey: .description)
        try values.encode(dueDate, forKey: .dueDate)
    }
}

public struct GoalProposalDocument: Sendable, Codable, Equatable {
    public let summary: String
    public let goal: GoalProposalFields?
    public let tasks: [GoalProposalTask]

    private enum CodingKeys: String, CodingKey { case summary, goal, tasks }

    public init(from decoder: Decoder) throws {
        try ProposalCoding.requireKeys(decoder, ["summary", "goal", "tasks"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        summary = try values.decode(String.self, forKey: .summary)
        goal = try values.decodeIfPresent(GoalProposalFields.self, forKey: .goal)
        tasks = try values.decode([GoalProposalTask].self, forKey: .tasks)
        try ProposalCoding.requireText(summary)
        guard summary.utf16.count <= 500, tasks.count <= 10, goal != nil || !tasks.isEmpty else {
            throw ProposalCoding.invalid("草案为空或超过条目/摘要上限")
        }
        let updatedIDs = tasks.compactMap(\.taskId)
        guard Set(updatedIDs).count == updatedIDs.count else {
            throw ProposalCoding.invalid("草案重复修改同一任务")
        }
        // 与服务端 JSON.stringify 的 UTF-16 字符计数一致；不把字节或字形数当字符数。
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard String(decoding: data, as: UTF8.self).utf16.count <= 16_000 else {
            throw ProposalCoding.invalid("草案 JSON 超过 16000 字符")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(summary, forKey: .summary)
        try values.encode(goal, forKey: .goal)
        try values.encode(tasks, forKey: .tasks)
    }
}

public struct GoalProposal: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let runId: String
    public let conversationId: String
    public let goalId: String?
    public let baseViewRevision: Int?
    public let document: GoalProposalDocument
    public let status: GoalProposalStatus
    public let appliedGoalId: String?
    public let createdAt: String
    public let updatedAt: String

    private enum CodingKeys: String, CodingKey {
        case id, runId, conversationId, goalId, baseViewRevision, document, status, appliedGoalId, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        try ProposalCoding.requireKeys(decoder, ["id", "runId", "conversationId", "goalId", "baseViewRevision",
            "document", "status", "appliedGoalId", "createdAt", "updatedAt"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        runId = try values.decode(String.self, forKey: .runId)
        conversationId = try values.decode(String.self, forKey: .conversationId)
        goalId = try values.decodeIfPresent(String.self, forKey: .goalId)
        baseViewRevision = try values.decodeIfPresent(Int.self, forKey: .baseViewRevision)
        document = try values.decode(GoalProposalDocument.self, forKey: .document)
        status = try values.decode(GoalProposalStatus.self, forKey: .status)
        appliedGoalId = try values.decodeIfPresent(String.self, forKey: .appliedGoalId)
        createdAt = try values.decode(String.self, forKey: .createdAt)
        updatedAt = try values.decode(String.self, forKey: .updatedAt)
        for value in [id, runId, conversationId] { try ProposalCoding.requireID(value) }
        if let goalId { try ProposalCoding.requireID(goalId) }
        if let appliedGoalId { try ProposalCoding.requireID(appliedGoalId) }
        try ProposalCoding.requireTimestamp(createdAt)
        try ProposalCoding.requireTimestamp(updatedAt)
        if goalId == nil {
            guard baseViewRevision == nil, document.goal != nil, document.tasks.allSatisfy({ $0.action == .create }) else {
                throw ProposalCoding.invalid("新目标草案不能修改既有任务或携带旧版本")
            }
        } else {
            guard let revision = baseViewRevision, revision >= 1, revision <= 9_007_199_254_740_991 else {
                throw ProposalCoding.invalid("既有目标草案缺少有效视图版本")
            }
        }
        guard (status == .applied) == (appliedGoalId != nil),
              status != .applied || goalId == nil || goalId == appliedGoalId else {
            throw ProposalCoding.invalid("草案状态与保存目标不匹配")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(runId, forKey: .runId)
        try values.encode(conversationId, forKey: .conversationId)
        try values.encode(goalId, forKey: .goalId)
        try values.encode(baseViewRevision, forKey: .baseViewRevision)
        try values.encode(document, forKey: .document)
        try values.encode(status, forKey: .status)
        try values.encode(appliedGoalId, forKey: .appliedGoalId)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct GoalProposalCommand: Sendable, Codable, Equatable {
    public let commandId: String
    public let action: GoalProposalAction

    private enum CodingKeys: String, CodingKey { case commandId, action }

    public init(commandId: String = UUID().uuidString, action: GoalProposalAction) {
        self.commandId = commandId
        self.action = action
    }

    public init(from decoder: Decoder) throws {
        try ProposalCoding.requireKeys(decoder, ["commandId", "action"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        commandId = try values.decode(String.self, forKey: .commandId)
        action = try values.decode(GoalProposalAction.self, forKey: .action)
        try ProposalCoding.requireCommandID(commandId)
    }

    public func encode(to encoder: Encoder) throws {
        try ProposalCoding.requireCommandID(commandId)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(commandId, forKey: .commandId)
        try values.encode(action, forKey: .action)
    }
}

public struct GoalProposalCommandResult: Sendable, Codable, Equatable {
    public let proposal: GoalProposal
    public let goalView: GoalDetail?
    public let created: Bool

    private enum CodingKeys: String, CodingKey { case proposal, goalView, created }

    public init(from decoder: Decoder) throws {
        try ProposalCoding.requireKeys(decoder, ["proposal", "goalView", "created"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        proposal = try values.decode(GoalProposal.self, forKey: .proposal)
        goalView = try values.decodeIfPresent(GoalDetail.self, forKey: .goalView)
        created = try values.decode(Bool.self, forKey: .created)
        guard (proposal.status == .applied && goalView?.goal.id == proposal.appliedGoalId && goalView != nil)
            || (proposal.status == .dismissed && goalView == nil) else {
            throw ProposalCoding.invalid("草案回执与业务保存结果不匹配")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(proposal, forKey: .proposal)
        try values.encode(goalView, forKey: .goalView)
        try values.encode(created, forKey: .created)
    }
}

public enum GoalProposalCommandState: String, Sendable, Codable { case sending, unconfirmed, rejected }

/// 首次发网前与整个快照一起原子落盘；恢复时不能另造 commandId 或切换 action。
public struct PendingGoalProposalCommand: Sendable, Codable, Equatable, Identifiable {
    public var id: String { proposalID }
    public let proposalID: String
    public let command: GoalProposalCommand
    public var state: GoalProposalCommandState
    public var error: String?

    public init(proposalID: String, command: GoalProposalCommand, state: GoalProposalCommandState = .sending,
                error: String? = nil) {
        self.proposalID = proposalID
        self.command = command
        self.state = state
        self.error = error
    }
}

public struct GoalProposalCache: Sendable, Codable, Equatable {
    public let proposals: [GoalProposal]
    public let pendingCommands: [PendingGoalProposalCommand]

    public init(proposals: [GoalProposal] = [], pendingCommands: [PendingGoalProposalCommand] = []) {
        self.proposals = proposals
        self.pendingCommands = pendingCommands
    }
}

private enum ProposalCoding {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    static func requireKeys(_ decoder: Decoder, _ expected: [String]) throws {
        let values = try decoder.container(keyedBy: Key.self)
        guard Set(values.allKeys.map(\.stringValue)) == Set(expected) else {
            throw invalid("草案存在未知字段或缺少必填字段", path: decoder.codingPath)
        }
    }

    static func requireAllowedKeys(_ decoder: Decoder, required: [String], optional: [String]) throws {
        let values = try decoder.container(keyedBy: Key.self)
        let actual = Set(values.allKeys.map(\.stringValue))
        guard Set(required).isSubset(of: actual), actual.isSubset(of: Set(required + optional)) else {
            throw invalid("草案存在未知字段或缺少必填字段", path: decoder.codingPath)
        }
    }

    static func requireCommandID(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf16.count <= 200 else {
            throw invalid("草案幂等键必须为 1..200 个字符")
        }
    }

    static func requireTimestamp(_ value: String) throws {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        guard value.hasSuffix("Z"), fractional.date(from: value) != nil || plain.date(from: value) != nil else {
            throw invalid("草案时间戳必须为 UTC ISO-8601")
        }
    }

    static func requireText(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid("草案文字不能为空") }
    }

    static func requireID(_ value: String) throws {
        guard value.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
            throw invalid("草案资源 ID 无效")
        }
    }

    static func requireDate(_ value: String?) throws {
        if let value, !GoalDraft.isNaturalDate(value) { throw invalid("草案自然日无效") }
    }

    static func invalid(_ message: String, path: [CodingKey] = []) -> DecodingError {
        .dataCorrupted(.init(codingPath: path, debugDescription: message))
    }
}
