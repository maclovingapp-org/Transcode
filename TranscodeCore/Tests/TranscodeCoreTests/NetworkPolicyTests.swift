import Foundation
import Testing

/// Sparkle must be the only network user (spec §7). Scans every Swift source in the repo.
@Suite("Network policy")
struct NetworkPolicyTests {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let forbidden = ["URLSession", "URLRequest", "NWConnection", "NWPathMonitor", "CFNetwork", "CFHTTPMessage",
                            "NSURLConnection", "WKWebView", "import Network", "SCNetworkReachability"]

    @Test("No networking APIs outside Sparkle")
    func noNetworking() throws {
        let fm = FileManager.default
        var offenders: [String] = []
        let skip = ["/.build/", "/build/", "/DerivedData/", "/SourcePackages/", "NetworkPolicyTests.swift"]
        let e = fm.enumerator(at: Self.repoRoot, includingPropertiesForKeys: nil)
        while let url = e?.nextObject() as? URL {
            let path = url.path
            guard url.pathExtension == "swift", !skip.contains(where: path.contains) else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for word in Self.forbidden where text.contains(word) {
                offenders.append("\(url.lastPathComponent): \(word)")
            }
        }
        #expect(offenders.isEmpty, "Networking found: \(offenders)")
    }
}
