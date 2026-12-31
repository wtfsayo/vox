import CryptoKit
import Foundation
import Security

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("Cloud signing: \(message)\n".utf8))
  exit(1)
}

// Use Security's macOS provisioning-profile signing policy, not generic CMS trust.
func verifiedPayload(_ profile: Data) -> Data {
  guard let policy = SecPolicyCreateWithProperties("1.2.840.113635.100.1.40" as CFString, nil)
  else {
    fail("macOS provisioning profile policy unavailable")
  }
  var decoder: CMSDecoder?
  var status = CMSSignerStatus.unsigned
  var payload: CFData?
  guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder,
    profile.withUnsafeBytes({ CMSDecoderUpdateMessage(decoder, $0.baseAddress!, $0.count) })
      == errSecSuccess,
    CMSDecoderFinalizeMessage(decoder) == errSecSuccess,
    CMSDecoderCopySignerStatus(decoder, 0, policy, true, &status, nil, nil) == errSecSuccess,
    status == .valid,
    CMSDecoderCopyContent(decoder, &payload) == errSecSuccess, let payload
  else { fail("invalid macOS provisioning profile signature") }
  return payload as Data
}

let args = CommandLine.arguments
guard args.count == 5, let profile = try? Data(contentsOf: URL(fileURLWithPath: args[1])),
  !profile.isEmpty
else { fail("cannot read provisioning profile") }
let identity = args[2].uppercased()
let environment = args[3]
let bundle = "org.wtfsayo.Vox"
let container = "iCloud.\(bundle)"
guard let plist = try? Data(contentsOf: URL(fileURLWithPath: "Info.plist")),
  let metadata = try? PropertyListSerialization.propertyList(from: plist, format: nil)
    as? [String: Any],
  metadata["CFBundleIdentifier"] as? String == bundle
else {
  fail("unexpected Vox bundle identifier")
}
let payload = verifiedPayload(profile)
guard
  let info = try? PropertyListSerialization.propertyList(from: payload, format: nil)
    as? [String: Any],
  let platforms = info["Platform"] as? [String], platforms.contains("OSX"),
  let expiry = info["ExpirationDate"] as? Date, expiry > Date(),
  let grants = info["Entitlements"] as? [String: Any]
else { fail("expected an unexpired macOS provisioning profile") }

guard let certificates = info["DeveloperCertificates"] as? [Data],
  certificates.contains(where: { certificate in
    // codesign identifies a certificate by its SHA-1 fingerprint.
    Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined() == identity
  })
else { fail("signing certificate is not in the provisioning profile") }

let teamKey = "com.apple.developer.team-identifier"
let appKey = "com.apple.application-identifier"
let serviceKey = "com.apple.developer.icloud-services"
let containerKey = "com.apple.developer.icloud-container-identifiers"
let environmentKey = "com.apple.developer.icloud-container-environment"
let pushKey = "com.apple.developer.aps-environment"
guard let team = grants[teamKey] as? String, info["TeamIdentifier"] as? [String] == [team],
  let app = grants[appKey] as? String,
  let prefixes = info["ApplicationIdentifierPrefix"] as? [String],
  prefixes.contains(where: { app == "\($0).\(bundle)" })
else { fail("profile must explicitly authorize the Vox app and team") }

guard let services = grants[serviceKey] as? [String],
  services.contains("CloudKit") || services.contains("*"),
  let containers = grants[containerKey] as? [String], containers.contains(container)
else { fail("profile must authorize CloudKit for \(container)") }
let environments = grants[environmentKey]
guard
  (environments as? [String])?.contains(environment) == true
    || environments as? String == environment,
  grants[pushKey] as? String == environment.lowercased()
else { fail("profile must authorize \(environment) iCloud and push notifications") }

let entitlements: [String: Any] = [
  teamKey: team, appKey: app, serviceKey: ["CloudKit"], containerKey: [container],
  environmentKey: environment, pushKey: environment.lowercased(),
  "com.apple.security.device.audio-input": true,
]
do {
  let data = try PropertyListSerialization.data(
    fromPropertyList: entitlements, format: .xml, options: 0)
  try data.write(to: URL(fileURLWithPath: args[4]))
} catch {
  fail("cannot write signing entitlements")
}
