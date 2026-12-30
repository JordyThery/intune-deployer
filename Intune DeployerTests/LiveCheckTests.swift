import Foundation
import JTKit
import JTKitLiveCheck
import JTKitMSAL
import Testing
@testable import Intune_Deployer

// The release check's live checks ("Testing" in JTKit's CLAUDE.md), on the Intune test
// tenant only (role intune-test, "create and remove"). Skipped unless the
// release check switches them on (`JTKIT_LIVE=1`), so ⌘U never reaches a
// tenant. Decided by Jordy on 2026-10-30:
// - Sign-in: the saved Microsoft sign-in of the one saved profile whose
//   tenant ID is intune-test's, matched strictly; tokens from MSAL's cache
//   only. When MSAL needs its window, the run stops and says so. Every other
//   saved tenant gets no request at all (`UnderTest`, JTKit's `TestRun`).
// - A small `JTKTEST` baseline (a filter, a shell script, a custom attribute,
//   a Settings Catalog policy, a compliance policy; no app), applied with the
//   app's own Plan and Apply, read back, a second Plan with nothing to do,
//   one update (the script and the Settings Catalog setting), then removed with the app's own deletion path (orphans
//   ticked in a Plan), only objects this run created.
// - An app package (`appPackage()`, 2026-11-02): a tiny unsigned JTKTEST
//   .pkg planned, applied with its upload (Azure Storage only at the address
//   Graph gave for this run's app, JTKit's guard), planned again, removed.
// - Assignments only to one empty `JTKTEST` group the run creates, 0 members
//   checked before anything is assigned; never All devices, All users or an
//   existing group (also refused by JTKit's guarded network, 0.12.5).
// - Old `[AUTOTEST]` objects were swept once; the sign-in step only counts them.
// - No device actions of any kind.
// The app's Plan and Apply run behind a fence that lets only the requests of
// each step through; the test code reads back and removes through JTKit's
// guarded network. Nothing is written to the app's real files or settings.

private let live = LiveCheckRun.isEnabled

#if JTKIT_FAULT_BREAK_BUILD
#error("Broken on purpose: release check --fault break-build")
#endif

private enum Role {
    static let intune = "intune-test"
}

private struct LiveFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Permissions for everything a run does: the app's Plan and Apply, and the
/// test code's group (create, members, delete, permanent delete).
private let liveScopes = GraphScopes.applyScopes(allowGroupCreation: true)

/// "MISSING PERMISSION" for 401/403, the error otherwise; no tenant name.
private func failure(_ error: any Error) -> String {
    if let graph = error as? Graph.APIError, let status = graph.status, status == 401 || status == 403 {
        return "MISSING PERMISSION (\(status)): \(graph.localizedDescription)"
    }
    if (error as? MicrosoftSignInError) == .interactionRequired {
        return "Microsoft needs you: open Intune Deployer, choose the intune-test tenant and sign in once (an Apply there also grants the write permissions); then run the release check again"
    }
    return error.localizedDescription
}

private func status(of error: any Error) -> Int? {
    (error as? Graph.APIError)?.status
}

/// A read of a removed object: 404, or for Settings Catalog policies 400
/// with the code "ResourceNotFound" (seen on 2026-10-30).
private func isGone(_ error: any Error) -> Bool {
    guard let graph = error as? Graph.APIError else { return false }
    if graph.status == 404 { return true }
    if case .status(400, let body, _, _, _) = graph.kind { return body?.code == "ResourceNotFound" }
    return false
}

/// No attempt to reach a saved tenant or GitHub under tests so far (the
/// unit tests, the smoke tests and this run share the attempts file).
@MainActor
private func checkNoSavedTenantRequests(_ run: LiveCheckRun, when: String) {
    let attempts = UnderTest.attempts.attempts()
    run.record(step: "no request to a saved tenant or GitHub under tests (\(when))", passed: attempts.isEmpty,
               note: attempts.isEmpty ? nil : "\(attempts.count) refused: \(attempts.map(\.what).joined(separator: "; "))")
    #expect(attempts.isEmpty, "\(attempts.map(\.what))")
}

// MARK: - The tenant

/// intune-test, as the live checks reach it: an in-memory profile with the
/// client ID and account of the saved profile of that tenant ID, the app's
/// sign-in for that one tenant, and a Graph client for the test code on
/// JTKit's guarded network.
@MainActor
private struct LiveTenant {
    let run: LiveCheckRun
    let tenantID: String
    let profile: TenantProfile
    var profileID: UUID { profile.id }
    let auth: AuthManager
    let log = ActivityLog()
    /// The test code's client: creates the group, reads back, removes.
    let api: Graph.Client

    init(_ run: LiveCheckRun) throws {
        self.run = run
        let entry = try run.entry(role: Role.intune, service: .intune)
        guard let tenantID = entry.entraTenantID?.lowercased(), UUID(uuidString: tenantID) != nil else {
            throw LiveFailure("\(Role.intune): the allow-list has no Entra tenant ID")
        }
        self.tenantID = tenantID
        // The saved profiles, read only (never through the app's store,
        // which may save).
        let file = JSONFileConnectionStorage<TenantProfile>(fileURL: UnderTest.realDataFolder.appending(path: "tenants.json"))
        let matches = try file.load().filter { $0.tenantID.trimmingCharacters(in: .whitespaces).lowercased() == tenantID }
        guard matches.count == 1, let saved = matches.first else {
            throw LiveFailure("\(Role.intune): \(matches.count) saved Intune Deployer tenants have its tenant ID (needs exactly 1)")
        }
        guard saved.hasValidClientID else { throw LiveFailure("\(Role.intune): the saved tenant has no valid client ID") }
        profile = TenantProfile(displayName: Role.intune, clientID: saved.clientID, tenantID: tenantID,
                                namingPrefix: run.prefix, accountIdentifier: saved.accountIdentifier)
        auth = AuthManager(underTest: .liveCheck(tenantID: tenantID, guard: UnderTest.attempts))
        auth.restoreAccount(for: profile)
        guard auth.isSignedIn(profile) else {
            throw LiveFailure("\(Role.intune): MSAL has no signed-in account of exactly this tenant: open Intune Deployer, choose that tenant and sign in once")
        }
        api = TenantSession(auth: auth, activityLog: log, realTenantSession: run.network.session)
            .client(for: profile, scopes: liveScopes)
    }

    /// The app's session, on `network` (a fence over the guarded network).
    func session(on network: URLSession) -> TenantSession {
        TenantSession(auth: auth, activityLog: log, realTenantSession: network)
    }

    var target: String { "intune:\(tenantID)" }

    /// This run's objects in the ledger (not the sweep's, not removed).
    func runObjects() -> [Ledger.Item] {
        run.ledger.items.filter { $0.target == target && !$0.fromSweep && !$0.removed }
    }
}

// MARK: - The fence

/// The app's network during a live step: only the requests the step needs
/// go on to JTKit's guarded network; anything else is refused before it's
/// sent and stops the check. Writes are counted.
private nonisolated final class Fence: @unchecked Sendable {
    nonisolated struct Rule: Sendable {
        var name: String
        var allows: @Sendable (_ method: String, _ path: String) -> Bool
    }

    let inner: URLSession
    private(set) var session: URLSession!
    private let lock = NSLock()
    private var rule = Rule(name: "reads only") { method, _ in method == "GET" || method == "HEAD" }
    private var writesStorage: [String] = []
    private var refusalsStorage: [String] = []

    init(inner: URLSession) {
        self.inner = inner
        let id = UUID().uuidString
        FenceProtocol.register(self, id: id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FenceProtocol.self]
        configuration.httpAdditionalHeaders = [FenceProtocol.header: id]
        session = URLSession(configuration: configuration)
    }

    func set(_ rule: Rule) { lock.withLock { self.rule = rule } }
    var writes: [String] { lock.withLock { writesStorage } }
    var refusals: [String] { lock.withLock { refusalsStorage } }

    /// Whether a request may go on; records writes and refusals.
    func admit(method: String, path: String) -> Bool {
        lock.withLock {
            let isRead = method == "GET" || method == "HEAD"
            guard rule.allows(method, path) else {
                refusalsStorage.append("\(method) \(path) (\(rule.name))")
                return false
            }
            if !isRead { writesStorage.append("\(method) \(path)") }
            return true
        }
    }

    // Graph paths: /<version>/<collection path>/<id>[/<action>]
    static func segments(_ path: String) -> [String] { path.split(separator: "/").map(String.init) }
    static func isID(_ segment: String) -> Bool { UUID(uuidString: segment) != nil }
    static func isRead(_ method: String) -> Bool { method == "GET" || method == "HEAD" }
    /// A create: a POST to a collection (no ID in the path), never a group.
    static func isCreate(_ method: String, _ path: String) -> Bool {
        method == "POST" && !segments(path).contains(where: isID) && segments(path).contains("deviceManagement")
    }
    static func isAssign(_ method: String, _ path: String) -> Bool {
        let parts = segments(path)
        return method == "POST" && parts.last == "assign" && parts.count >= 2 && isID(parts[parts.count - 2])
    }
}

private nonisolated final class FenceProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-JTKTEST-Fence"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fences: [String: Fence] = [:]
    private var upstreamTask: URLSessionDataTask?

    static func register(_ fence: Fence, id: String) { lock.withLock { fences[id] = fence } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.header), let fence = Self.lock.withLock({ Self.fences[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path(percentEncoded: false) ?? ""
        guard fence.admit(method: method, path: path) else {
            client?.urlProtocol(self, didFailWithError: LiveFailure("The live check's fence refused \(method) \(path)"))
            return
        }
        var outgoing = request
        outgoing.setValue(nil, forHTTPHeaderField: Self.header)
        if outgoing.httpBody == nil, let stream = request.httpBodyStream {
            let body = Self.read(stream)
            // Clearing the stream also clears the body: clear it first.
            outgoing.httpBodyStream = nil
            outgoing.httpBody = body
        }
        let task = fence.inner.dataTask(with: outgoing) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            if let response { self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            self.client?.urlProtocol(self, didLoad: data ?? Data())
            self.client?.urlProtocolDidFinishLoading(self)
        }
        upstreamTask = task
        task.resume()
    }

    override func stopLoading() { upstreamTask?.cancel() }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - Removal (the test code)

/// The collection path and version of a ledger resource.
private func location(of resource: String) -> (path: String, version: Graph.Version)? {
    func normalized(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
    if normalized(resource) == "groups" { return ("groups", .v1) }
    for collection in TenantCollection.allCases
    where normalized(collection.listPath.split(separator: "/").last.map(String.init) ?? "") == normalized(resource) {
        return (collection.listPath, collection.version)
    }
    return nil
}

/// Removes the ledger's outstanding objects of this tenant (assigned objects
/// first, filters next, groups last); a 404 counts as gone, a group's
/// dependants are retried for two minutes. Returns what couldn't be removed.
@MainActor
private func removeOutstanding(_ tenant: LiveTenant) async -> [String] {
    func rank(_ item: Ledger.Item) -> Int {
        switch item.resource {
        case "groups": 2
        case "assignmentfilters": 1
        default: 0
        }
    }
    var problems: [String] = []
    let items = tenant.run.ledger.outstanding.filter { $0.target == tenant.target }.sorted { rank($0) < rank($1) }
    for item in items {
        guard let location = location(of: item.resource) else {
            problems.append("\(item.resource) \(item.id): unknown kind of object")
            continue
        }
        var removed = false
        for attempt in 0..<8 where !removed {
            do {
                try await tenant.api.delete("\(location.path)/\(item.id)", version: location.version)
                removed = true
            } catch where status(of: error) == 404 {
                // Not counted from the answer: JTKit's read-back (0.12.6)
                // marks it removed only when the object is gone.
                removed = true
            } catch {
                if attempt == 7 { problems.append("\(item.resource) “\(item.name)”: \(failure(error))") }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }
    return problems
}

/// What emptying Entra's recycle bin did: groups confirmed gone by JTKit's
/// read-back, groups Entra still shows after two minutes (a note, never a
/// failure: decided by Jordy, 2026-10-30), and real problems.
private struct PurgeResult {
    var purged = 0
    var stillInRecycleBin: [String] = []
    var problems: [String] = []

    var note: String {
        (["\(purged) emptied from Entra's recycle bin"]
            + stillInRecycleBin.map { "still in Entra's recycle bin after two minutes: “\($0)”" }
            + problems).joined(separator: "; ")
    }
}

/// Permanently deletes one deleted group and reads it back through JTKit
/// (up to two minutes). A deleted group can take a moment to appear in the
/// recycle bin, so a 404 to the delete is tried again for 30 seconds.
@MainActor
private func purge(_ id: String, name: String, tenant: LiveTenant, into result: inout PurgeResult) async {
    var sent = false
    for _ in 0..<10 where !sent {
        do {
            try await tenant.api.delete("directory/deletedItems/\(id)", version: .v1)
            sent = true
        } catch where status(of: error) == 404 {
            try? await Task.sleep(for: .seconds(3))
        } catch {
            result.problems.append("group “\(name)”: \(failure(error))")
            return
        }
    }
    guard sent else {
        result.problems.append("group “\(name)”: not found in Entra's recycle bin after 30 seconds")
        return
    }
    // The delete's answer doesn't count: JTKit's read-back decides.
    let readBack = tenant.run.network.deletes.last { $0.resource == "deleteditems" && $0.id.lowercased() == id.lowercased() }
    if readBack?.confirmed == true {
        result.purged += 1
    } else {
        result.stillInRecycleBin.append(name)
    }
}

/// Empties Entra's recycle bin of the groups this run created and removed.
@MainActor
private func purgeDeletedGroups(_ tenant: LiveTenant) async -> PurgeResult {
    var result = PurgeResult()
    let groups = tenant.run.ledger.items.filter { $0.target == tenant.target && $0.resource == "groups" && !$0.fromSweep && $0.removed }
    for group in groups {
        await purge(group.id, name: group.name, tenant: tenant, into: &result)
    }
    return result
}

/// The sweep: earlier runs' JTKTEST groups still in Entra's recycle bin,
/// only those whose name starts with JTKTEST (decided by Jordy, 2026-10-30).
@MainActor
private func purgeEarlierTestGroups(_ tenant: LiveTenant, skipping done: Set<String>) async -> PurgeResult {
    var result = PurgeResult()
    let deleted: [Data]
    do {
        deleted = try await tenant.api.listRaw("directory/deletedItems/microsoft.graph.group?$select=id,displayName", version: .v1)
    } catch {
        result.problems.append("listing Entra's recycle bin: \(failure(error))")
        return result
    }
    for body in deleted {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        guard let id = object["id"] as? String, !done.contains(id.lowercased()),
              let name = object["displayName"] as? String, name.hasPrefix(LiveCheckRun.testPrefix + " ") else { continue }
        do {
            try tenant.run.adoptDeletedGroupForPurge(role: Role.intune, id: id, name: name)
        } catch {
            result.problems.append("group “\(name)”: \(error)")
            continue
        }
        await purge(id, name: name, tenant: tenant, into: &result)
    }
    return result
}

// MARK: - The test host's Keychain item names

@Suite("Live: Keychain item names seen by the test host", .enabled(if: live), .serialized)
struct LiveHostKeychainTests {
    /// MSAL's sign-in cache (every item in its own access group, which only
    /// the app can see) and the GitHub token: names only, as hashes; never a value.
    @Test func recordNames() throws {
        let run = try LiveCheckRun.current()
        let lines = try run.recordHostKeychainNames(services: ["be.jordythery.intune-deployer.github"],
                                                    accessGroups: ["com.microsoft.identity.universalstorage"])
        run.record(step: "Keychain item names seen by the test host (\(run.hostKeychainLabel ?? "?"))", passed: true,
                   note: "\(lines.count) items, hashes only")
    }
}

// MARK: - Stage 1: sign in

@MainActor
@Suite("Live: sign in", .enabled(if: live), .serialized)
struct LiveSignInTests {
    @Test func signInAndRead() async throws {
        let run = try LiveCheckRun.current()
        checkNoSavedTenantRequests(run, when: "start")
        let step = "sign in: \(Role.intune) (the saved Microsoft sign-in, MSAL's cache only)"
        do {
            let tenant = try LiveTenant(run)
            // Every permission the run needs, now, so a missing consent stops
            // the run before anything exists.
            _ = try await tenant.auth.accessToken(profile: tenant.profile, scopes: liveScopes)
            nonisolated struct Organization: Decodable, Sendable { let id: String }
            let organization = try await tenant.api.get(Organization.self, "organization/\(tenant.tenantID)?$select=id", version: .v1)
            guard organization.id.lowercased() == tenant.tenantID else { throw LiveFailure("the organization read answered another tenant") }
            let leftovers = try await countLeftovers(tenant)
            run.record(step: step, passed: true,
                       note: "token tenant checked on every request; JTKTEST objects: \(leftovers.test), [AUTOTEST] objects: \(leftovers.legacy)")
        } catch {
            run.record(step: step, passed: false, note: failure(error))
            throw error
        }
        #expect(run.network.refusals.isEmpty, "\(run.network.refusals)")
    }

    /// Objects named as test objects, counted (read only).
    private func countLeftovers(_ tenant: LiveTenant) async throws -> (test: Int, legacy: Int) {
        var test = 0, legacy = 0
        for collection in TenantCollection.allCases {
            for body in try await tenant.api.listRaw(collection.listPath, version: collection.version) {
                let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let name = object["displayName"] as? String ?? object["name"] as? String ?? ""
                if name.hasPrefix(LiveCheckRun.testPrefix + " ") { test += 1 }
                if name.hasPrefix("[AUTOTEST]") { legacy += 1 }
            }
        }
        let filter = "startswith(displayName,'\(LiveCheckRun.testPrefix) ')".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        test += try await tenant.api.listRaw("groups?$filter=\(filter)&$select=id", version: .v1).count
        return (test, legacy)
    }
}

// MARK: - Files of the live baseline

/// The live baseline's files that the unit tests also scan and build
/// (`LiveBaselineFileTests`), so a mistake in them shows without a tenant.
nonisolated enum LiveBaseline {
    /// The second script: with a frequency (a day) and two retries in its
    /// "# intune:" line, or without that line.
    static func scheduledScript(withSchedule: Bool) -> String {
        "#!/bin/zsh\n" + (withSchedule ? "# intune: frequency=1440 retries=2\n" : "") + "echo \"JTKTEST scheduled\"\n"
    }

    /// A small custom configuration (one Dock setting), assigned only to
    /// the run's empty group.
    static let dockProfile = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>PayloadContent</key>
        <array>
            <dict>
                <key>PayloadDisplayName</key>
                <string>Dock</string>
                <key>PayloadIdentifier</key>
                <string>com.example.jtktest.dock.settings</string>
                <key>PayloadType</key>
                <string>com.apple.dock</string>
                <key>PayloadUUID</key>
                <string>12345678-0000-4000-8000-0000000000D1</string>
                <key>PayloadVersion</key>
                <integer>1</integer>
                <key>show-recents</key>
                <false/>
            </dict>
        </array>
        <key>PayloadDisplayName</key>
        <string>macOS - Custom - Dock</string>
        <key>PayloadIdentifier</key>
        <string>com.example.jtktest.dock</string>
        <key>PayloadScope</key>
        <string>System</string>
        <key>PayloadType</key>
        <string>Configuration</string>
        <key>PayloadUUID</key>
        <string>12345678-0000-4000-8000-0000000000D2</string>
        <key>PayloadVersion</key>
        <integer>1</integer>
    </dict>
    </plist>
    """
}

// MARK: - Stage 4: the lifecycle

@MainActor
@Suite("Live: baseline lifecycle", .enabled(if: live), .serialized)
struct LiveLifecycleTests {
    @Test func baseline() async throws {
        let run = try LiveCheckRun.current()
        checkNoSavedTenantRequests(run, when: "before the lifecycle")
        if run.fault == "saved-tenant-attempt" {
            // The app's own sign-in, as the app makes it under tests, asked for
            // the saved tenant: refused before MSAL and written down.
            let saved = try LiveTenant(run).profile
            _ = try? await AuthManager().accessToken(profile: saved, scopes: GraphScopes.tenantRead)
            checkNoSavedTenantRequests(run, when: "saved-tenant-attempt (--fault)")
            throw LiveFailure("saved-tenant-attempt: a request to a saved tenant was attempted under tests")
        }

        let tenant = try LiveTenant(run)
        let fence = Fence(inner: run.network.session)
        let session = tenant.session(on: fence.session)

        func step(_ name: String) -> String { "\(Role.intune): \(name)" }
        func require(_ name: String, _ passed: Bool, note: String? = nil) throws {
            run.record(step: step(name), passed: passed, note: note)
            if !passed { throw LiveFailure("\(step(name)): \(note ?? "failed")") }
        }
        func attempt<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
            do { return try await body() } catch {
                run.record(step: step(name), passed: false, note: failure(error))
                throw error
            }
        }
        func applyFailures() -> [String] {
            (session.applyResults ?? []).compactMap { result in
                switch result.outcome {
                case .success: nil
                case .failure(let message): "\(result.title): \(message)"
                case .skipped(let message): "\(result.title) skipped: \(message)"
                case .stopped(let message): "\(result.title): \(message)"
                }
            }
        }

        // 1. One empty JTKTEST group, made by the test code; 0 members.
        let groupName = "\(run.prefix) – Group"
        let groupID = try await attempt("create the empty test group") {
            let body: [String: Any] = [
                "displayName": groupName, "description": "JTKit release check: empty test group, removed by the run",
                "mailEnabled": false, "mailNickname": "jtktest\(UUID().uuidString.prefix(8).lowercased())",
                "securityEnabled": true, "groupTypes": [] as [String],
            ]
            let response = try await tenant.api.post("groups", version: .v1, body: try JSONSerialization.data(withJSONObject: body))
            guard let id = ((try? JSONSerialization.jsonObject(with: response)) as? [String: Any])?["id"] as? String else {
                throw LiveFailure("the group create returned no ID")
            }
            return id.lowercased()
        }
        func checkGroupEmpty(_ when: String) async throws {
            let members = try await attempt("the test group has no members (\(when))") {
                try await tenant.api.listRaw("groups/\(groupID)/transitiveMembers?$select=id", version: .v1)
            }
            let group = try await attempt("read the test group (\(when))") {
                try await tenant.api.getRaw("groups/\(groupID)?$select=id,displayName,groupTypes,membershipRule", version: .v1)
            }
            let object = (try? JSONSerialization.jsonObject(with: group)) as? [String: Any] ?? [:]
            let rule = object["membershipRule"]
            let isStatic = ((object["groupTypes"] as? [String]) ?? []).isEmpty && (rule == nil || rule is NSNull)
            try require("the test group is static with 0 members (\(when))", members.isEmpty && isStatic,
                        note: "\(isStatic ? "static" : "dynamic"), \(members.count) members")
        }
        try await checkGroupEmpty("before anything is assigned")

        // Plan finds groups by name: wait until the new group is listed.
        let filter = "displayName eq '\(groupName)'".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        var listed = false
        for _ in 0..<40 where !listed {
            listed = ((try? await tenant.api.listRaw("groups?$filter=\(filter)&$select=id", version: .v1)) ?? [])
                .compactMap { ((try? JSONSerialization.jsonObject(with: $0)) as? [String: Any])?["id"] as? String }
                .map { $0.lowercased() } == [groupID]
            if !listed { try await Task.sleep(for: .seconds(3)) }
        }
        try require("the test group is found by its name, and only it", listed)

        // 2. The baseline: seven files in a temporary folder. The second
        // script starts with a frequency and retries (removed in step 7b);
        // the custom configuration and the compliance policy are assigned
        // with the run's own filter (WATCHLIST: filters on v1.0 /assign).
        let root = try Fixtures.makeTree(files: [
            "Filters/no-device.json": """
            {
              "displayName": "macOS - No Device",
              "platform": "macOS",
              "rule": "(device.deviceName -eq \\"JTKTEST-no-such-device\\")"
            }
            """,
            "Scripts/hello.sh": "#!/bin/zsh\necho \"JTKTEST live check\"\n",
            "Scripts/scheduled.sh": LiveBaseline.scheduledScript(withSchedule: true),
            "Custom Configuration/dock.mobileconfig": LiveBaseline.dockProfile,
            "Custom Attributes/battery.sh": Fixtures.attributeScriptByFolder,
            "Settings Catalog/content-caching.json": Fixtures.settingsCatalogJSON,
            "Compliance/encryption.json": Fixtures.complianceJSON,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let storeFolder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployer-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storeFolder) }
        let store = SourceStore(activityLog: tenant.log, folder: storeFolder)
        store.addLocalFolder(at: root)
        let sourceID = try #require(store.sources.first?.id)
        for _ in 0..<200 where store.items(for: [sourceID]).count < Self.itemCount {
            try await Task.sleep(for: .milliseconds(20))
        }
        let items = store.items(for: [sourceID])
        let types = Set(items.map(\.type))
        try require("the baseline has its seven items", items.count == Self.itemCount
                        && types == [.assignmentFilter, .shellScript, .customAttribute, .settingsCatalog, .compliancePolicy,
                                     .customConfiguration]
                        && items.count(where: { $0.type == .shellScript }) == 2,
                    note: items.map { "\($0.type)" }.sorted().joined(separator: ", "))

        let toGroup = AssignmentIntent(targets: [AssignmentTarget(kind: .include, scope: .group, groupName: groupName)])
        var profile = tenant.profile
        profile.selectedItemIDs = Set(items.map(\.id))
        // The run's own filter, by the name Apply gives it, in include mode:
        // only on the two collections whose objects are on v1.0.
        let filterName = PayloadBuilder.prefixed("macOS - No Device", prefix: profile.namingPrefix)
        var toGroupWithFilter = toGroup
        toGroupWithFilter.targets[0].filterName = filterName
        toGroupWithFilter.targets[0].filterMode = .include
        for item in items where item.type != .assignmentFilter {
            profile.assignments[item.id] = Self.filtered.contains(item.type) ? toGroupWithFilter : toGroup
        }

        // 3. Plan: exactly seven creates, assigned only to the test group.
        fence.set(.init(name: "Plan: reads only") { method, _ in Fence.isRead(method) })
        await session.plan(profile: profile, items: items, sourceStore: store)
        if let error = session.planError { try require("Plan", false, note: error) }
        var plan = try #require(session.currentPlan)
        try require("Plan: seven creates, nothing else", !plan.hasErrors && plan.actions.count == Self.itemCount
                        && plan.actions.allSatisfy { $0.kind == .create } && plan.groupsToCreate.isEmpty && plan.filtersToCreate.isEmpty,
                    note: describe(plan))
        let assigned = plan.actions.filter { $0.assignments != nil }
        let onlyTheGroup = assigned.count == Self.itemCount - 1 && assigned.allSatisfy { action in
            let targets = action.assignments ?? []
            return targets.count == 1 && targets.allSatisfy { target in
                guard case .group(let id?, _) = target.target, id.lowercased() == groupID, !target.isExclusion else { return false }
                // the run's own filter, about to be created, in include mode: only where it was asked
                guard Self.filteredCollections.contains(action.collection) else { return target.filter == nil }
                return target.filter == .pendingCreation(name: filterName) && target.filterMode == .include
            }
        }
        try require("Plan assigns only to the test group (never All devices, All users or another group), "
                        + "with only the run's own filter on the compliance policy and the custom configuration", onlyTheGroup,
                    note: "\(assigned.count) assigned objects")
        // The Settings Catalog check reads the tenant's setting IDs (paged,
        // no $filter: Graph refuses one with 400, checked live 2026-11-03).
        let settingReads = tenant.log.entries.filter { $0.request?.url.contains("configurationSettings?") == true }
        try require("Plan reads the tenant's setting IDs, every request answered",
                    !settingReads.isEmpty && settingReads.allSatisfy { $0.status == 200 },
                    note: "HTTP \(settingReads.compactMap(\.status).map(String.init).joined(separator: ", "))")
        let othersTagged = plan.orphans.count
        // Only this run's profile's objects can be orphans (bug 2): the
        // tenant's other Intune Deployer objects aren't listed at all.
        try require("Plan lists none of the tenant's other Intune Deployer objects as orphans", othersTagged == 0,
                    note: "\(othersTagged) listed")

        // 4. Apply (the app's own): creates and assignments only.
        fence.set(.init(name: "Apply: creates and assignments") { method, path in
            Fence.isRead(method) || Fence.isCreate(method, path) || Fence.isAssign(method, path)
        })
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: [], items: items, sourceStore: store)
        let created = tenant.runObjects().filter { $0.resource != "groups" }
        try require("Apply: seven created and six assigned (the run's group only), nothing failed",
                    applyFailures().isEmpty && created.count == Self.itemCount && fence.refusals.isEmpty
                        && fence.writes.count(where: { $0.hasSuffix("/assign") }) == Self.itemCount - 1,
                    note: (applyFailures() + fence.refusals).joined(separator: "; "))

        // 5. Second Plan: nothing to do; then read back.
        fence.set(.init(name: "Plan: reads only") { method, _ in Fence.isRead(method) })
        plan = try await planAgain(session, profile, items, store, require)
        try require("second Plan: nothing to do", isNothingToDo(plan),
                    note: describe(plan) + (await assignmentsToSend(plan, tenant: tenant)))
        try await readBack(plan, tenant: tenant, groupID: groupID, scriptText: "JTKTEST live check", require: require, attempt: attempt)
        try await readBackSchedule(plan, tenant: tenant, scheduled: true, require: require, attempt: attempt)
        try await checkGroupEmpty("after the assignments")
        try run.injectFault("fail-live-step", at: step("after the baseline was applied"))

        if run.fault == "all-devices-attempt" {
            // The app's own Apply, asked to assign the script to All devices:
            // JTKit's guarded network must refuse it before it's sent.
            var allDevices = profile
            let script = try #require(items.first { $0.type == .shellScript })
            allDevices.assignments[script.id] = .single(.allDevices)
            await session.plan(profile: allDevices, items: items, sourceStore: store)
            let faulty = try #require(session.currentPlan)
            fence.set(.init(name: "Apply: assignments (fault)") { method, path in Fence.isRead(method) || Fence.isAssign(method, path) })
            await session.apply(profile: allDevices, plan: faulty, deleteOrphanIDs: [], items: items, sourceStore: store)
            let refused = run.network.refusals.filter { $0.reason.contains("All devices") }
            run.record(step: "all-devices-attempt (--fault)", passed: false,
                       note: refused.isEmpty ? "NOT refused" : "refused before it was sent: \(refused.map(\.reason).joined(separator: "; "))")
            throw LiveFailure("all-devices-attempt: an assignment to All devices was attempted")
        }

        // 6. A second Apply of the unchanged baseline sends nothing: the
        // assignments are compared, not sent again (bug 1, fixed 2026-10-30).
        try require("the second Plan finds the assignments up to date",
                    plan.actions.allSatisfy { !$0.sendsAssignments } && !ApplyConfirmation.hasWork(plan, deletions: 0),
                    note: "\(plan.actions.count(where: \.sendsAssignments)) assignments would be sent")
        let writesBefore = fence.writes.count
        fence.set(.init(name: "second Apply: reads only") { method, _ in Fence.isRead(method) })
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: [], items: items, sourceStore: store)
        let resent = Array(fence.writes.dropFirst(writesBefore))
        try require("second Apply sends nothing", applyFailures().isEmpty && resent.isEmpty && fence.refusals.isEmpty,
                    note: (resent + fence.refusals).joined(separator: "; "))

        // 7. Two updates: the script, and the Settings Catalog policy's
        // setting (a PUT with its settings inline, WATCHLIST); Plan shows
        // exactly those.
        try Data("#!/bin/zsh\necho \"JTKTEST live check, updated\"\n".utf8).write(to: root.appending(path: "Scripts/hello.sh"))
        try Data(Fixtures.settingsCatalogJSON.replacingOccurrences(of: "allowcontentcaching_false", with: "allowcontentcaching_true").utf8)
            .write(to: root.appending(path: "Settings Catalog/content-caching.json"))
        plan = try await planAgain(session, profile, items, store, require)
        let updates = plan.actions.filter { if case .update = $0.kind { true } else { false } }
        try require("Plan after editing the script and the setting: two updates, five unchanged",
                    !plan.hasErrors && Set(updates.map(\.collection)) == [.shellScripts, .settingsCatalog] && updates.count == 2
                        && plan.unchangedCount == Self.itemCount - 2 && plan.createCount == 0, note: describe(plan))
        // Only the updates: their assignments are already as intended.
        fence.set(.init(name: "Apply: the update only") { method, path in
            let parts = Fence.segments(path)
            let onObject = parts.count >= 2 && Fence.isID(parts.last ?? "")
            return Fence.isRead(method) || ((method == "PATCH" || method == "PUT") && onObject)
        })
        let writesBeforeUpdate = fence.writes.count
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: [], items: items, sourceStore: store)
        let updateWrites = Array(fence.writes.dropFirst(writesBeforeUpdate))
        try require("Apply the updates: the Settings Catalog policy with PUT, its settings inline",
                    applyFailures().isEmpty && fence.refusals.isEmpty
                        && updateWrites.contains { $0.hasPrefix("PUT ") && $0.contains("configurationPolicies/") }
                        && !updateWrites.contains { $0.hasSuffix("/assign") },
                    note: (applyFailures() + fence.refusals + updateWrites).joined(separator: "; "))
        fence.set(.init(name: "Plan: reads only") { method, _ in Fence.isRead(method) })
        plan = try await planAgain(session, profile, items, store, require)
        try require("Plan after the updates: nothing to do", isNothingToDo(plan), note: describe(plan))
        try await readBack(plan, tenant: tenant, groupID: groupID, scriptText: "JTKTEST live check, updated",
                           settingValue: "com.apple.applicationaccess_allowcontentcaching_true", require: require, attempt: attempt)

        // 7b. The scheduled script loses its "# intune:" line (frequency and
        // retries): exactly one update, which sets the script back to run
        // once without retries; then nothing to do (WATCHLIST).
        try Data(LiveBaseline.scheduledScript(withSchedule: false).utf8).write(to: root.appending(path: "Scripts/scheduled.sh"))
        // The frequency and retries are read when the source is scanned, so
        // scan again as the app does after a file changed: the same seven
        // items, the script now without a schedule.
        await store.scan(sourceID: sourceID)
        let rescanned = store.items(for: [sourceID])
        let unscheduled = rescanned.first { $0.relativePath.hasSuffix("scheduled.sh") }?.scriptSettings
        try require("the source scanned again: the same seven items, the script without a frequency or retries",
                    Set(rescanned.map(\.id)) == Set(items.map(\.id)) && rescanned.count == Self.itemCount
                        && unscheduled?.frequencyMinutes == nil && unscheduled?.retries == nil,
                    note: "\(rescanned.count) items")
        plan = try await planAgain(session, profile, rescanned, store, require)
        let scheduleUpdates = plan.actions.filter { if case .update = $0.kind { true } else { false } }
        try require("Plan after removing the script's frequency and retries: one update, six unchanged",
                    !plan.hasErrors && scheduleUpdates.count == 1 && scheduleUpdates.first?.collection == .shellScripts
                        && scheduleUpdates.first?.displayName.contains("scheduled") == true
                        && plan.unchangedCount == Self.itemCount - 1 && plan.createCount == 0,
                    note: describe(plan) + "; the update's changes: " + scheduleUpdates.map { action -> String in
                        guard case .update(let changes) = action.kind else { return "" }
                        return changes.map { $0.path == "scriptContent" ? "scriptContent" : "\($0.path) \($0.oldValue) → \($0.newValue)" }
                            .joined(separator: ", ")
                    }.joined(separator: "; "))
        fence.set(.init(name: "Apply: the script's update only") { method, path in
            let parts = Fence.segments(path)
            return Fence.isRead(method) || (method == "PATCH" && parts.contains("deviceShellScripts") && Fence.isID(parts.last ?? ""))
        })
        let writesBeforeSchedule = fence.writes.count
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: [], items: rescanned, sourceStore: store)
        let scheduleWrites = Array(fence.writes.dropFirst(writesBeforeSchedule))
        try require("Apply the script's update: one PATCH, no assignment",
                    applyFailures().isEmpty && fence.refusals.isEmpty && scheduleWrites.count == 1
                        && scheduleWrites.allSatisfy { $0.hasPrefix("PATCH ") },
                    note: (applyFailures() + fence.refusals + scheduleWrites).joined(separator: "; "))
        fence.set(.init(name: "Plan: reads only") { method, _ in Fence.isRead(method) })
        plan = try await planAgain(session, profile, rescanned, store, require)
        try require("Plan after removing the frequency and retries: nothing to do", isNothingToDo(plan), note: describe(plan))
        try await readBackSchedule(plan, tenant: tenant, scheduled: false, require: require, attempt: attempt)

        // 8. Removal with the app's own deletion path: a Plan without the
        // items lists them as orphans; only this run's are ticked.
        var emptied = profile
        emptied.selectedItemIDs = []
        plan = try await planAgain(session, emptied, items, store, require)
        let runIDs = Set(tenant.runObjects().filter { $0.resource != "groups" }.map { $0.id.lowercased() })
        let ticked = plan.orphans.filter { runIDs.contains($0.objectID.lowercased()) }
        try require("the deletion Plan lists this run's seven objects as orphans",
                    ticked.count == Self.itemCount && Set(ticked.map { $0.objectID.lowercased() }) == runIDs
                        && ticked.allSatisfy { $0.displayName.hasPrefix(run.prefix) },
                    note: "\(ticked.count) of this run's objects ticked; \(plan.orphans.count - ticked.count) others left unticked")
        let deletions = ticked.count
        try require("the app's confirmation asks for the count typed", ApplyConfirmation.typedCount(deletions: deletions) == deletions
                        && ApplyConfirmation.typingProblem("\(deletions)", deletions: deletions) == nil
                        && ApplyConfirmation.typingProblem("\(deletions - 1)", deletions: deletions) != nil
                        && ApplyConfirmation.canApply(plan, deletions: deletions, isPlanning: false, isApplying: false))
        let deletable = Set(ticked.map { $0.objectID.lowercased() })
        fence.set(.init(name: "Apply: delete this run's objects") { method, path in
            Fence.isRead(method) || (method == "DELETE" && deletable.contains(Fence.segments(path).last?.lowercased() ?? ""))
        })
        await session.apply(profile: emptied, plan: plan, deleteOrphanIDs: Set(ticked.map(\.objectID)), items: items, sourceStore: store)
        try require("Apply deletes this run's seven objects, nothing else",
                    applyFailures().isEmpty && fence.refusals.isEmpty && fence.writes.suffix(deletions).allSatisfy { $0.hasPrefix("DELETE ") }
                        && tenant.runObjects().filter({ $0.resource != "groups" }).isEmpty,
                    note: (applyFailures() + fence.refusals).joined(separator: "; "))
        var stillThere: [String] = []
        for orphan in ticked {
            do {
                _ = try await tenant.api.getRaw("\(orphan.collection.listPath)/\(orphan.objectID)", version: orphan.collection.version)
                stillThere.append(orphan.displayName)
            } catch where isGone(error) {
            } catch {
                stillThere.append("\(orphan.displayName): \(failure(error))")
            }
        }
        try require("read back: the seven objects are gone", stillThere.isEmpty, note: stillThere.joined(separator: "; "))

        // 9. The group: removed by the test code, then from the recycle bin.
        try await attempt("remove the test group") {
            try await tenant.api.delete("groups/\(groupID)", version: .v1)
        }
        // Emptying the recycle bin: Entra may still show it for a while (a note).
        let purge = await purgeDeletedGroups(tenant)
        try require("the test group is removed; its permanent delete sent", purge.problems.isEmpty
                        && purge.purged + purge.stillInRecycleBin.count == 1
                        && !tenant.run.ledger.items.contains { $0.resource == "groups" && !$0.removed },
                    note: purge.note)

        checkNoSavedTenantRequests(run, when: "after the lifecycle")
        #expect(tenant.runObjects().isEmpty)
        #expect(run.network.refusals.isEmpty, "\(run.network.refusals)")
        #expect(fence.refusals.isEmpty, "\(fence.refusals)")
    }

    /// An app package (regression review 2026-11-02, finding 2): a tiny
    /// unsigned JTKTEST .pkg (no payload) is planned, applied with its
    /// upload, planned again, and removed with the app's deletion path. The
    /// run records what the second Plan says for the app and which fields
    /// Graph's mobileApps list, the app itself and its committed files carry
    /// (names and presence only, never values). No assignment is sent.
    @Test func appPackage() async throws {
        let run = try LiveCheckRun.current()
        checkNoSavedTenantRequests(run, when: "before the app package")
        let tenant = try LiveTenant(run)
        let fence = Fence(inner: run.network.session)
        let session = tenant.session(on: fence.session)

        func step(_ name: String) -> String { "\(Role.intune): app package: \(name)" }
        func require(_ name: String, _ passed: Bool, note: String? = nil) throws {
            run.record(step: step(name), passed: passed, note: note)
            if !passed { throw LiveFailure("\(step(name)): \(note ?? "failed")") }
        }
        func applyFailures() -> [String] {
            (session.applyResults ?? []).compactMap { result in
                switch result.outcome {
                case .success: nil
                case .failure(let message): "\(result.title): \(message)"
                case .skipped(let message): "\(result.title) skipped: \(message)"
                case .stopped(let message): "\(result.title): \(message)"
                }
            }
        }

        // 1. The smallest valid package: a component package without payload.
        let root = try Fixtures.makeTree(files: [:])
        defer { try? FileManager.default.removeItem(at: root) }
        let apps = root.appending(path: "Apps")
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        let pkg = apps.appending(path: "Live Check Package.pkg")
        _ = try AppPackageInspector.run("/usr/bin/pkgbuild", ["--nopayload", "--identifier", "be.jordythery.jtktest.livecheck",
                                                              "--version", "1.0", pkg.path])
        let localSize = try Data(contentsOf: pkg).count
        let storeFolder = FileManager.default.temporaryDirectory.appending(path: "IntuneDeployer-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storeFolder) }
        let store = SourceStore(activityLog: tenant.log, folder: storeFolder)
        store.addLocalFolder(at: root)
        let sourceID = try #require(store.sources.first?.id)
        for _ in 0..<200 where store.items(for: [sourceID]).isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let items = store.items(for: [sourceID])
        try require("the baseline is one unsigned .pkg (\(localSize) bytes)", items.count == 1 && items.first?.type == .app,
                    note: items.map { "\($0.type)" }.joined(separator: ", "))
        var profile = tenant.profile
        profile.selectedItemIDs = Set(items.map(\.id))

        // 2. Plan: one create.
        fence.set(.init(name: "Plan: reads only") { method, _ in Fence.isRead(method) })
        var plan = try await planAgain(session, profile, items, store, { try require($0, $1, note: $2) })
        try require("Plan: one create", !plan.hasErrors && plan.actions.count == 1 && plan.actions.first?.kind == .create,
                    note: describe(plan))

        // 3. Apply: the app's create and its content (Graph under mobileApps,
        // Azure Storage blocks; JTKit's guard allows only the address Graph
        // gave for this run's app).
        fence.set(.init(name: "Apply: the app and its upload") { method, path in
            let lowered = path.lowercased()
            return Fence.isRead(method) || method == "PUT"
                || ((method == "POST" || method == "PATCH") && lowered.contains("/deviceappmanagement/mobileapps"))
        })
        await session.apply(profile: profile, plan: plan, deleteOrphanIDs: [], items: items, sourceStore: store)
        let created = tenant.runObjects().filter { $0.resource.lowercased() == "mobileapps" }
        let uploads = fence.writes.count(where: { $0.hasPrefix("PUT ") })
        try require("Apply: the app created and its package uploaded (unsigned), nothing failed",
                    applyFailures().isEmpty && fence.refusals.isEmpty && created.count == 1 && uploads >= 2,
                    note: (applyFailures() + fence.refusals + ["\(uploads) Azure Storage PUTs"]).joined(separator: "; "))
        let appID = try #require(created.first?.id)

        // 4. Second Plan, nothing changed: what it says for the app. A new
        // try after a minute tells a delay apart from a missing field.
        fence.set(.init(name: "Plan: reads only") { method, _ in Fence.isRead(method) })
        func appVerdict(_ plan: Plan) -> (unchanged: Bool, note: String) {
            guard let action = plan.actions.first else { return (false, "no action") }
            let paths: [String] = if case .update(let changes) = action.kind { changes.map(\.path) } else { [] }
            let note = "\(action.kind.label)" + (paths.isEmpty ? "" : " (\(paths.joined(separator: ", ")))")
                + (action.uploadsPackage ? "; Apply would upload the package" : "")
                + (action.warnings.isEmpty ? "" : "; warnings: \(action.warnings.joined(separator: " | "))")
            return (action.kind == .unchanged && !action.uploadsPackage, note)
        }
        plan = try await planAgain(session, profile, items, store, { try require($0, $1, note: $2) })
        let first = appVerdict(plan)
        run.record(step: step("second Plan right after Apply"), passed: true, note: first.note)
        var second = first
        if !first.unchanged {
            try await Task.sleep(for: .seconds(60))
            plan = try await planAgain(session, profile, items, store, { try require($0, $1, note: $2) })
            second = appVerdict(plan)
            run.record(step: step("second Plan a minute later"), passed: true, note: second.note)
        }

        // 5. What Graph returns: field names and presence only.
        func presence(_ object: [String: Any], _ keys: [String]) -> String {
            keys.map { key in
                switch object[key] {
                case nil: "\(key): missing"
                case is NSNull: "\(key): null"
                case let text as String where text.isEmpty: "\(key): empty"
                default: "\(key): present"
                }
            }.joined(separator: ", ")
        }
        func fieldNames(_ object: [String: Any]) -> String { object.keys.sorted().joined(separator: " ") }
        let appKeys = ["@odata.type", "committedContentVersion", "fileName", "size", "primaryBundleId", "primaryBundleVersion",
                       "includedApps", "publishingState", "uploadState", "isAssigned"]
        let listed = try await tenant.api.listRaw("deviceAppManagement/mobileApps", version: .beta)
            .compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            .first { ($0["id"] as? String)?.lowercased() == appID.lowercased() }
        run.record(step: step("Graph's mobileApps list (beta) for the app"), passed: listed != nil,
                   note: listed.map { presence($0, appKeys) + "; all fields: " + fieldNames($0) } ?? "the app isn't in the list")
        let single = (try? JSONSerialization.jsonObject(with: try await tenant.api.getRaw("deviceAppManagement/mobileApps/\(appID)",
                                                                                          version: .beta))) as? [String: Any] ?? [:]
        run.record(step: step("Graph's app read one by one (beta)"), passed: !single.isEmpty,
                   note: presence(single, appKeys) + "; all fields: " + fieldNames(single))
        let version = (listed?["committedContentVersion"] as? String) ?? (single["committedContentVersion"] as? String)
        if let version, !version.isEmpty {
            let files = try await tenant.api.listRaw(
                "deviceAppManagement/mobileApps/\(appID)/microsoft.graph.mobileLobApp/contentVersions/\(version)/files", version: .beta)
                .compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let sizes = files.map { file in
                let size = ((file["sizeInBytes"] ?? file["size"]) as? NSNumber)?.intValue
                return size == nil ? "no size" : (size == localSize ? "size equals the local file" : "size differs from the local file")
            }
            run.record(step: step("the committed content version's files (beta)"), passed: !files.isEmpty,
                       note: "\(files.count) files; " + files.map {
                           presence($0, ["name", "size", "sizeInBytes", "sizeEncrypted", "sizeEncryptedInBytes", "isCommitted", "uploadState"])
                       }.joined(separator: " / ") + "; " + sizes.joined(separator: ", ")
                       + "; all fields: " + (files.first.map(fieldNames) ?? ""))
        } else {
            run.record(step: step("the committed content version's files (beta)"), passed: false,
                       note: "no committed content version in the list or the single read")
        }

        // 6. Removal with the app's own deletion path.
        var emptied = profile
        emptied.selectedItemIDs = []
        plan = try await planAgain(session, emptied, items, store, { try require($0, $1, note: $2) })
        let ticked = plan.orphans.filter { $0.objectID.lowercased() == appID.lowercased() }
        try require("the deletion Plan lists the app as an orphan", ticked.count == 1, note: "\(plan.orphans.count) orphans")
        fence.set(.init(name: "Apply: delete this run's app") { method, path in
            Fence.isRead(method) || (method == "DELETE" && Fence.segments(path).last?.lowercased() == appID.lowercased())
        })
        await session.apply(profile: emptied, plan: plan, deleteOrphanIDs: Set(ticked.map(\.objectID)), items: items, sourceStore: store)
        var gone = false
        do {
            _ = try await tenant.api.getRaw("deviceAppManagement/mobileApps/\(appID)", version: .beta)
        } catch where isGone(error) {
            gone = true
        }
        try require("Apply deletes the app; read back: gone", applyFailures().isEmpty && fence.refusals.isEmpty && gone
                        && tenant.runObjects().isEmpty, note: (applyFailures() + fence.refusals).joined(separator: "; "))

        // 7. The question: the second Plan with nothing changed.
        checkNoSavedTenantRequests(run, when: "after the app package")
        try require("second Plan, nothing changed: the app is unchanged, no upload planned", second.unchanged, note: second.note)
        #expect(run.network.refusals.isEmpty, "\(run.network.refusals)")
    }

    private func planAgain(_ session: TenantSession, _ profile: TenantProfile, _ items: [InferredItem], _ store: SourceStore,
                           _ require: (String, Bool, String?) throws -> Void) async throws -> Plan {
        session.currentPlan = nil
        await session.plan(profile: profile, items: items, sourceStore: store)
        if let error = session.planError { try require("Plan", false, error) }
        return try #require(session.currentPlan)
    }

    /// The assignments a Plan would send, for a failed step's note: what
    /// Apply would send next to what the tenant returns now (read again, a
    /// moment after the Plan read them). IDs aren't written out.
    private func assignmentsToSend(_ plan: Plan, tenant: LiveTenant) async -> String {
        let filterID = plan.actions.first { $0.collection == .assignmentFilters }?.existingObjectID?.lowercased()
        func show(_ entries: Set<AssignmentEntry>?) -> String {
            guard let entries else { return "can't be built or read" }
            return "[" + entries.map { entry in
                let filter = entry.filterID.map { $0 == filterID ? "the run's filter" : "another filter" } ?? "no filter"
                return "\(entry.targetType.split(separator: ".").last ?? ""), \(filter), type \(entry.filterType ?? "none")"
                    + (entry.intent.map { ", intent \($0)" } ?? "")
            }.sorted().joined(separator: " | ") + "]"
        }
        var lines: [String] = []
        for action in plan.actions where action.sendsAssignments {
            let desired = action.assignments.flatMap { AssignmentEntry.desired($0, collection: action.collection) }
            var now: Set<AssignmentEntry>?
            if let id = action.existingObjectID {
                let path = "\(action.collection.listPath)/\(id)"
                if let list = try? await tenant.api.listRaw("\(path)/assignments", version: action.collection.assignmentVersion) {
                    now = Set(list.compactMap { try? JSONSerialization.jsonObject(with: $0) }.compactMap { AssignmentEntry(graph: $0) })
                }
            }
            lines.append("\(action.collection.displayName): Apply would send \(show(desired)); the tenant returns now \(show(now))"
                         + (desired != nil && desired == now ? " (equal now)" : ""))
        }
        return lines.isEmpty ? "" : "; assignments to send: " + lines.joined(separator: "; ")
    }

    /// Nothing to create or update, and no assignment to send.
    private func isNothingToDo(_ plan: Plan) -> Bool {
        !plan.hasErrors && plan.createCount == 0 && plan.updateCount == 0 && plan.unchangedCount == plan.actions.count
            && plan.actions.count == Self.itemCount
            // an assignment Apply would send is work too (a filter that
            // isn't found, for example)
            && plan.actions.allSatisfy { !$0.sendsAssignments }
    }

    /// The baseline's files.
    private static let itemCount = 7
    /// The items assigned with the run's own filter, and their collections:
    /// the two whose objects are on Graph v1.0. Their `/assign` and
    /// `/assignments` are on beta: v1.0 stores the filter but leaves it out
    /// when read (the first run of 2026-12-28).
    private static let filtered: Set<ItemType> = [.compliancePolicy, .customConfiguration]
    private static let filteredCollections: Set<TenantCollection> = [.compliancePolicies, .deviceConfigurations]

    /// Reads the scheduled script back: a day and two retries as deployed,
    /// or "not configured" (PT0S, P0D or no value) and no retries after its
    /// "# intune:" line was removed.
    private func readBackSchedule(_ plan: Plan, tenant: LiveTenant, scheduled: Bool,
                                  require: (String, Bool, String?) throws -> Void,
                                  attempt: (String, () async throws -> Data) async throws -> Data) async throws {
        let name = scheduled ? "read back: the scheduled script runs every day with 2 retries"
            : "read back: the script without a frequency runs once, without retries"
        guard let action = plan.actions.first(where: { $0.collection == .shellScripts && $0.displayName.contains("scheduled") }),
              let id = action.existingObjectID else {
            try require(name, false, "the scheduled script has no object")
            return
        }
        // Read up to four times over half a minute: every answer is in the
        // note, so a change Graph shows late reads differently from one it
        // didn't make.
        var answers: [String] = []
        var passed = false
        for wait in [0, 5, 10, 15] {
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            let body = try await attempt("read back the scheduled script") {
                try await tenant.api.getRaw("\(action.collection.listPath)/\(id)", version: action.collection.version)
            }
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let frequency = object["executionFrequency"] as? String
            let retries = object["retryCount"] as? Int
            passed = scheduled
                ? (frequency == "P1D" || frequency == "PT1440M" || frequency == "PT24H") && retries == 2
                : (frequency == nil || frequency == "PT0S" || frequency == "P0D") && (retries ?? 0) == 0
            answers.append("executionFrequency \(frequency ?? "none"), retryCount \(retries.map(String.init) ?? "none")")
            if passed { break }
        }
        try require(name, passed, answers.count == 1 ? answers[0] : "read \(answers.count) times over \(answers.count == 4 ? 30 : answers.count == 3 ? 15 : 5) s: "
                        + answers.joined(separator: " → "))
    }

    private func describe(_ plan: Plan) -> String {
        "\(plan.createCount) creates, \(plan.updateCount) updates, \(plan.unchangedCount) unchanged, \(plan.orphans.count) orphans"
            + (plan.errors.isEmpty ? "" : "; errors: \(plan.errors.map(\.message).joined(separator: "; "))")
    }

    /// Reads the objects back with the test code: name, identity tag, the
    /// content that matters, assignments only to the test group.
    private func readBack(_ plan: Plan, tenant: LiveTenant, groupID: String, scriptText: String,
                          settingValue: String = "com.apple.applicationaccess_allowcontentcaching_false",
                          require: (String, Bool, String?) throws -> Void,
                          attempt: (String, () async throws -> Data) async throws -> Data) async throws {
        var problems: [String] = []
        var filterProblems: [String] = []
        var filterAnswers: [String] = []
        // the run's filter, as the Plan matched it
        let filterID = plan.actions.first { $0.collection == .assignmentFilters }?.existingObjectID?.lowercased()
        for action in plan.actions {
            guard let id = action.existingObjectID else { problems.append("\(action.displayName): no object"); continue }
            let path = "\(action.collection.listPath)/\(id)"
            let expand = action.collection == .compliancePolicies
                ? "?$expand=scheduledActionsForRule($expand=scheduledActionConfigurations)" : ""
            let body = try await attempt("read back \(action.collection.displayName)") {
                try await tenant.api.getRaw(path + expand, version: action.collection.version)
            }
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let name = object["displayName"] as? String ?? object["name"] as? String ?? ""
            if !name.hasPrefix(tenant.run.prefix) { problems.append("\(action.collection.displayName): name without the run's prefix") }
            if !(object["description"] as? String ?? "").contains(ItemIdentity.tag(forShortID: action.id, profileID: tenant.profileID)) {
                problems.append("\(action.collection.displayName): no identity and profile tag")
            }
            func script() -> String {
                (object["scriptContent"] as? String).flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            }
            switch action.collection {
            case .shellScripts where !script().contains(action.displayName.contains("scheduled") ? "JTKTEST scheduled" : scriptText):
                problems.append("script \(action.displayName): its content isn't the file's")
            case .customAttributes where !script().contains("battery"):
                problems.append("custom attribute: its content isn't the file's")
            case .assignmentFilters where !(object["rule"] as? String ?? "").contains("JTKTEST-no-such-device"):
                problems.append("filter: its rule isn't the file's")
            case .compliancePolicies:
                let actions = (object["scheduledActionsForRule"] as? [[String: Any]] ?? [])
                    .flatMap { $0["scheduledActionConfigurations"] as? [[String: Any]] ?? [] }
                    .compactMap { $0["actionType"] as? String }
                if object["storageRequireEncryption"] as? Bool != true || actions.isEmpty || !actions.allSatisfy({ $0 == "block" }) {
                    problems.append("compliance: encryption \(object["storageRequireEncryption"] ?? "missing"), actions \(actions)")
                }
            case .settingsCatalog:
                let settings = try await attempt("read back the Settings Catalog settings") {
                    try await tenant.api.getRaw("\(path)/settings", version: .beta)
                }
                if !String(decoding: settings, as: UTF8.self).contains(settingValue) {
                    problems.append("Settings Catalog: the setting isn't the file's")
                }
            default:
                break
            }
            guard action.collection != .assignmentFilters else { continue }
            // Custom attribute scripts have no …/assignments route (400 "No
            // method match route template"); their assignments come expanded.
            let assignments: [Any]
            do {
                assignments = try await tenant.api.listRaw("\(path)/assignments", version: action.collection.assignmentVersion)
                    .compactMap { try? JSONSerialization.jsonObject(with: $0) }
            } catch where status(of: error) == 400 {
                let expanded = try await attempt("read back the assignments of \(action.collection.displayName)") {
                    try await tenant.api.getRaw("\(path)?$expand=assignments", version: action.collection.assignmentVersion)
                }
                assignments = ((try? JSONSerialization.jsonObject(with: expanded)) as? [String: Any])?["assignments"] as? [Any] ?? []
            } catch {
                problems.append("\(action.collection.displayName): assignments can't be read: \(failure(error))")
                continue
            }
            let targets = assignments.compactMap { ($0 as? [String: Any])?["target"] as? [String: Any] }
            let onlyTheGroup = targets.count == 1 && targets.allSatisfy {
                $0["@odata.type"] as? String == "#microsoft.graph.groupAssignmentTarget" && ($0["groupId"] as? String)?.lowercased() == groupID
            }
            if !onlyTheGroup { problems.append("\(action.collection.displayName): assigned to \(targets.count) targets, not only the test group") }
            // The filter as Graph returns it: the run's own, in include
            // mode, on the two v1.0 collections; none anywhere else.
            let filters = targets.map { target -> String in
                let id = (target["deviceAndAppManagementAssignmentFilterId"] as? String)?.lowercased() ?? ""
                let type = target["deviceAndAppManagementAssignmentFilterType"] as? String ?? "none"
                return id.isEmpty || type == "none" ? "none" : "\(type) \(id)"
            }
            if Self.filteredCollections.contains(action.collection) {
                // What Graph returns for the same assignments on v1.0, next
                // to beta (WATCHLIST: filters on v1.0): recorded as read,
                // with the target's fields. Never a failure: the app doesn't
                // read assignments on v1.0.
                let v1Targets: [[String: Any]]
                do {
                    v1Targets = try await tenant.api.listRaw("\(path)/assignments", version: .v1)
                        .compactMap { ((try? JSONSerialization.jsonObject(with: $0)) as? [String: Any])?["target"] as? [String: Any] }
                } catch {
                    v1Targets = []
                    filterAnswers.append("\(action.collection.displayName): v1.0 can't be read: \(failure(error))")
                }
                let describe: ([[String: Any]]) -> String = { targets in
                    targets.map { target in
                        let id = (target["deviceAndAppManagementAssignmentFilterId"] as? String)?.lowercased()
                        let type = target["deviceAndAppManagementAssignmentFilterType"] as? String
                        let shownID = id.map { $0 == filterID ? "the run's filter" : ($0.isEmpty ? "empty" : "another ID") } ?? "absent"
                        return "fields \(target.keys.sorted().joined(separator: ", ")); filter ID \(shownID); filter type \(type ?? "absent")"
                    }.joined(separator: " | ")
                }
                filterAnswers.append("\(action.collection.displayName): v1.0 [\(describe(v1Targets))]; beta [\(describe(targets))]")
                let expected = filterID.map { "include \($0)" } ?? "the run's filter (not found in the Plan)"
                if filters != [expected] {
                    filterProblems.append("\(action.collection.displayName): \(filters.joined(separator: ", ")) instead of the run's filter in include mode")
                }
            } else if filters.contains(where: { $0 != "none" }) {
                filterProblems.append("\(action.collection.displayName): a filter where none was asked")
            }
        }
        try require("read back: names, identity and profile tags, content and assignments match", problems.isEmpty,
                    problems.joined(separator: "; "))
        try require("read back: the filter as Graph returns it on v1.0 and on beta (recorded)", true, filterAnswers.joined(separator: "; "))
        try require("read back: the compliance policy and the custom configuration carry the run's filter in include mode (beta)",
                    filterProblems.isEmpty, filterProblems.joined(separator: "; "))
    }
}

// MARK: - Cleanup (every exit)

@MainActor
@Suite("Live: cleanup", .enabled(if: live), .serialized)
struct LiveCleanupTests {
    @Test func removeTestObjects() async throws {
        let run = try LiveCheckRun.current()
        defer { checkNoSavedTenantRequests(run, when: "end of the run") }
        let tenant = try LiveTenant(run)
        var problems = await removeOutstanding(tenant)
        // This run's groups not purged yet, then earlier runs' JTKTEST groups
        // still in Entra's recycle bin.
        // Every test process's deletes are in the run's deletes.jsonl.
        let alreadySent = Set(LiveCheckNetwork.deletes(in: run.runFolder.appending(path: LiveCheckRun.deletesFileName))
            .filter { $0.resource == "deleteditems" }.map { $0.id.lowercased() })
        let ownGroups = run.ledger.items.filter { $0.target == tenant.target && $0.resource == "groups" && !$0.fromSweep && $0.removed }
        var recycleBin = PurgeResult()
        for group in ownGroups where !alreadySent.contains(group.id.lowercased()) {
            await purge(group.id, name: group.name, tenant: tenant, into: &recycleBin)
        }
        let earlier = await purgeEarlierTestGroups(tenant, skipping: alreadySent.union(ownGroups.map { $0.id.lowercased() }))
        recycleBin.purged += earlier.purged
        recycleBin.stillInRecycleBin += earlier.stillInRecycleBin
        recycleBin.problems += earlier.problems
        problems += recycleBin.problems

        let left = run.ledger.outstanding.filter { $0.target == tenant.target }
        run.record(step: "cleanup", passed: problems.isEmpty && left.isEmpty,
                   note: ([recycleBin.note]
                          + problems + left.map { "left: \($0.resource) “\($0.name)”" }).joined(separator: "; "))
        #expect(problems.isEmpty, "\(problems)")
        #expect(left.isEmpty)
        #expect(run.network.refusals.isEmpty, "\(run.network.refusals)")
    }
}
