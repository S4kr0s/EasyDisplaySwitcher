// Publishing gate: verifies feed entry URL, sparkle:version, length, and EdDSA signature.
import CryptoKit
import Foundation

func fail(_ msg: String) -> Never { FileHandle.standardError.write(Data("verify-appcast: \(msg)\n".utf8)); exit(1) }

let args = CommandLine.arguments
guard args.count == 5 || args.count == 6 else { fail("usage: verify-appcast.swift <appcast.xml> <zip> <Info.plist> <version> [<download url prefix>]") }
let (feedURL, zipURL, plistURL, version, prefix) = (URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]), URL(fileURLWithPath: args[3]), args[4], args.count == 6 ? args[5] : nil)

guard let plist = NSDictionary(contentsOf: plistURL), let keyText = plist["SUPublicEDKey"] as? String,
      let keyData = Data(base64Encoded: keyText), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else { fail("no valid SUPublicEDKey in \(plistURL.path)") }
guard let zip = try? Data(contentsOf: zipURL) else { fail("can't read \(zipURL.path)") }
guard let doc = try? XMLDocument(contentsOf: feedURL) else { fail("can't parse \(feedURL.path)") }

let items = (try? doc.nodes(forXPath: "/rss/channel/item")) as? [XMLElement] ?? []
let item = items.first { el in
    let short = (try? el.nodes(forXPath: "*[local-name()='shortVersionString']"))?.first?.stringValue
    let encShort = (el.elements(forName: "enclosure").first?.attributes ?? []).first { $0.localName == "shortVersionString" }?.stringValue
    return short == version || encShort == version
}
guard let item, let enc = item.elements(forName: "enclosure").first else { fail("no feed item for \(version)") }
func attr(_ name: String) -> String? { (enc.attributes ?? []).first { $0.localName == name || $0.name == name }?.stringValue }

guard let url = attr("url"), url.hasSuffix("/" + zipURL.lastPathComponent) else { fail("enclosure url \(attr("url") ?? "none") doesn't end with \(zipURL.lastPathComponent)") }
if let prefix, url != prefix + zipURL.lastPathComponent { fail("enclosure url \(url) isn't \(prefix + zipURL.lastPathComponent)") }
guard let build = plist["CFBundleVersion"] as? String else { fail("no CFBundleVersion in \(plistURL.path)") }
let feedBuilds = ((try? item.nodes(forXPath: "*[local-name()='version']")) ?? []).map(\.stringValue) + (attr("version").map { [$0] } ?? [])
guard !feedBuilds.isEmpty else { fail("no sparkle:version (the app's build \(build))") }
for b in feedBuilds where b != build { fail("sparkle:version \(b ?? "none") isn't the app's build \(build)") }
guard attr("length") == String(zip.count) else { fail("enclosure length \(attr("length") ?? "none") != zip size \(zip.count)") }
guard let sigText = attr("edSignature"), let sig = Data(base64Encoded: sigText) else { fail("no sparkle:edSignature") }
guard publicKey.isValidSignature(sig, for: zip) else { fail("the signature doesn't verify with the app's SUPublicEDKey (public and private key don't match)") }
print("appcast OK: \(version) → \(url), \(zip.count) bytes, signature verified")
