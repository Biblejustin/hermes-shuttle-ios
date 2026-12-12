import Foundation
import Observation

/// Server URL in UserDefaults, API key in the Keychain. Both are mirrored into the App Group
/// (SharedSettings) so the share extension can send; these copies here stay the app's own.
@MainActor @Observable
final class SettingsStore {
    static let defaultURL = "http://127.0.0.1:8642"

    var baseURL: String {
        didSet {
            UserDefaults.standard.set(baseURL, forKey: "hermesBaseURL")
            AppGroup.defaults.set(baseURL, forKey: SharedSettings.baseURLKey)
        }
    }
    var apiKey: String {
        didSet {
            Keychain.set(apiKey, account: "hermes-api-key")
            Keychain.set(apiKey, account: SharedSettings.apiKeyAccount, group: AppGroup.id)
        }
    }

    init() {
        // A "-hermesBaseURL <url>" launch argument lands in UserDefaults too.
        baseURL = UserDefaults.standard.string(forKey: "hermesBaseURL") ?? Self.defaultURL
        var key = Keychain.get(account: "hermes-api-key") ?? ""
        #if DEBUG
        // Simulator testing against a mock server: SIMCTL_CHILD_HERMES_TEST_API_KEY.
        if key.isEmpty, let testKey = ProcessInfo.processInfo.environment["HERMES_TEST_API_KEY"] {
            key = testKey
        }
        #endif
        apiKey = key
        mirror()
    }

    /// Installs from before the share extension have no shared copies yet; this writes them
    /// (didSet doesn't run for assignments made in init).
    private func mirror() {
        if SharedSettings.baseURL != baseURL {
            AppGroup.defaults.set(baseURL, forKey: SharedSettings.baseURLKey)
        }
        if (SharedSettings.apiKey ?? "") != apiKey {
            Keychain.set(apiKey, account: SharedSettings.apiKeyAccount, group: AppGroup.id)
        }
    }

    func client() throws -> HermesClient {
        try HermesClient(baseURL: baseURL, apiKey: apiKey)
    }
}
