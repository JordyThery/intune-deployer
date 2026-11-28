import Foundation
import JTKit
import JTKitTestSupport
import os
import Testing
@testable import Intune_Deployer

@Suite("GitHub sources")
struct GitHubSourceTests {
    // MARK: - Repo input parsing

    @Test func parsesOwnerRepoFromVariousInputs() {
        let expectations: [(String, (String, String)?)] = [
            ("microsoft/intune-my-macs", ("microsoft", "intune-my-macs")),
            ("https://github.com/SkipToTheEndpoint/OpenIntuneBaseline", ("SkipToTheEndpoint", "OpenIntuneBaseline")),
            ("http://github.com/a/b.git", ("a", "b")),
            ("github.com/a/b/tree/main/macOS", ("a", "b")),
            ("  owner/repo  ", ("owner", "repo")),
            ("justoneword", nil),
            ("", nil),
        ]
        for (input, expected) in expectations {
            let parsed = GitHubSpec.parseRepoInput(input)
            #expect(parsed?.owner == expected?.0, "input: \(input)")
            #expect(parsed?.repo == expected?.1, "input: \(input)")
        }
    }

    // MARK: - Release picking

    private func release(_ tag: String, draft: Bool = false, prerelease: Bool = false, daysAgo: Int) -> GitHubClient.Release {
        GitHubClient.Release(
            tagName: tag,
            draft: draft,
            prerelease: prerelease,
            publishedAt: Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now)
        )
    }

    @Test func picksLatestPublishedReleaseMatchingPrefix() {
        let releases = [
            release("windows-v4.0", daysAgo: 1),
            release("macos-v2.0", daysAgo: 10),
            release("macos-v2.1", prerelease: true, daysAgo: 2),
            release("macos-v1.9", daysAgo: 60),
            release("macos-v3.0", draft: true, daysAgo: 0),
        ]
        // Prefix filter: newest published macos-v*, skipping drafts/prereleases.
        #expect(GitHubClient.pickRelease(from: releases, tagPrefix: "macos-v")?.tagName == "macos-v2.0")
        // Case-insensitive prefix.
        #expect(GitHubClient.pickRelease(from: releases, tagPrefix: "MACOS-")?.tagName == "macos-v2.0")
        // No prefix: newest published overall.
        #expect(GitHubClient.pickRelease(from: releases, tagPrefix: nil)?.tagName == "windows-v4.0")
        // No match → nil (sync falls back to the default branch).
        #expect(GitHubClient.pickRelease(from: releases, tagPrefix: "linux-") == nil)
        #expect(GitHubClient.pickRelease(from: [], tagPrefix: nil) == nil)
    }

    // MARK: - Zipball content root

    @Test func findsSingleTopLevelFolderInExtractedZipball() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "gh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = dir.appending(path: "owner-repo-abc123/macOS")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)

        let root = try GitHubClient.contentRoot(in: dir)
        #expect(root.lastPathComponent == "owner-repo-abc123")

        // Two top-level folders → unexpected layout → throws.
        try FileManager.default.createDirectory(at: dir.appending(path: "second"), withIntermediateDirectories: true)
        #expect(throws: GitHubError.self) {
            _ = try GitHubClient.contentRoot(in: dir)
        }
    }

    // MARK: - Token storage

    /// On a fake store: the real Keychain item is the user's own token, which
    /// a test must never overwrite or delete.
    @Test func tokenIsTrimmedAndEmptyDeletes() throws {
        let store = InMemorySecretStore()
        GitHubTokenStore.save("  github_pat_test_123\n", to: store)
        #expect(try GitHubTokenStore.load(from: store) == "github_pat_test_123")
        #expect(try store.readSecret(for: "personal-access-token") == "github_pat_test_123")
        // Saving empty removes the token.
        GitHubTokenStore.save("   ", to: store)
        #expect(try GitHubTokenStore.load(from: store) == nil)
        #expect(try store.readSecret(for: "personal-access-token") == nil)
    }

    @MainActor
    @Test("A Keychain that can't be read is reported as such, not as no token")
    func unreadableKeychainIsReported() throws {
        let store = InMemorySecretStore()
        GitHubTokenStore.save("github_pat_test_123", to: store)
        store.refusesReads = true
        #expect(throws: SecretStoreError.self) { try GitHubTokenStore.load(from: store) }

    }

    @Test func tokenKeepsItsKeychainNames() {
        #expect(GitHubTokenStore.keychain.service == "be.jordythery.intune-deployer.github")
        #expect(GitHubTokenStore.keychain.accessibility == .whenUnlocked)
        #expect(GitHubTokenStore.account == "personal-access-token")
    }

    // MARK: - Persistence migration

    @Test func legacyLocalFolderSourceStillDecodes() throws {
        // sources.json written by earlier builds (no gitHub key).
        let legacy = Data(#"""
        [{"id": "11111111-2222-3333-4444-555555555555",
          "name": "Baselines",
          "kind": {"localFolder": {"bookmark": "AAEC"}},
          "lastKnownPath": "/Users/x/Baselines"}]
        """#.utf8)
        let sources = try JSONDecoder().decode([BaselineSource].self, from: legacy)
        #expect(sources.count == 1)
        #expect(!sources[0].isGitHub)
        #expect(sources[0].gitHub == nil)
    }

    @Test func gitHubSourceRoundTripsThroughJSON() throws {
        let source = BaselineSource(
            name: "owner/repo · macOS",
            kind: .gitHub(GitHubSpec(owner: "owner", repo: "repo", subfolder: "macOS", tagPrefix: "macos-v")),
            lastKnownPath: "https://github.com/owner/repo",
            gitHub: GitHubSyncState(
                syncedTag: "macos-v2.0",
                defaultBranch: "main",
                licenseName: "MIT License",
                licenseSPDX: "MIT",
                lastSynced: .now
            )
        )
        let data = try JSONEncoder().encode([source])
        let decoded = try JSONDecoder().decode([BaselineSource].self, from: data)
        #expect(decoded.first?.gitHubSpec?.tagPrefix == "macos-v")
        #expect(decoded.first?.gitHub?.licenseSPDX == "MIT")
    }
}

@Suite("GitHub sync, end to end")
struct GitHubSyncTests {
    /// A zip shaped like GitHub's zipball: one "owner-repo-sha" folder.
    static func zipball(files: [String: String]) throws -> Data {
        let work = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-zipball-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let root = work.appending(path: "example-baseline-abc1234")
        for (path, contents) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        let zip = work.appending(path: "zipball.zip")
        _ = try AppPackageInspector.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", root.path, zip.path])
        return try Data(contentsOf: zip)
    }

    @MainActor
    @Test("A GitHub source syncs its latest release, is scanned, and a newer release shows as an update")
    func syncAndUpdate() async throws {
        let zip = try Self.zipball(files: ["scripts/hello.sh": Fixtures.plainScript])
        let v1 = #"{"tag_name":"v1.0","draft":false,"prerelease":false,"published_at":"2026-10-01T00:00:00Z"}"#
        let releases = OSAllocatedUnfairLock(initialState: [v1])
        let server = MockServer { request in
            let path = request.path
            if path.hasSuffix("/repos/example/baseline") {
                return .json(200, #"{"default_branch":"main","html_url":"https://github.com/example/baseline","license":{"name":"MIT License","spdx_id":"MIT"}}"#)
            }
            if path.hasSuffix("/releases") {
                return .json(200, "[" + releases.withLock { $0 }.joined(separator: ",") + "]")
            }
            if path.hasSuffix("/zipball/v1.0") { return MockResponse(status: 200, headers: ["Content-Type": "application/zip"], body: zip) }
            return .json(404, #"{"message":"Not Found"}"#)
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceStore(activityLog: ActivityLog(), folder: folder, gitHubSession: server.session, gitHubToken: { nil })
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "baseline"))
        let id = try #require(store.sources.first?.id)
        for _ in 0..<250 where store.items(for: [id]).isEmpty && store.scanErrors[id] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.scanErrors[id] == nil, "\(store.scanErrors[id] ?? "")")
        #expect(store.items(for: [id]).map(\.relativePath) == ["scripts/hello.sh"])
        #expect(store.sources.first?.gitHub?.syncedTag == "v1.0")
        #expect(store.sources.first?.gitHub?.licenseSPDX == "MIT")

        await store.checkGitHubUpdates()
        #expect(store.availableUpdates[id] == nil, "nothing newer yet")
        releases.withLock { $0.append(#"{"tag_name":"v1.1","draft":false,"prerelease":false,"published_at":"2026-10-20T00:00:00Z"}"#) }
        await store.checkGitHubUpdates()
        #expect(store.availableUpdates[id] == "v1.1")
    }

    @MainActor
    @Test("A Keychain that can't be read doesn't stop a public repository's sync; a refused one names the Keychain problem")
    func unreadableKeychainSyncsWithoutToken() async throws {
        let keychain = InMemorySecretStore()
        GitHubTokenStore.save("github_pat_test_123", to: keychain)
        keychain.refusesReads = true
        let zip = try Self.zipball(files: ["scripts/hello.sh": Fixtures.plainScript])
        let server = MockServer { request in
            let path = request.path
            if request.header("Authorization") != nil { return .json(500, "{}") }
            if path.contains("/repos/example/private") { return .json(404, #"{"message":"Not Found"}"#) }
            if path.hasSuffix("/repos/example/baseline") { return .json(200, #"{"default_branch":"main"}"#) }
            if path.hasSuffix("/releases") { return .json(200, "[]") }
            if path.hasSuffix("/zipball/main") { return MockResponse(status: 200, headers: ["Content-Type": "application/zip"], body: zip) }
            return .json(404, #"{"message":"Not Found"}"#)
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-keychain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceStore(activityLog: ActivityLog(), folder: folder, gitHubSession: server.session,
                                gitHubToken: { try GitHubTokenStore.load(from: keychain) })
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "baseline"))
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "private"))
        let ids = store.sources.map(\.id)
        try #require(ids.count == 2)
        for _ in 0..<250 where store.items(for: [ids[0]]).isEmpty || store.scanErrors[ids[1]] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.scanErrors[ids[0]] == nil, "\(store.scanErrors[ids[0]] ?? "")")
        #expect(store.items(for: [ids[0]]).count == 1, "the public repository synced without a token")
        #expect(store.scanErrors[ids[1]]?.contains("The saved GitHub token wasn’t used") == true, "\(store.scanErrors[ids[1]] ?? "")")
        #expect(store.scanErrors[ids[1]]?.contains("Keychain couldn’t be read") == true)
    }
}

/// GitHub's answers, with the zipball held until the test releases it.
/// The held answer waits on a background queue, never on the loading thread.
private final class HeldGitHubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated struct State: Sendable {
        var zip = Data()
        var zipballRequests = 0
        /// Answer the held zipball with a server error.
        var failsZipball = false
        /// Hold the zipball until `release` is signaled.
        var holdsZipball = true
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    static let release = DispatchSemaphore(value: 0)

    static func session(zip: Data) -> URLSession {
        state.withLock { $0 = State(zip: zip) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldGitHubProtocol.self]
        return URLSession(configuration: configuration)
    }

    static var zipballRequests: Int { state.withLock { $0.zipballRequests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/repos/example/baseline") {
            respond(200, Data(#"{"default_branch":"main"}"#.utf8))
        } else if path.hasSuffix("/releases") {
            respond(200, Data("[]".utf8))
        } else if path.hasSuffix("/zipball/main") {
            let (zip, fails, holds) = Self.state.withLock { state in
                state.zipballRequests += 1
                return (state.zip, state.failsZipball, state.holdsZipball)
            }
            DispatchQueue.global().async {
                if holds { Self.release.wait() }
                if fails {
                    self.respond(500, Data(#"{"message":"Server Error"}"#.utf8))
                } else {
                    self.respond(200, zip, contentType: "application/zip")
                }
            }
        } else {
            respond(404, Data(#"{"message":"Not Found"}"#.utf8))
        }
    }

    override func stopLoading() {}

    private func respond(_ status: Int, _ body: Data, contentType: String = "application/json") {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": contentType]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite("GitHub sync while it downloads", .serialized)
struct GitHubSyncHeldTests {
    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @MainActor
    @Test("A rescan during a sync keeps the source scanning, doesn't start a second sync, and runs after the sync")
    func rescanDuringSync() async throws {
        let session = HeldGitHubProtocol.session(zip: try GitHubSyncTests.zipball(files: ["scripts/hello.sh": Fixtures.plainScript]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-rescan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceStore(activityLog: ActivityLog(), folder: folder, gitHubSession: session, gitHubToken: { nil })
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "baseline"))
        let id = try #require(store.sources.first?.id)
        try await waitUntil { HeldGitHubProtocol.zipballRequests == 1 }
        try #require(HeldGitHubProtocol.zipballRequests == 1, "the download is held")

        // e.g. an item edit saved during the download
        await store.scan(sourceID: id)
        #expect(store.scanningSourceIDs.contains(id), "still syncing")
        await store.syncGitHub(sourceID: id)
        #expect(HeldGitHubProtocol.zipballRequests == 1, "no second sync")

        HeldGitHubProtocol.release.signal()
        try await waitUntil { !store.scanningSourceIDs.contains(id) }
        #expect(!store.scanningSourceIDs.contains(id))
        #expect(store.scanErrors[id] == nil, "\(store.scanErrors[id] ?? "")")
        #expect(store.items(for: [id]).map(\.relativePath) == ["scripts/hello.sh"])
    }

    @MainActor
    @Test("A source removed during its first sync leaves no downloaded content behind")
    func removedDuringSync() async throws {
        let session = HeldGitHubProtocol.session(zip: try GitHubSyncTests.zipball(files: ["scripts/hello.sh": Fixtures.plainScript]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-removed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceStore(activityLog: ActivityLog(), folder: folder, gitHubSession: session, gitHubToken: { nil })
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "baseline"))
        let id = try #require(store.sources.first?.id)
        try await waitUntil { HeldGitHubProtocol.zipballRequests == 1 }
        try #require(HeldGitHubProtocol.zipballRequests == 1)

        store.removeSource(id: id)
        HeldGitHubProtocol.release.signal()
        try await waitUntil { !store.scanningSourceIDs.contains(id) }
        #expect(!store.scanningSourceIDs.contains(id))
        let cache = folder.appending(path: "GitHubSources/\(id.uuidString)")
        #expect(!FileManager.default.fileExists(atPath: cache.path), "the removed source's download is deleted")
    }

    @MainActor
    @Test("A rescan asked for during a sync that fails still runs, on the content synced before")
    func rescanAfterFailedSync() async throws {
        let session = HeldGitHubProtocol.session(zip: try GitHubSyncTests.zipball(files: ["scripts/hello.sh": Fixtures.plainScript]))
        HeldGitHubProtocol.state.withLock { $0.holdsZipball = false }
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-failed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceStore(activityLog: ActivityLog(), folder: folder, gitHubSession: session, gitHubToken: { nil })
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "baseline"))
        let id = try #require(store.sources.first?.id)
        try await waitUntil { store.items(for: [id]).count == 1 }
        try #require(store.items(for: [id]).count == 1)

        // the next sync is held, then fails
        HeldGitHubProtocol.state.withLock { $0.holdsZipball = true; $0.failsZipball = true }
        let sync = Task { await store.syncGitHub(sourceID: id) }
        try await waitUntil { HeldGitHubProtocol.zipballRequests == 2 }
        try #require(HeldGitHubProtocol.zipballRequests == 2)
        // a file appears in the synced content (as an edit would change it)
        let content = folder.appending(path: "GitHubSources/\(id.uuidString)/content")
        let top = try #require(try FileManager.default.contentsOfDirectory(at: content, includingPropertiesForKeys: nil)
            .first { !$0.lastPathComponent.hasPrefix(".") })
        try Data(Fixtures.plainScript.utf8).write(to: top.appending(path: "scripts/second.sh"))
        await store.scan(sourceID: id)

        HeldGitHubProtocol.release.signal()
        await sync.value
        #expect(store.items(for: [id]).count == 2, "the rescan ran after the failed sync")
        #expect(store.scanErrors[id]?.hasPrefix("Sync failed") == true, "\(store.scanErrors[id] ?? "nil")")
        #expect(!store.scanningSourceIDs.contains(id))
    }

    @MainActor
    @Test("A source removed during a download that then fails leaves no folder and no error behind")
    func removedDuringFailedSync() async throws {
        let session = HeldGitHubProtocol.session(zip: Data())
        HeldGitHubProtocol.state.withLock { $0.failsZipball = true }
        let folder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployerTests-removedfail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SourceStore(activityLog: ActivityLog(), folder: folder, gitHubSession: session, gitHubToken: { nil })
        store.addGitHubSource(GitHubSpec(owner: "example", repo: "baseline"))
        let id = try #require(store.sources.first?.id)
        try await waitUntil { HeldGitHubProtocol.zipballRequests == 1 }
        try #require(HeldGitHubProtocol.zipballRequests == 1)

        store.removeSource(id: id)
        HeldGitHubProtocol.release.signal()
        try await waitUntil { !store.scanningSourceIDs.contains(id) }
        #expect(store.scanErrors[id] == nil)
        let cache = folder.appending(path: "GitHubSources/\(id.uuidString)")
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }
}
