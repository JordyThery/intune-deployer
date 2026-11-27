import Foundation

/// What signing out or deleting a tenant profile says about the other
/// profiles it signs out too (same app registration and account, see
/// `AuthManager.profilesSharingSignIn`), and when it can't be done now.
nonisolated enum SignOutConfirmation {
    /// "“Contoso Test”", "“A” and “B”", "“A”, “B” and “C”".
    static func names(_ others: [String]) -> String {
        others.map { "“\($0)”" }.formatted(.list(type: .and))
    }

    /// The Sign Out dialog's title: asked only when other profiles go too.
    static func title(profile: String) -> String {
        "Sign out of “\(profile)”?"
    }

    /// The Sign Out dialog's message.
    static func message(others: [String]) -> String {
        let verb = others.count == 1 ? "uses" : "use"
        let pronoun = others.count == 1 ? "it’s" : "they’re"
        return "\(names(others)) \(verb) the same app registration and account, so \(pronoun) signed out too."
    }

    /// The delete confirmation's text in Settings › Connections: the usual
    /// text, plus the other profiles signed out with it.
    static func deleteMessage(others: [String]) -> String {
        let base = "Its item selection, variables and assignments are removed, and the tenant’s account is signed out. Objects in the tenant aren’t affected."
        guard !others.isEmpty else { return base }
        return "\(base) \(message(others: others))"
    }

    /// Why signing out or deleting a tenant profile waits: an Apply or
    /// Remove Baseline still sends requests with its sign-in. Nil when it can.
    static func busyReason(isApplying: Bool) -> String? {
        isApplying ? "Wait for Apply or Remove Baseline to finish." : nil
    }
}
