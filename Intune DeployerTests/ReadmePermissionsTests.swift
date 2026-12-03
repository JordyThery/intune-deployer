import Foundation
import JTKit
import Testing
@testable import Intune_Deployer

/// The README's Permissions table must list exactly the Graph permissions
/// the app asks for (`GraphScopes`), required and optional as the code uses
/// them, so the table can't drift from the code.
@Suite("README permissions")
struct ReadmePermissionsTests {
    private struct Row {
        let permission: String
        let isRequired: Bool
    }

    /// The rows of the table under "## Permissions" in README.md.
    private static func readmeRows() throws -> [Row] {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let readme = try String(contentsOf: repository.appendingPathComponent("README.md"), encoding: .utf8)
        let start = try #require(readme.range(of: "\n## Permissions\n"), "README has a Permissions section")
        let rest = readme[start.upperBound...]
        let section = rest.range(of: "\n## ").map { rest[..<$0.lowerBound] } ?? rest
        let lines = section.split(separator: "\n").filter { $0.hasPrefix("| `") }
        return try lines.map { line in
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            try #require(cells.count == 3, "three columns: \(line)")
            let name = try #require(cells[0].split(separator: "`").first.map(String.init), "\(line)")
            #expect(cells[0] == "`\(name)` (Delegated)", "the app uses delegated permissions only: \(line)")
            let required = cells[1].hasPrefix("**Required.**")
            #expect(required || cells[1].hasPrefix("Optional."), "Needed for starts with Required or Optional: \(line)")
            #expect(cells[2].hasPrefix("`") && cells[2].hasSuffix("`"), "Endpoint in backticks: \(line)")
            return Row(permission: name, isRequired: required)
        }
    }

    /// Everything the app asks for. Sign-in, Plan and Apply ask for these
    /// together, so a missing one stops that step: required.
    private static let required = Set(GraphScopes.planRead + GraphScopes.applyScopes(allowGroupCreation: false))
    /// Asked for only when a profile creates groups or Remove Baseline deletes them.
    private static let optional = Set(GraphScopes.applyScopes(allowGroupCreation: true)).subtracting(required)

    @Test("The table lists every permission the app asks for, and nothing else")
    func tableMatchesCode() throws {
        let rows = try Self.readmeRows()
        let names = rows.map(\.permission)
        #expect(names.count == Set(names).count, "no permission listed twice")
        #expect(Set(names) == Self.required.union(Self.optional))
        #expect(Set(rows.filter(\.isRequired).map(\.permission)) == Self.required)
        #expect(Set(rows.filter { !$0.isRequired }.map(\.permission)) == Self.optional)
        #expect(Self.optional == ["Group.ReadWrite.All"])
    }

    @Test("Required rows come before optional ones")
    func requiredFirst() throws {
        let flags = try Self.readmeRows().map(\.isRequired)
        #expect(!flags.isEmpty)
        #expect(flags == flags.sorted { $0 && !$1 })
    }

    /// The requests the app sends, checked against JTKit's table of which
    /// permission each Graph request needs: each must be in the README.
    @Test("Every request the app sends needs a permission in the table")
    func requestsNeedListedPermissions() throws {
        let names = Set(try Self.readmeRows().map(\.permission))
        var requests: [(String, String)] = [
            ("GET", "me"),
            ("GET", "organization"),
            ("GET", "organization/{id}"),
            ("GET", "deviceManagement/applePushNotificationCertificate"),
            ("GET", "deviceManagement/depOnboardingSettings"),
            ("GET", "deviceManagement/configurationSettings/{id}"),
            ("GET", "groups"),
            ("POST", "groups"),
            ("DELETE", "groups/{id}"),
            ("POST", "deviceAppManagement/mobileApps/{id}/microsoft.graph.mobileLobApp/contentVersions"),
        ]
        for collection in TenantCollection.allCases {
            requests += [
                ("GET", collection.listPath),
                ("POST", collection.listPath),
                ("PATCH", "\(collection.listPath)/{id}"),
                ("POST", "\(collection.listPath)/{id}/assign"),
                ("DELETE", "\(collection.listPath)/{id}"),
            ]
        }
        for (method, path) in requests {
            let permission = try #require(Graph.Permission.required(method: method, path: path), "\(method) \(path)")
            #expect(names.contains(permission.name(for: .delegated)), "\(method) \(path) needs \(permission)")
        }
    }
}
