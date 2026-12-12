import Foundation
import Security

/// What the app and its share extension both reach: the App Group's defaults and folder, and
/// the Keychain items kept in the group's access group. The app stays the owner of its settings:
/// it keeps its own copies where they always were and mirrors them here for the extension.
enum AppGroup {
    static let id = "group.com.biblejustin.hermes"

    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }

    static var folder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }
}

/// Server URL and API key as the share extension reads them (mirrored by SettingsStore).
enum SharedSettings {
    // Not "hermesBaseURL": a launch argument of that name would shadow this copy inside the app
    // (the argument domain covers every suite), so the app would never refresh it.
    static let baseURLKey = "sharedHermesBaseURL"
    static let apiKeyAccount = "shared-hermes-api-key"

    static var baseURL: String? { AppGroup.defaults.string(forKey: baseURLKey) }
    static var apiKey: String? { Keychain.get(account: apiKeyAccount, group: AppGroup.id) }

    static func client() throws -> HermesClient {
        guard let baseURL, !baseURL.isEmpty, let apiKey, !apiKey.isEmpty else {
            throw HermesError.notMirrored
        }
        return try HermesClient(baseURL: baseURL, apiKey: apiKey)
    }
}

enum Keychain {
    private static let service = "Hermes"

    /// `group` nil reads from any access group this target has; set, only from that one.
    static func get(account: String, group: String? = nil) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Without `group` the item goes where it always went (this target's own access group).
    static func set(_ value: String, account: String, group: String? = nil) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// A message that could not reach the Mac (asleep, off the tailnet, Hermes down).
/// Kept on disk and sent, in order, once the Mac answers again. The idempotency key stays
/// the same across retries, so Hermes replays rather than runs twice a message whose first
/// attempt did get through.
struct PendingMessage: Codable, Identifiable, Equatable {
    let id: UUID                     // the chat row's id
    let sessionID: String
    let text: String
    let previews: [AttachmentPreview]
    let input: JSONValue
    let idempotencyKey: String
    let created: Date
}

/// A run this phone started. Kept so a notification's buttons can find the request waiting in
/// that chat, and (while in `awaiting`) so the app checks how a run nobody watched ended.
struct AwaitingRun: Codable, Equatable {
    let runID: String
    let sessionID: String
    let started: Date
}

/// What the share extension hands the app: runs it started and messages it could not send.
/// A file in the App Group folder, separate from the app's outbox so neither process
/// overwrites the other's writes. The app empties it whenever it runs.
enum ShareInbox {
    struct Contents: Codable {
        var pending: [PendingMessage] = []
        var runs: [AwaitingRun] = []
    }

    private static var url: URL? { AppGroup.folder?.appending(path: "share-inbox.json") }

    /// False when there is no App Group folder to write to (a build without the entitlement).
    @discardableResult
    static func add(pending: PendingMessage? = nil, run: AwaitingRun? = nil) -> Bool {
        guard url != nil else { return false }
        update { contents in
            if let pending { contents.pending.append(pending) }
            if let run { contents.runs.append(run) }
        }
        return true
    }

    /// Everything waiting, and an empty inbox behind it.
    static func take() -> Contents {
        var taken = Contents()
        update { contents in
            taken = contents
            contents = Contents()
        }
        return taken
    }

    private static func update(_ change: (inout Contents) -> Void) {
        guard let url else { return }
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinatorError) { url in
            var contents = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Contents.self, from: $0) }
                ?? Contents()
            change(&contents)
            if contents.pending.isEmpty && contents.runs.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else if let data = try? JSONEncoder().encode(contents) {
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }
}
