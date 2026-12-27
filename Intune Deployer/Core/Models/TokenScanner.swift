import Foundation

/// Finds `{{TokenName}}` variable placeholders in file content.
///
/// Tokens may appear in JSON values, mobileconfig strings and scripts.
/// Substitution happens at plan time; scanning only reports which variables
/// an item needs.
nonisolated enum TokenScanner {
    /// The one `{{Token}}` pattern: scanning and substitution must agree on
    /// what a token is. Token names: a letter, then letters/digits/underscores.
    /// Regex is not Sendable, so it is built per call rather than cached.
    static var tokenPattern: Regex<(Substring, Substring)> {
        /\{\{\s*([A-Za-z][A-Za-z0-9_]*)\s*\}\}/
    }

    /// Returns the unique token names found in `text`, sorted alphabetically.
    /// - Parameter keepsIntuneTokens: the item's `ItemType.keepsIntuneTokens`.
    ///   With it, Intune's own device-side tokens (`IntuneTokens`) aren't the
    ///   app's variables and aren't listed.
    static func tokens(in text: String, keepsIntuneTokens: Bool) -> [String] {
        var names = Set<String>()
        for match in text.matches(of: tokenPattern)
        where !(keepsIntuneTokens && IntuneTokens.isReserved(String(match.1))) {
            names.insert(String(match.1))
        }
        return names.sorted()
    }
}

/// Tokens Intune itself fills in on the device, such as `{{serialnumber}}`
/// in a custom profile or app configuration, and `{{UserPrincipalName}}` in
/// certificate and Wi-Fi profiles. The app leaves them in place for Intune
/// only in configuration profiles and Settings Catalog items
/// (`ItemType.keepsIntuneTokens`), and only when the tenant profile has no
/// variable of exactly that name: Intune fills in no tokens in a script, a
/// custom attribute, a compliance policy or a filter, so there such a token
/// is a variable like any other. Compared without case: Intune's tables
/// write them in both forms.
nonisolated enum IntuneTokens {
    static let names: Set<String> = [
        // device
        "serialnumber", "serialnumberlast4digits", "device_serial",
        "deviceid", "aaddeviceid", "azureaddeviceid", "aad_device_id",
        "devicename", "device_type", "udid", "udidlast4digits",
        "imei", "imeinumber", "device_imei", "meid", "wifimacaddress",
        "fullyqualifieddomainname", "issupervised",
        // user
        "userprincipalname", "partialupn", "mail", "emailaddress",
        "accountid", "userid", "username", "onpremisessamaccountname",
        "onprem_distinguished_name",
    ]

    static func isReserved(_ name: String) -> Bool {
        names.contains(name.lowercased())
    }
}
