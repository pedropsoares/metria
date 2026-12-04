import Foundation
import Security

/// Reads credentials that other apps store in the macOS Keychain on the user's behalf.
///
/// Claude Code creates its OAuth credential as a Keychain generic password owned by Claude
/// Code, not by Metria. macOS therefore shows an authorization prompt the first time Metria
/// reads it — and because Metria's release builds are unsigned (`CODE_SIGNING_ALLOWED: NO`),
/// macOS treats every rebuild as a different app and re-prompts each time. To avoid that, the
/// first authorized read is cached to a file Metria owns; later launches read that file and
/// only go back to the original source when the cached tokens stop working.
///
/// Sources, in order: Metria's own cache, the Keychain item `Claude Code-credentials` (or a
/// `Claude Code-credentials-<suffix>` variant, which Claude Code uses for a custom
/// `CLAUDE_CONFIG_DIR`), then the plaintext `.credentials.json` Claude Code writes when the
/// Keychain is unavailable.
enum KeychainReader {
    private static let claudeKeychainService = "Claude Code-credentials"
    private static let claudeCredentialsLock = NSLock()
    private static var cachedClaudeCredentials: ClaudeCredentials?
    /// Set only when the user explicitly denies the Keychain prompt, so Metria does not keep
    /// re-prompting on every refresh. Any other failure (missing item, locked Keychain) is
    /// retried on the next refresh. Cleared by relaunching Metria.
    private static var claudeKeychainAccessDenied = false

    static var hasClaudeCredentials: Bool {
        claudeCredentialsLock.lock()
        let hasCachedCredentials = cachedClaudeCredentials != nil
        let isKeychainDenied = claudeKeychainAccessDenied
        claudeCredentialsLock.unlock()
        // Never probe the Keychain here: this runs while UsageStore is being initialized, and
        // the first actual provider fetch performs the single protected read instead.
        if hasCachedCredentials || !isKeychainDenied { return true }
        return claudeCredentialFileURLs.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Returns the Claude Code credential.
    ///
    /// - Parameter reloadFromSource: discard Metria's cached copy and read Claude Code's own
    ///   storage again. Use it when the cached tokens expired or were rejected, typically because
    ///   Claude Code refreshed its session. This may show the Keychain prompt.
    static func readClaudeCredentials(reloadFromSource: Bool = false) throws -> ClaudeCredentials {
        claudeCredentialsLock.lock()
        defer { claudeCredentialsLock.unlock() }

        // A reload keeps the current cache until a newer credential is found, so a failed
        // reload never leaves Metria with nothing to fall back on.
        if !reloadFromSource {
            if let cachedClaudeCredentials { return cachedClaudeCredentials }
            // The disk cache (written after the first authorized Keychain read) is the normal
            // path — it never prompts.
            if let cachedDocument = ClaudeCredentialCache.load(),
               let credentials = makeCredentials(from: cachedDocument) {
                cachedClaudeCredentials = credentials
                return credentials
            }
        }

        var failure = ProviderError.credentialsNotFound
        if claudeKeychainAccessDenied {
            failure = .credentialAccessDenied
        } else {
            switch readClaudeKeychainDocument() {
            case .success(let document):
                if let credentials = makeCredentials(from: document) {
                    remember(credentials)
                    return credentials
                }
                logUnusableDocument(source: "Keychain", document: document)
                failure = .invalidCredentials
            case .failure(let error):
                if case .credentialAccessDenied = error { claudeKeychainAccessDenied = true }
                failure = error
            }
        }

        for url in claudeCredentialFileURLs where FileManager.default.fileExists(atPath: url.path) {
            let data = try? Data(contentsOf: url)
            if let data, let document = credentialDocument(from: data),
               let credentials = makeCredentials(from: document) {
                remember(credentials)
                return credentials
            }
            logUnreadableCredential(source: url.path, data: data)
            if case .credentialsNotFound = failure { failure = .invalidCredentials }
        }

        FileHandle.standardError.write("[KeychainReader] Claude credential read failed: \(failure.localizedDescription)\n".data(using: .utf8)!)
        throw failure
    }

    /// Records tokens Metria obtained by refreshing the OAuth session itself, so the next fetch
    /// and the next launch use them instead of the now-rotated originals. Only Metria's own
    /// cache is updated; Claude Code's Keychain item and files are never written.
    static func storeRefreshedClaudeCredentials(
        from previous: ClaudeCredentials,
        accessToken: String,
        refreshToken: String?,
        expiresIn: TimeInterval?
    ) -> ClaudeCredentials {
        var document = previous.document
        var oauth = document["claudeAiOauth"] as? [String: Any] ?? [:]
        oauth["accessToken"] = accessToken
        if let refreshToken, !refreshToken.isEmpty {
            oauth["refreshToken"] = refreshToken
        }
        if let expiresIn {
            oauth["expiresAt"] = Int64((Date().timeIntervalSince1970 + expiresIn) * 1000)
        }
        document["claudeAiOauth"] = oauth
        let credentials = makeCredentials(from: document) ?? previous

        claudeCredentialsLock.lock()
        defer { claudeCredentialsLock.unlock() }
        remember(credentials)
        return credentials
    }

    /// Caller must hold `claudeCredentialsLock`.
    private static func remember(_ credentials: ClaudeCredentials) {
        cachedClaudeCredentials = credentials
        ClaudeCredentialCache.save(credentials.document)
    }

    private static func readClaudeKeychainDocument() -> Result<[String: Any], ProviderError> {
        var status = readClaudeKeychainItem(service: claudeKeychainService)
        if case .failure(.credentialsNotFound) = status {
            for service in suffixedClaudeKeychainServices() {
                status = readClaudeKeychainItem(service: service)
                if case .failure(.credentialsNotFound) = status { continue }
                break
            }
        }
        return status
    }

    private static func readClaudeKeychainItem(service: String) -> Result<[String: Any], ProviderError> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let document = credentialDocument(from: data) else {
                logUnreadableCredential(source: "Keychain item \"\(service)\"", data: result as? Data)
                return .failure(.invalidCredentials)
            }
            return .success(document)
        case errSecItemNotFound:
            return .failure(.credentialsNotFound)
        case errSecUserCanceled, errSecAuthFailed:
            return .failure(.credentialAccessDenied)
        default:
            FileHandle.standardError.write("[KeychainReader] SecItemCopyMatching(\(service)) returned OSStatus \(status)\n".data(using: .utf8)!)
            return .failure(.keychain(status))
        }
    }

    /// Lists `Claude Code-credentials-<suffix>` items, most recently modified first. Reading
    /// attributes only never triggers the Keychain authorization prompt.
    private static func suffixedClaudeKeychainServices() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        let prefix = claudeKeychainService + "-"
        var seen = Set<String>()
        return items
            .compactMap { item -> (service: String, modified: Date)? in
                guard let service = item[kSecAttrService as String] as? String,
                      service.hasPrefix(prefix) else { return nil }
                return (service, item[kSecAttrModificationDate as String] as? Date ?? .distantPast)
            }
            .sorted { $0.modified > $1.modified }
            .map(\.service)
            .filter { seen.insert($0).inserted }
    }

    /// The plaintext credential files Claude Code falls back to when it cannot use the Keychain.
    private static var claudeCredentialFileURLs: [URL] {
        var urls: [URL] = []
        if let configDirectory = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !configDirectory.isEmpty {
            let expanded = (configDirectory as NSString).expandingTildeInPath
            urls.append(URL(fileURLWithPath: expanded, isDirectory: true).appendingPathComponent(".credentials.json"))
        }
        urls.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent(".credentials.json"))
        return urls
    }

    /// Decodes a stored credential payload. Claude Code normally stores plain JSON, but some
    /// versions write the Keychain password as a hex string of the JSON bytes.
    private static func credentialDocument(from data: Data) -> [String: Any]? {
        if let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return document
        }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count.isMultiple(of: 2),
              text.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    }

    /// Logs why a payload could not be decoded, without ever writing its contents.
    private static func logUnreadableCredential(source: String, data: Data?) {
        let description: String
        if let data {
            if let document = credentialDocument(from: data) {
                logUnusableDocument(source: source, document: document)
                return
            }
            description = "\(data.count) bytes that are not a JSON object"
        } else {
            description = "no readable data"
        }
        FileHandle.standardError.write("[KeychainReader] \(source) contains \(description)\n".data(using: .utf8)!)
    }

    /// Logs the key layout of a credential document that has no usable Claude token. Only key
    /// names are written, never values.
    private static func logUnusableDocument(source: String, document: [String: Any]) {
        var layout = "top-level keys \(document.keys.sorted())"
        if let oauth = document["claudeAiOauth"] as? [String: Any] {
            layout += ", claudeAiOauth keys \(oauth.keys.sorted())"
        }
        FileHandle.standardError.write("[KeychainReader] \(source) has no usable Claude token: \(layout)\n".data(using: .utf8)!)
    }

    private static func makeCredentials(from document: [String: Any]) -> ClaudeCredentials? {
        guard let oauth = document["claudeAiOauth"] as? [String: Any],
              let accessToken = oauth["accessToken"] as? String, !accessToken.isEmpty else { return nil }
        // Long-lived tokens (e.g. from `claude setup-token`) have no refresh token.
        let refreshToken = (oauth["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Claude Code stores `expiresAt` as milliseconds since the Unix epoch.
        let expiresAt = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return ClaudeCredentials(
            document: document,
            accessToken: accessToken,
            refreshToken: refreshToken,
            scopes: oauth["scopes"] as? [String],
            expiresAt: expiresAt
        )
    }

    /// The single on-disk copy of Claude Code's credential, kept restricted to the current user.
    /// Deliberately JSON so the same loading logic used for the Keychain document can read it.
    private enum ClaudeCredentialCache {
        private static var fileURL: URL {
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Metria", isDirectory: true)
                .appendingPathComponent("claude-credentials.json")
        }

        static func load() -> [String: Any]? {
            guard let data = try? Data(contentsOf: fileURL),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return object
        }

        static func save(_ document: [String: Any]) {
            do {
                let directory = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: fileURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            } catch {
                // Best-effort. If the write fails the provider still works; it just re-reads the
                // Keychain (and re-prompts) next launch.
                FileHandle.standardError.write("[KeychainReader] cache save failed: \(error)\n".data(using: .utf8)!)
            }
        }

    }

    static func accountEmail(from credentials: ClaudeCredentials) -> String? {
        if let oauth = credentials.document["claudeAiOauth"] as? [String: Any],
           let email = oauth["email"] as? String,
           email.contains("@") {
            return email
        }
        return tokenEmail(credentials.accessToken)
    }

    /// Reads the plan name Claude Code caches locally next to the OAuth tokens: prefers
    /// `subscriptionType` (e.g. "max", "claude_pro_2025"), falling back to `rateLimitTier`
    /// (e.g. "default_claude_max_5x") when that's missing. Best-effort — both fields are
    /// undocumented and have been observed absent in some Claude Code versions.
    static func planLabel(from credentials: ClaudeCredentials) -> String? {
        guard let oauth = credentials.document["claudeAiOauth"] as? [String: Any] else { return nil }
        if let subscriptionType = oauth["subscriptionType"] as? String, !subscriptionType.isEmpty {
            return planDisplayName(subscriptionType)
        }
        if let rateLimitTier = oauth["rateLimitTier"] as? String, !rateLimitTier.isEmpty {
            return planDisplayName(rateLimitTier)
        }
        return nil
    }

    private static func planDisplayName(_ raw: String) -> String {
        let normalized = raw.lowercased()
        let multiplier = normalized.range(of: #"\d+x"#, options: .regularExpression).map { String(normalized[$0]) }
        if normalized.contains("max") { return ["Max", multiplier].compactMap { $0 }.joined(separator: " ") }
        if normalized.contains("enterprise") { return "Enterprise" }
        // Team plan seats come in two tiers ("Standard" and "Premium"); check the more
        // specific "premium" match first so it isn't swallowed by the generic "team" check.
        if normalized.contains("team") {
            if normalized.contains("premium") { return "Team Premium" }
            if normalized.contains("standard") { return "Team Standard" }
            return "Team"
        }
        if normalized.contains("pro") { return "Pro" }
        return raw.capitalized
    }

    static func tokenEmail(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2,
              let data = Data(base64Encoded: String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - parts[1].count % 4) % 4)),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return ["email", "preferred_username", "unique_name"].compactMap { claims[$0] as? String }.first { $0.contains("@") }
    }

    struct ClaudeCredentials {
        fileprivate let document: [String: Any]
        let accessToken: String
        let refreshToken: String?
        let scopes: [String]?
        let expiresAt: Date?

        var isAccessTokenExpired: Bool {
            guard let expiresAt else { return false }
            return expiresAt <= Date().addingTimeInterval(60)
        }
    }
}
