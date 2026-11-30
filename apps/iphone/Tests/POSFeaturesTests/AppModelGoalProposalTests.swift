import Foundation
import XCTest
import POSCore
import POSFeatures

final class AppModelGoalProposalTests: XCTestCase {
    @MainActor
    func testGeneratedProposalDoesNotApplyWithoutExplicitConfirmation() async throws {
        let api = ProposalScenarioAPI()
        let (model, _) = try await makeModel(api)
        defer { model.signOut() }
        await model.sendGoalProposal("为我拆分目标")
        await model.loadGoalProposal("proposal-run")
        XCTAssertEqual(model.goalProposals["proposal-run"]?.status, .pending)
        XCTAssertEqual(model.runRecords.first?.kind, "goal_proposal")
        let commands = await api.recordedCommands()
        XCTAssertTrue(commands.isEmpty)
        let ordinary = await api.ordinaryCount()
        XCTAssertEqual(ordinary, 0)
    }

    @MainActor
    func testLostApplyAckRestoresExactCommandAfterRestart() async throws {
        let api = ProposalScenarioAPI()
        await api.setLoseCommandAck(true)
        let (model, store) = try await makeModel(api, proposal: true)
        let applied = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertFalse(applied)
        let pending = try XCTUnwrap(model.proposalCommands["proposal-1"])
        XCTAssertEqual(pending.state, .unconfirmed)
        let persisted = try XCTUnwrap(try store.loadSnapshot()?.proposalCache.pendingCommands.first)
        XCTAssertEqual(persisted.command, pending.command)
        model.signOut()
        let (restored, _) = try await makeModel(api, store: store)
        defer { restored.signOut() }
        let succeeded = await restored.submitGoalProposal("proposal-run", action: .apply, identity: restored.cacheIdentityKey)
        XCTAssertTrue(succeeded)
        let commands = await api.recordedCommands()
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(commands.first, commands.last)
        let appliedCount = await api.applicationCount()
        XCTAssertEqual(appliedCount, 1)
        XCTAssertNil(restored.proposalCommands["proposal-1"])
        XCTAssertEqual(restored.goalProposals["proposal-run"]?.status, .applied)
    }

    @MainActor
    func testLostDismissAckPreventsApplyAndRetriesSameDismiss() async throws {
        let api = ProposalScenarioAPI()
        await api.setLoseCommandAck(true)
        let (model, _) = try await makeModel(api, proposal: true)
        defer { model.signOut() }
        let first = await model.submitGoalProposal("proposal-run", action: .dismiss, identity: model.cacheIdentityKey)
        XCTAssertFalse(first)
        let apply = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertFalse(apply)
        let retried = await model.submitGoalProposal("proposal-run", action: .dismiss, identity: model.cacheIdentityKey)
        XCTAssertTrue(retried)
        let commands = await api.recordedCommands()
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(commands.first, commands.last)
        XCTAssertEqual(model.goalProposals["proposal-run"]?.status, .dismissed)
        let count = await api.applicationCount()
        XCTAssertEqual(count, 0)
    }

    @MainActor
    func testSnapshotFailurePreventsConfirmationNetworkRequest() async throws {
        let api = ProposalScenarioAPI()
        let (model, store) = try await makeModel(api, proposal: true)
        defer { model.signOut() }
        store.setFailWrites(true)
        let saved = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertFalse(saved)
        let commands = await api.recordedCommands()
        XCTAssertTrue(commands.isEmpty)
        let retained = try XCTUnwrap(model.proposalCommands["proposal-1"])
        store.setFailWrites(false)
        let recovered = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertTrue(recovered)
        let sent = await api.recordedCommands()
        XCTAssertEqual(sent.first?.commandId, retained.command.commandId)
    }

    @MainActor
    func testRejectedProposalKeepsOriginalDocumentAndCannotRebaseApply() async throws {
        let api = ProposalScenarioAPI()
        await api.setRejectApply(true)
        let (model, _) = try await makeModel(api, proposal: true)
        defer { model.signOut() }
        let original = try XCTUnwrap(model.goalProposals["proposal-run"])
        let first = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertFalse(first)
        XCTAssertEqual(model.proposalCommands["proposal-1"]?.state, .rejected)
        XCTAssertEqual(model.goalProposals["proposal-run"]?.document, original.document)
        let retry = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertFalse(retry)
        let commands = await api.recordedCommands()
        XCTAssertEqual(commands.count, 1)
        let dismissed = await model.submitGoalProposal("proposal-run", action: .dismiss, identity: model.cacheIdentityKey)
        XCTAssertTrue(dismissed)
        let after = await api.recordedCommands()
        XCTAssertNotEqual(after.first?.commandId, after.last?.commandId)
        XCTAssertEqual(after.last?.action, .dismiss)
    }

    @MainActor
    func testLateCommandResponseAfterSignOutDoesNotWriteCurrentState() async throws {
        let api = ProposalScenarioAPI()
        let (model, store) = try await makeModel(api, proposal: true)
        await api.holdNextCommand()
        let identity = model.cacheIdentityKey
        let operation = Task { @MainActor in await model.submitGoalProposal("proposal-run", action: .apply, identity: identity) }
        await api.waitForCommand()
        let persisted = try store.loadSnapshot()
        model.signOut()
        await api.releaseCommand()
        let result = await operation.value
        XCTAssertFalse(result)
        XCTAssertTrue(model.goalProposals.isEmpty)
        XCTAssertTrue(model.proposalCommands.isEmpty)
        XCTAssertEqual(try store.loadSnapshot(), persisted)
    }

    @MainActor
    func testStoredSendingCommandBecomesUnconfirmedWithoutAutomaticResubmission() async throws {
        let api = ProposalScenarioAPI()
        let command = PendingGoalProposalCommand(proposalID: "proposal-1", command: GoalProposalCommand(action: .apply), state: .sending)
        let store = ProposalScenarioStore(snapshot: try ProposalScenarioValues.snapshot(proposal: true, commands: [command]))
        let (model, _) = try await makeModel(api, store: store)
        defer { model.signOut() }
        XCTAssertEqual(model.proposalCommands["proposal-1"]?.state, .unconfirmed)
        let commands = await api.recordedCommands()
        XCTAssertTrue(commands.isEmpty)
    }

    @MainActor
    func testDisabledCapabilityDoesNotSendProposalAsOrdinaryChat() async throws {
        let api = ProposalScenarioAPI()
        await api.setEnabled(false)
        let (model, _) = try await makeModel(api)
        defer { model.signOut() }
        await model.sendGoalProposal("不要降级普通聊天")
        let generations = await api.recordedGenerations()
        let ordinary = await api.ordinaryCount()
        XCTAssertTrue(generations.isEmpty)
        XCTAssertEqual(ordinary, 0)
    }

    @MainActor
    func testUnacknowledgedProposalKeepsIntentAndGoalAcrossRestart() async throws {
        let api = ProposalScenarioAPI()
        let pending = PendingMessage(conversationID: "proposal-conv", clientRequestID: "frozen-request", text: "固定草案请求",
            createdAt: ProposalScenarioValues.time, goalID: "original-goal", kind: "goal_proposal")
        let snapshot = CachedSnapshot(savedAt: ProposalScenarioValues.time,
            conversations: try [ProposalScenarioValues.conversation()], selectedConversationID: "proposal-conv", pendingMessages: [pending])
        let (model, _) = try await makeModel(api, store: ProposalScenarioStore(snapshot: snapshot))
        defer { model.signOut() }
        await model.retryPending(pending)
        let requests = await api.recordedGenerations()
        XCTAssertEqual(requests.first?.clientRequestId, "frozen-request")
        XCTAssertEqual(requests.first?.goalId, "original-goal")
        XCTAssertEqual(requests.first?.text, "固定草案请求")
        let ordinary = await api.ordinaryCount()
        XCTAssertEqual(ordinary, 0)
    }

    @MainActor
    func testProposalOnlyCapabilityCanAssociateExistingGoalWithoutEnablingQuestions() async throws {
        let api = ProposalScenarioAPI()
        await api.setQuestionsEnabled(false)
        await api.setExistingGoal(true)
        let (model, _) = try await makeModel(api)
        defer { model.signOut() }
        XCTAssertFalse(model.supportsGoalQuestions)
        XCTAssertTrue(model.supportsGoalAssociation)
        await model.chatAboutGoal("saved-goal")
        XCTAssertEqual(model.associatedGoalID, "saved-goal")
        XCTAssertTrue(model.canGenerateGoalProposal)
        await model.send("仍不可发送目标问答")
        let ordinaryBefore = await api.ordinaryCount()
        XCTAssertEqual(ordinaryBefore, 0)
        await model.sendGoalProposal("为现有目标提出变更")
        let generated = await api.recordedGenerations()
        XCTAssertEqual(generated.count, 1)
        XCTAssertEqual(generated.first?.goalId, "saved-goal")
        XCTAssertEqual(model.runRecords.last?.kind, "goal_proposal")
    }

    @MainActor
    func testPollingPreservesFrozenGoalAssociationIncludingNil() async throws {
        for (savedGoalID, returnedGoalID, shouldAccept) in [
            (nil as String?, "unexpected-goal" as String?, false),
            ("saved-goal" as String?, nil as String?, false),
            ("saved-goal" as String?, "saved-goal" as String?, true),
        ] {
            let api = ProposalScenarioAPI()
            await api.setPolledGoalID(returnedGoalID)
            let snapshot = CachedSnapshot(savedAt: ProposalScenarioValues.time,
                conversations: try [ProposalScenarioValues.conversation()], selectedConversationID: "proposal-conv",
                runRecords: [RunRecord(runID: "proposal-run", conversationID: "proposal-conv", messageID: "proposal-message",
                    status: .queued, goalID: savedGoalID, kind: "goal_proposal")])
            let (model, store) = try await makeModel(api, store: ProposalScenarioStore(snapshot: snapshot))
            defer { model.signOut() }
            await model.setApplicationActive(true)
            await model.refreshRunStates()
            let record = try XCTUnwrap(model.runRecords.first)
            XCTAssertEqual(record.goalID, savedGoalID)
            XCTAssertEqual(record.status, shouldAccept ? .completed : .queued)
            XCTAssertEqual(record.pollingError == nil, shouldAccept)
            XCTAssertEqual(try store.loadSnapshot()?.runRecords.first?.goalID, savedGoalID)
        }
    }

    @MainActor
    func testFirstConfirmationRequiresMatchingCompleteFrozenPreview() async throws {
        for (updateTask, revision, truncated, includeTask, shouldConfirm) in [
            (false, 6, [String](), true, false),
            (false, 7, ["goal.description"], true, false),
            (false, 7, ["tasks.preview-task.description"], true, true),
            (true, 7, ["tasks.preview-task.title"], true, false),
            (true, 7, [String](), false, false),
            (true, 7, ["tasks.preview-task.resultNote"], true, true),
        ] {
            let api = ProposalScenarioAPI()
            let store = ProposalScenarioStore(snapshot: try ProposalScenarioValues.linkedSnapshot(
                updateTask: updateTask, contextRevision: revision, truncated: truncated, includeTask: includeTask))
            let (model, _) = try await makeModel(api, store: store)
            defer { model.signOut() }
            let proposal = try XCTUnwrap(model.goalProposals["proposal-run"])
            XCTAssertEqual(model.canConfirmGoalProposal(proposal), shouldConfirm,
                "revision=\(revision), truncated=\(truncated), task=\(includeTask)")
            if !shouldConfirm {
                let saved = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
                XCTAssertFalse(saved)
                let commands = await api.recordedCommands()
                XCTAssertTrue(commands.isEmpty)
                XCTAssertTrue(model.proposalCommands.isEmpty)
            }
        }
    }

    @MainActor
    func testUnconfirmedLinkedCommandCanRecoverWithoutOriginalPreview() async throws {
        let api = ProposalScenarioAPI()
        let command = PendingGoalProposalCommand(proposalID: "proposal-1",
            command: GoalProposalCommand(commandId: "linked-original-command", action: .apply), state: .unconfirmed)
        let snapshot = try ProposalScenarioValues.linkedSnapshot(commands: [command], includeContext: false)
        await api.setProposal(try XCTUnwrap(snapshot.proposalCache.proposals.first))
        let store = ProposalScenarioStore(snapshot: snapshot)
        let (model, _) = try await makeModel(api, store: store)
        defer { model.signOut() }
        let proposal = try XCTUnwrap(model.goalProposals["proposal-run"])
        XCTAssertFalse(model.canConfirmGoalProposal(proposal))
        let recovered = await model.submitGoalProposal("proposal-run", action: .apply, identity: model.cacheIdentityKey)
        XCTAssertTrue(recovered)
        let sent = await api.recordedCommands()
        XCTAssertEqual(sent, [command.command], "恢复已有命令不需要重新构造预览或幂等键")
    }

    @MainActor
    private func makeModel(_ api: ProposalScenarioAPI, proposal: Bool = false, store: ProposalScenarioStore? = nil) async throws -> (AppModel, ProposalScenarioStore) {
        let store = try store ?? ProposalScenarioStore(snapshot: ProposalScenarioValues.snapshot(proposal: proposal))
        let model = AppModel(serverURL: ProposalScenarioValues.url, api: api,
            credentials: ProposalScenarioCredentials(try ProposalScenarioValues.session()), store: store)
        await model.bootstrap()
        await model.setApplicationActive(false)
        await model.refreshGoals()
        return (model, store)
    }
}

private actor ProposalScenarioAPI: POSAPI {
    private var enabled = true
    private var questionsEnabled = true
    private var hasExistingGoal = false
    private var loseAck = false
    private var rejectApply = false
    private var holdCommand = false
    private var gate: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var commands: [GoalProposalCommand] = []
    private var generations: [GoalProposalRequest] = []
    private var receipts: [String: GoalProposalCommandResult] = [:]
    private var applications = 0
    private var ordinary = 0
    private var status = "pending"
    private var polledGoalID: String?
    private var providedProposal: GoalProposal?
    func setProposal(_ value: GoalProposal) { providedProposal = value }
    func setPolledGoalID(_ value: String?) { polledGoalID = value }
    func setEnabled(_ value: Bool) { enabled = value }
    func setQuestionsEnabled(_ value: Bool) { questionsEnabled = value }
    func setExistingGoal(_ value: Bool) { hasExistingGoal = value }
    func setLoseCommandAck(_ value: Bool) { loseAck = value }
    func setRejectApply(_ value: Bool) { rejectApply = value }
    func holdNextCommand() { holdCommand = true }
    func waitForCommand() async {
        if gate != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func releaseCommand() { gate?.resume(); gate = nil }
    func recordedCommands() -> [GoalProposalCommand] { commands }
    func recordedGenerations() -> [GoalProposalRequest] { generations }
    func applicationCount() -> Int { applications }
    func ordinaryCount() -> Int { ordinary }
    func health() async throws -> HealthResponse {
        try ProposalScenarioValues.decode(["ok": true, "service": "personal-os-cloud", "protocolVersion": 2])
    }
    func pair(secret: String, _ request: PairRequest) async throws -> AuthSession { try ProposalScenarioValues.session() }
    func me(_ session: AuthSession) async throws -> DeviceInfo { session.device }
    func createConversation(_ session: AuthSession, title: String?) async throws -> Conversation { try ProposalScenarioValues.conversation() }
    func conversations(_ session: AuthSession) async throws -> [Conversation] { try [ProposalScenarioValues.conversation()] }
    func messages(_ session: AuthSession, conversationID: String, after: Int, waitSeconds: Int) async throws -> MessagePage {
        if waitSeconds > 0 { try await Task.sleep(nanoseconds: 60_000_000_000) }
        return try ProposalScenarioValues.decode(["messages": [], "nextCursor": after])
    }
    func sendMessage(_ session: AuthSession, conversationID: String, _ request: SendMessageRequest) async throws -> SendMessageAck {
        ordinary += 1
        throw POSAPIError.decoding("unexpected ordinary send")
    }
    func run(_ session: AuthSession, runID: String) async throws -> Run {
        try ProposalScenarioValues.decode(["id": runID, "conversationId": "proposal-conv", "messageId": "proposal-message",
            "status": "completed", "kind": "goal_proposal", "goalId": polledGoalID as Any? ?? NSNull()])
    }
    func cancelRun(_ session: AuthSession, runID: String) async throws -> Run { try await run(session, runID: runID) }
    func capabilities(_ session: AuthSession) async throws -> POSCapabilities {
        POSCapabilities(goalsTasksVersion: 1, goalQuestionsVersion: questionsEnabled ? 1 : 0, goalProposalsVersion: enabled ? 1 : 0)
    }
    func goals(_ session: AuthSession, status: GoalStatus) async throws -> [Goal] {
        guard hasExistingGoal, status == .active else { return [] }
        return try [ProposalScenarioValues.detail().goal]
    }
    func goal(_ session: AuthSession, goalID: String) async throws -> GoalDetail { try ProposalScenarioValues.detail() }
    func generateGoalProposal(_ session: AuthSession, conversationID: String, _ request: GoalProposalRequest) async throws -> SendMessageAck {
        generations.append(request)
        return try ProposalScenarioValues.decode(["message": ["id": "proposal-message", "conversationId": conversationID,
            "role": "user", "text": request.text, "clientRequestId": request.clientRequestId, "seq": 1, "createdAt": ProposalScenarioValues.time],
            "run": ["id": "proposal-run", "conversationId": conversationID, "messageId": "proposal-message", "status": "completed",
                "goalId": request.goalId as Any? ?? NSNull(), "kind": "goal_proposal"], "created": true])
    }
    func goalProposal(_ session: AuthSession, runID: String) async throws -> GoalProposal? {
        try ProposalScenarioValues.proposal(status: status)
    }
    func commandGoalProposal(_ session: AuthSession, proposalID: String, _ command: GoalProposalCommand) async throws -> GoalProposalCommandResult {
        commands.append(command)
        if holdCommand {
            holdCommand = false
            await withCheckedContinuation { continuation in
                gate = continuation
                for waiter in waiters { waiter.resume() }; waiters = []
            }
        }
        if let result = receipts[command.commandId] { return result }
        if command.action == .apply && rejectApply { throw POSAPIError.conflict("proposal_stale") }
        if command.action == .apply { applications += 1; status = "applied" } else { status = "dismissed" }
        var proposalObject = try XCTUnwrap(try ProposalScenarioValues.object(providedProposal ?? ProposalScenarioValues.proposal()) as? [String: Any])
        proposalObject["status"] = status
        proposalObject["appliedGoalId"] = command.action == .apply ? "saved-goal" as Any : NSNull()
        let result: GoalProposalCommandResult = try ProposalScenarioValues.decode([
            "proposal": proposalObject,
            "goalView": command.action == .apply ? ProposalScenarioValues.object(ProposalScenarioValues.detail()) : NSNull(), "created": true])
        receipts[command.commandId] = result
        if loseAck { loseAck = false; throw POSAPIError.transport("ack lost after commit") }
        return result
    }
}

private enum ProposalScenarioValues {
    static let url = URL(string: "https://proposals.invalid")!
    static let time = "2026-11-27T08:00:00Z"
    static func decode<T: Decodable>(_ value: Any) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }
    static func object<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
    static func session() throws -> AuthSession {
        try decode(["token": "test-token", "device": ["id": "proposal-device", "name": "iPhone", "role": "client", "createdAt": time]])
    }
    static func conversation() throws -> Conversation {
        try decode(["id": "proposal-conv", "ownerId": "default", "title": "草案", "createdAt": time, "updatedAt": time])
    }
    static func proposal(status: String = "pending") throws -> GoalProposal {
        try decode(["id": "proposal-1", "runId": "proposal-run", "conversationId": "proposal-conv", "goalId": NSNull(),
            "baseViewRevision": NSNull(), "status": status, "appliedGoalId": status == "applied" ? "saved-goal" as Any : NSNull(),
            "document": ["summary": "建议创建目标和任务", "goal": ["title": "明确目标", "description": NSNull(),
                "successCriteria": NSNull(), "targetDate": NSNull()],
                "tasks": [["action": "create", "title": "第一步", "description": NSNull(), "dueDate": NSNull()]]],
            "createdAt": time, "updatedAt": time])
    }
    static func detail() throws -> GoalDetail {
        try decode(["goal": ["id": "saved-goal", "title": "明确目标", "status": "active", "revision": 1, "createdAt": time, "updatedAt": time],
            "tasks": [], "summary": ["completedTasks": 0, "activeTasks": 0, "blockedTasks": 0, "canceledTasks": 0],
            "viewRevision": 1, "asOf": time])
    }
    static func linkedSnapshot(updateTask: Bool = false, contextRevision: Int = 7, truncated: [String] = [],
                               includeTask: Bool = true, commands: [PendingGoalProposalCommand] = [],
                               includeContext: Bool = true) throws -> CachedSnapshot {
        let oldTask: [String: Any] = ["id": "preview-task", "goalId": "saved-goal", "title": "原任务", "description": "原说明",
            "dueDate": NSNull(), "status": "todo", "revision": 1, "createdAt": time, "updatedAt": time]
        let fields: [String: Any] = ["title": "更新目标", "description": NSNull(), "successCriteria": NSNull(), "targetDate": NSNull()]
        let taskUpdate: [String: Any] = ["action": "update", "taskId": "preview-task", "title": "更新任务",
            "description": NSNull(), "dueDate": NSNull()]
        var proposalObject = try object(proposal()) as! [String: Any]
        proposalObject["goalId"] = "saved-goal"
        proposalObject["baseViewRevision"] = 7
        proposalObject["document"] = ["summary": "调整现有内容", "goal": updateTask ? NSNull() as Any : fields,
            "tasks": updateTask ? [taskUpdate] : []]
        let linkedProposal: GoalProposal = try decode(proposalObject)
        let context: GoalQuestionContext = try decode(["runId": "proposal-run", "goalId": "saved-goal",
            "goal": object(detail().goal), "viewRevision": contextRevision, "asOf": time,
            "summary": object(detail().summary), "includedTasks": includeTask ? [["task": oldTask, "progressEntries": []]] : [],
            "omissions": ["taskCount": includeTask ? 0 : 1, "progressEntryCount": 0, "truncatedFields": truncated, "reasons": []]])
        return CachedSnapshot(savedAt: time, conversations: try [conversation()], selectedConversationID: "proposal-conv",
            runRecords: [RunRecord(runID: "proposal-run", conversationID: "proposal-conv", messageID: "proposal-message",
                status: .completed, goalID: "saved-goal", kind: "goal_proposal")],
            goalCache: GoalCache(contexts: includeContext ? [context] : []),
            proposalCache: GoalProposalCache(proposals: [linkedProposal], pendingCommands: commands))
    }

    static func snapshot(proposal: Bool = false, commands: [PendingGoalProposalCommand] = []) throws -> CachedSnapshot {
        CachedSnapshot(savedAt: time, conversations: try [conversation()], selectedConversationID: "proposal-conv",
            runRecords: proposal ? [RunRecord(runID: "proposal-run", conversationID: "proposal-conv", messageID: "proposal-message",
                status: .completed, kind: "goal_proposal")] : [],
            proposalCache: GoalProposalCache(proposals: proposal ? try [self.proposal()] : [], pendingCommands: commands))
    }
}

private final class ProposalScenarioCredentials: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: AuthSession?
    init(_ value: AuthSession) { self.value = value }
    func load() throws -> AuthSession? { lock.lock(); defer { lock.unlock() }; return value }
    func save(_ value: AuthSession) throws { lock.lock(); defer { lock.unlock() }; self.value = value }
    func clear() throws { lock.lock(); defer { lock.unlock() }; value = nil }
}

private final class ProposalScenarioStore: SnapshotStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: CachedSnapshot?
    private var failWrites = false
    init(snapshot: CachedSnapshot?) { value = snapshot }
    func setFailWrites(_ value: Bool) { lock.lock(); defer { lock.unlock() }; failWrites = value }
    func loadSnapshot() throws -> CachedSnapshot? { lock.lock(); defer { lock.unlock() }; return value }
    func saveSnapshot(_ value: CachedSnapshot) throws {
        lock.lock(); defer { lock.unlock() }
        if failWrites { throw POSAPIError.transport("disk full") }
        self.value = try JSONDecoder().decode(CachedSnapshot.self, from: JSONEncoder().encode(value))
    }
}
