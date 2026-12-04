#if UPDATE_INSTALLER_TEST
import Foundation
import AppKit
import Darwin

@MainActor
final class FixtureDelegate: NSObject, NSApplicationDelegate {
    var helper: Process?
    let args = CommandLine.arguments
    func mark(_ text: String) {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("events.txt")
        let line = "\(text) pid=\(getpid()) version=\(Bundle.main.object(forInfoDictionaryKey: "CodexQuotaReleaseVersion") ?? "?")\n"
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        if let handle = try? FileHandle(forWritingTo: file) { try? handle.seekToEnd(); try? handle.write(contentsOf: Data(line.utf8)); try? handle.close() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let index = args.firstIndex(of: "--fixture-update"), args.indices.contains(index + 4) {
            let work = URL(fileURLWithPath: args[index + 1], isDirectory: true)
            let executable = URL(fileURLWithPath: args[index + 2])
            let tag = args[index + 3]
            let scenario = args[index + 4]
            mark("parent-start")
            Task { @MainActor in
                do {
                    let token = UUID().uuidString
                    let plan = UpdateInstallation.Plan(target: try UpdateInstallation.canonical(Bundle.main.bundleURL), staged: work.appendingPathComponent("Codex Quota.app"), workspace: work, tag: tag, parentPID: getpid(), parentLaunch: NSRunningApplication.current.launchDate!, token: token)
                    try JSONEncoder().encode(plan).write(to: work.appendingPathComponent("plan.json"), options: .atomic)
                    let process = Process(); process.executableURL = executable; process.arguments = [work.path]; try process.run(); helper = process
                    let deadline = Date().addingTimeInterval(20)
                    while process.isRunning && Date() < deadline {
                        if (try? String(contentsOf: work.appendingPathComponent("ready"), encoding: .utf8)) == token {
                            if scenario == "abort" {
                                try Data(token.utf8).write(to: work.appendingPathComponent("abort"), options: .atomic)
                            } else {
                                try Data(token.utf8).write(to: work.appendingPathComponent("commit"), options: .atomic)
                            }
                            mark("parent-ready-"+scenario)
                            NSApp.terminate(nil); return
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    mark("parent-helper-failed")
                } catch { mark("parent-error-\(error)") }
                NSApp.terminate(nil)
            }
            return
        }
        if args.contains("--quota-update-recovered") {
            mark("old-recovered")
            Task { try? await Task.sleep(for: .seconds(1)); NSApp.terminate(nil) }
            return
        }
        if args.contains("--quota-update-receipt") {
            mark("new-launch")
            let behavior = Bundle.main.object(forInfoDictionaryKey: "FixtureBehavior") as? String ?? "success"
            if behavior == "crash" { exit(10) }
            if behavior == "success" {
                UpdateInstallation.acknowledgeLaunch()
                mark("new-acknowledged")
                Task { try? await Task.sleep(for: .seconds(3)); NSApp.terminate(nil) }
            }
        } else {
            mark("unexpected-open")
            NSApp.terminate(nil)
        }
    }
}
@main
struct FixtureApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = FixtureDelegate(); app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
