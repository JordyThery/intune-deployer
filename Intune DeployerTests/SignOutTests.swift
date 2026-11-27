import Foundation
import JTKitMSAL
import Testing
@testable import Intune_Deployer

@MainActor
@Suite("Sign out of profiles that share a sign-in")
struct SignOutTests {
    private let clientID = "EEEEEEEE-1111-4111-8111-0000000000A1"
    private let otherClientID = "EEEEEEEE-1111-4111-8111-0000000000B2"
    private let tenantID = "EEEEEEEE-2222-4222-8222-0000000000C3"

    /// MSAL is never set up: the sign-out still forgets the accounts.
    private func makeAuth() -> AuthManager {
        AuthManager(makeSignIn: { _ in throw MicrosoftSignInError.noWindow }, underTest: .off)
    }

    private func signIn(_ auth: AuthManager, _ profile: TenantProfile, account: String) {
        let account = MicrosoftAccount(username: "\(account)@contoso.example", identifier: account)
        auth.received(MicrosoftToken(accessToken: "token", scopes: ["User.Read"], account: account), for: profile)
    }

    @Test("Same registration (case aside) and same account share the sign-in; another account or registration doesn't")
    func sharing() {
        let auth = makeAuth()
        let a = TenantProfile(displayName: "A", clientID: clientID, tenantID: tenantID)
        let b = TenantProfile(displayName: "B", clientID: " \(clientID.lowercased()) ", tenantID: tenantID)
        let c = TenantProfile(displayName: "C", clientID: clientID, tenantID: tenantID)
        let d = TenantProfile(displayName: "D", clientID: otherClientID, tenantID: tenantID)
        let e = TenantProfile(displayName: "E", clientID: clientID, tenantID: tenantID)
        signIn(auth, a, account: "admin")
        signIn(auth, b, account: "admin")
        signIn(auth, c, account: "other")
        signIn(auth, d, account: "admin")
        // e isn't signed in
        let all = [a, b, c, d, e, .demo]
        #expect(auth.profilesSharingSignIn(with: a, among: all).map(\.displayName) == ["B"])
        #expect(auth.profilesSharingSignIn(with: c, among: all).isEmpty)
        #expect(auth.profilesSharingSignIn(with: e, among: all).isEmpty, "not signed in: nothing to share")
        #expect(auth.profilesSharingSignIn(with: .demo, among: all).isEmpty)
    }

    @Test("Signing out (or deleting) a profile signs out the profiles sharing its sign-in, and only those")
    func signOutClearsSiblings() async {
        let auth = makeAuth()
        let a = TenantProfile(displayName: "A", clientID: clientID, tenantID: tenantID)
        let b = TenantProfile(displayName: "B", clientID: clientID, tenantID: tenantID)
        let c = TenantProfile(displayName: "C", clientID: clientID, tenantID: tenantID)
        signIn(auth, a, account: "admin")
        signIn(auth, b, account: "admin")
        signIn(auth, c, account: "other")

        // deleted in Settings: A is no longer in the list it's given
        await auth.signOut(profile: a, among: [b, c])
        #expect(!auth.isSignedIn(a))
        #expect(!auth.isSignedIn(b), "B used A's registration and account")
        #expect(auth.grantedScopes(for: b).isEmpty)
        #expect(auth.isSignedIn(c), "another account stays signed in")
    }

    @Test("The confirmations name the other profiles")
    func wording() {
        #expect(SignOutConfirmation.title(profile: "A") == "Sign out of “A”?")
        #expect(SignOutConfirmation.message(others: ["B"])
                == "“B” uses the same app registration and account, so it’s signed out too.")
        #expect(SignOutConfirmation.message(others: ["B", "C"])
                == "“B” and “C” use the same app registration and account, so they’re signed out too.")
        let alone = SignOutConfirmation.deleteMessage(others: [])
        #expect(alone.hasSuffix("Objects in the tenant aren’t affected."))
        #expect(SignOutConfirmation.deleteMessage(others: ["B"]) == alone + " " + SignOutConfirmation.message(others: ["B"]))
    }

    @Test("Sign Out and deleting a profile wait for Apply or Remove Baseline")
    func busy() {
        #expect(SignOutConfirmation.busyReason(isApplying: true) == "Wait for Apply or Remove Baseline to finish.")
        #expect(SignOutConfirmation.busyReason(isApplying: false) == nil)
    }
}
