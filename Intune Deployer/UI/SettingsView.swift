import JTKit
import SwiftUI
import UniformTypeIdentifiers

/// The app's own parts of JTKit's Settings window: General (item editing),
/// then the Connections and GitHub tabs. JTKit adds Updates last.
@MainActor
enum SettingsContent {
    /// The General tab.
    static var general: some View {
        ItemEditingSection()
    }

    /// The app's tabs, between General and Updates.
    @ViewBuilder static func tabs(tenants: TenantStore, auth: AuthManager, sources: SourceStore,
                                  session: TenantSession) -> some View {
        TenantConnectionsTab(tenants: tenants, auth: auth, sources: sources, session: session)
        SettingsTab("GitHub", systemImage: "key") {
            GitHubAccessSection()
        }
    }
}

struct ItemEditingSection: View {
    // Same key ItemDetailView reads; unset means disabled.
    @AppStorage("enableItemEditing") private var enableItemEditing = false

    var body: some View {
        Section {
            Toggle("Enable item editing", isOn: $enableItemEditing)
        } header: {
            Text("Item Editing")
        } footer: {
            Text("""
            Shows an Edit button on items so their content can be changed inside the \
            app. Edits never modify the source files — they are deployed instead of \
            the file until reverted, and are marked in the item list and every plan. \
            Turning this off hides the button; existing edits stay applied.
            """)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Settings › Connections: JTKit's shared list and editor for the tenant
/// profiles' name, tenant ID and client ID, with import and export. The
/// baseline settings stay in the main window. "Use This Connection" sets the
/// tenant in use, as the toolbar picker does.
struct TenantConnectionsTab: View {
    let tenants: TenantStore
    let auth: AuthManager
    let sources: SourceStore
    let session: TenantSession

    var body: some View {
        ConnectionsSettingsTab(
            store: tenants.connections,
            services: [.intune],
            allowsChangingService: false,
            signInMethods: [.intune: [.microsoftInteractive]],
            roles: [tenants.connectionRole(lockedWhile: { session.locksTenant })],
            height: 600,
            footer: """
            Tenant ID: Entra admin center › Overview. Client ID: the Application (client) ID of \
            the app registration an admin creates in that tenant. Naming prefix, default \
            assignments and variables are set in the main window, in Baseline Settings… \
            (select the tenant in the sidebar).
            """,
            newRecord: { _ in TenantProfile(displayName: "New tenant") },
            importer: tenants.makeImport(adopt: sources.adopt),
            deleteMessage: SignOutConfirmation.deleteMessage(others: []),
            // names the other profiles its sign-out signs out too
            deleteMessages: { profile in
                let others = auth.profilesSharingSignIn(with: profile, among: tenants.profiles)
                return others.isEmpty ? nil : SignOutConfirmation.deleteMessage(others: others.map(\.displayName))
            },
            // an Apply or Remove Baseline still sends requests with the sign-in
            deleteRefusal: { _ in SignOutConfirmation.busyReason(isApplying: session.isApplying) },
            didDelete: { profile in
                tenants.didDelete(profile)
                // also signs out the profiles the confirmation named
                Task { await auth.signOut(profile: profile, among: tenants.profiles) }
            }
        ) { $profile in
            TenantIDIssueSection(profile: profile)
            AppRegistrationSection()
            TenantExportSection(saved: tenants.connections.record(id: profile.id), sources: sources)
        }
    }
}

/// Says below the shared fields when the tenant ID is neither a tenant ID
/// (a UUID) nor a domain: such a profile can't sign in.
private struct TenantIDIssueSection: View {
    let profile: TenantProfile

    var body: some View {
        if let issue = profile.tenantIDIssue {
            Section {
                WarningLabel(issue)
                    .font(.callout)
            }
        }
    }
}

/// Saves a tenant profile as a file to import on another Mac.
private struct TenantExportSection: View {
    let saved: TenantProfile?
    let sources: SourceStore
    @State private var exportDocument: TextExportDocument?

    var body: some View {
        Section {
            Button("Export Tenant Profile…") {
                exportDocument = saved.flatMap {
                    try? $0.exportText(sourceIdentities: sources.exportedIdentities(for: $0), sourceUse: sources.sourceUse(of: $0))
                }
                    .map { TextExportDocument(text: $0) }
            }
            .disabled(saved == nil)
            .fileExporter(
                isPresented: Binding(
                    get: { exportDocument != nil },
                    set: { if !$0 { exportDocument = nil } }
                ),
                document: exportDocument,
                contentType: .json,
                defaultFilename: "\(TenantProfile.fileNameSafe(saved?.displayName ?? "Tenant")).intune-deployer-profile.json"
            ) { _ in
                exportDocument = nil
            }
        } footer: {
            Text("The saved profile with its baseline (items, assignments, variables), to import on another Mac with Import Tenant Profile… in the + menu. Add the same sources there: their items keep their identity. Sign-in isn’t included.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Registration reference: every tenant gets its own app registration, and
/// all of them use these identical values.
struct AppRegistrationSection: View {
    var body: some View {
        Section {
            LabeledContent("Bundle ID") {
                Text(AppRegistrationInfo.bundleID)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            LabeledContent("Redirect URI") {
                Text(AppRegistrationInfo.redirectURI)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
        } header: {
            Text("App Registration Values")
        } footer: {
            Text("""
            For each tenant you deploy to, an admin creates an app registration in that \
            Entra tenant: single-tenant, public client, no secret. Add the “iOS/macOS” \
            platform with the bundle ID above so the redirect URI is accepted, then enter \
            the registration’s Application (client) ID and the tenant ID above. See the \
            README for step-by-step instructions.
            """)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

struct GitHubAccessSection: View {
    @Environment(DemoMode.self) private var demo: DemoMode?
    @State private var gitHubToken = ""
    @State private var tokenStatus: String?

    /// In demo mode the saved token is used for GitHub sources, never changed.
    private var isReadOnly: Bool { demo?.isOn == true }

    var body: some View {
        Section {
            SecureField("Personal access token", text: $gitHubToken, prompt: Text("github_pat_… (optional)"))
                .font(.body.monospaced())
                .disabled(isReadOnly)
            if isReadOnly {
                Label("\(DemoMode.title) is on. Your saved token is still used for GitHub sources, but can’t be changed.",
                      systemImage: "testtube.2")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Save Token") {
                    let saved = GitHubTokenStore.save(gitHubToken)
                    tokenStatus = GitHubTokenStore.status(saving: gitHubToken, succeeded: saved)
                }
                .disabled(isReadOnly)
                Button("Remove Token") {
                    let removed = GitHubTokenStore.delete()
                    if removed { gitHubToken = "" }
                    tokenStatus = GitHubTokenStore.status(saving: "", succeeded: removed)
                }
                .disabled(isReadOnly)
                if let tokenStatus {
                    Text(tokenStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("GitHub Access")
        } footer: {
            Text("""
            Only needed for private repositories (it also raises the API rate limit). \
            Create a fine-grained personal access token with read-only Contents \
            permission for the repositories you use. Stored in the Keychain, never in \
            files.
            """)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onAppear {
            do {
                gitHubToken = try GitHubTokenStore.load() ?? ""
            } catch {
                gitHubToken = ""
                tokenStatus = "The saved token couldn’t be read: \(error.localizedDescription)"
            }
        }
    }
}

#if DEBUG
#Preview {
    SettingsTabs {
        SettingsContent.general
    } tabs: {
        SettingsContent.tabs(tenants: TenantStore(storageURL: FileManager.default.temporaryDirectory
                                 .appending(path: "intune-deployer-preview/tenants.json")),
                             auth: AuthManager(),
                             sources: SourceStore(folder: FileManager.default.temporaryDirectory
                                 .appending(path: "intune-deployer-preview")),
                             session: TenantSession(auth: AuthManager(), activityLog: ActivityLog()))
    }
    .environment(UpdateChecker(configuration: UpdateConfiguration(
        owner: "JordyThery",
        repository: "intune-deployer",
        appName: "Intune Deployer"
    )))
}
#endif
