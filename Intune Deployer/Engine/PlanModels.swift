import Foundation

/// A single field-level difference between desired and tenant state.
nonisolated struct FieldChange: Sendable, Hashable, Identifiable {
    var id: String { path }
    /// Dotted path, e.g. "settings[2].settingInstance.choiceSettingValue".
    let path: String
    let oldValue: String
    let newValue: String
}

nonisolated enum PlanActionKind: Sendable, Hashable {
    case create
    case update([FieldChange])
    case unchanged

    var label: String {
        switch self {
        case .create: "Create"
        case .update: "Update"
        case .unchanged: "Unchanged"
        }
    }
}

/// One planned operation on an Intune object.
nonisolated struct PlanItemAction: Sendable, Identifiable {
    /// Item short ID (identity hash).
    let id: String
    let collection: TenantCollection
    let displayName: String
    let kind: PlanActionKind
    /// Desired Graph body, ready to POST (create) or PUT/PATCH (update).
    let payload: Data
    /// Tenant object ID when updating.
    let existingObjectID: String?
    /// Resolved include/exclude targets; nil means "leave assignments
    /// untouched". Posting happens via the /assign action and replaces the
    /// whole set.
    let assignments: [ResolvedAssignment]?
    /// Setting-level changes of a Settings Catalog update (empty otherwise);
    /// the raw field changes stay in `kind`.
    var settingChanges: [SettingChange] = []
    let warnings: [String]
    /// The tenant object's assignments are already exactly `assignments`
    /// (read at plan time), so Apply sends none. False when they couldn't
    /// be read: Apply then sends them.
    var assignmentsUpToDate = false
    /// False when the tenant object's assignments couldn't be read at plan
    /// time, so whether they differ isn't known.
    var assignmentsRead = true
    /// An app's package as Plan read it; Apply refuses to upload another.
    var package: PlanInput.PackageFile?
    /// The payload as the as-built report shows it: built again with "••••"
    /// for every variable, so a value is masked only where a variable put it.
    var reportPayload: ReportPayload = .same
    /// The name as the as-built report shows it: with "••••" where a
    /// variable is; nil when no variable is in it (or it couldn't be built).
    var reportName: String?

    /// The payload for the as-built report.
    enum ReportPayload: Sendable, Equatable {
        /// No variable in it: the payload as sent.
        case same
        /// With "••••" where each variable's value is.
        case masked(Data)
        /// It has variable values but couldn't be built masked (a variable
        /// outside a string, e.g. a number): left out of the report.
        case leftOut
    }

    /// Whether Apply uploads this app's package.
    var uploadsPackage: Bool {
        collection == .apps && PlanEngine.uploadsPackage(kind)
    }

    /// Whether Apply sends this action's assignments.
    var sendsAssignments: Bool {
        assignments != nil && (kind == .create || !assignmentsUpToDate)
    }

    /// Why Apply sends the assignments of an object it otherwise leaves as
    /// it is; nil for every other action.
    var assignmentNote: AssignmentNote? {
        guard kind == .unchanged, sendsAssignments else { return nil }
        return assignmentsRead ? .differs : .unread
    }

    /// The line on an unchanged item's row in the Plan.
    enum AssignmentNote: Sendable, Equatable {
        case differs
        case unread

        var text: String {
            switch self {
            case .differs: "Assignment differs"
            case .unread: "Assignments couldn’t be read and will be sent again"
            }
        }

        var help: String {
            switch self {
            case .differs: "The item itself is unchanged, but its assignments in Intune differ from this tenant profile’s. Apply sends its assignments again."
            case .unread: "The item itself is unchanged, but the app couldn’t read its assignments in Intune, so it can’t tell whether they differ. Apply sends its assignments again."
            }
        }
    }
}

/// A static security group the apply step will create (opt-in only).
nonisolated struct PlannedGroupCreation: Sendable, Identifiable, Hashable {
    var id: String { name }
    let name: String
}

/// A filter created from the built-in template because an intent referenced it.
nonisolated struct PlannedFilterCreation: Sendable, Identifiable, Hashable {
    var id: String { name }
    let name: String
    /// Rule with variables already substituted.
    let rule: String
    let platform: ItemPlatform
    /// The rule as the as-built report shows it: "••••" where a variable
    /// was filled in.
    let reportRule: String

    init(name: String, rule: String, platform: ItemPlatform, reportRule: String? = nil) {
        self.name = name
        self.rule = rule
        self.platform = platform
        self.reportRule = reportRule ?? rule
    }
}

/// A tenant object carrying the app's identity tag whose item is no longer selected.
nonisolated struct OrphanedObject: Sendable, Identifiable, Hashable {
    var id: String { objectID }
    let collection: TenantCollection
    let objectID: String
    let displayName: String
    let shortID: String
}

/// A plan error: Apply is refused until it is fixed. Warnings belong to
/// their action (`PlanItemAction.warnings`).
nonisolated struct PlanIssue: Sendable, Identifiable {
    enum Severity: Sendable {
        case error
    }

    let id = UUID()
    let severity: Severity
    /// Display name of the related item, if any.
    let itemName: String?
    let message: String
}

/// The dry-run result. Nothing is written until the user applies it.
nonisolated struct Plan: Sendable {
    /// The profile and tenant the plan was made for; Apply refuses it for
    /// any other. Nil only in plans made by tests.
    var profileID: UUID?
    var tenantID: String?
    var actions: [PlanItemAction] = []
    var groupsToCreate: [PlannedGroupCreation] = []
    var filtersToCreate: [PlannedFilterCreation] = []
    var orphans: [OrphanedObject] = []
    var issues: [PlanIssue] = []
    /// Notes above the plan, e.g. why older objects aren't offered as orphans.
    var notes: [String] = []
    /// Names for the setting definitions the plan's setting changes refer
    /// to; filled after planning, missing entries fall back to the ID.
    var settingDefinitions: [String: SettingDefinitionInfo] = [:]

    var errors: [PlanIssue] { issues.filter { $0.severity == .error } }
    var hasErrors: Bool { !errors.isEmpty }

    var createCount: Int { actions.count(where: { $0.kind == .create }) + groupsToCreate.count + filtersToCreate.count }
    var updateCount: Int {
        actions.count(where: { if case .update = $0.kind { true } else { false } })
    }
    var unchangedCount: Int { actions.count(where: { $0.kind == .unchanged }) }
}

// MARK: - Apply results

nonisolated struct ApplyResult: Sendable, Identifiable {
    enum Outcome: Sendable, Equatable {
        case success
        case failure(String)
        case skipped(String)
        /// Ended by Stop: `Stopping.sentence` for a step that was never
        /// carried out, `Stopping.mayHaveBeenDone` for a change that was
        /// sent at least once.
        case stopped(String)
    }

    let id = UUID()
    let title: String
    let outcome: Outcome

    var isFailure: Bool {
        if case .failure = outcome { true } else { false }
    }

    var isSkipped: Bool {
        if case .skipped = outcome { true } else { false }
    }

    var isStopped: Bool {
        if case .stopped = outcome { true } else { false }
    }

    /// The line under finished results: skipped and stopped steps are
    /// counted apart from the ones that were applied.
    static func summary(_ results: [ApplyResult]) -> String {
        let failures = results.count(where: \.isFailure)
        let skipped = results.count(where: \.isSkipped)
        let stopped = results.count(where: \.isStopped)
        let applied = results.count - failures - skipped - stopped
        func steps(_ count: Int) -> String { "\(count) step\(count == 1 ? "" : "s")" }
        if failures > 0 {
            return "\(failures) of \(steps(results.count)) failed"
        }
        guard skipped > 0 || stopped > 0 else { return "Applied \(steps(applied)) successfully" }
        var parts = ["\(steps(applied)) applied"]
        if stopped > 0 { parts.append("\(stopped) stopped") }
        if skipped > 0 { parts.append("\(skipped) skipped") }
        return parts.joined(separator: ", ")
    }
}
