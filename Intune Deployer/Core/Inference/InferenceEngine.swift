import Foundation

/// Scans a baseline source folder recursively and turns each supported file
/// into an `InferredItem` — no manifests, the file itself is the truth.
nonisolated enum InferenceEngine {
    /// Scans `root` and returns inferred items plus skipped files with reasons.
    /// `sourceID` feeds the stable item identity. Hidden files and bundle
    /// contents are skipped.
    /// `overrides` maps relative paths to in-app edited content, classified
    /// instead of the file on disk; `platformOverrides` maps relative paths
    /// to the user's platform choice for `.mobileconfig` profiles.
    /// `rootFolderNames`: the source root's own folder and its parent
    /// (`SourceStore.rootFolderNames(of:root:)`), so the folder rules also
    /// hold when that folder itself is the source.
    static func scan(
        root: URL,
        sourceID: UUID,
        overrides: [String: Data] = [:],
        platformOverrides: [String: ItemPlatform] = [:],
        rootFolderNames: [String] = []
    ) throws -> ScanResult {
        let fileManager = FileManager.default
        var result = ScanResult()

        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }

        var fileURLs: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            fileURLs.append(url)
        }

        let rootPath = root.standardizedFileURL.path
        for url in fileURLs.sorted(by: { $0.path < $1.path }) {
            let relativePath = relativePath(of: url, underRootPath: rootPath)
            switch classify(
                url: url,
                relativePath: relativePath,
                sourceID: sourceID,
                overrideData: overrides[relativePath],
                platformOverride: platformOverrides[relativePath],
                rootFolderNames: rootFolderNames
            ) {
            case .item(let item):
                result.items.append(item)
            case .skip(let reason):
                result.skipped.append(SkippedFile(relativePath: relativePath, reason: reason))
            }
        }
        return result
    }

    /// The outcome of classifying a single file's content.
    enum Classification {
        case item(InferredItem)
        case skip(reason: String)
    }

    /// Classifies in-memory content as if it were the file at `url` — used to
    /// validate in-app edits without touching the file.
    static func classify(data: Data, url: URL, relativePath: String, sourceID: UUID, rootFolderNames: [String] = []) -> Classification {
        classify(url: url, relativePath: relativePath, sourceID: sourceID, overrideData: data, platformOverride: nil,
                 rootFolderNames: rootFolderNames)
    }

    private static func relativePath(of url: URL, underRootPath rootPath: String) -> String {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(String(path.dropFirst(rootPath.count)).trimmingPrefix("/"))
    }

    private static func classify(
        url: URL,
        relativePath: String,
        sourceID: UUID,
        overrideData: Data? = nil,
        platformOverride: ItemPlatform? = nil,
        rootFolderNames: [String] = []
    ) -> Classification {
        let ext = url.pathExtension.lowercased()
        let baseName = url.deletingPathExtension().lastPathComponent
        // In-app edits replace the file content for classification.
        func fileData() -> Data? {
            overrideData ?? (try? Data(contentsOf: url))
        }

        func makeItem(
            type: ItemType,
            platform: ItemPlatform = .macOS,
            displayName: String?,
            reason: String,
            tokens: [String] = [],
            scriptSettings: ScriptSettings? = nil,
            customAttributeType: CustomAttributeValueType? = nil
        ) -> Classification {
            .item(InferredItem(
                id: ItemIdentity.shortID(sourceID: sourceID, relativePath: relativePath),
                sourceID: sourceID,
                relativePath: relativePath,
                fileURL: url,
                type: type,
                platform: platform,
                displayName: displayName.flatMap { $0.isEmpty ? nil : $0 } ?? baseName,
                detectionReason: reason,
                tokens: tokens,
                scriptSettings: scriptSettings,
                customAttributeType: customAttributeType,
                rootFolderNames: rootFolderNames
            ))
        }

        switch ext {
        case "json":
            guard let data = fileData() else {
                return .skip(reason: "Couldn’t read the file.")
            }
            switch JSONInference.classify(data: data) {
            case .item(let detection):
                let text = String(data: data, encoding: .utf8) ?? ""
                return makeItem(
                    type: detection.type,
                    platform: detection.platform,
                    displayName: detection.displayName,
                    reason: detection.reason,
                    tokens: TokenScanner.tokens(in: text, keepsIntuneTokens: detection.type.keepsIntuneTokens)
                )
            case .skip(let reason):
                return .skip(reason: reason)
            }

        case "mobileconfig":
            guard let data = fileData() else {
                return .skip(reason: "Couldn’t read the file.")
            }
            switch MobileConfigInference.classify(data: data) {
            case .item(let detection):
                // A profile cannot state its platform: the per-item override
                // wins, then the export layout's top-level platform folder,
                // then the macOS default.
                let platform = platformOverride
                    ?? (pathIsInIOSExportFolder(relativePath, rootFolderNames: rootFolderNames) ? .iOSiPadOS : .macOS)
                return makeItem(
                    type: .customConfiguration,
                    platform: platform,
                    displayName: detection.displayName,
                    reason: detection.reason,
                    tokens: TokenScanner.tokens(in: detection.scannableText ?? "",
                                                keepsIntuneTokens: ItemType.customConfiguration.keepsIntuneTokens)
                )
            case .skip(let reason):
                return .skip(reason: reason)
            }

        case "sh", "zsh":
            guard let data = fileData() else {
                return .skip(reason: "Couldn’t read the file.")
            }
            // Deployed as UTF-8 only (PayloadBuilder), so skipped here rather
            // than failing the Plan later.
            guard let text = String(data: data, encoding: .utf8) else {
                return .skip(reason: "Not UTF-8 text. Save the script as UTF-8 to deploy it.")
            }
            let directive = ScriptDirective.parse(scriptText: text)
            // a script or a custom attribute: Intune fills in no tokens there
            let tokens = TokenScanner.tokens(in: text, keepsIntuneTokens: false)
            // A misspelled key in the header is shown with the detection.
            let ignored = directive.unknownKeys.isEmpty ? ""
                : ". Ignored in the # intune: line: \(directive.unknownKeys.joined(separator: ", "))"

            // Decide script vs custom attribute:
            // 1. header directive, 2. folder name, 3. default shell script.
            if directive.declaredType == .customAttribute {
                return makeItem(
                    type: .customAttribute,
                    displayName: baseName,
                    reason: "Header directive: # intune: type=customAttribute" + ignored,
                    tokens: tokens,
                    // runAsAccount=user is kept: the attribute runs as the user.
                    scriptSettings: directive.scriptSettings,
                    customAttributeType: directive.attributeType ?? .string
                )
            }
            if directive.declaredType == nil, pathSuggestsCustomAttribute(relativePath, rootFolderNames: rootFolderNames) {
                return makeItem(
                    type: .customAttribute,
                    displayName: baseName,
                    reason: "Folder name indicates a custom attribute" + ignored,
                    tokens: tokens,
                    // runAsAccount=user is kept: the attribute runs as the user.
                    scriptSettings: directive.scriptSettings,
                    customAttributeType: directive.attributeType ?? .string
                )
            }
            return makeItem(
                type: .shellScript,
                displayName: baseName,
                reason: (directive.declaredType == .shellScript
                    ? "Header directive: # intune: type=shellScript"
                    : "Shell script by default (no directive, no custom-attribute folder)") + ignored,
                tokens: tokens,
                scriptSettings: directive.scriptSettings
            )

        case "pkg", "dmg":
            return makeItem(
                type: .app,
                displayName: baseName,
                reason: "macOS app package (.\(ext)) — bundle details are read at plan time"
            )

        case "ipa":
            return makeItem(
                type: .app,
                platform: .iOSiPadOS,
                displayName: baseName,
                reason: "iOS app package (.ipa) — bundle details are read at plan time"
            )

        case "xml":
            return .skip(reason: "XML manifests from other tools are ignored")

        default:
            return .skip(reason: ext.isEmpty ? "Unsupported file (no extension)" : "Unsupported file type (.\(ext))")
        }
    }

    /// True when the path contains the tenant export layout's iOS folder, so
    /// exports keep their platform even when a subtree is added as the
    /// source: that folder itself, or one of its type folders (the source
    /// root and its parent are in `rootFolderNames`). This is the only
    /// path-based platform rule: no baseline repository uses this exact
    /// folder name, so existing sources are unaffected.
    static func pathIsInIOSExportFolder(_ relativePath: String, rootFolderNames: [String] = []) -> Bool {
        let folderName = ItemPlatform.iOSiPadOS.exportFolderName.lowercased()
        let folders = rootFolderNames.suffix(2) + relativePath.split(separator: "/").dropLast().map(String.init)
        return folders.contains { $0.lowercased() == folderName }
    }

    /// True if any folder in the relative path, or the source root's own
    /// folder, looks like a custom-attribute folder, e.g. "CustomAttributes",
    /// "Custom Attributes", "custom-attribute".
    private static func pathSuggestsCustomAttribute(_ relativePath: String, rootFolderNames: [String] = []) -> Bool {
        let folders = rootFolderNames.suffix(1) + relativePath.split(separator: "/").dropLast().map(String.init)
        return folders.contains { component in
            let normalized = component.lowercased()
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
            return normalized.contains("customattribute")
        }
    }
}
