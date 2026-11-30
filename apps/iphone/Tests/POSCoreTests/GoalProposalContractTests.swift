import Foundation
import XCTest
import POSCore

final class GoalProposalContractTests: XCTestCase {
    override func setUp() { super.setUp(); XCTAssertTrue(URLProtocolStubRegistry.shared.reset()) }
    override func tearDown() async throws {
        do {
            try await URLProtocolStubRegistry.shared.invalidateSessions()
        } catch {
            try await super.tearDown()
            throw error
        }
        XCTAssertTrue(URLProtocolStubRegistry.shared.reset())
        try await super.tearDown()
    }

    func testStrictDocumentDecodesNewAndExistingGoalShapes() throws {
        let create = try Fixtures.decode(GoalProposal.self, from: Wire.newProposal)
        XCTAssertNil(create.goalId)
        XCTAssertNil(create.baseViewRevision)
        XCTAssertEqual(create.document.goal?.title, "明确目标")
        XCTAssertEqual(create.document.tasks.map(\.action), [.create])

        let update = try Fixtures.decode(GoalProposal.self, from: Wire.updateProposal)
        XCTAssertEqual(update.goalId, "goal-1")
        XCTAssertEqual(update.baseViewRevision, 7)
        XCTAssertNil(update.document.goal)
        XCTAssertEqual(update.document.tasks.first?.taskId, "task-1")
    }

    func testStrictDocumentRejectsUnknownKeysMissingNullableFieldsAndUnknownActions() {
        let invalid = [
            Wire.newProposal.replacingOccurrences(of: #""summary":"建议""#, with: #""summary":"建议","extra":true"#),
            Wire.newProposal.replacingOccurrences(of: #""description":null,"successCriteria""#, with: #""successCriteria""#),
            Wire.newProposal.replacingOccurrences(of: #""action":"create""#, with: #""action":"delete""#),
            Wire.newProposal.replacingOccurrences(of: #""dueDate":null"#, with: #""dueDate":"2027-02-29""#),
            Wire.updateProposal.replacingOccurrences(of: #""taskId":"task-1""#, with: #""taskId":"task/1""#)
        ]
        for (index, json) in invalid.enumerated() {
            XCTAssertNotEqual(json, index == 4 ? Wire.updateProposal : Wire.newProposal, "非法夹具 \(index) 必须改变原文")
            XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: json), "非法夹具 \(index)")
        }
    }

    func testStrictDocumentRejectsInvalidShapeLimitsAndEmptyChanges() throws {
        let elevenTasks = Array(repeating: Wire.createTask, count: 11).joined(separator: ",")
        let tooMany = Wire.newProposal.replacingOccurrences(of: "\(Wire.createTask)]", with: "\(elevenTasks)]")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: tooMany))
        let empty = Wire.updateProposal.replacingOccurrences(of: "\(Wire.updateTask)]", with: "]")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: empty))
        let oversizedSummary = String(repeating: "x", count: 501)
        let oversized = Wire.newProposal.replacingOccurrences(of: "建议", with: oversizedSummary)
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: oversized))
        let oversizedTaskTitle = Wire.newProposal.replacingOccurrences(
            of: #""title":"第一步""#, with: "\"title\":\"\(String(repeating: "x", count: 16_001))\"")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: oversizedTaskTitle))
        let invalidTimestamp = Wire.newProposal.replacingOccurrences(of: "2026-11-27T00:00:00Z", with: "yesterday")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: invalidTimestamp))
    }

    func testStrictDocumentRejectsDuplicateUpdatedTaskIDs() {
        let two = "\(Wire.updateTask),\(Wire.updateTask)"
        let duplicate = Wire.updateProposal.replacingOccurrences(of: "\(Wire.updateTask)]", with: "\(two)]")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: duplicate))
    }

    func testProposalRequiresVersionForExistingGoalAndAppliedGoalMarker() {
        let missingRevision = Wire.updateProposal.replacingOccurrences(of: #""baseViewRevision":7"#, with: #""baseViewRevision":null"#)
        XCTAssertNotEqual(missingRevision, Wire.updateProposal, "缺版本夹具必须改变原始合法 JSON")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: missingRevision))
        let pendingAppliedID = Wire.newProposal.replacingOccurrences(of: #""appliedGoalId":null"#, with: #""appliedGoalId":"goal-1""#)
        XCTAssertNotEqual(pendingAppliedID, Wire.newProposal, "非法终态夹具必须改变原始合法 JSON")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: pendingAppliedID))
        let createUpdate = Wire.newProposal.replacingOccurrences(of: #""action":"create""#, with: #""action":"update","taskId":"task-1""#)
        XCTAssertThrowsError(try Fixtures.decode(GoalProposal.self, from: createUpdate))
    }

    func testGoalProposalCommandResultRequiresAtomicAppliedViewOrDismissalNull() throws {
        let applied = try Fixtures.decode(GoalProposalCommandResult.self, from: Wire.appliedResult)
        XCTAssertEqual(applied.proposal.status, .applied)
        XCTAssertEqual(applied.goalView?.goal.id, "goal-1")
        XCTAssertTrue(applied.created)
        let appliedWithoutView = Wire.appliedResult.replacingOccurrences(
            of: "\"goalView\":\(Wire.goalView)", with: "\"goalView\":null")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalCommandResult.self, from: appliedWithoutView))
        let dismissedWithView = Wire.dismissedResult.replacingOccurrences(of: "\"goalView\":null", with: "\"goalView\":{}")
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalCommandResult.self, from: dismissedWithView))
    }

    func testProposalCacheRoundTripPreservesPendingCommandForExactRetry() throws {
        let pending = PendingGoalProposalCommand(proposalID: "proposal-1",
            command: GoalProposalCommand(commandId: "stable-command", action: .apply), state: .unconfirmed,
            error: "结果未确认")
        let cache = GoalProposalCache(proposals: [try Fixtures.decode(GoalProposal.self, from: Wire.newProposal)],
            pendingCommands: [pending])
        let restored = try JSONDecoder().decode(GoalProposalCache.self, from: JSONEncoder().encode(cache))
        XCTAssertEqual(restored, cache)
        XCTAssertEqual(restored.pendingCommands.first?.command.commandId, "stable-command")
        XCTAssertEqual(restored.pendingCommands.first?.command.action, .apply)
        XCTAssertEqual(restored.pendingCommands.first?.state, .unconfirmed)
    }

    func testRequestUsesProposalIntentAndDoesNotRequireGoalQuestionCapability() throws {
        let request = GoalProposalRequest(clientRequestId: "request-1", text: "拆解目标", goalId: "goal-1")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(object["clientRequestId"] as? String, "request-1")
        XCTAssertEqual(object["text"] as? String, "拆解目标")
        XCTAssertEqual(object["goalId"] as? String, "goal-1")
        let capabilities = try Fixtures.decode(POSCapabilities.self,
            from: #"{"goalsTasksVersion":1,"goalQuestionsVersion":0,"goalProposalsVersion":1}"#)
        XCTAssertTrue(capabilities.supportsGoalProposals)
        XCTAssertFalse(capabilities.supportsGoalQuestions)
    }

    func testRequestAndCommandDecodingRejectsUnknownFieldsAndInvalidIdempotencyKeys() {
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalRequest.self,
            from: #"{"clientRequestId":"r1","text":"草案","unexpected":true}"#))
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalRequest.self,
            from: #"{"clientRequestId":" ","text":"草案"}"#))
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalCommand.self,
            from: #"{"commandId":"c1","action":"replace"}"#))
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalCommand.self,
            from: #"{"commandId":"c1","action":"apply","goalId":"goal-1"}"#))
        XCTAssertThrowsError(try Fixtures.decode(GoalProposalCommand.self,
            from: #"{"commandId":" ","action":"dismiss"}"#))
    }

    func testGenerateGoalProposalUsesDedicatedRouteAndValidatesIntentMarker() async throws {
        URLProtocolStubRegistry.shared.setHandler { _ in .json(201, Wire.proposalAck) }
        let request = GoalProposalRequest(clientRequestId: "proposal-request", text: "拆解目标", goalId: "goal-1")
        let ack = try await makeStubAPI().generateGoalProposal(Fixtures.session(), conversationID: "conv-1", request)
        XCTAssertEqual(ack.run.kind, "goal_proposal")
        let http = try XCTUnwrap(URLProtocolStubRegistry.shared.requests.first)
        XCTAssertEqual(http.stubPath, "/v2/conversations/conv-1/goal-proposals")
        XCTAssertEqual(http.httpMethod, "POST")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(http.stubBody)) as? [String: Any])
        XCTAssertEqual(body["clientRequestId"] as? String, "proposal-request")
        XCTAssertEqual(body["goalId"] as? String, "goal-1")
        XCTAssertNil(body["action"], "生成草案请求不能携带确认动作")
    }

    func testGenerateGoalProposalRejectsWrongIntentMarker() async throws {
        URLProtocolStubRegistry.shared.setHandler { _ in
            .json(201, Wire.proposalAck.replacingOccurrences(of: #""kind":"goal_proposal""#, with: #""kind":"ordinary""#))
        }
        let request = GoalProposalRequest(clientRequestId: "proposal-request", text: "拆解目标", goalId: "goal-1")
        do {
            _ = try await makeStubAPI().generateGoalProposal(Fixtures.session(), conversationID: "conv-1", request)
            XCTFail("wrong intent marker must be rejected")
        } catch let error as POSAPIError {
            guard case .decoding = error else { return XCTFail("expected decoding error, got \(error)") }
        }
    }

    func testProposalReceiptRejectsMalformedAtomicGoalView() async throws {
        let task = #"{"id":"task-1","goalId":"goal-1","title":"保存任务","status":"todo","revision":1,"createdAt":"2026-11-27T00:00:00Z","updatedAt":"2026-11-27T00:00:00Z"}"#
        let invalidViews = [
            Wire.goalView.replacingOccurrences(of: #""tasks":[]"#, with: "\"tasks\":[\(task),\(task)]"),
            Wire.goalView.replacingOccurrences(of: #""tasks":[]"#, with: "\"tasks\":[\(task.replacingOccurrences(of: "goal-1", with: "foreign-goal"))]"),
            Wire.goalView.replacingOccurrences(of: #""viewRevision":1"#, with: #""viewRevision":0"#),
            Wire.goalView.replacingOccurrences(of: #""activeTasks":0"#, with: #""activeTasks":1"#),
        ]
        for view in invalidViews {
            let response = Wire.appliedResult.replacingOccurrences(of: Wire.goalView, with: view)
            URLProtocolStubRegistry.shared.setHandler { _ in .json(200, response) }
            do {
                _ = try await makeStubAPI().commandGoalProposal(Fixtures.session(), proposalID: "proposal-1",
                    GoalProposalCommand(commandId: "verify-view", action: .apply))
                XCTFail("畸形保存视图不能作为已确认回执返回")
            } catch let error as POSAPIError {
                guard case .decoding = error else { return XCTFail("expected decoding error, got \(error)") }
            }
        }
    }

    func testProposalReadAndCommandUseDedicatedEndpointsAndOneWholeDocumentCommand() async throws {
        URLProtocolStubRegistry.shared.setHandler { request in
            if request.stubPath.hasSuffix("/goal-proposal") {
                return .json(200, "{\"proposal\":\(Wire.newProposal)}")
            }
            return .json(200, Wire.appliedResult)
        }
        let api = makeStubAPI()
        let fetched = try await api.goalProposal(Fixtures.session(), runID: "run-1")
        let proposal = try XCTUnwrap(fetched)
        XCTAssertEqual(proposal.id, "proposal-1")
        let result = try await api.commandGoalProposal(Fixtures.session(), proposalID: "proposal-1",
            GoalProposalCommand(commandId: "apply-once", action: .apply))
        XCTAssertEqual(result.proposal.status, .applied)
        let requests = URLProtocolStubRegistry.shared.requests
        XCTAssertEqual(requests.map(\.stubPath), ["/v2/runs/run-1/goal-proposal", "/v2/goal-proposals/proposal-1/commands"])
        XCTAssertEqual(requests.last?.httpMethod, "POST")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.stubBody)) as? [String: Any])
        XCTAssertEqual(body["commandId"] as? String, "apply-once")
        XCTAssertEqual(body["action"] as? String, "apply")
        XCTAssertEqual(Set(body.keys), ["commandId", "action"], "确认是一次性整份草案命令，不拆成业务实体写入")
    }
}

private enum Wire {
    static let createTask = #"{"action":"create","title":"第一步","description":null,"dueDate":null}"#
    static let updateTask = #"{"action":"update","taskId":"task-1","title":"改进","description":null,"dueDate":"2027-01-31"}"#
    static let newProposal = #"{"id":"proposal-1","runId":"run-1","conversationId":"conv-1","goalId":null,"baseViewRevision":null,"document":{"summary":"建议","goal":{"title":"明确目标","description":null,"successCriteria":null,"targetDate":"2027-01-31"},"tasks":[{"action":"create","title":"第一步","description":null,"dueDate":null}]},"status":"pending","appliedGoalId":null,"createdAt":"2026-11-27T00:00:00Z","updatedAt":"2026-11-27T00:00:00Z"}"#
    static let updateProposal = #"{"id":"proposal-2","runId":"run-2","conversationId":"conv-1","goalId":"goal-1","baseViewRevision":7,"document":{"summary":"修改一个目标内任务","goal":null,"tasks":[{"action":"update","taskId":"task-1","title":"改进","description":null,"dueDate":"2027-01-31"}]},"status":"pending","appliedGoalId":null,"createdAt":"2026-11-27T00:00:00Z","updatedAt":"2026-11-27T00:00:00Z"}"#
    static let appliedProposal = #"{"id":"proposal-1","runId":"run-1","conversationId":"conv-1","goalId":null,"baseViewRevision":null,"document":{"summary":"建议","goal":{"title":"明确目标","description":null,"successCriteria":null,"targetDate":"2027-01-31"},"tasks":[{"action":"create","title":"第一步","description":null,"dueDate":null}]},"status":"applied","appliedGoalId":"goal-1","createdAt":"2026-11-27T00:00:00Z","updatedAt":"2026-11-27T00:00:00Z"}"#
    static let dismissedProposal = #"{"id":"proposal-1","runId":"run-1","conversationId":"conv-1","goalId":null,"baseViewRevision":null,"document":{"summary":"建议","goal":{"title":"明确目标","description":null,"successCriteria":null,"targetDate":"2027-01-31"},"tasks":[{"action":"create","title":"第一步","description":null,"dueDate":null}]},"status":"dismissed","appliedGoalId":null,"createdAt":"2026-11-27T00:00:00Z","updatedAt":"2026-11-27T00:00:00Z"}"#
    static let goalView = #"{"goal":{"id":"goal-1","ownerId":"default","title":"明确目标","description":null,"successCriteria":null,"targetDate":null,"status":"active","archivedFromStatus":null,"revision":1,"createdAt":"2026-11-27T00:00:00Z","updatedAt":"2026-11-27T00:00:00Z"},"tasks":[],"summary":{"completedTasks":0,"todoTasks":0,"inProgressTasks":0,"activeTasks":0,"blockedTasks":0,"canceledTasks":0,"completionPercent":null,"latestUpdatedAt":null},"viewRevision":1,"asOf":"2026-11-27T00:00:00Z"}"#
    static let appliedResult = "{\"proposal\":\(appliedProposal),\"goalView\":\(goalView),\"created\":true}"
    static let dismissedResult = "{\"proposal\":\(dismissedProposal),\"goalView\":null,\"created\":true}"
    static let proposalAck = "{\"message\":\(Fixtures.message(text: "拆解目标", conversationID: "conv-1", clientRequestID: "proposal-request")),\"run\":{\"id\":\"run-1\",\"conversationId\":\"conv-1\",\"messageId\":\"m1\",\"status\":\"queued\",\"goalId\":\"goal-1\",\"kind\":\"goal_proposal\"},\"created\":true}"
}
