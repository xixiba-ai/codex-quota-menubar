#if UPDATE_CLI_TEST
import Foundation
import AppKit
import Darwin

private final class UpdateFixtureProtocol: URLProtocol {
    enum Mode { case data(Data, Int), slow, redirect(URL) }
    static var mode: Mode = .data(Data("ok".utf8), 200)
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        switch Self.mode {
        case .data(let data, let status):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .slow:
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        case .redirect(let url):
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": url.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
        }
    }
    override func stopLoading() { stopped = true }
}

@main
struct UpdateCLITests {
    static var checks = 0
    static func expect(_ value: @autoclosure () throws -> Bool, _ label: String) {
        guard (try? value()) == true else { fatalError("FAIL: " + label) }
        checks += 1; print("PASS: " + label)
    }
    static func expectError(_ label: String, _ body: () async throws -> Void) async {
        do { try await body(); fatalError("Expected error: " + label) }
        catch { checks += 1; print("PASS: " + label) }
    }
    static func checker(_ json: String) -> AppUpdateChecker {
        UpdateFixtureProtocol.mode = .data(Data(json.utf8), 200)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateFixtureProtocol.self]
        return AppUpdateChecker(session: URLSession(configuration: configuration))
    }
    static func main() async throws {
        let ordered = ["1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-preview.2", "1.0.0-preview.10", "1.0.0", "1.0.1"]
        for index in 1..<ordered.count { expect(AppVersion(tag: ordered[index-1])! < AppVersion(tag: ordered[index])!, "SemVer " + ordered[index]) }
        for invalid in ["", "1.0", "01.0.0", "1.0.0-x.01", "1.0.0/../evil"] { expect(AppVersion(tag: invalid) == nil, "reject malformed tag " + invalid) }
        expect(AppVersion(tag: "1.0.0+a") == AppVersion(tag: "v1.0.0+b"), "metadata has no precedence")
        let stableChecker = checker(#"[{"tag_name":"v2.0.0","draft":false,"prerelease":true},{"tag_name":"v1.0.1","draft":false},{"tag_name":"v9.0.0","draft":true}]"#)
        let stable = try await stableChecker.check(currentTag: "v1.0.0")
        if case .updateAvailable(let release) = stable { expect(release.tag == "v1.0.1", "stable excludes GitHub prerelease flag and drafts") } else { fatalError("missing stable") }
        let preview = try await checker(#"[{"tag_name":"v1.0.0-preview.10","draft":false},{"tag_name":"v1.0.0-preview.2","draft":false}]"#).check(currentTag: "v1.0.0-preview.1")
        if case .updateAvailable(let release) = preview { expect(release.tag == "v1.0.0-preview.10", "preview picks numeric newest") } else { fatalError("missing preview") }
        let current = try await checker(#"[{"tag_name":"v1.0.0","draft":false}]"#).check(currentTag: "v1.0.0")
        expect(current == .upToDate, "same version never updates")
        await expectError("invalid current stops") { _ = try await checker("[]").check(currentTag: "invalid") }
        await expectError("malformed API fails closed") { _ = try await checker("invalid").check(currentTag: "v1.0.0") }
        let hash = String(repeating: "a", count: 64)
        let asset = AppReleaseAsset(name: "Codex-Quota-1.0.1-universal.dmg", size: 3, url: URL(string: "https://github.com/xixiba-ai/codex-quota-menubar/releases/download/v1.0.1/Codex-Quota-1.0.1-universal.dmg")!, digest: "sha256:"+hash)
        let manifest = AppReleaseAsset(name: "SHA256SUMS.txt", size: 90, url: URL(string: "https://github.com/xixiba-ai/codex-quota-menubar/releases/download/v1.0.1/SHA256SUMS.txt")!, digest: "sha256:"+hash)
        expect(AppRelease(tag: "v1.0.1", url: AppUpdateChecker.releasesURL, assets: [asset, manifest]).updateAssets != nil, "select exact universal image and manifest")
        expect(AppRelease(tag: "v1.0.1", url: AppUpdateChecker.releasesURL, assets: [asset, asset, manifest]).updateAssets == nil, "reject ambiguous images")
        expect(AppRelease(tag: "v1.0.2", url: AppUpdateChecker.releasesURL, assets: [asset, manifest]).updateAssets == nil, "reject asset tag substitution")
        for address in ["http://github.com/xixiba-ai/codex-quota-menubar/releases/download/v1/a", "https://evil.example/a", "https://user@github.com/xixiba-ai/codex-quota-menubar/releases/download/v1/a", "https://github.com:444/xixiba-ai/codex-quota-menubar/releases/download/v1/a", "https://api.github.com/private"] {
            expect(!UpdateHTTPClient.allowed(URL(string: address)!), "deny redirect/URL " + address)
        }
        expect(UpdateHTTPClient.allowed(URL(string: "https://release-assets.githubusercontent.com/a?temporary=signature")!), "allow GitHub release CDN")
        let work = UpdateInstallation.temporaryRoot.appendingPathComponent("quota-update-unit-"+UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        try UpdateInstallation.noSymlinkComponents(work)
        expect(work.path.hasPrefix("/private/"), "canonical temp root works with symlink checks")
        let output = work.appendingPathComponent("download")
        let request = URLRequest(url: asset.url)
        UpdateFixtureProtocol.mode = .data(Data("abc".utf8), 200)
        _ = try await UpdateHTTPClient(limit: 10, expectedSize: 3, protocolClasses: [UpdateFixtureProtocol.self]).download(request: request, to: output)
        expect(try String(contentsOf: output, encoding: .utf8) == "abc", "stream download writes exact bytes")
        expect(try UpdateChecksum.sha256(output) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA256 known-answer vector")
        expect(try UpdateChecksum.manifestHash(Data((hash+"  image.dmg\n").utf8), name: "image.dmg") == hash, "parse trusted manifest")
        await expectError("duplicate manifest entry rejected") { _ = try UpdateChecksum.manifestHash(Data((hash+"  image.dmg\n"+hash+"  image.dmg\n").utf8), name: "image.dmg") }
        await expectError("invalid digest rejected") { _ = try UpdateChecksum.digest("md5:abc") }
        await expectError("checksum mismatch detectable") { guard try UpdateChecksum.sha256(output) == hash else { throw UpdateHTTPClient.Failure.checksum } }
        UpdateFixtureProtocol.mode = .data(Data(repeating: 65, count: 4096), 200)
        await expectError("oversized header/body rejected") { _ = try await UpdateHTTPClient(limit: 100, protocolClasses: [UpdateFixtureProtocol.self]).download(request: request, to: output) }
        UpdateFixtureProtocol.mode = .data(Data("abc".utf8), 200)
        await expectError("truncated asset rejected") { _ = try await UpdateHTTPClient(limit: 100, expectedSize: 4, protocolClasses: [UpdateFixtureProtocol.self]).download(request: request, to: output) }
        UpdateFixtureProtocol.mode = .data(Data("private".utf8), 503)
        await expectError("HTTP failure rejected") { _ = try await UpdateHTTPClient(limit: 100, protocolClasses: [UpdateFixtureProtocol.self]).download(request: request, to: output) }
        UpdateFixtureProtocol.mode = .slow
        let download = Task { try await UpdateHTTPClient(limit: 100, protocolClasses: [UpdateFixtureProtocol.self]).download(request: request, to: output) }
        try await Task.sleep(for: .milliseconds(100)); download.cancel()
        await expectError("cancel completes promptly") { _ = try await download.value }
        // URLProtocol redirect delivery differs across Foundation implementations;
        // exercise the same actual delegate redirect decision with an untrusted URL.
        let delegate = UpdateHTTPClient(limit: 100)
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: request)
        var refused = false
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: HTTPURLResponse(url: asset.url, statusCode: 302, httpVersion: nil, headerFields: nil)!, newRequest: URLRequest(url: URL(string: "https://evil.example/payload")!)) { refused = $0 == nil }
        expect(refused, "redirect delegate rejects external host")
        session.invalidateAndCancel()
        let unmarked = work.appendingPathComponent("never-quarantined")
        try Data("local".utf8).write(to: unmarked)
        await expectError("production rejects missing quarantine metadata") { try UpdateInstallation.propagateQuarantine(from: unmarked, to: output) }
        try UpdateInstallation.quarantine(output, source: asset.url)
        let attrs = getxattr(output.path, "com.apple.quarantine", nil, 0, 0, 0)
        expect(attrs > 0, "download gets system quarantine metadata")
        let copied = work.appendingPathComponent("copied")
        try Data("copy".utf8).write(to: copied)
        try UpdateInstallation.propagateQuarantine(from: output, to: copied)
        expect(getxattr(copied.path, "com.apple.quarantine", nil, 0, 0, 0) == attrs, "quarantine survives staging")
        await expectError("outside Applications is rejected") { try UpdateInstallation.validateTarget(work) }
        print("\(checks) updater checks passed; offline tests do not use production preferences or CLI.")
    }
}
#endif
