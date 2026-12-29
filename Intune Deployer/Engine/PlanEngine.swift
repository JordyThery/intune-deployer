import Foundation

/// A tenant object fetched for planning (full body for diffing).
nonisolated struct RemoteObject: Sendable {
    let id: String
    let displayName: String
    let description: String?
    let body: Data

    var taggedShortID: String? {
        description.flatMap(ItemIdentity.shortID(inDescription:))
    }
}

nonisolated enum GroupLookup: Sendable {
    case found(id: String, isDynamic: Bool)
    case missing
    /// Several groups have this name: which one is meant can't be told.
    case ambiguous(count: Int)
}

/// Everything the pure plan computation needs — fetched up front so the
/// engine itself is synchronous and fully testable.
nonisolated struct PlanInput: Sendable {
    struct SelectedItem: Sendable {
        let item: InferredItem
        let fileData: Data
        /// Bundle info for .pkg/.dmg items, inspected before planning.
        /// nil for other types, or when inspection failed (plan error).
        let appInfo: AppPackageInfo?
        /// True when `fileData` is an in-app edit, not the source file.
        let isEdited: Bool
        /// The package of an app item, as Plan read it.
        var package: PackageFile?
        /// Why an app's package couldn't be inspected.
        var inspectionError: String?
        /// IDs the item had under its source's earlier identities: tenant
        /// objects tagged with one are this item's (`SourceStore.earlierIDs`).
        var earlierIDs: Set<String> = []

        /// The item's ID and its earlier ones.
        var allIDs: Set<String> { earlierIDs.union([item.id]) }

        init(item: InferredItem, fileData: Data, appInfo: AppPackageInfo? = nil, isEdited: Bool = false,
             package: PackageFile? = nil) {
            self.item = item
            self.fileData = fileData
            self.appInfo = appInfo
            self.isEdited = isEdited
            self.package = package
        }
    }

    /// An app package's size and SHA-256 at Plan time: Apply uploads only
    /// this file, and Plan compares its size with the tenant's.
    struct PackageFile: Sendable, Hashable {
        let size: Int
        let hash: String
    }

    let selectedItems: [SelectedItem]
    let profile: TenantProfile
    /// Existing tenant objects per collection, with full bodies.
    let existingObjects: [TenantCollection: [RemoteObject]]
    /// Lookup results for every group name referenced by an intent.
    let groups: [String: GroupLookup]
    /// Valid Settings Catalog setting definition IDs; nil when the tenant
    /// catalog could not be fetched (validation skipped with a warning).
    let knownSettingDefinitionIDs: Set<String>?
    /// The assignments of tagged tenant objects, by object ID (lowercased),
    /// read at plan time; an object missing here couldn't be read, and its
    /// assignments are sent again.
    var existingAssignments: [String: Set<AssignmentEntry>] = [:]
    /// The files of each tagged app's committed content version, by object
    /// ID (lowercased); an app missing here couldn't be read and isn't checked.
    var committedFiles: [String: [CommittedFile]] = [:]
    /// The profile is the only tenant profile for its tenant ID: without a
    /// naming prefix it then claims tagged objects that have no profile tag
    /// (`ItemIdentity.belongs`).
    var isOnlyProfileForTenant = false
    /// Item IDs whose objects are never listed as orphans: chosen items
    /// that aren't in the sources of a profile imported without a list of
    /// its sources (`TenantProfile.ImportedSources.unknown`).
    var withheldOrphanIDs: Set<String> = []
    /// Why objects deployed before profile tags can't be claimed (a tenant
    /// ID isn't known); shown when such objects are left out.
    var unclaimedOlderObjectsNote: String?
}

/// A file of an app's committed content version, as Graph returns it.
nonisolated struct CommittedFile: Sendable, Hashable {
    let name: String?
    /// The package's size before encryption; nil when Graph gives none.
    let size: Int?

    init(name: String?, size: Int?) {
        self.name = name
        self.size = size
    }

    init?(graph body: Data) {
        guard let dict = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        name = dict["name"] as? String
        // Graph returns `size` (checked live); `sizeInBytes` only as a fallback.
        size = ((dict["size"] ?? dict["sizeInBytes"]) as? NSNumber)?.intValue
    }
}

nonisolated extension PlanEngine {
    /// What the as-built report shows for an item: its payload built again
    /// with "••••" for every variable, so only the places a variable filled
    /// are masked; the same payload when no variable is in it.
    static func reportPayload(of selected: PlanInput.SelectedItem, built: PayloadBuilder.Built,
                              input: PlanInput) -> (payload: PlanItemAction.ReportPayload, name: String?) {
        let variables = input.profile.variables.filter { !$0.value.isEmpty }
        guard !variables.isEmpty, selected.item.type != .app else { return (.same, nil) }
        guard let masked = try? PayloadBuilder.build(
            item: selected.item,
            fileData: selected.fileData,
            namingPrefix: input.profile.namingPrefix,
            variables: variables.mapValues { _ in AsBuiltReport.mask },
            appInfo: selected.appInfo,
            profileID: input.profile.id
        ) else {
            // the name can't be rebuilt masked either: hide the values over
            // four characters in it, as in the Apply steps' titles
            return (.leftOut, AsBuiltReport.masking(built.displayName, values: Array(variables.values), minimumLength: 5))
        }
        let name = masked.displayName == built.displayName ? nil : masked.displayName
        return (masked.body == built.body ? .same : .masked(masked.body), name)
    }
}

nonisolated extension TenantCollection {
    /// Whether its objects have assignments. Assignment filters don't: Plan
    /// reads no assignments for them.
    var hasAssignments: Bool { self != .assignmentFilters }

    /// Deployment order: filters/groups → custom attributes → scripts →
    /// apps → configuration profiles → compliance. Assignments run last.
    var applyOrder: Int {
        switch self {
        case .assignmentFilters: 0
        case .customAttributes: 1
        case .shellScripts: 2
        case .apps: 3
        case .deviceConfigurations: 4
        case .settingsCatalog: 5
        case .compliancePolicies: 6
        }
    }
}

/// Pure dry-run computation: payloads, matching by identity tag, diffing,
/// assignment resolution, ordering. No network access.
nonisolated enum PlanEngine {
    static func makePlan(input: PlanInput) -> Plan {
        var plan = Plan()
        var groupsToCreate: Set<String> = []
        var templateFilters: [String: (rule: String, platform: ItemPlatform)] = [:]

        // Filter items created in this same plan (lowercased name → canonical
        // display name + platform), so intents can reference them before they
        // exist and apply can look them up by the exact created name.
        var pendingFilterNames: [String: (name: String, platform: ItemPlatform)] = [:]
        var builtPayloads: [(PlanInput.SelectedItem, PayloadBuilder.Built)] = []
        // Selected items whose payload couldn't be built (a plan error): their
        // tenant objects are still wanted, so they are never orphans.
        var failedItemIDs: Set<String> = []

        for selected in input.selectedItems {
            do {
                let built = try PayloadBuilder.build(
                    item: selected.item,
                    fileData: selected.fileData,
                    namingPrefix: input.profile.namingPrefix,
                    variables: input.profile.variables,
                    appInfo: selected.appInfo,
                    profileID: input.profile.id
                )
                if built.collection == .assignmentFilters {
                    pendingFilterNames[built.displayName.lowercased()] = (built.displayName, selected.item.platform)
                }
                builtPayloads.append((selected, built))
            } catch {
                failedItemIDs.formUnion(selected.allIDs)
                let detail = selected.inspectionError.map { " (\($0))" } ?? ""
                plan.issues.append(PlanIssue(
                    severity: .error,
                    itemName: selected.item.displayName,
                    message: error.localizedDescription + detail
                ))
            }
        }

        let existingFilters = input.existingObjects[.assignmentFilters] ?? []
        // Tenant objects matched by a selected item; everything else that
        // carries the app's tag is an orphan.
        var matchedObjectIDs: Set<String> = []

        for (selected, built) in builtPayloads {
            var warnings = built.warnings
            let item = selected.item

            if selected.isEdited {
                warnings.append("Content was edited in the app. It differs from the source file.")
            }

            // Settings Catalog: validate settingDefinitionIds against the tenant.
            if built.collection == .settingsCatalog {
                validateSettingDefinitions(
                    body: built.body,
                    known: input.knownSettingDefinitionIDs,
                    itemName: built.displayName,
                    issues: &plan.issues,
                    warnings: &warnings
                )
            }

            // Resolve the assignment intent (explicit, else per-type default).
            var intent = input.profile.effectiveAssignment(for: item.id, type: item.type)
            if !item.type.supportsAssignmentFilters {
                for index in intent.targets.indices
                where intent.targets[index].kind == .include
                    && !intent.targets[index].filterName.trimmingCharacters(in: .whitespaces).isEmpty {
                    let types = switch item.type {
                    case .customAttribute: "custom attributes"
                    case .assignmentFilter: "assignment filters"
                    default: "shell scripts"
                    }
                    warnings.append("Intune doesn’t support assignment filters on \(types), so filter “\(intent.targets[index].filterName)” is ignored.")
                    intent.targets[index].filterName = ""
                }
            }
            let assignments = resolveAssignments(
                intent: intent,
                itemName: built.displayName,
                itemPlatform: item.platform,
                collection: built.collection,
                input: input,
                existingFilters: existingFilters,
                pendingFilterNames: pendingFilterNames,
                groupsToCreate: &groupsToCreate,
                templateFilters: &templateFilters,
                issues: &plan.issues,
                warnings: &warnings
            )

            // Match tenant object by identity tag AND Graph type: Graph
            // cannot retype an object, so a platform change (e.g.
            // macOSCustomConfiguration → iosCustomConfiguration) must become
            // a create, with the old object orphaned.
            let desiredType = Self.odataType(of: built.body)
            // Objects tagged with the item's ID come first; then those of
            // its earlier identities, which the update tags with the new one.
            let allIDs = selected.allIDs
            let matches = (input.existingObjects[built.collection] ?? [])
                .filter { $0.taggedShortID.map(allIDs.contains) == true }
                .sorted { ($0.taggedShortID == item.id ? 0 : 1) < ($1.taggedShortID == item.id ? 0 : 1) }
                .filter { candidate in
                    guard let desiredType, let remoteType = Self.odataType(of: candidate.body) else { return true }
                    return desiredType == remoteType
                }
            if matches.count > 1 {
                warnings.append("Several tenant objects carry this item’s identity tag; only “\(matches[0].displayName)” is managed. Remove the duplicates in the Intune admin center.")
            }
            let existing = matches.first
            if let existing {
                matchedObjectIDs.insert(existing.id)
            }

            var kind: PlanActionKind
            var settingChanges: [SettingChange] = []
            if let existing {
                do {
                    let rawChanges = try GraphDiff.changes(
                        desired: built.body,
                        remote: existing.body,
                        ignoringKeys: Self.diffIgnoredKeys(for: built.collection)
                            .union(PayloadBuilder.createOnlyKeys(in: built.body))
                    )
                    if built.collection == .settingsCatalog,
                       let perSetting = SettingsCatalogDiff.changes(desired: built.body, remote: existing.body) {
                        // Settings compare by definition ID (order-independent);
                        // the other fields by the regular diff. The raw changes
                        // stay available for the plan's raw view.
                        settingChanges = perSetting
                        let otherFields = try GraphDiff.changes(
                            desired: built.body,
                            remote: existing.body,
                            ignoringKeys: Self.diffIgnoredKeys(for: built.collection).union(["settings"])
                        )
                        if perSetting.isEmpty, otherFields.isEmpty, SettingsCatalogDiff.explains(rawChanges) {
                            kind = .unchanged
                        } else if perSetting.isEmpty, SettingsCatalogDiff.explains(rawChanges) {
                            // Only top-level fields changed: omit positional
                            // noise from reordered settings.
                            kind = .update(otherFields)
                        } else {
                            kind = .update(rawChanges)
                        }
                    } else {
                        kind = rawChanges.isEmpty ? .unchanged : .update(rawChanges)
                    }
                } catch {
                    // Never treat an uncomparable object as unchanged.
                    warnings.append("Couldn’t compare with the tenant object, so it’s updated.")
                    kind = .update([FieldChange(path: "(comparison failed)", oldValue: "tenant state", newValue: "desired state")])
                }
            } else {
                kind = .create
            }

            // An app whose content never arrived has no committed content
            // version, or one whose files aren't this package (an upload
            // that failed after the app was created or its version written):
            // upload it again.
            if built.collection == .apps, let existing, !Self.uploadsPackage(kind) {
                var problem: String?
                if Self.committedContentVersion(of: existing) == nil {
                    problem = "The app in the tenant has no uploaded content."
                } else if let files = input.committedFiles[existing.id.lowercased()], let package = selected.package,
                          !Self.contains(files, package: package) {
                    problem = "The package in the tenant isn’t this file; its upload may not have arrived."
                }
                if let problem {
                    let missing = FieldChange(path: Self.missingContentPath, oldValue: "no content", newValue: "upload the package")
                    switch kind {
                    case .update(let changes): kind = .update(changes + [missing])
                    default: kind = .update([missing])
                    }
                    warnings.append("\(problem) Apply uploads the package again.")
                }
            }
            if built.collection == .apps, Self.uploadsPackage(kind), let package = selected.package {
                let size = Int64(package.size).formatted(.byteCount(style: .file))
                warnings.append("Apply uploads the package (\(size)).")
            }

            // Assignments already exactly as intended: Apply sends none.
            var assignmentsUpToDate = false
            let remoteAssignments = existing.flatMap { input.existingAssignments[$0.id.lowercased()] }
            if let assignments, let remoteAssignments,
               let desired = AssignmentEntry.desired(assignments, collection: built.collection) {
                assignmentsUpToDate = desired == remoteAssignments
            }

            let report = Self.reportPayload(of: selected, built: built, input: input)
            plan.actions.append(PlanItemAction(
                id: item.id,
                collection: built.collection,
                displayName: built.displayName,
                kind: kind,
                payload: built.body,
                existingObjectID: existing?.id,
                assignments: assignments,
                settingChanges: settingChanges,
                warnings: warnings,
                assignmentsUpToDate: assignmentsUpToDate,
                assignmentsRead: existing == nil || remoteAssignments != nil,
                package: built.collection == .apps ? selected.package : nil,
                reportPayload: report.payload,
                reportName: report.name
            ))
        }

        plan.actions.sort {
            ($0.collection.applyOrder, $0.displayName) < ($1.collection.applyOrder, $1.displayName)
        }
        plan.groupsToCreate = groupsToCreate.sorted().map(PlannedGroupCreation.init(name:))
        let usedFilterIDs = Set(plan.actions.flatMap { $0.assignments ?? [] }.compactMap { assignment -> String? in
            if case .existing(let id) = assignment.filter { id } else { nil }
        })
        plan.notes += Self.outdatedTemplateFilterNotes(input: input, usedFilterIDs: usedFilterIDs)
        // the report shows the template's rule with the variable masked
        let maskedRule = VariableSubstitution.substitute(
            BuiltInFilterTemplate.rule,
            variables: input.profile.variables.mapValues { _ in AsBuiltReport.mask }
        ).text
        plan.filtersToCreate = templateFilters
            .map { PlannedFilterCreation(name: $0.key, rule: $0.value.rule, platform: $0.value.platform, reportRule: maskedRule) }
            .sorted { $0.name < $1.name }

        // Orphans: objects with the app's tag that no selected item matched:
        // the item was deselected, deploys to another collection, or changed
        // its Graph type (platform change). Untagged objects are never
        // considered, and only this profile's objects are: another profile's
        // objects in the same tenant are not its orphans. An item that failed
        // to build keeps its objects.
        var unclaimedOlder = 0
        for (collection, objects) in input.existingObjects {
            for object in objects {
                guard let shortID = object.taggedShortID, !matchedObjectIDs.contains(object.id),
                      !failedItemIDs.contains(shortID), !input.withheldOrphanIDs.contains(shortID) else { continue }
                let belongs = ItemIdentity.belongs(description: object.description, displayName: object.displayName,
                                                   to: input.profile, isOnlyProfileForTenant: input.isOnlyProfileForTenant)
                // would be this profile's if its tenant ID were known
                if !belongs, input.unclaimedOlderObjectsNote != nil,
                   ItemIdentity.belongs(description: object.description, displayName: object.displayName,
                                        to: input.profile, isOnlyProfileForTenant: true) {
                    unclaimedOlder += 1
                }
                if belongs {
                    plan.orphans.append(OrphanedObject(
                        collection: collection,
                        objectID: object.id,
                        displayName: object.displayName,
                        shortID: shortID
                    ))
                }
            }
        }
        plan.orphans.sort { $0.displayName < $1.displayName }
        if unclaimedOlder > 0, let note = input.unclaimedOlderObjectsNote {
            plan.notes.append("\(note) (\(unclaimedOlder) object\(unclaimedOlder == 1 ? "" : "s") left out.)")
        }
        plan.profileID = input.profile.id
        plan.tenantID = input.profile.tenantID.trimmingCharacters(in: .whitespaces).lowercased()
        return plan
    }

    /// The change that makes Apply upload an app's package again.
    static let missingContentPath = "committedContentVersion"

    /// Changes of an app that mean new binary content: a bundle version,
    /// build number, file name or provisioning expiry (an .ipa re-signed in
    /// place), or content that never arrived.
    static let uploadPaths: Set<String> = ["primaryBundleVersion", "versionNumber", "buildNumber", "fileName",
                                           "expirationDateTime", missingContentPath]

    /// Whether Apply uploads an app's package for this action kind.
    static func uploadsPackage(_ kind: PlanActionKind) -> Bool {
        switch kind {
        case .create: true
        case .update(let changes): changes.contains { uploadPaths.contains($0.path) }
        case .unchanged: false
        }
    }

    /// A tenant app's committed content version, nil when none was committed.
    static func committedContentVersion(of object: RemoteObject) -> String? {
        let dict = try? JSONSerialization.jsonObject(with: object.body) as? [String: Any]
        guard let version = (dict?["committedContentVersion"] as? String)?.trimmingCharacters(in: .whitespaces),
              !version.isEmpty else { return nil }
        return version
    }

    /// Whether the committed files hold this package. A file without a size
    /// can't be checked and counts as holding it.
    private static func contains(_ files: [CommittedFile], package: PlanInput.PackageFile) -> Bool {
        files.contains { $0.size == nil || $0.size == package.size }
    }

    /// Notes for the built-in ADE filters this profile created whose rule no
    /// longer names the EnrollmentProfileName variable's value (it changed
    /// in Baseline Settings): the filter is used as it is and not updated.
    /// The note doesn't show the rule (the value is masked in reports).
    static func outdatedTemplateFilterNotes(input: PlanInput, usedFilterIDs: Set<String>) -> [String] {
        let current = VariableSubstitution.substitute(BuiltInFilterTemplate.rule, variables: input.profile.variables)
        guard current.unresolved.isEmpty else { return [] }
        let marker = ItemIdentity.profileMarker(for: input.profile.id)
        return (input.existingObjects[.assignmentFilters] ?? []).compactMap { filter in
            guard usedFilterIDs.contains(filter.id), BuiltInFilterTemplate.platform(forName: filter.displayName) != nil,
                  let description = filter.description, description.hasPrefix(TenantSession.templateFilterDescription),
                  ItemIdentity.profileMarker(inDescription: description) == marker,
                  let body = try? JSONSerialization.jsonObject(with: filter.body) as? [String: Any],
                  let rule = body["rule"] as? String,
                  rule.trimmingCharacters(in: .whitespacesAndNewlines) != current.text else { return nil }
            return "Filter “\(filter.displayName)” has a rule with another enrollment profile name than the EnrollmentProfileName "
                + "variable. Assignments use the filter as it is: change its rule in the Intune admin center if the variable is right."
        }
    }

    /// Fields the service rewrites or returns inconsistently, excluded from
    /// change detection (verified against live tenant behavior):
    /// - custom attributes: name/type are immutable and often returned null
    /// - compliance: the service stores rule names as null
    static func diffIgnoredKeys(for collection: TenantCollection) -> Set<String> {
        switch collection {
        case .customAttributes: ["customAttributeName", "customAttributeType"]
        case .compliancePolicies: ["ruleName"]
        default: []
        }
    }

    // MARK: - Assignment resolution

    /// Resolves every target of an intent; nil = leave assignments untouched.
    /// Any target error is reported and also yields nil, so a partial target
    /// list can never replace the tenant's assignments.
    private static func resolveAssignments(
        intent: AssignmentIntent,
        itemName: String,
        itemPlatform: ItemPlatform,
        collection: TenantCollection,
        input: PlanInput,
        existingFilters: [RemoteObject],
        pendingFilterNames: [String: (name: String, platform: ItemPlatform)],
        groupsToCreate: inout Set<String>,
        templateFilters: inout [String: (rule: String, platform: ItemPlatform)],
        issues: inout [PlanIssue],
        warnings: inout [String]
    ) -> [ResolvedAssignment]? {
        guard !intent.targets.isEmpty else { return nil }

        // Cross-target checks.
        let includedGroups = Set(intent.targets.filter { $0.kind == .include && $0.scope == .group }.map { $0.trimmedGroupName.lowercased() })
        let excludedGroups = Set(intent.targets.filter { $0.kind == .exclude && $0.scope == .group }.map { $0.trimmedGroupName.lowercased() })
        var conflicting = false
        for name in includedGroups.intersection(excludedGroups) where !name.isEmpty {
            conflicting = true
            let display = intent.targets.first { $0.trimmedGroupName.lowercased() == name }?.trimmedGroupName ?? name
            issues.append(PlanIssue(
                severity: .error,
                itemName: itemName,
                message: "Group “\(display)” is both included and excluded"
            ))
        }
        let includeScopes = Set(intent.targets.filter { $0.kind == .include }.map(\.scope))
        if includeScopes.contains(.allDevices), includeScopes.contains(.allUsers) {
            warnings.append("Included for both All devices and All users. Usually only one is intended.")
        }
        if includeScopes.isEmpty {
            warnings.append("Only exclusions are set. Apply removes the item’s existing included targets.")
        }

        var resolved: [ResolvedAssignment] = []
        var failed = conflicting
        // Duplicates match on kind, scope and group name (case-insensitive,
        // as Graph resolves names); exact repeats are dropped, repeats with
        // a different filter or install intent are ambiguous.
        var seen: [String: AssignmentTarget] = [:]
        for target in intent.targets {
            let key = "\(target.kind)|\(target.scope)|\(target.scope == .group ? target.trimmedGroupName.lowercased() : "")"
            if let earlier = seen[key] {
                let sameOptions = target.kind == .exclude
                    || (earlier.trimmedFilterName == target.trimmedFilterName
                        && earlier.filterMode == target.filterMode
                        && earlier.appIntent == target.appIntent)
                if !sameOptions {
                    failed = true
                    issues.append(PlanIssue(
                        severity: .error,
                        itemName: itemName,
                        message: "\(target.scope == .group ? "Group “\(target.trimmedGroupName)”" : target.scope.displayName) is listed more than once with different settings"
                    ))
                }
                continue
            }
            seen[key] = target
            if let assignment = resolveTarget(
                target,
                itemName: itemName,
                itemPlatform: itemPlatform,
                collection: collection,
                input: input,
                existingFilters: existingFilters,
                pendingFilterNames: pendingFilterNames,
                groupsToCreate: &groupsToCreate,
                templateFilters: &templateFilters,
                issues: &issues,
                warnings: &warnings
            ) {
                resolved.append(assignment)
            } else {
                failed = true
            }
        }
        // A partial list would silently drop the failed targets on apply;
        // leave assignments untouched instead (the plan error blocks Apply).
        return failed ? nil : resolved
    }

    private static func resolveTarget(
        _ spec: AssignmentTarget,
        itemName: String,
        itemPlatform: ItemPlatform,
        collection: TenantCollection,
        input: PlanInput,
        existingFilters: [RemoteObject],
        pendingFilterNames: [String: (name: String, platform: ItemPlatform)],
        groupsToCreate: inout Set<String>,
        templateFilters: inout [String: (rule: String, platform: ItemPlatform)],
        issues: inout [PlanIssue],
        warnings: inout [String]
    ) -> ResolvedAssignment? {
        let isExclusion = spec.kind == .exclude
        // Intune excludes groups only, and exclusions carry no filter.
        if isExclusion, spec.scope != .group {
            issues.append(PlanIssue(
                severity: .error,
                itemName: itemName,
                message: "Exclusions can only target groups, not \(spec.scope.displayName.lowercased())"
            ))
            return nil
        }

        // Install intent only exists for app includes; Available is
        // user-based and cannot target All devices.
        let appIntent: AssignmentIntent.AppIntent = collection == .apps && !isExclusion ? spec.appIntent : .required
        if appIntent == .available {
            switch spec.scope {
            case .allDevices:
                issues.append(PlanIssue(
                    severity: .error,
                    itemName: itemName,
                    message: "“Available in Company Portal” requires a user assignment. Choose All users or a user group."
                ))
                return nil
            case .group:
                warnings.append("“Available in Company Portal” only works for user groups. Devices in “\(spec.trimmedGroupName)” wouldn’t see the app.")
            case .allUsers:
                break
            }
        }

        let target: ResolvedAssignment.Target
        switch spec.scope {
        case .allDevices:
            target = .allDevices
        case .allUsers:
            target = .allUsers
        case .group:
            let name = spec.groupName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                issues.append(PlanIssue(severity: .error, itemName: itemName, message: "Assignment group name is empty"))
                return nil
            }
            switch input.groups[name] {
            case .found(let id, let isDynamic):
                if isDynamic, !isExclusion {
                    warnings.append("“\(name)” is a dynamic group. Delivery of enrollment-critical policies may be delayed past Await Configuration.")
                }
                target = .group(id: id, name: name)
            case .ambiguous(let count):
                issues.append(PlanIssue(
                    severity: .error,
                    itemName: itemName,
                    message: "\(count) groups are named “\(name)”. Rename them so that one name is unique, then run Plan again."
                ))
                return nil
            case .missing, nil:
                if input.profile.allowGroupCreation {
                    // Entra compares group names without case: names that
                    // differ only in case are one group, created once
                    let spelling = groupsToCreate.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name
                    groupsToCreate.insert(spelling)
                    target = .group(id: nil, name: spelling)
                } else {
                    issues.append(PlanIssue(
                        severity: .error,
                        itemName: itemName,
                        message: "Group “\(name)” doesn’t exist. Turn on group creation in Baseline Settings, or create the group in Entra."
                    ))
                    return nil
                }
            }
        }

        // Filter resolution. A filter's platform must match the item's —
        // Intune rejects cross-platform filter assignments.
        var filter: ResolvedAssignment.FilterResolution?
        let filterName = isExclusion ? "" : spec.filterName.trimmingCharacters(in: .whitespaces)
        if !filterName.isEmpty {
            // nil = the tenant's filter names no platform: it can't be checked,
            // so it isn't assigned.
            func requirePlatform(_ filterPlatformValue: String?) -> Bool {
                guard let filterPlatformValue else {
                    issues.append(PlanIssue(
                        severity: .error,
                        itemName: itemName,
                        message: "Filter “\(filterName)” has no platform in the tenant, so it can’t be matched to \(itemPlatform.displayName) items. Check the filter in the Intune admin center."
                    ))
                    return false
                }
                guard filterPlatformValue.caseInsensitiveCompare(itemPlatform.filterPlatformValue) != .orderedSame else {
                    return true
                }
                issues.append(PlanIssue(
                    severity: .error,
                    itemName: itemName,
                    message: "Filter “\(filterName)” targets \(filterPlatformValue) devices and can’t be assigned to \(itemPlatform.displayName) items"
                ))
                return false
            }

            if let existing = existingFilters.first(where: { $0.displayName.caseInsensitiveCompare(filterName) == .orderedSame }) {
                guard requirePlatform(Self.filterPlatformValue(of: existing)) else { return nil }
                filter = .existing(id: existing.id)
            } else if let pending = pendingFilterNames[filterName.lowercased()] {
                guard requirePlatform(pending.platform.filterPlatformValue) else { return nil }
                filter = .pendingCreation(name: pending.name)
            } else if let templatePlatform = BuiltInFilterTemplate.platform(forName: filterName) {
                // Create the built-in ADE template filter during apply.
                guard requirePlatform(templatePlatform.filterPlatformValue) else { return nil }
                let templateName = BuiltInFilterTemplate.name(for: templatePlatform)
                let substitution = VariableSubstitution.substitute(
                    BuiltInFilterTemplate.rule,
                    variables: input.profile.variables
                )
                if input.profile.variables[BuiltInFilterTemplate.requiredToken]?.contains("\"") == true {
                    // a quote would end the rule's string: Graph refuses the filter
                    issues.append(PlanIssue(
                        severity: .error,
                        itemName: itemName,
                        message: "The \(BuiltInFilterTemplate.requiredToken) variable contains a quotation mark (\"), which the built-in ADE filter’s rule can’t hold. Change it in the tenant profile."
                    ))
                } else if substitution.unresolved.isEmpty {
                    templateFilters[templateName] = (substitution.text, templatePlatform)
                    filter = .pendingCreation(name: templateName)
                } else {
                    issues.append(PlanIssue(
                        severity: .error,
                        itemName: itemName,
                        message: "The built-in ADE filter needs the \(BuiltInFilterTemplate.requiredToken) variable. Set it in the tenant profile."
                    ))
                }
            } else {
                issues.append(PlanIssue(
                    severity: .error,
                    itemName: itemName,
                    message: "Assignment filter “\(filterName)” not found in the tenant or in the selected items"
                ))
            }
        }

        return ResolvedAssignment(
            target: target,
            filter: filter,
            filterMode: spec.filterMode,
            appIntent: appIntent,
            isExclusion: isExclusion
        )
    }

    /// The devicePlatformType value of an existing tenant filter; nil when
    /// the body carries none (the filter is then refused).
    private static func filterPlatformValue(of filter: RemoteObject) -> String? {
        let dict = try? JSONSerialization.jsonObject(with: filter.body) as? [String: Any]
        return dict?["platform"] as? String
    }

    /// Lowercased @odata.type of a JSON body, nil when it declares none
    /// (Settings Catalog policies and assignment filters).
    private static func odataType(of body: Data) -> String? {
        let dict = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return (dict?["@odata.type"] as? String)?.lowercased()
    }

    // MARK: - Settings Catalog validation

    private static func validateSettingDefinitions(
        body: Data,
        known: Set<String>?,
        itemName: String,
        issues: inout [PlanIssue],
        warnings: inout [String]
    ) {
        let used = settingDefinitionIDs(in: body)
        guard !used.isEmpty else { return }
        guard let known else {
            warnings.append("Couldn’t read the tenant’s Settings Catalog, so the setting IDs aren’t checked.")
            return
        }
        let unknown = used.subtracting(known).sorted()
        if !unknown.isEmpty {
            issues.append(PlanIssue(
                severity: .error,
                itemName: itemName,
                message: "Unknown settingDefinitionIds in this tenant: \(unknown.joined(separator: ", "))"
            ))
        }
    }

    /// Collects every `settingDefinitionId` value in the payload.
    static func settingDefinitionIDs(in body: Data) -> Set<String> {
        guard let object = try? JSONSerialization.jsonObject(with: body) else { return [] }
        var ids = Set<String>()
        collectSettingDefinitionIDs(object, into: &ids)
        return ids
    }

    private static func collectSettingDefinitionIDs(_ value: Any, into ids: inout Set<String>) {
        if let dict = value as? [String: Any] {
            if let id = dict["settingDefinitionId"] as? String {
                ids.insert(id)
            }
            for nested in dict.values {
                collectSettingDefinitionIDs(nested, into: &ids)
            }
        } else if let array = value as? [Any] {
            for element in array {
                collectSettingDefinitionIDs(element, into: &ids)
            }
        }
    }
}
