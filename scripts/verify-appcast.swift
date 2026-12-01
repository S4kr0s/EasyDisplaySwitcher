// Publishing gate: checks that the feed entry for <version> points at <zip> (under <download url prefix> when
// given), has the app's build number as sparkle:version (Sparkle compares that one), has the zip's exact length,
// and that its EdDSA signature verifies with the SUPublicEDKey inside the packaged app. A mismatched key pair
// fails here.
// Usage: swift scripts/verify-appcast.swift <appcast.xml> <zip> <Info.plist> <version> [<download url prefix>]
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("verify-appcast: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 5 || args.count == 6 else {
    fail("usage: verify-appcast.swift <appcast.xml> <zip> <Info.plist> <version> [<download url prefix>]")
}
let (feedURL, zipURL, plistURL, version) = (URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]),
                                            URL(fileURLWithPath: args[3]), args[4])
let prefix = args.count == 6 ? args[5] : nil

guard let plist = NSDictionary(contentsOf: plistURL), let keyText = plist["SUPublicEDKey"] as? String,
      let keyData = Data(base64Encoded: keyText), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else { fail("no valid SUPublicEDKey in \(plistURL.path)") }

guard let zip = try? Data(contentsOf: zipURL) else { fail("can't read \(zipURL.path)") }
guard let document = try? XMLDocument(contentsOf: feedURL) else { fail("can't parse \(feedURL.path)") }

// Where Sparkle looks: items of the feed's channel.
let items = (try? document.nodes(forXPath: "/rss/channel/item")) as? [XMLElement] ?? []
let item = items.first { element in
    let short = (try? element.nodes(forXPath: "*[local-name()='shortVersionString']"))?.first?.stringValue
    let enclosureShort = (element.elements(forName: "enclosure").first?.attributes ?? [])
        .first { $0.localName == "shortVersionString" }?.stringValue
    return short == version || enclosureShort == version
}
guard let item, let enclosure = item.elements(forName: "enclosure").first else { fail("no feed item for \(version)") }
func attribute(_ name: String) -> String? {
    (enclosure.attributes ?? []).first { $0.localName == name || $0.name == name }?.stringValue
}
guard let url = attribute("url"), url.hasSuffix("/" + zipURL.lastPathComponent) else {
    fail("enclosure url \(attribute("url") ?? "none") doesn't end with \(zipURL.lastPathComponent)")
}
if let prefix, url != prefix + zipURL.lastPathComponent {
    fail("enclosure url \(url) isn't \(prefix + zipURL.lastPathComponent)")
}
// Sparkle decides "newer" by sparkle:version: it must be the build number of the app in the zip.
guard let build = plist["CFBundleVersion"] as? String else { fail("no CFBundleVersion in \(plistURL.path)") }
// Sparkle reads the enclosure attribute before the item element, so every one present must match.
let feedBuilds = ((try? item.nodes(forXPath: "*[local-name()='version']")) ?? []).map { $0.stringValue }
    + (attribute("version").map { [$0] } ?? [])
guard !feedBuilds.isEmpty else { fail("no sparkle:version (the app's build \(build))") }
for feedBuild in feedBuilds where feedBuild != build {
    fail("sparkle:version \(feedBuild ?? "none") isn't the app's build \(build)")
}
guard attribute("length") == String(zip.count) else {
    fail("enclosure length \(attribute("length") ?? "none") != zip size \(zip.count)")
}
guard let signatureText = attribute("edSignature"), let signature = Data(base64Encoded: signatureText) else {
    fail("no sparkle:edSignature")
}
guard publicKey.isValidSignature(signature, for: zip) else {
    fail("the signature doesn't verify with the app's SUPublicEDKey (public and private key don't match)")
}
print("appcast OK: \(version) → \(url), \(zip.count) bytes, signature verified")
