import Foundation
import JTKit
import JTKitTestSupport
import Testing
@testable import Intune_Deployer

// The fixes of 27 December: Intune's own tokens only where Intune fills
// them in, orphans deleted after the assignments with filters last, and an
// imported profile whose source isn't on this Mac.

private let tenantA = "aaaaaaaa-0000-4000-8000-00000000000a"
private let sourceID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!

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

private func tempFolder(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
}

/// A source store on a folder of files, scanned.
@MainActor
private func scannedStore(_ files: [String: String], folder: URL = tempFolder("store")) async throws -> (store: SourceStore, root: URL) {
    let root = try Fixtures.makeTree(files: files)
    let store = SourceStore(folder: folder)
    store.addLocalFolder(at: root)
    try await waitForItems(store, count: files.count)
    return (store, root)
}

@MainActor
private func waitForItems(_ store: SourceStore, count: Int) async throws {
    for _ in 0..<250 {
        if store.sources.allSatisfy({ store.scanResults[$0.id] != nil && !store.scanningSourceIDs.contains($0.id) }),
           store.items(for: Set(store.sources.map(\.id))).count >= count { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("the source wasn't scanned")
}

@MainActor
private func allItems(_ store: SourceStore) -> [InferredItem] {
    store.items(for: Set(store.sources.map(\.id)))
}

private func makeItem(_ relativePath: String, type: ItemType) -> InferredItem {
    let url = URL(filePath: "/tmp/fixture/\(relativePath)")
    return InferredItem(id: ItemIdentity.shortID(sourceID: sourceID, relativePath: relativePath), sourceID: sourceID,
                        relativePath: relativePath, fileURL: url, type: type,
                        displayName: url.deletingPathExtension().lastPathComponent, detectionReason: "test")
}

// MARK: - Intune's own tokens

@Suite("Intune's own tokens only where Intune fills them in")
struct IntuneTokenScopeTests {

    @Test("Only configuration profiles and Settings Catalog items keep them")
    func whichItems() {
        #expect(ItemType.allCases.filter(\.keepsIntuneTokens) == [.settingsCatalog, .customConfiguration])
    }

    @Test("In a script, a custom attribute, a compliance policy or a filter such a token is an unresolved variable")
    func elsewhereUnresolved() {
        let result = VariableSubstitution.substitute("echo {{serialnumber}}", variables: [:])
        #expect(result.unresolved == ["serialnumber"])
        #expect(TokenScanner.tokens(in: "echo {{serialnumber}} {{OrgName}}", keepsIntuneTokens: false) == ["OrgName", "serialnumber"])
        // with a value it is filled in like any variable
        #expect(VariableSubstitution.substitute("echo {{serialnumber}}", variables: ["serialnumber": "X"]).text == "echo X")
    }

    @Test("An empty variable of that name blocks, also in a profile")
    func emptyVariableBlocks() {
        let result = VariableSubstitution.substitute("<string>{{serialnumber}}</string>", variables: ["serialnumber": ""],
                                                     escaping: .xml, keepsIntuneTokens: true)
        #expect(result.unresolved == ["serialnumber"])
        // a variable with another spelling isn't that variable: Intune's token stays
        let other = VariableSubstitution.substitute("<string>{{serialnumber}}</string>", variables: ["SerialNumber": ""],
                                                    escaping: .xml, keepsIntuneTokens: true)
        #expect(other.unresolved.isEmpty)
    }

    @Test("A profile with Intune's token builds; a script, a custom attribute and a compliance policy with one don't")
    func payloads() throws {
        let profile = Fixtures.mobileconfig.replacingOccurrences(of: "{{OrgName}}", with: "{{serialnumber}}")
        let built = try PayloadBuilder.build(item: makeItem("profiles/dock.mobileconfig", type: .customConfiguration),
                                             fileData: Data(profile.utf8), namingPrefix: "", variables: [:])
        let body = try #require(try JSONSerialization.jsonObject(with: built.body) as? [String: Any])
        let payload = try #require((body["payload"] as? String).flatMap { Data(base64Encoded: $0) })
        #expect(String(decoding: payload, as: UTF8.self).contains("{{serialnumber}}"), "sent as it is, for Intune")

        let script = "#!/bin/zsh\necho {{serialnumber}}\n"
        for (path, type) in [("scripts/a.sh", ItemType.shellScript), ("attributes/a.sh", .customAttribute)] {
            #expect(throws: PayloadError.self) {
                try PayloadBuilder.build(item: makeItem(path, type: type), fileData: Data(script.utf8), namingPrefix: "", variables: [:])
            }
        }
        let compliance = Fixtures.complianceJSON.replacingOccurrences(of: "macOS - Compliance - Encryption", with: "Compliance {{devicename}}")
        do {
            _ = try PayloadBuilder.build(item: makeItem("compliance/a.json", type: .compliancePolicy),
                                         fileData: Data(compliance.utf8), namingPrefix: "", variables: [:])
            Issue.record("a compliance policy with Intune's token must not build")
        } catch let error as PayloadError {
            #expect(error.localizedDescription == "Unresolved variables: devicename")
        }
        // with the variable set, it builds
        _ = try PayloadBuilder.build(item: makeItem("compliance/a.json", type: .compliancePolicy),
                                     fileData: Data(compliance.utf8), namingPrefix: "", variables: ["devicename": "Mac"])
    }

    @MainActor
    @Test("The item list names the token as a variable for a script, not for a profile")
    func scanned() async throws {
        let (store, root) = try await scannedStore([
            "scripts/hello.sh": "#!/bin/zsh\necho {{serialnumber}}\n",
            "profiles/dock.mobileconfig": Fixtures.mobileconfig.replacingOccurrences(of: "{{OrgName}}", with: "{{serialnumber}}"),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let items = allItems(store)
        #expect(items.first { $0.type == .shellScript }?.tokens == ["serialnumber"])
        #expect(items.first { $0.type == .customConfiguration }?.tokens == [])
    }
}

// MARK: - Orphans after the assignments

@Suite("Orphans are deleted after the assignments, filters last")
struct OrphanOrderTests {

    static let orphans = [
        OrphanedObject(collection: .assignmentFilters, objectID: "filter-1", displayName: "A filter", shortID: "0a0b0c01"),
        OrphanedObject(collection: .shellScripts, objectID: "script-1", displayName: "B script", shortID: "0a0b0c02"),
        OrphanedObject(collection: .assignmentFilters, objectID: "filter-2", displayName: "C filter", shortID: "0a0b0c03"),
        OrphanedObject(collection: .compliancePolicies, objectID: "policy-1", displayName: "D policy", shortID: "0a0b0c04"),
    ]

    @Test("Filters go last; the rest keeps the Plan's order")
    func order() {
        #expect(TenantSession.deletionOrder(Self.orphans).map(\.objectID) == ["script-1", "policy-1", "filter-1", "filter-2"])
    }

    @MainActor
    @Test("Apply sends the assignment before it deletes the orphaned filter that assignment used")
    func applyOrder() async throws {
        let profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        var plan = Plan()
        plan.profileID = profile.id
        plan.tenantID = tenantA
        plan.actions = [
            PlanItemAction(id: "0a0b0c09", collection: .compliancePolicies, displayName: "Policy",
                           kind: .unchanged, payload: Data(#"{"displayName":"Policy"}"#.utf8), existingObjectID: "policy-9",
                           assignments: [ResolvedAssignment(target: .group(id: "group-1", name: "Pilots"))], warnings: []),
        ]
        plan.orphans = Self.orphans
        let server = MockServer { request in
            request.method == "GET" ? .json(200, #"{"id":"me"}"#) : .json(200, "{}")
        }
        let session = session(server)
        let store = SourceStore(folder: tempFolder("order"))
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: Set(Self.orphans.map(\.objectID)),
                            items: [], sourceStore: store)
        let results = try #require(session.applyResults)
        #expect(!results.contains { $0.isFailure }, "\(results.map(\.title))")
        let writes = server.requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.path.split(separator: "/").suffix(2).joined(separator: "/"))" }
        let assign = try #require(writes.firstIndex { $0.hasSuffix("policy-9/assign") })
        let deletes = writes.indices.filter { writes[$0].hasPrefix("DELETE") }
        #expect(deletes.count == 4)
        #expect(deletes.allSatisfy { $0 > assign }, "\(writes)")
        #expect(writes.suffix(2).allSatisfy { $0.contains("filter-") }, "\(writes)")
    }
}

// MARK: - An imported profile whose source isn't on this Mac

@Suite("An imported profile whose source isn't on this Mac")
struct ImportedSourceTests {

    @Test("Plan is refused and names the source")
    func problemNamesSource() throws {
        let problem = try #require(TenantSession.sourcesProblem(missing: 2, sourceCount: 1, unscanned: [], unreadLists: [],
                                                                awaitedSources: ["github:contoso/baseline/macos"]))
        #expect(problem == "2 chosen items aren’t in the sources on this Mac. This profile was imported with the GitHub repository "
                + "contoso/baseline/macos, which isn’t on this Mac. Plan doesn’t run, so their objects aren’t offered for deletion. "
                + "Add that source, then run Plan again.")
        let folder = try #require(TenantSession.sourcesProblem(missing: 1, sourceCount: 0, unscanned: [], unreadLists: [],
                                                               awaitedSources: ["folder:baseline"]))
        #expect(folder.contains("the folder “baseline”"))
        // nothing missing, or nothing awaited: as before
        #expect(TenantSession.sourcesProblem(missing: 0, sourceCount: 1, unscanned: [], unreadLists: [],
                                             awaitedSources: ["folder:baseline"]) == nil)
        #expect(TenantSession.sourcesProblem(missing: 2, sourceCount: 1, unscanned: [], unreadLists: []) == nil)
    }

    @MainActor
    @Test("Imported on a Mac that has another source: the missing source is awaited, Plan sends nothing, and adding it settles the import")
    func importedBesideAnotherSource() async throws {
        let (macA, rootA) = try await scannedStore(["scripts/hello.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: rootA) }
        let item = try #require(allItems(macA).first)
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = [item.id]
        let exported = Data(try profile.exportText(sourceIdentities: macA.currentIdentities).utf8)

        // Mac B has a different folder, scanned.
        let (macB, rootB) = try await scannedStore(["scripts/other.sh": Fixtures.plainScript], folder: tempFolder("mac-b"))
        defer { try? FileManager.default.removeItem(at: rootB) }
        let imported = try macB.adopt(try TenantProfile.importedProfile(from: exported, existingIDs: []),
                                      identities: TenantProfile.exportedIdentities(in: exported))
        let key = try #require(macA.sources.first?.identityKey)
        #expect(imported.importedSources == TenantProfile.ImportedSources(awaited: [key], unknown: false))

        let server = MockServer { _ in .json(200, #"{"value":[]}"#) }
        let session = session(server)
        await session.plan(profile: imported, items: allItems(macB), sourceStore: macB)
        #expect(session.currentPlan == nil)
        #expect(session.planError?.contains(SourceIdentity.description(ofKey: key)) == true, "\(session.planError ?? "")")
        #expect(server.requests.isEmpty)

        // The source is added: its item keeps its ID, nothing is awaited any more.
        macB.addLocalFolder(at: rootA)
        try await waitForItems(macB, count: 2)
        let present = Set(macB.sources.map(\.identityKey))
        #expect(imported.awaitedSources(presentKeys: present).isEmpty)
        let settled = imported.settlingImportedSources(presentKeys: present, allFound: true)
        #expect(settled.importedSources == nil)
        #expect(settled.selectedItemIDs == [item.id])
    }

    @MainActor
    @Test("The awaited source arrives under an identity it had on this Mac before: the choices move, and nothing is an orphan")
    func arrivesUnderEarlierIdentity() async throws {
        let (macA, rootA) = try await scannedStore(["scripts/hello.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: rootA) }
        let itemA = try #require(allItems(macA).first)
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = [itemA.id]
        profile.assignments[itemA.id] = AssignmentIntent(targets: [AssignmentTarget(scope: .allUsers)])
        let exported = Data(try profile.exportText(sourceIdentities: macA.exportedIdentities(for: profile),
                                                   sourceUse: macA.sourceUse(of: profile)).utf8)

        // Mac B had this folder once, under its own identity, and has another one now.
        let (macB, rootB) = try await scannedStore(["scripts/other.sh": Fixtures.plainScript], folder: tempFolder("mac-b"))
        defer { try? FileManager.default.removeItem(at: rootB) }
        macB.addLocalFolder(at: rootA)
        try await waitForItems(macB, count: 2)
        let earlier = try #require(macB.sources.last)
        macB.removeSource(id: earlier.id)

        let tenants = TenantStore(storageURL: tempFolder("tenants").appending(path: "tenants.json"), defaults: TestSettings.makeDefaults("arrives").defaults)
        let imported = try macB.adopt(try TenantProfile.importedProfile(from: exported, existingIDs: []),
                                      identities: TenantProfile.exportedIdentities(in: exported),
                                      use: TenantProfile.exportedSourceUse(in: exported))
        #expect(imported.importedSources?.awaited == [earlier.identityKey])
        try tenants.connections.save(imported)
        macB.addLocalFolder(at: rootA)
        // added but not scanned yet: still awaited, nothing moves
        #expect(!macB.scannedSourceKeys.contains(earlier.identityKey))
        #expect(tenants.settlingImport(of: imported, sourceKeys: macB.scannedSourceKeys, itemIDs: [],
                                       moved: macB.movedItemIDs([], for: imported), sourcesComplete: false) == imported)
        try await waitForItems(macB, count: 2)
        // exported again before a Plan moved the choices: the identity they were made under goes along
        let again = macB.exportedIdentities(for: imported)
        #expect(again.contains { $0.sourceID == itemA.sourceID })
        #expect(Set(again).count == again.count)
        let itemB = try #require(allItems(macB).first { $0.relativePath == itemA.relativePath })
        #expect(itemB.sourceID == earlier.id)
        #expect(itemB.id != itemA.id, "the case this test is about")

        let items = allItems(macB)
        // a profile that waits for nothing keeps its choices as they are
        var local = imported
        local.importedSources = nil
        #expect(macB.movedItemIDs(items, for: local).isEmpty)
        let settled = tenants.settlingImport(of: imported, sourceKeys: macB.scannedSourceKeys, itemIDs: Set(items.map(\.id)),
                                             moved: macB.movedItemIDs(items, for: imported), sourcesComplete: true)
        #expect(settled.importedSources == nil)
        #expect(settled.selectedItemIDs == [itemB.id])
        #expect(settled.assignments == [itemB.id: profile.assignments[itemA.id]!])
        #expect(tenants.profile(id: imported.id)?.selectedItemIDs == [itemB.id], "saved")

        // the object Mac A deployed is updated, not offered for deletion
        let tag = ItemIdentity.tag(forShortID: itemA.id, profileID: imported.id)
        let object = #"{"id":"obj-1","displayName":"hello","description":"\#(tag)"}"#
        let server = MockServer { request in
            if request.path.hasSuffix("/deviceShellScripts") { return .json(200, "{\"value\":[\(object)]}") }
            if request.path.hasSuffix("/deviceShellScripts/obj-1") { return .json(200, object) }
            return .json(200, #"{"value":[]}"#)
        }
        let session = session(server)
        await session.plan(profile: settled, items: items, sourceStore: macB)
        #expect(session.planError == nil, "\(session.planError ?? "")")
        let plan = try #require(session.currentPlan)
        #expect(plan.orphans.isEmpty)
        #expect(plan.actions.map(\.existingObjectID) == ["obj-1"])
        #expect(plan.actions.first?.assignments?.map(\.target) == [.allUsers])
    }

    @MainActor
    @Test("A source here under another identity lacks a chosen file at import: its choice moves once the file is there")
    func fileArrivesAfterImport() async throws {
        let (macA, rootA) = try await scannedStore(["scripts/hello.sh": Fixtures.plainScript, "scripts/late.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: rootA) }
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = Set(allItems(macA).map(\.id))
        let exported = Data(try profile.exportText(sourceIdentities: macA.exportedIdentities(for: profile),
                                                   sourceUse: macA.sourceUse(of: profile)).utf8)
        let lateFile = rootA.appending(path: "scripts/late.sh")
        try FileManager.default.removeItem(at: lateFile)

        let (macB, rootB) = try await scannedStore(["scripts/other.sh": Fixtures.plainScript], folder: tempFolder("mac-b"))
        defer { try? FileManager.default.removeItem(at: rootB) }
        macB.addLocalFolder(at: rootA)
        try await waitForItems(macB, count: 2)
        let imported = try macB.adopt(try TenantProfile.importedProfile(from: exported, existingIDs: []),
                                      identities: TenantProfile.exportedIdentities(in: exported),
                                      use: TenantProfile.exportedSourceUse(in: exported))
        let source = try #require(macB.sources.last)
        #expect(imported.importedSources == TenantProfile.ImportedSources(awaited: [], unknown: false, renamed: [source.identityKey]))
        let tenants = TenantStore(storageURL: tempFolder("tenants").appending(path: "tenants.json"), defaults: TestSettings.makeDefaults("late").defaults)
        try tenants.connections.save(imported)
        func settle(_ profile: TenantProfile) -> TenantProfile {
            let items = macB.allItems
            return tenants.settlingImport(of: profile, sourceKeys: macB.scannedSourceKeys, itemIDs: Set(items.map(\.id)),
                                          moved: macB.movedItemIDs(items, for: profile), sourcesComplete: true)
        }
        #expect(settle(imported) == imported, "the file isn't there yet")

        try Data(Fixtures.plainScript.utf8).write(to: lateFile)
        await macB.scan(sourceID: source.id)
        let settled = settle(imported)
        #expect(settled.selectedItemIDs == Set(macB.allItems.filter { $0.sourceID == source.id }.map(\.id)))
        #expect(settled.selectedItemIDs.count == 2)
        #expect(settled.importedSources == nil)
    }

    @Test("Moved choices: an item already chosen under its own ID keeps its own assignment, an unchosen one isn't chosen")
    func movingChoices() {
        let users = AssignmentIntent(targets: [AssignmentTarget(scope: .allUsers)])
        let devices = AssignmentIntent(targets: [AssignmentTarget(scope: .allDevices)])
        var profile = TenantProfile(displayName: "Lab")
        profile.selectedItemIDs = ["old1", "new1", "old2", "kept"]
        profile.assignments = ["old1": users, "old2": devices, "old3": users, "kept": devices, "new2": users]
        let moved = profile.movingChoices(["old1": "new1", "old2": "new2", "old3": "new3"])
        #expect(moved.selectedItemIDs == ["new1", "new2", "kept"])
        // new1 follows its type default as before; new2 wasn't chosen here, so the choice brings its own
        #expect(moved.assignments == ["new2": devices, "new3": users, "kept": devices])
        #expect(profile.movingChoices([:]) == profile)
    }

    @MainActor
    @Test("Only sources the profile uses are awaited; a profile exported again before its source arrived still names it")
    func onlyUsedSourcesAwaited() async throws {
        let (macA, rootA) = try await scannedStore(["scripts/hello.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: rootA) }
        let unused = try Fixtures.makeTree(files: ["scripts/unused.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: unused) }
        let item = try #require(allItems(macA).first)
        macA.addLocalFolder(at: unused)
        try await waitForItems(macA, count: 2)
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = [item.id]
        let usedKey = try #require(macA.sources.first?.identityKey)
        #expect(macA.sourceUse(of: profile) == SourceUse(used: [usedKey], complete: true))
        func export(_ profile: TenantProfile, _ store: SourceStore) throws -> Data {
            Data(try profile.exportText(sourceIdentities: store.exportedIdentities(for: profile), sourceUse: store.sourceUse(of: profile)).utf8)
        }
        func adopt(_ data: Data, _ store: SourceStore) throws -> TenantProfile {
            try store.adopt(try TenantProfile.importedProfile(from: data, existingIDs: []),
                            identities: TenantProfile.exportedIdentities(in: data), use: TenantProfile.exportedSourceUse(in: data))
        }
        let exported = try export(profile, macA)
        #expect(TenantProfile.exportedIdentities(in: exported).count == 2, "every identity is exported")

        // Mac B has neither: only the used source is awaited
        let (macB, rootB) = try await scannedStore(["scripts/other.sh": Fixtures.plainScript], folder: tempFolder("mac-b"))
        defer { try? FileManager.default.removeItem(at: rootB) }
        let onB = try adopt(exported, macB)
        #expect(onB.importedSources == TenantProfile.ImportedSources(awaited: [usedKey], unknown: false))

        // exported from B while still waiting: Mac C waits for it too
        let (macC, rootC) = try await scannedStore(["scripts/third.sh": Fixtures.plainScript], folder: tempFolder("mac-c"))
        defer { try? FileManager.default.removeItem(at: rootC) }
        #expect(macB.sourceUse(of: onB).used == nil)
        #expect(try adopt(try export(onB, macB), macC).importedSources?.awaited.contains(usedKey) == true)

        // a profile whose sources weren't known stays that way
        var unknown = profile
        unknown.importedSources = TenantProfile.ImportedSources(awaited: [], unknown: true)
        unknown.selectedItemIDs = ["0a0b0c01"]
        #expect(try adopt(try export(unknown, macB), macC).importedSources?.unknown == true)
    }

    @MainActor
    @Test("Every source of the export is here: nothing is awaited")
    func nothingAwaited() async throws {
        let (macA, root) = try await scannedStore(["scripts/hello.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: root) }
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = Set(allItems(macA).map(\.id))
        let exported = Data(try profile.exportText(sourceIdentities: macA.currentIdentities).utf8)
        let imported = try macA.adopt(try TenantProfile.importedProfile(from: exported, existingIDs: []),
                                      identities: TenantProfile.exportedIdentities(in: exported))
        #expect(imported.importedSources == nil)
    }

    @MainActor
    @Test("An export without a list of sources: the missing items' objects aren't offered for deletion, and the Plan says why")
    func withoutSourceList() async throws {
        let (macB, root) = try await scannedStore(["scripts/other.sh": Fixtures.plainScript])
        defer { try? FileManager.default.removeItem(at: root) }
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.selectedItemIDs = ["0a0b0c01"]
        let exported = Data(try profile.exportText().utf8)
        let imported = try macB.adopt(try TenantProfile.importedProfile(from: exported, existingIDs: []), identities: [])
        #expect(imported.importedSources == TenantProfile.ImportedSources(awaited: [], unknown: true))

        // Its object and another orphan of the profile are in the tenant.
        func object(_ id: String, shortID: String) -> RemoteObject {
            RemoteObject(id: id, displayName: "Script \(id)", description: ItemIdentity.tag(forShortID: shortID, profileID: imported.id),
                         body: Data("{}".utf8))
        }
        var input = PlanInput(selectedItems: [], profile: imported,
                              existingObjects: [.shellScripts: [object("kept", shortID: "0a0b0c01"), object("gone", shortID: "0a0b0c02")]],
                              groups: [:], knownSettingDefinitionIDs: nil)
        input.withheldOrphanIDs = ["0a0b0c01"]
        #expect(PlanEngine.makePlan(input: input).orphans.map(\.objectID) == ["gone"])
        input.withheldOrphanIDs = []
        #expect(Set(PlanEngine.makePlan(input: input).orphans.map(\.objectID)) == ["kept", "gone"])

        let note = try #require(TenantSession.missingItemsNote(missing: 1, withheld: true))
        #expect(note.contains("imported without a list of its sources"))
        #expect(note.contains("its object isn’t offered for deletion"))
        #expect(TenantSession.missingItemsNote(missing: 1)?.contains("listed under Orphaned") == true)

        // once every chosen item is found, the import is settled
        #expect(imported.settlingImportedSources(presentKeys: [], allFound: false).importedSources?.unknown == true)
        #expect(imported.settlingImportedSources(presentKeys: [], allFound: true).importedSources == nil)
    }

    @MainActor
    @Test("What an import knew is saved with the profile, never exported, and never taken from an export file")
    func savedNotExported() throws {
        var profile = TenantProfile(displayName: "Lab", clientID: "c", tenantID: tenantA)
        profile.importedSources = TenantProfile.ImportedSources(awaited: ["folder:baseline"], unknown: false)
        let saved = try JSONDecoder().decode(TenantProfile.self, from: JSONEncoder().encode(profile))
        #expect(saved.importedSources == profile.importedSources)
        let exported = try profile.exportText()
        #expect(!exported.contains("importedSources"))
        // a file that claims it is ignored
        let crafted = Data(String(decoding: try JSONEncoder().encode(profile), as: UTF8.self).utf8)
        #expect(try TenantProfile.importedProfile(from: crafted, existingIDs: []).importedSources == nil)
        // a profile saved by an earlier version reads as before
        let older = Data(#"{"id":"\#(UUID().uuidString)","displayName":"Old","tenantID":"\#(tenantA)"}"#.utf8)
        #expect(try JSONDecoder().decode(TenantProfile.self, from: older).importedSources == nil)
    }
}

// MARK: - The live check's new files

@Suite("The live check's scheduled script and custom configuration")
struct LiveBaselineFileTests {

    @MainActor
    @Test("They scan as a script with a daily frequency and two retries, and a custom configuration, and build")
    func scanAndBuild() async throws {
        let (store, root) = try await scannedStore([
            "Scripts/scheduled.sh": LiveBaseline.scheduledScript(withSchedule: true),
            "Custom Configuration/dock.mobileconfig": LiveBaseline.dockProfile,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let items = allItems(store)
        let script = try #require(items.first { $0.type == .shellScript })
        #expect(script.scriptSettings?.frequencyMinutes == 1440)
        #expect(script.scriptSettings?.retries == 2)
        let profile = try #require(items.first { $0.type == .customConfiguration })
        #expect(profile.displayName == "macOS - Custom - Dock")
        #expect(profile.platform == .macOS)

        let built = try PayloadBuilder.build(item: script, fileData: Data(LiveBaseline.scheduledScript(withSchedule: true).utf8),
                                             namingPrefix: "JTKTEST X", variables: [:])
        let body = try #require(try JSONSerialization.jsonObject(with: built.body) as? [String: Any])
        #expect(body["executionFrequency"] as? String == "P1D")
        #expect(body["retryCount"] as? Int == 2)
        _ = try PayloadBuilder.build(item: profile, fileData: Data(LiveBaseline.dockProfile.utf8), namingPrefix: "JTKTEST X", variables: [:])
    }

    @MainActor
    @Test("Without its # intune: line the script is sent as run once, without retries")
    func withoutSchedule() async throws {
        let (store, root) = try await scannedStore(["Scripts/scheduled.sh": LiveBaseline.scheduledScript(withSchedule: false)])
        defer { try? FileManager.default.removeItem(at: root) }
        let script = try #require(allItems(store).first)
        let built = try PayloadBuilder.build(item: script, fileData: Data(LiveBaseline.scheduledScript(withSchedule: false).utf8),
                                             namingPrefix: "JTKTEST X", variables: [:])
        let body = try #require(try JSONSerialization.jsonObject(with: built.body) as? [String: Any])
        #expect(body["executionFrequency"] as? String == "PT0S")
        #expect(body["retryCount"] as? Int == 0)
    }
}
