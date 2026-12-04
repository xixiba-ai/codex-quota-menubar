#if UPDATE_UI_PREVIEW
import Foundation
import AppKit
import SwiftUI

private final class AboutPreviewProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let hash = String(repeating: "a", count: 64)
        let payload: [[String: Any]] = [["tag_name": "v1.0.1", "draft": false, "prerelease": false, "assets": [
            ["name": "Codex-Quota-1.0.1-universal.dmg", "size": 100, "digest": "sha256:"+hash, "browser_download_url": "https://github.com/xixiba-ai/codex-quota-menubar/releases/download/v1.0.1/Codex-Quota-1.0.1-universal.dmg"],
            ["name": "SHA256SUMS.txt", "size": 100, "digest": "sha256:"+hash, "browser_download_url": "https://github.com/xixiba-ai/codex-quota-menubar/releases/download/v1.0.1/SHA256SUMS.txt"]
        ]]]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: payload))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@MainActor final class AboutPreviewDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var updater: AppUpdateCoordinator?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AboutPreviewProtocol.self]
        let coordinator = AppUpdateCoordinator(currentTag: "v1.0.0", checker: AppUpdateChecker(session: URLSession(configuration: configuration)))
        updater = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 438, height: 430), styleMask: [.titled,.closable], backing: .buffered, defer: false)
        window.title = "Offline updater preview"
        window.contentView = NSHostingView(rootView: AboutView(currentTag: "v1.0.0", updater: coordinator))
        self.window = window; window.center(); window.makeKeyAndOrderFront(nil)
        coordinator.check()
        if CommandLine.arguments.contains("--failure") {
            Task { try? await Task.sleep(for: .milliseconds(200)); coordinator.updateAndRestart() }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--capture"), CommandLine.arguments.indices.contains(index+1) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[index+1]))
                }
                NSApp.terminate(nil)
            }
        }
    }
}
@main struct AboutPreviewMain {
    @MainActor static func main() {
        let delegate = AboutPreviewDelegate()
        NSApplication.shared.delegate = delegate
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }
}
#endif
