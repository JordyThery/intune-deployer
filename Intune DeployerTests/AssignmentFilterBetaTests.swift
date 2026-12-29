import Foundation
import JTKit
import JTKitTestSupport
import Testing
@testable import Intune_Deployer

// Assignments of compliance policies and custom configurations go through
// Graph beta: v1.0 stores an assignment's filter but leaves it out when the
// assignment is read (checked live 2026-12-28), so the filter always looked
// missing. The objects themselves stay on v1.0.

private let tenantA = "aaaaaaaa-0000-4000-8000-00000000000a"
private let sourceID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
private let groupID = "99999999-0000-4000-8000-000000000001"
private let filterID = "77777777-0000-4000-8000-000000000002"

/// A made-up access token for a tenant (only its `tid` claim is read).
private func token(tid: String) -> String {
    func encode(_ object: [String: Any]) -> String {
        (try! JSONSerialization.data(withJSONObject: object)).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }
    return "\(encode(["alg": "none"])).\(encode(["tid": tid])).sig"
}

@MainActor
private func session(_ server: MockServer) -> TenantSession {
    let savedTenantGuard = TestRun.AttemptLog(fileURL: FileManager.default.temporaryDirectory
        .appending(path: "IntuneDeployerTests-guard-\(UUID().uuidString).jsonl"))
    return TenantSession(auth: AuthManager(underTest: .refuseAll(savedTenantGuard)), activityLog: ActivityLog(),
                         realTenantSession: server.session, tokenProvider: { _, _, _ in token(tid: tenantA) })
}

private func makeItem(_ relativePath: String, type: ItemType) -> InferredItem {
    let url = URL(filePath: "/tmp/fixture/\(relativePath)")
    return InferredItem(id: ItemIdentity.shortID(sourceID: sourceID, relativePath: relativePath), sourceID: sourceID,
                        relativePath: relativePath, fileURL: url, type: type,
                        displayName: url.deletingPathExtension().lastPathComponent, detectionReason: "test")
}

private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<250 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("the condition wasn't met in time")
}

/// An assignment as Graph returns it: to the group, with or without a filter.
private func remote(filter: String? = nil, mode: String = "include") -> AssignmentEntry {
    var target: [String: Any] = ["@odata.type": "#microsoft.graph.groupAssignmentTarget", "groupId": groupID]
    if let filter {
        target["deviceAndAppManagementAssignmentFilterId"] = filter
        target["deviceAndAppManagementAssignmentFilterType"] = mode
    }
    return AssignmentEntry(graph: ["id": "a1", "target": target])!
}

@Suite("Assignments of compliance policies and custom configurations go through beta")
struct AssignmentFilterBetaTests {

    /// The two kinds of item whose objects are on v1.0, with their file.
    static let cases: [(path: String, type: ItemType, collection: TenantCollection, file: String)] = [
        ("compliance/encryption.json", .compliancePolicy, .compliancePolicies, Fixtures.complianceJSON),
        ("profiles/dock.mobileconfig", .customConfiguration, .deviceConfigurations,
         Fixtures.mobileconfig.replacingOccurrences(of: "{{OrgName}}", with: "Lab")),
    ]

    @Test("Assignments are sent and read on beta for every collection; the two kinds of object stay on v1.0")
    func versions() {
        for collection in TenantCollection.allCases {
            #expect(collection.assignmentVersion == .beta, "\(collection)")
        }
        #expect(TenantCollection.compliancePolicies.version == .v1)
        #expect(TenantCollection.deviceConfigurations.version == .v1)
    }

    /// A Plan for one item, assigned to the group with the tenant's filter
    /// in include mode; the object is in the tenant as deployed (or with
    /// another name), with the given assignments.
    private func plan(_ index: Int, assignments: Set<AssignmentEntry>?, renamed: Bool = false) throws -> (Plan, TenantProfile) {
        let test = Self.cases[index]
        let item = makeItem(test.path, type: test.type)
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = [item.id]
        var target = AssignmentTarget(scope: .group, groupName: "Lab Macs")
        target.filterName = "Lab Filter"
        target.filterMode = .include
        profile.assignments[item.id] = AssignmentIntent(targets: [target])
        let built = try PayloadBuilder.build(item: item, fileData: Data(test.file.utf8), namingPrefix: profile.namingPrefix,
                                             variables: [:], profileID: profile.id)
        var body = built.body
        if renamed {
            var object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            object["displayName"] = "An older name"
            body = try JSONSerialization.data(withJSONObject: object)
        }
        let object = RemoteObject(id: "OBJ-1", displayName: renamed ? "An older name" : built.displayName,
                                  description: ItemIdentity.tag(forShortID: item.id, profileID: profile.id), body: body)
        let filter = RemoteObject(id: filterID, displayName: "Lab Filter", description: nil,
                                  body: Data(#"{"displayName":"Lab Filter","platform":"macOS"}"#.utf8))
        let plan = PlanEngine.makePlan(input: PlanInput(
            selectedItems: [.init(item: item, fileData: Data(test.file.utf8))], profile: profile,
            existingObjects: [test.collection: [object], .assignmentFilters: [filter]],
            groups: ["Lab Macs": .found(id: groupID, isDynamic: false)], knownSettingDefinitionIDs: nil,
            existingAssignments: assignments.map { ["obj-1": $0] } ?? [:]))
        #expect(!plan.hasErrors, "\(plan.errors.map(\.message))")
        return (plan, profile)
    }

    @Test("An unchanged item whose assignment lost its filter: Plan has an assignment to send", arguments: 0..<2)
    func lostFilterUnchanged(index: Int) throws {
        let (plan, _) = try plan(index, assignments: [remote()])
        let action = try #require(plan.actions.first)
        #expect(action.kind == .unchanged, "\(action.kind)")
        #expect(!action.assignmentsUpToDate)
        #expect(action.sendsAssignments)
        #expect(ApplyConfirmation.hasWork(plan, deletions: 0))
        #expect(ApplyConfirmation.canApply(plan, deletions: 0, isPlanning: false, isApplying: false))
        #expect(ApplyConfirmation.summary(plan, deletions: 0) == "0 creates, 0 updates, 1 assignment")
    }

    @Test("A changed item whose assignment lost its filter: the update and the assignment", arguments: 0..<2)
    func lostFilterChanged(index: Int) throws {
        let (plan, _) = try plan(index, assignments: [remote()], renamed: true)
        let action = try #require(plan.actions.first)
        guard case .update = action.kind else { Issue.record("\(action.kind)"); return }
        #expect(action.sendsAssignments)
        #expect(ApplyConfirmation.summary(plan, deletions: 0) == "0 creates, 1 update, 1 assignment")
    }

    @Test("The filter in another mode, or another filter, is sent again; the same filter isn't", arguments: 0..<2)
    func otherFilters(index: Int) throws {
        #expect(try plan(index, assignments: [remote(filter: filterID, mode: "exclude")]).0.actions.first?.sendsAssignments == true)
        #expect(try plan(index, assignments: [remote(filter: "66666666-0000-4000-8000-000000000003")]).0.actions.first?.sendsAssignments == true)
        let (same, _) = try plan(index, assignments: [remote(filter: filterID.uppercased())])
        #expect(same.actions.first?.sendsAssignments == false)
        #expect(!ApplyConfirmation.hasWork(same, deletions: 0), "Everything is already up to date")
    }

    @Test("The row of an unchanged item says that its assignment differs, and that Apply sends it again", arguments: 0..<2)
    func differsNote(index: Int) throws {
        let (differs, _) = try plan(index, assignments: [remote()])
        let action = try #require(differs.actions.first)
        #expect(action.assignmentsRead)
        let note = try #require(action.assignmentNote)
        #expect(note == .differs)
        #expect(note.text == "Assignment differs")
        #expect(note.help.contains("Apply sends its assignments again"))
        #expect(ApplyConfirmation.countLine(differs) == "0 create · 0 update · 1 unchanged · 1 assignment · 0 orphaned")
        // assigned to nothing in the tenant: read, and different
        #expect(try plan(index, assignments: []).0.actions.first?.assignmentNote == .differs)
    }

    @Test("Assignments that couldn't be read aren't said to differ, and are counted as sent", arguments: 0..<2)
    func unreadNote(index: Int) throws {
        let (unread, _) = try plan(index, assignments: nil)
        let action = try #require(unread.actions.first)
        #expect(action.kind == .unchanged)
        #expect(action.sendsAssignments)
        #expect(!action.assignmentsRead)
        let note = try #require(action.assignmentNote)
        #expect(note == .unread)
        #expect(note.text == "Assignments couldn’t be read and will be sent again")
        #expect(note.help.contains("Apply sends its assignments again"))
        #expect(!note.text.contains("differ") && !note.help.contains("but its assignments in Intune differ"))
        #expect(ApplyConfirmation.countLine(unread) == "0 create · 0 update · 1 unchanged · 1 assignment · 0 orphaned")
    }

    @Test("No line on a row with nothing to send, or on an update, whose row already says that something is done", arguments: 0..<2)
    func noNote(index: Int) throws {
        let (same, _) = try plan(index, assignments: [remote(filter: filterID)])
        #expect(same.actions.first?.assignmentNote == nil)
        #expect(ApplyConfirmation.countLine(same) == "0 create · 0 update · 1 unchanged · 0 orphaned")
        let (update, _) = try plan(index, assignments: [remote()], renamed: true)
        #expect(update.actions.first?.sendsAssignments == true)
        #expect(update.actions.first?.assignmentNote == nil)
        #expect(ApplyConfirmation.countLine(update) == "0 create · 1 update · 0 unchanged · 1 assignment · 0 orphaned")
    }

    @MainActor
    @Test("A refused read, or an assignment without a target, counts as not read", arguments: 0..<2, [false, true])
    func planCannotRead(index: Int, answersOddly: Bool) async throws {
        let test = Self.cases[index]
        let root = try Fixtures.makeTree(files: [test.path: test.file])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SourceStore(folder: FileManager.default.temporaryDirectory
            .appending(path: "IntuneDeployerTests-beta-\(UUID().uuidString)", directoryHint: .isDirectory))
        store.addLocalFolder(at: root)
        try await waitUntil { store.items(for: Set(store.sources.map(\.id))).count == 1 && store.scanningSourceIDs.isEmpty }
        let item = try #require(store.items(for: Set(store.sources.map(\.id))).first)
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = [item.id]
        profile.assignments[item.id] = AssignmentIntent(targets: [AssignmentTarget(scope: .allUsers)])
        let built = try PayloadBuilder.build(item: item, fileData: Data(test.file.utf8), namingPrefix: profile.namingPrefix,
                                             variables: [:], profileID: profile.id)
        var body = try #require(try JSONSerialization.jsonObject(with: built.body) as? [String: Any])
        body["id"] = "obj-1"
        let object = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let list = "/v1.0/\(test.collection.listPath)"
        let server = MockServer { request in
            let path = request.path
            if path.contains("/obj-1"), path.hasPrefix("/beta") {
                // what is meant is there, next to an entry the app can't read
                return answersOddly
                    ? .json(200, ##"{"value":[{"id":"a1","target":{"@odata.type":"#microsoft.graph.allLicensedUsersAssignmentTarget"}},{"id":"a2"}]}"##)
                    : .json(403, #"{"error":{"code":"Forbidden","message":"No"}}"#)
            }
            if path == list { return .json(200, "{\"value\":[\(object)]}") }
            if path == "\(list)/obj-1" { return .json(200, object) }
            return .json(200, #"{"value":[]}"#)
        }
        let session = session(server)
        await session.plan(profile: profile, items: [item], sourceStore: store)
        #expect(session.planError == nil, "\(session.planError ?? "")")
        let action = try #require(session.currentPlan?.actions.first)
        #expect(action.kind == .unchanged, "\(action.kind)")
        #expect(action.sendsAssignments)
        #expect(action.assignmentNote == .unread)
    }

    @Test("Beta's default intent on a configuration profile's assignment is no difference; remove is")
    func defaultIntent() throws {
        let target: [String: Any] = ["@odata.type": "#microsoft.graph.groupAssignmentTarget", "groupId": groupID,
                                     "deviceAndAppManagementAssignmentFilterId": filterID,
                                     "deviceAndAppManagementAssignmentFilterType": "include"]
        let sent = try #require(AssignmentEntry(graph: ["target": target]))
        #expect(AssignmentEntry(graph: ["id": "a1", "intent": "apply", "target": target]) == sent)
        #expect(AssignmentEntry(graph: ["id": "a1", "intent": "remove", "target": target]) != sent)
        #expect(AssignmentEntry(graph: ["id": "a1", "intent": "required", "target": target]) != sent, "an app's intent still counts")
    }

    @MainActor
    @Test("Apply repairs it: one /assign on beta with the filter, and the unchanged object isn't sent", arguments: 0..<2)
    func applyRepairs(index: Int) async throws {
        let (plan, profile) = try plan(index, assignments: [remote()])
        let server = MockServer { request in
            request.method == "GET" ? .json(200, #"{"id":"me"}"#) : .json(200, "{}")
        }
        let session = session(server)
        let store = SourceStore(folder: FileManager.default.temporaryDirectory
            .appending(path: "IntuneDeployerTests-beta-\(UUID().uuidString)", directoryHint: .isDirectory))
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: [], items: [], sourceStore: store)
        let results = try #require(session.applyResults)
        #expect(!results.contains { $0.isFailure }, "\(results.map(\.title))")
        let writes = server.requests.filter { $0.method != "GET" }
        #expect(writes.map { "\($0.method) \($0.path)" }
                    == ["POST /beta/\(Self.cases[index].collection.listPath)/OBJ-1/assign"])
        let body = try #require(writes.first?.bodyString)
        #expect(body.contains(filterID) && body.contains("\"deviceAndAppManagementAssignmentFilterType\":\"include\""), "\(body)")
        #expect(body.contains(groupID))
    }

    @MainActor
    @Test("Plan reads the object on v1.0 and its assignments on beta, where the filter is", arguments: 0..<2)
    func planReadsBeta(index: Int) async throws {
        let test = Self.cases[index]
        let root = try Fixtures.makeTree(files: [test.path: test.file])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SourceStore(folder: FileManager.default.temporaryDirectory
            .appending(path: "IntuneDeployerTests-beta-\(UUID().uuidString)", directoryHint: .isDirectory))
        store.addLocalFolder(at: root)
        try await waitUntil { store.items(for: Set(store.sources.map(\.id))).count == 1 && store.scanningSourceIDs.isEmpty }
        let item = try #require(store.items(for: Set(store.sources.map(\.id))).first)
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = [item.id]
        var target = AssignmentTarget(scope: .group, groupName: "Lab Macs")
        target.filterName = "Lab Filter"
        target.filterMode = .include
        profile.assignments[item.id] = AssignmentIntent(targets: [target])

        let tag = ItemIdentity.tag(forShortID: item.id, profileID: profile.id)
        let object = #"{"id":"obj-1","displayName":"In the tenant","description":"\#(tag)"}"#
        let group = ##"{"@odata.type":"#microsoft.graph.groupAssignmentTarget","groupId":"\##(groupID)""##
        let withFilter = group + #","deviceAndAppManagementAssignmentFilterId":"\#(filterID)","deviceAndAppManagementAssignmentFilterType":"include"}"#
        // beta returns a custom configuration's assignment with its default intent
        let intent = test.collection == .deviceConfigurations ? #""intent":"apply","# : ""
        let list = "/\(test.collection.listPath)"
        let server = MockServer { request in
            let path = request.path
            // as Microsoft answers: the filter only on beta
            if path == "/beta\(list)/obj-1/assignments" { return .json(200, #"{"value":[{"id":"a1",\#(intent)"target":\#(withFilter)}]}"#) }
            if path == "/v1.0\(list)/obj-1/assignments" { return .json(200, #"{"value":[{"id":"a1","target":\#(group)}}]}"#) }
            if path == "/v1.0\(list)" { return .json(200, "{\"value\":[\(object)]}") }
            if path == "/v1.0\(list)/obj-1" { return .json(200, object) }
            if path.hasSuffix("/assignmentFilters") {
                return .json(200, #"{"value":[{"id":"\#(filterID)","displayName":"Lab Filter","platform":"macOS"}]}"#)
            }
            if path == "/v1.0/groups" { return .json(200, #"{"value":[{"id":"\#(groupID)","displayName":"Lab Macs","groupTypes":[]}]}"#) }
            return .json(200, #"{"value":[]}"#)
        }
        let session = session(server)
        await session.plan(profile: profile, items: [item], sourceStore: store)
        #expect(session.planError == nil, "\(session.planError ?? "")")
        let plan = try #require(session.currentPlan)
        #expect(!plan.hasErrors, "\(plan.errors.map(\.message))")
        let action = try #require(plan.actions.first)
        #expect(action.existingObjectID == "obj-1")
        #expect(action.assignmentsUpToDate, "the filter is found on beta")
        #expect(!action.sendsAssignments)
        let paths = server.requests.map(\.path)
        #expect(paths.contains("/v1.0\(list)"), "the objects are listed on v1.0: \(paths)")
        #expect(paths.contains("/beta\(list)/obj-1/assignments"))
        #expect(!paths.contains { $0.hasPrefix("/v1.0") && $0.contains("assign") }, "\(paths)")
    }
}
