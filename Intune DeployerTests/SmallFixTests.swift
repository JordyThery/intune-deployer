import Foundation
import JTKit
import Testing
@testable import Intune_Deployer

@Suite("Group nicknames, script encoding, report fences")
struct SmallFixTests {
    @Test("A new group's mail nickname keeps only ASCII letters and digits")
    func mailNicknameIsASCII() {
        #expect(TenantSession.mailNickname(for: "Macs Zürich") == "macszrich")
        #expect(TenantSession.mailNickname(for: "Équipe IT") == "quipeit")
        #expect(TenantSession.mailNickname(for: "東京") == "intunedeployer", "nothing ASCII left")
        #expect(TenantSession.mailNickname(for: "Pilot Macs 2") == "pilotmacs2")
        #expect(TenantSession.mailNickname(for: String(repeating: "a", count: 100)).count == 64)
    }

    @Test("A shell script that isn't UTF-8 is skipped at scan time with the reason")
    func latin1ScriptIsSkipped() throws {
        let latin1 = try #require("#!/bin/sh\n# café\necho hi\n".data(using: .isoLatin1))
        #expect(String(data: latin1, encoding: .utf8) == nil)
        let result = InferenceEngine.classify(data: latin1, url: URL(filePath: "/tmp/fixture/a.sh"),
                                              relativePath: "a.sh", sourceID: UUID())
        guard case .skip(let reason) = result else {
            Issue.record("a non-UTF-8 script was listed as an item")
            return
        }
        #expect(reason.hasPrefix("Not UTF-8 text."))

        let utf8 = Data("#!/bin/sh\n# café\necho hi\n".utf8)
        let listed = InferenceEngine.classify(data: utf8, url: URL(filePath: "/tmp/fixture/a.sh"),
                                              relativePath: "a.sh", sourceID: UUID())
        guard case .item = listed else {
            Issue.record("a UTF-8 script wasn't listed")
            return
        }
    }

    @Test("The report's payload fence is longer than any backtick run in the payload")
    func codeFence() {
        #expect(AsBuiltReport.codeFence(for: #"{"a": "b"}"#) == "```")
        #expect(AsBuiltReport.codeFence(for: #"{"a": "```html"}"#) == "````")
        #expect(AsBuiltReport.codeFence(for: "`` and `````") == "``````")
    }

    @Test("The report shows a template filter's rule with the variable masked")
    func reportRuleIsMasked() {
        var plan = Plan()
        plan.filtersToCreate = [PlannedFilterCreation(name: "macOS - ADE Enrolled Devices",
                                                      rule: #"(device.enrollmentProfileName -eq "Lab ADE")"#,
                                                      platform: .macOS,
                                                      reportRule: #"(device.enrollmentProfileName -eq "••••")"#)]
        let input = AsBuiltReport.Input(profileName: "Lab", tenantID: "eeeeeeee-0000-4000-8000-0000000000d2",
                                        namingPrefix: "", plan: plan, results: [], date: .now)
        for report in [AsBuiltReport.markdown(input), AsBuiltReport.html(input)] {
            #expect(!report.contains("Lab ADE"))
            #expect(report.contains("••••"))
        }
    }
}

@MainActor
@Suite("Reading an item's file")
struct FileReadTests {
    @Test("An app package read in the background gives the same bytes")
    func backgroundRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Baseline")
        try FileManager.default.createDirectory(at: folder.appending(path: "Scripts"), withIntermediateDirectories: true)
        try Data(Fixtures.plainScript.utf8).write(to: folder.appending(path: "Scripts/hello.sh"))
        let store = SourceStore(activityLog: ActivityLog(), folder: root.appending(path: "data"),
                                gitHubToken: { nil })
        store.addLocalFolder(at: folder)
        let id = try #require(store.sources.first?.id)
        for _ in 0..<250 where store.items(for: [id]).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let item = try #require(store.items(for: [id]).first)

        #expect(try await store.loadFileContents(of: item) == store.fileContents(of: item))
        #expect(try await store.loadFileContents(of: item) == Data(Fixtures.plainScript.utf8))
    }

    @Test("A folder added with the name of an earlier one says so in the Plan's notes")
    func reusedFolderIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-reuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func makeFolder(_ parent: String) throws -> URL {
            let folder = root.appending(path: "\(parent)/macOS")
            try FileManager.default.createDirectory(at: folder.appending(path: "Scripts"), withIntermediateDirectories: true)
            try Data(Fixtures.plainScript.utf8).write(to: folder.appending(path: "Scripts/hello.sh"))
            return folder
        }
        let store = SourceStore(activityLog: ActivityLog(), folder: root.appending(path: "data"), gitHubToken: { nil })
        func scannedItems() async throws -> [InferredItem] {
            let id = try #require(store.sources.first?.id)
            for _ in 0..<250 where store.items(for: [id]).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            return store.items(for: [id])
        }
        store.addLocalFolder(at: try makeFolder("Export A"))
        let first = try await scannedItems()
        #expect(store.reusedFolderNotes(forMatched: first).isEmpty, "a new name: nothing to say")

        store.removeSource(id: try #require(store.sources.first?.id))
        store.addLocalFolder(at: try makeFolder("Export B"))
        let second = try await scannedItems()
        #expect(second.map(\.id) == first.map(\.id), "same name, same identity")
        let notes = store.reusedFolderNotes(forMatched: second)
        #expect(notes.count == 1)
        #expect(notes.first?.contains("earlier folder with the same name") == true)
        #expect(store.reusedFolderNotes(forMatched: []).isEmpty, "only when the Plan matched its items")

        // a second folder with that name while the first is still added: a new identity
        store.addLocalFolder(at: try makeFolder("Export C"))
        let third = try #require(store.sources.last)
        #expect(third.id != store.sources.first?.id)
        for _ in 0..<250 where store.items(for: [third.id]).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!store.items(for: [third.id]).isEmpty)
        #expect(store.reusedFolderNotes(forMatched: store.items(for: [third.id])).isEmpty, "a new identity: nothing to say")
    }
}
