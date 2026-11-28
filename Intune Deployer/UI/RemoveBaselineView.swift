import JTKit
import SwiftUI

/// Deletes the tenant profile's own objects in the tenant: it first counts
/// them, then asks for the tenant profile's name, and deletes only what it
/// counted.
struct RemoveBaselineView: View {
    @Environment(TenantSession.self) private var session
    @Environment(TenantStore.self) private var tenantStore
    @Environment(\.dismiss) private var dismiss
    let profile: TenantProfile

    private var isOnlyProfileForTenant: Bool { tenantStore.isOnlyProfile(forTenantOf: profile) }
    private var unclaimedOlderObjectsNote: String? { tenantStore.unclaimedOlderObjectsNote(for: profile) }
    /// Remove Baseline refused to start (another run was going).
    @State private var refused = false

    @State private var typedName = ""
    @State private var started = false
    @State private var counted: TenantSession.RemovalCount?
    private var objectCount: Int? { counted?.count }
    @State private var countError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Remove Baseline — \(profile.displayName)", systemImage: "trash")
                    .font(.title3.bold())
                Spacer()
                if session.isApplying {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Deleting")
                }
            }
            .padding()
            Divider()

            if started && refused {
                ContentUnavailableView("Nothing Was Deleted", systemImage: "hand.raised",
                                       description: Text(RemoveBaselineConfirmation.refusedLine))
            } else if started {
                ApplyResultsList(results: session.applyResults ?? [], isRunning: session.isApplying)
            } else {
                Form {
                    Text("""
                    This deletes the objects this tenant profile deployed, the template filters \
                    it created and its empty groups. Older objects without a profile tag are \
                    matched by naming prefix or, without a prefix, only when this is the only \
                    profile for the tenant. Other profiles’ objects and untagged objects are \
                    never touched. This can’t be undone.
                    """)
                    .font(.callout)

                    countRow

                    TextField("Type the tenant profile name to confirm", text: $typedName, prompt: Text(profile.displayName))
                        .disabled((objectCount ?? 0) == 0)
                }
                .formStyle(.grouped)
            }

            RequestWaitsBar(waits: session.waits)
            Divider()
            HStack {
                Spacer()
                Button(started ? "Close" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !started {
                    Button("Delete Tagged Objects", role: .destructive) {
                        started = true
                        Task {
                            let ran = await session.removeBaseline(profile: profile, counted: counted,
                                                                   isOnlyProfileForTenant: isOnlyProfileForTenant)
                            refused = !ran
                        }
                    }
                    .disabled(!RemoveBaselineConfirmation.canDelete(typedName: typedName, profileName: profile.displayName,
                                                                    isApplying: session.isApplying, isPlanning: session.isPlanning,
                                                                    objectCount: objectCount))
                    .help(RemoveBaselineConfirmation.busyReason(isApplying: session.isApplying, isPlanning: session.isPlanning) ?? "")
                }
            }
            .padding()
        }
        .frame(width: 560, height: 400)
        .onAppear { session.sheetAppeared(.removeBaseline) }
        .onDisappear { session.sheetDisappeared(.removeBaseline) }
        .task { await count() }
    }

    /// How many objects go, before anything is typed.
    @ViewBuilder
    private var countRow: some View {
        if let objectCount {
            Text(RemoveBaselineConfirmation.countLine(objectCount))
                .font(.callout.bold())
            if let note = counted?.unclaimedOlderNote {
                WarningLabel(note)
                    .font(.callout)
            }
            if let busy = RemoveBaselineConfirmation.busyReason(isApplying: session.isApplying, isPlanning: session.isPlanning) {
                Text(busy)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else if let countError {
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn’t count the objects.", systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                Text(countError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Count Again") { Task { await count() } }
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Counting the objects this tenant profile deployed…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func count() async {
        counted = nil
        countError = nil
        do {
            counted = try await session.removalCount(profile: profile, isOnlyProfileForTenant: isOnlyProfileForTenant,
                                                     unclaimedOlderObjectsNote: unclaimedOlderObjectsNote)
        } catch {
            countError = Stopping.describe(error)
        }
    }
}
