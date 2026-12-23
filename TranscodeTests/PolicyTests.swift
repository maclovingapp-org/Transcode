import Foundation
import Security
import Testing
import TranscodeCore
@testable import Transcode

/// Enforces the permission policy (spec §6.1) against the built, signed app.
@Suite("Permission policy")
struct PolicyTests {
    private var appBundle: Bundle { Bundle.main }

    @Test("Info.plist contains no NS*UsageDescription keys")
    func noUsageDescriptions() throws {
        let info = try #require(appBundle.infoDictionary)
        let offending = info.keys.filter { $0.hasPrefix("NS") && $0.hasSuffix("UsageDescription") }
        #expect(offending.isEmpty, "Found usage-description keys: \(offending)")
    }

    @Test("Only the allowed entitlements are signed into the app")
    func entitlements() throws {
        var code: SecCode?
        #expect(SecCodeCopySelf([], &code) == errSecSuccess)
        var staticCode: SecStaticCode?
        #expect(SecCodeCopyStaticCode(try #require(code), [], &staticCode) == errSecSuccess)
        var info: CFDictionary?
        #expect(SecCodeCopySigningInformation(try #require(staticCode), SecCSFlags(rawValue: kSecCSRequirementInformation), &info) == errSecSuccess)
        let dict = try #require(info as? [String: Any])
        let ents = (dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any]) ?? [:]
        let allowed: Set<String> = [
            "com.apple.security.app-sandbox",
            "com.apple.security.files.user-selected.read-write",
            "com.apple.security.files.bookmarks.app-scope",
            "com.apple.security.network.client",
            // Sparkle's sandboxed installer XPC lookup (see Transcode.entitlements).
            "com.apple.security.temporary-exception.mach-lookup.global-name",
            // Added by Xcode to Debug builds only so the debugger/test runner can attach.
            "com.apple.security.get-task-allow",
            // Injected by Xcode into the *test host* only, so it can load the test bundle.
            // Scripts/check_policy.sh verifies the shipping Release build has none of these.
            "com.apple.security.temporary-exception.files.absolute-path.read-only",
        ]
        let extra = Set(ents.keys).subtracting(allowed)
        #expect(extra.isEmpty, "Unexpected entitlements: \(extra)")
        #expect(ents["com.apple.security.app-sandbox"] as? Bool == true)
        let lookups = ents["com.apple.security.temporary-exception.mach-lookup.global-name"] as? [String] ?? []
        #expect(lookups.contains { $0.hasSuffix("-spks") } && lookups.contains { $0.hasSuffix("-spki") }, "\(lookups)")
    }

    #if DEBUG
    nonisolated static let isRelease = false
    #else
    nonisolated static let isRelease = true
    #endif

    /// Certificate-signed builds (Apple Development or Developer ID) must have the hardened runtime. Ad-hoc builds
    /// can't: library validation would reject the separately ad-hoc-signed Sparkle framework.
    nonisolated static var isCertificateSigned: Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var info: CFDictionary?
        SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        return (info as? [String: Any])?[kSecCodeInfoCertificates as String] != nil
    }

    @Test("Hardened runtime is on for certificate-signed builds",
          .enabled(if: isCertificateSigned, "Only applies to certificate-signed builds; this build is ad-hoc"))
    func hardenedRuntime() throws {
        var code: SecStaticCode?
        #expect(SecStaticCodeCreateWithPath(appBundle.bundleURL as CFURL, [], &code) == errSecSuccess)
        var info: CFDictionary?
        #expect(SecCodeCopySigningInformation(try #require(code), SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess)
        let flags = ((info as? [String: Any])?[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        #expect(flags & 0x10000 != 0, "runtime flag missing") // kSecCodeSignatureRuntime
    }

    @Test("Bundled presets load and every one decodes")
    func bundledPresets() {
        let presets = PresetStore.loadBundled()
        #expect(presets.count == BuiltInPresets.all.count)
        #expect(presets.map(\.id) == BuiltInPresets.all.map(\.id))
    }

    @Test("Version comes from the bundle, build number is stamped")
    func version() {
        #expect(AppInfo.version == "1.0.0" || AppInfo.version.split(separator: ".").count == 3)
        #expect(Int(AppInfo.build) ?? 0 >= 1)
    }

    @Test("Sparkle feed and public key are configured")
    func sparkleConfig() throws {
        let feed = try #require(appBundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)
        #expect(feed.hasPrefix("https://"))
        let key = try #require(appBundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)
        #expect(!key.isEmpty)
        #expect(appBundle.object(forInfoDictionaryKey: "SUEnableInstallerLauncherService") as? Bool == true)
    }
}
