import Foundation
import JTKit

/// A tenant profile: which Entra tenant to deploy to and how.
///
/// Each target tenant gets its OWN app registration (public client, no
/// secret), so client ID and tenant ID travel together here. The profile also
/// remembers which signed-in account (MSAL identifier) to use for this tenant.
/// Stored as JSON in Application Support; exportable from the tenant view.
nonisolated struct TenantProfile: Identifiable, Codable, Sendable, Hashable {
    var id: UUID
    var displayName: String
    /// Application (client) ID of the app registration in this tenant.
    var clientID: String
    /// Entra tenant ID (GUID) or verified domain.
    var tenantID: String
    /// Prepended to object names on deploy, e.g. "[CONTOSO]".
    var namingPrefix: String
    /// Values for `{{Token}}` placeholders, substituted at plan time.
    var variables: [String: String]
    /// Item IDs (inference short IDs) selected for this tenant.
    var selectedItemIDs: Set<String>
    /// Per-item assignment intents, keyed by item ID.
    var assignments: [String: AssignmentIntent]
    /// Default assignment intents per item type, used for items without their
    /// own intent. Assignment filters cannot be assigned and have no default.
    var defaultAssignments: [ItemType: AssignmentIntent]
    /// Whether Apply may create missing static Entra groups
    /// (requires consenting to Group.ReadWrite.All).
    var allowGroupCreation: Bool
    /// MSAL account identifier last used to sign in to this tenant.
    var accountIdentifier: String?
    /// The tenant ID Microsoft's sign-in named for the tenant as typed: a
    /// profile with a domain learns it at sign-in or at its first checked
    /// request. Only valid while `tenantID` is still what it was learned for.
    var signedInTenant: SignedInTenant?
    /// Set when the profile was imported and its chosen items may come from
    /// a source that isn't on this Mac; nil for a profile made here, and
    /// once that is settled (`settlingImportedSources`). Never exported.
    var importedSources: ImportedSources?

    /// What an import knew about the sources the profile was exported with.
    nonisolated struct ImportedSources: Codable, Sendable, Hashable {
        /// The keys (`BaselineSource.identityKey`) of the sources the export
        /// named that aren't on this Mac. While one is still missing, chosen
        /// items that aren't found may be its items: Plan doesn't run.
        var awaited: [String]
        /// The export named no sources (an older export) and some chosen
        /// items weren't found: the app can't tell whether they left the
        /// baseline or their source isn't here, so their objects aren't
        /// offered for deletion.
        var unknown: Bool
        /// The keys of sources that were on this Mac under another identity
        /// while some chosen items weren't found: a choice for one of their
        /// files that appears later still has to move to its current ID.
        /// Until every chosen item is found.
        var renamed: [String]? = nil

        /// The sources whose items may have choices under an earlier identity.
        var unsettledKeys: [String] { awaited + (renamed ?? []) }

        var isSettled: Bool { awaited.isEmpty && !unknown && (renamed ?? []).isEmpty }
    }

    /// The awaited sources that still aren't on this Mac.
    func awaitedSources(presentKeys: Set<String>) -> [String] {
        (importedSources?.awaited ?? []).filter { !presentKeys.contains($0) }
    }

    /// The profile with choices made under an item's earlier ID moved to the
    /// ID it has now. An item chosen under its own ID already keeps its own
    /// assignment.
    /// - Parameter moved: earlier item ID → current one (`SourceStore.movedItemIDs`).
    func movingChoices(_ moved: [String: String]) -> TenantProfile {
        var profile = self
        for earlier in selectedItemIDs.union(assignments.keys).sorted() {
            guard let id = moved[earlier], id != earlier else { continue }
            let intent = profile.assignments.removeValue(forKey: earlier)
            let wasChosen = profile.selectedItemIDs.remove(earlier) != nil
            guard !profile.selectedItemIDs.contains(id) else { continue }
            if wasChosen {
                // the choice comes with its assignment, or with the type's default
                profile.selectedItemIDs.insert(id)
                profile.assignments[id] = intent
            } else if profile.assignments[id] == nil {
                profile.assignments[id] = intent
            }
        }
        return profile
    }

    /// The profile once its import is (partly) settled: a source that has
    /// arrived is no longer awaited, and an import without a list of sources
    /// is settled when every chosen item is found. From then on a chosen
    /// item that goes missing has left the baseline.
    /// - Parameter allFound: every chosen item is in the scanned sources,
    ///   and every source is scanned.
    func settlingImportedSources(presentKeys: Set<String>, allFound: Bool) -> TenantProfile {
        guard var imported = importedSources else { return self }
        imported.awaited = awaitedSources(presentKeys: presentKeys)
        if allFound {
            imported.unknown = false
            imported.renamed = nil
        }
        var settled = self
        settled.importedSources = imported.isSettled ? nil : imported
        return settled
    }

    /// The tenant ID a sign-in named, for the tenant field as it was then.
    nonisolated struct SignedInTenant: Codable, Sendable, Hashable {
        /// The tenant field (trimmed, lowercased) it was learned for.
        var typed: String
        /// The token's tenant ID (`tid`), lowercased.
        var id: String
    }

    init(
        id: UUID = UUID(),
        displayName: String = "",
        clientID: String = "",
        tenantID: String = "",
        namingPrefix: String = "",
        variables: [String: String] = [:],
        selectedItemIDs: Set<String> = [],
        assignments: [String: AssignmentIntent] = [:],
        defaultAssignments: [ItemType: AssignmentIntent] = [:],
        allowGroupCreation: Bool = false,
        accountIdentifier: String? = nil,
        signedInTenant: SignedInTenant? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.clientID = clientID
        self.tenantID = tenantID
        self.namingPrefix = namingPrefix
        self.variables = variables
        self.selectedItemIDs = selectedItemIDs
        self.assignments = assignments
        self.defaultAssignments = defaultAssignments
        self.allowGroupCreation = allowGroupCreation
        self.accountIdentifier = accountIdentifier
        self.signedInTenant = signedInTenant
    }

    /// The keys in tenants.json and exported profiles. Never rename them.
    private enum CodingKeys: String, CodingKey {
        case id, displayName, clientID, tenantID, namingPrefix, variables, selectedItemIDs,
             assignments, defaultAssignments, allowGroupCreation, accountIdentifier, signedInTenant,
             importedSources
    }

    /// Tolerant decoding so profiles saved by earlier builds (without
    /// clientID/accountIdentifier) keep loading.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        clientID = try container.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        tenantID = try container.decode(String.self, forKey: .tenantID)
        namingPrefix = try container.decodeIfPresent(String.self, forKey: .namingPrefix) ?? ""
        variables = try container.decodeIfPresent([String: String].self, forKey: .variables) ?? [:]
        selectedItemIDs = try container.decodeIfPresent(Set<String>.self, forKey: .selectedItemIDs) ?? []
        assignments = try container.decodeIfPresent([String: AssignmentIntent].self, forKey: .assignments) ?? [:]
        defaultAssignments = try container.decodeIfPresent([ItemType: AssignmentIntent].self, forKey: .defaultAssignments) ?? [:]
        allowGroupCreation = try container.decodeIfPresent(Bool.self, forKey: .allowGroupCreation) ?? false
        accountIdentifier = try container.decodeIfPresent(String.self, forKey: .accountIdentifier)
        signedInTenant = try? container.decodeIfPresent(SignedInTenant.self, forKey: .signedInTenant)
        importedSources = try? container.decodeIfPresent(ImportedSources.self, forKey: .importedSources)
    }

    /// The same keys and shape as before. The chosen items are written in
    /// sorted order, so tenants.json only changes when its content does.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(clientID, forKey: .clientID)
        try container.encode(tenantID, forKey: .tenantID)
        try container.encode(namingPrefix, forKey: .namingPrefix)
        try container.encode(variables, forKey: .variables)
        try container.encode(selectedItemIDs.sorted(), forKey: .selectedItemIDs)
        try container.encode(assignments, forKey: .assignments)
        try container.encode(defaultAssignments, forKey: .defaultAssignments)
        try container.encode(allowGroupCreation, forKey: .allowGroupCreation)
        try container.encodeIfPresent(accountIdentifier, forKey: .accountIdentifier)
        try container.encodeIfPresent(signedInTenant, forKey: .signedInTenant)
        try container.encodeIfPresent(importedSources, forKey: .importedSources)
    }

    /// The tenant field as compared: trimmed and lowercased.
    var typedTenant: String {
        tenantID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The tenant's ID as Microsoft knows it: the tenant ID typed (a UUID),
    /// or the one a sign-in named for the domain typed; nil until a profile
    /// with a domain has signed in. Compare tenants with this
    /// (`EntraTenant.isSame`), not as typed.
    var knownTenantID: String? {
        if UUID(uuidString: typedTenant) != nil { return typedTenant }
        guard let signedInTenant, signedInTenant.typed == typedTenant, !signedInTenant.id.isEmpty else { return nil }
        return signedInTenant.id
    }

    /// What's wrong with the tenant field, for the Connections editor; nil
    /// when it's a tenant ID (a UUID) or a domain, or still empty.
    var tenantIDIssue: String? {
        let tenant = tenantID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tenant.isEmpty, !Graph.TokenProvider.isTenant(tenant) else { return nil }
        return "The tenant ID isn’t a tenant ID or a domain. Copy the Directory (tenant) ID from Entra (a UUID), or enter a verified domain such as contoso.onmicrosoft.com."
    }

    /// A name for a file's default name: "/" and ":" can't be in a file
    /// name, so they become "-".
    static func fileNameSafe(_ name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : String($0) }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Tenant" : cleaned
    }

    /// Whether any assignment names a group (Remove Baseline may delete
    /// the ones this profile created).
    var hasNamedGroups: Bool {
        (Array(assignments.values) + Array(defaultAssignments.values)).contains { intent in
            intent.targets.contains { $0.scope == .group && !$0.trimmedGroupName.isEmpty }
        }
    }

    var hasValidClientID: Bool {
        UUID(uuidString: clientID.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    /// The intent used at plan time: an explicit per-item intent wins, then
    /// the per-type default, then "leave unchanged". A stored intent — even
    /// "leave unchanged" — overrides the type default. Assignment filters
    /// cannot be assigned, so any intent stored for one is ignored.
    func effectiveAssignment(for itemID: String, type: ItemType) -> AssignmentIntent {
        guard type != .assignmentFilter else { return AssignmentIntent() }
        if let explicit = assignments[itemID] { return explicit }
        return defaultAssignments[type] ?? AssignmentIntent()
    }
}

/// What JTKit's Settings › Connections shows and changes: the name, tenant ID
/// and client ID. Everything else is the tenant's baseline, set in the main
/// window.
nonisolated extension TenantProfile: ConnectionRecord {
    var connection: Connection {
        get {
            Connection(id: id, name: displayName, service: .intune, signIn: .microsoftInteractive,
                       clientID: clientID, tenantID: tenantID)
        }
        set {
            displayName = newValue.name
            clientID = newValue.clientID
            tenantID = newValue.tenantID
        }
    }
}
