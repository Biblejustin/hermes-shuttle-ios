import Foundation
import UIKit
import UserNotifications

/// Remote notifications through the push relay (relay/pushrelay.py).
///
/// The app registers with APNs, then hands its device token to the relay with this profile's
/// relay key. The Hermes plugin on the Mac (relay/hermes-plugin/push-relay) tells the relay when an
/// app chat gets an answer, needs approval, or fails; the relay sends the notification. When the
/// Mac comes back after sleeping, the relay sends a silent push that wakes the app to send its
/// outbox.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set in HermesApp.init, before any notification can arrive (a tap can cold-launch the app).
    static var chat: ChatModel?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        NotificationActions.register()
        Push.registerIfAllowed()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Push.deviceToken = token.map { String(format: "%02x", $0) }.joined()
        Task { await Push.registerWithRelay() }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Push.status = "iOS refused push registration: \(error.localizedDescription)"
    }

    /// Silent push: the Mac's Hermes is reachable again.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any])
        async -> UIBackgroundFetchResult {
        guard userInfo["kind"] as? String == "mac-online" else { return .noData }
        if application.applicationState == .active, let chat = Self.chat {
            await chat.flush()
        } else {
            await BackgroundOutbox.run()
        }
        return .newData
    }

    /// A notification while the app is open: skip it for the chat on screen, which shows the
    /// answer itself; show it for any other chat.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        if info["kind"] as? String == "update" {
            Task { await UpdatesStore.shared.load() }
            return [.banner, .list, .sound]
        }
        if let session = info["session_id"] as? String, session == Self.chat?.sessionID,
           info["kind"] as? String != "approval" {
            return []
        }
        return [.banner, .list, .sound]
    }

    /// A button (Allow, Deny, Answer, Reply) is handled where it was pressed. A tap opens that
    /// chat (bringing back its approval or question if one is waiting), or the update.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if await NotificationActions.handle(response) { return }
        let info = response.notification.request.content.userInfo
        if info["kind"] as? String == "update" {
            // A scheduled job's output: open it in the Updates tab.
            UpdatesStore.shared.open(info["item_id"] as? String ?? "")
            return
        }
        guard let session = info["session_id"] as? String, !session.isEmpty, let chat = Self.chat else { return }
        await chat.openFromNotification(session)
    }
}

@MainActor
enum Push {
    static var deviceToken: String?
    /// Last outcome, shown in Settings.
    static var status = "Not set up"

    static let relayURLKey = "pushRelayURL"
    static let relayKeyAccount = "push-relay-key"

    static var relayURL: String {
        get { UserDefaults.standard.string(forKey: relayURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: relayURLKey) }
    }
    static var relayKey: String {
        get {
            let key = Keychain.get(account: relayKeyAccount) ?? ""
            #if DEBUG
            // Simulator testing against a local relay: SIMCTL_CHILD_HERMES_TEST_RELAY_KEY, with a
            // "-pushRelayURL <url>" launch argument. It wins over the Keychain, where an earlier
            // test may have left a key the local relay doesn't know.
            if let test = ProcessInfo.processInfo.environment["HERMES_TEST_RELAY_KEY"] { return test }
            #endif
            return key
        }
        set { Keychain.set(newValue, account: relayKeyAccount) }
    }
    static var configured: Bool { !relayURL.isEmpty && !relayKey.isEmpty }
    /// True once the relay has this phone's token, so local "answered" notifications would only
    /// duplicate the pushed ones.
    static var registered: Bool { UserDefaults.standard.bool(forKey: "pushRegistered") }

    /// Asks for notification permission (once; iOS remembers the answer), then registers.
    static func requestPermissionAndRegister() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            Task { @MainActor in UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    static func registerIfAllowed() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            Task { @MainActor in UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    /// Sandbox for builds signed with a development profile (every Xcode install), production
    /// for TestFlight and the App Store.
    static var apnsEnvironment: String {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return "production" }
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: "<key>aps-environment</key>") else { return "sandbox" }
        return text[range.upperBound...].prefix(80).contains("production") ? "production" : "sandbox"
    }

    static func request(_ path: String, body: [String: String]?) throws -> URLRequest {
        guard let base = URL(string: relayURL.trimmingCharacters(in: .whitespaces)), base.scheme != nil else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: base.appending(path: path), timeoutInterval: 20)
        req.httpMethod = body == nil ? "GET" : "POST"
        req.setValue("Bearer \(relayKey)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return req
    }

    static func registerWithRelay() async {
        guard configured else { status = "No relay set. Scan a new setup code from the Mac."; return }
        guard let token = deviceToken else { status = "Waiting for iOS to give a push token."; return }
        do {
            let req = try request("register", body: ["token": token, "environment": apnsEnvironment,
                                                     "device": UIDevice.current.name])
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                UserDefaults.standard.set(false, forKey: "pushRegistered")
                status = code == 401 ? "The relay didn't accept the relay key." : "The relay answered \(code)."
                return
            }
            let reply = try? JSONDecoder().decode(JSONValue.self, from: data)
            UserDefaults.standard.set(true, forKey: "pushRegistered")
            let profile = reply?["profile"]?.string ?? "?"
            status = reply?["apns"]?.bool == true
                ? "On (profile \(profile))."
                : "Registered (profile \(profile)), but the relay has no APNs key yet."
        } catch {
            status = "Couldn't reach the relay: \(error.localizedDescription)"
        }
    }

    /// This profile's scheduled-job output, newest first (relay GET /feed).
    static func feed() async throws -> [JSONValue] {
        let (data, response) = try await URLSession.shared.data(for: request("feed", body: nil))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw URLError(code == 401 ? .userAuthenticationRequired : .badServerResponse)
        }
        return (try JSONDecoder().decode(JSONValue.self, from: data))["items"]?.array ?? []
    }

    static func sendTest() async -> String {
        do {
            let (data, response) = try await URLSession.shared.data(for: request("test", body: [:]))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return "The relay refused the test." }
            let reply = try? JSONDecoder().decode(JSONValue.self, from: data)
            let sent = reply?["sent"]?.int ?? 0
            return sent > 0 ? "Sent to \(sent) device\(sent == 1 ? "" : "s"). Lock the phone to see it."
                            : "The relay has no device for this profile yet."
        } catch {
            return "Couldn't reach the relay: \(error.localizedDescription)"
        }
    }
}
