#!/usr/bin/env swift
// Shows a QR code that sets up the Hermes app (iPhone or Android) for one Hermes profile.
//
//     swift tools/connect_qr.swift home                 # profile "home" at /p/home
//     swift tools/connect_qr.swift default              # the default profile
//     swift tools/connect_qr.swift home --server https://other-mac.example.ts.net:8642
//     swift tools/connect_qr.swift home --check         # self-test: decode, compare, show nothing
//
// The server defaults to this Mac's Tailscale name (`tailscale status --json`, Self.DNSName) on
// port 8642, where `tailscale serve --https=8642` publishes the API; HERMES_SERVER or --server
// overrides it. Scan it with the iPhone's Camera (or Settings, Scan in the Android app) and
// confirm in the app. The code
// holds the profile's API key (and its push relay key, from <profile home>/push_relay.json): it is opened in Preview and the image file is deleted
// a few seconds later, so close the Preview window once the phone has it. Never print
// or post the code. The key is read from the profile's .env and never shown here.
import AppKit
import CoreImage

/// This Mac's MagicDNS name from the Tailscale CLI, or nil.
func tailscaleName() -> String? {
    let candidates = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                      "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    guard let cli = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
    let run = Process(); let pipe = Pipe()
    run.executableURL = URL(fileURLWithPath: cli)
    run.arguments = ["status", "--json"]
    run.standardOutput = pipe; run.standardError = FileHandle.nullDevice
    guard (try? run.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    run.waitUntilExit()
    guard run.terminationStatus == 0,
          let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let me = status["Self"] as? [String: Any],
          let dns = me["DNSName"] as? String, !dns.isEmpty else { return nil }
    return dns.hasSuffix(".") ? String(dns.dropLast()) : dns
}

var args = Array(CommandLine.arguments.dropFirst())
var server = ProcessInfo.processInfo.environment["HERMES_SERVER"] ?? ""
let checkOnly = args.contains("--check")   // decode the code and compare; shows nothing
args.removeAll { $0 == "--check" }
if let i = args.firstIndex(of: "--server"), i + 1 < args.count {
    server = args[i + 1]; args.removeSubrange(i...(i + 1))
}
guard args.count == 1, let profile = args.first, profile.range(of: "^[a-z0-9_-]+$", options: .regularExpression) != nil else {
    FileHandle.standardError.write("usage: swift tools/connect_qr.swift <profile> [--server URL]\n".data(using: .utf8)!)
    exit(2)
}
if server.isEmpty {
    guard let name = tailscaleName() else {
        FileHandle.standardError.write("could not read this Mac's Tailscale name; pass --server https://<mac>.<tailnet>.ts.net:8642\n".data(using: .utf8)!)
        exit(1)
    }
    server = "https://\(name):8642"
}

let home = FileManager.default.homeDirectoryForCurrentUser
let envURL = profile == "default"
    ? home.appendingPathComponent(".hermes/.env")
    : home.appendingPathComponent(".hermes/profiles/\(profile)/.env")
guard let env = try? String(contentsOf: envURL, encoding: .utf8) else {
    FileHandle.standardError.write("no .env for profile \(profile) at \(envURL.path)\n".data(using: .utf8)!); exit(1)
}
let key = env.split(separator: "\n").compactMap { line -> String? in
    let t = line.trimmingCharacters(in: .whitespaces)
    guard t.hasPrefix("API_SERVER_KEY=") else { return nil }
    return String(t.dropFirst("API_SERVER_KEY=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
}.last ?? ""
guard !key.isEmpty else {
    FileHandle.standardError.write("profile \(profile) has no API_SERVER_KEY\n".data(using: .utf8)!); exit(1)
}

let base = server.hasSuffix("/") ? String(server.dropLast()) : server
let serverURL = profile == "default" ? base : "\(base)/p/\(profile)"
var link = URLComponents()
link.scheme = "hermesios"; link.host = "connect"
link.queryItems = [URLQueryItem(name: "url", value: serverURL), URLQueryItem(name: "key", value: key)]

// Push notifications: the profile's relay settings (written for the Hermes push-relay plugin), if
// any. The phone gets the same relay key, so the relay knows which profile it belongs to.
let relayFile = (profile == "default" ? home.appendingPathComponent(".hermes")
                                      : home.appendingPathComponent(".hermes/profiles/\(profile)"))
    .appendingPathComponent("push_relay.json")
var relayNote = "no push relay"
if let data = try? Data(contentsOf: relayFile),
   let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let relayURL = cfg["url"] as? String, relayURL.hasPrefix("https://"),
   let relayKey = cfg["key"] as? String, !relayKey.isEmpty {
    link.queryItems! += [URLQueryItem(name: "relay", value: relayURL), URLQueryItem(name: "relaykey", value: relayKey)]
    relayNote = "push relay \(relayURL)"
}
// URLComponents leaves ":" "/" "+" etc. in query values; encode them fully.
var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
link.percentEncodedQuery = link.queryItems!.map {
    "\($0.name)=\($0.value!.addingPercentEncoding(withAllowedCharacters: allowed)!)"
}.joined(separator: "&")
guard let linkString = link.string else { exit(1) }

let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(Data(linkString.utf8), forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
guard let qr = filter.outputImage else { exit(1) }
let scale = 760 / qr.extent.width
let big = qr.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
let rep = NSCIImageRep(ciImage: big)

let size = NSSize(width: 900, height: 1010)
let image = NSImage(size: size)
image.lockFocus()
NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
let interp = NSGraphicsContext.current!.imageInterpolation
NSGraphicsContext.current!.imageInterpolation = .none
rep.draw(in: NSRect(x: 70, y: 180, width: 760, height: 760))
NSGraphicsContext.current!.imageInterpolation = interp
let style = NSMutableParagraphStyle(); style.alignment = .center
let title: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 40), .foregroundColor: NSColor.black, .paragraphStyle: style]
let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.darkGray, .paragraphStyle: style]
("Hermes: \(profile)" as NSString).draw(in: NSRect(x: 0, y: 95, width: 900, height: 60), withAttributes: title)
("Scan with the iPhone Camera, or in the Android app. Contains a key: don't share." as NSString)
    .draw(in: NSRect(x: 40, y: 20, width: 820, height: 70), withAttributes: small)
image.unlockFocus()

guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { exit(1) }

if checkOnly {
    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])!
    let decoded = (detector.features(in: CIImage(data: png)!) as? [CIQRCodeFeature])?.first?.messageString
    let ok = decoded == linkString
    print("profile \(profile): server \(serverURL), \(relayNote), link \(linkString.count) chars, QR decodes to it: \(ok ? "yes" : "NO")")
    exit(ok ? 0 : 1)
}
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-qr-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let file = dir.appendingPathComponent("Hermes \(profile) setup.png")
try png.write(to: file, options: .atomic)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

let open = Process()
open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
open.arguments = ["-a", "Preview", file.path]
try open.run(); open.waitUntilExit()
Thread.sleep(forTimeInterval: 5)
try? FileManager.default.removeItem(at: dir)
print("Showing the setup code for \(profile) (\(serverURL), \(relayNote)) in Preview. The image file is already deleted; close the window when the phone is connected.")
