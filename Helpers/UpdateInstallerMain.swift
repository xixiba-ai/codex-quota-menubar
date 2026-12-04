import Foundation
import AppKit
import Darwin

@main
struct UpdateInstallerMain {
    @MainActor static func showRecovery(_ folder: URL?) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Codex Quota: update needs attention / 更新需要处理"
        alert.informativeText = "The update could not finish automatically. Complete application bundles were retained. Open the previous app manually if needed.\n更新未能自动完成，完整应用包已保留。必要时请手动打开旧版。\n\n" + (folder?.path ?? "")
        alert.addButton(withTitle: "OK / 好")
        alert.runModal()
    }

    @MainActor static func main() async {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let workspace = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var recovery: URL?
        var originalToRelaunch: (url: URL, inode: ino_t, device: dev_t)?
        do {
            try UpdateInstallation.noSymlinkComponents(workspace)
            let attributes = try FileManager.default.attributesOfItem(atPath: workspace.path)
            guard attributes[.ownerAccountID] as? UInt32 == getuid(),
                  attributes[.posixPermissions] as? Int == 0o700,
                  workspace.lastPathComponent.hasPrefix("codex-quota-update-"),
                  workspace.deletingLastPathComponent().standardizedFileURL == UpdateInstallation.temporaryRoot.standardizedFileURL else { throw UpdateInstallation.Failure.unsafePath }
            let plan = try JSONDecoder().decode(UpdateInstallation.Plan.self, from: Data(contentsOf: workspace.appendingPathComponent("plan.json")))
            guard plan.workspace == workspace, UUID(uuidString: plan.token) != nil,
                  plan.parentPID == getppid(), plan.staged == workspace.appendingPathComponent("Codex Quota.app") else { throw UpdateInstallation.Failure.unsafePath }
            guard let parentIdentity = UpdateInstallation.processIdentity(plan.parentPID),
                  let parentApp = NSRunningApplication(processIdentifier: plan.parentPID),
                  parentApp.bundleURL.flatMap { try? UpdateInstallation.canonical($0) } == plan.target, parentApp.launchDate == plan.parentLaunch else { throw UpdateInstallation.Failure.unsafePath }
            try UpdateInstallation.validateTarget(plan.target)
            try UpdateInstallation.validateBundle(plan.staged, tag: plan.tag)
            guard Bundle(url: plan.staged)?.object(forInfoDictionaryKey: "CodexQuotaUpdateProtocol") as? Int == 1 else { throw UpdateInstallation.Failure.incompatible }
            let parent = plan.target.deletingLastPathComponent()
            let lockURL = parent.appendingPathComponent(".CodexQuota-update.lock")
            let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard lockFD >= 0 else { throw UpdateInstallation.Failure.busy }
            defer { flock(lockFD, LOCK_UN); close(lockFD) }
            var lockStat = stat()
            guard fstat(lockFD, &lockStat) == 0, lockStat.st_uid == getuid(), lockStat.st_nlink == 1,
                  (lockStat.st_mode & S_IFMT) == S_IFREG, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw UpdateInstallation.Failure.busy }
            var original = stat()
            guard lstat(plan.target.path, &original) == 0 else { throw UpdateInstallation.Failure.unsafePath }
            let transaction = parent.appendingPathComponent(".CodexQuota-update-" + plan.token, isDirectory: true)
            try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            recovery = transaction
            let candidate = transaction.appendingPathComponent("Codex Quota.app")
            _ = try UpdateInstallation.run("/usr/bin/ditto", [plan.staged.path, candidate.path])
            try UpdateInstallation.propagateQuarantine(from: plan.staged, to: candidate)
            try UpdateInstallation.validateBundle(candidate, tag: plan.tag)
            func record(_ status: String) {
                let result = ["status": status, "target": plan.target.path, "recoveryBundle": candidate.path, "tag": plan.tag]
                if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: transaction.appendingPathComponent("transaction.json"), options: .atomic)
                    try? data.write(to: workspace.appendingPathComponent("result.json"), options: .atomic)
                }
            }
            // Probe the same filesystem before asking the running app to quit.
            let probeA = transaction.appendingPathComponent("probe-a")
            let probeB = transaction.appendingPathComponent("probe-b")
            try FileManager.default.createDirectory(at: probeA, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: probeB, withIntermediateDirectories: false)
            guard renamex_np(probeA.path, probeB.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateInstallation.Failure.command }
            try FileManager.default.removeItem(at: probeA); try FileManager.default.removeItem(at: probeB)
            var incoming = stat()
            guard lstat(candidate.path, &incoming) == 0 else { throw UpdateInstallation.Failure.unsafePath }
            record("prepared")
            try Data(plan.token.utf8).write(to: workspace.appendingPathComponent("ready"), options: .atomic)
            let quitDeadline = Date().addingTimeInterval(30)
            var committed = false
            while Date() < quitDeadline {
                if FileManager.default.fileExists(atPath: workspace.appendingPathComponent("abort").path) {
                    record("aborted before installation; original unchanged"); exit(2)
                }
                committed = (try? String(contentsOf: workspace.appendingPathComponent("commit"), encoding: .utf8)) == plan.token
                if UpdateInstallation.hasExited(parentIdentity) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard committed, UpdateInstallation.hasExited(parentIdentity) else {
                record("no commit or parent did not exit; original unchanged"); throw UpdateInstallation.Failure.parentRunning
            }
            originalToRelaunch = (plan.target, original.st_ino, original.st_dev)
            try UpdateInstallation.validateTarget(plan.target)
            var current = stat()
            guard lstat(plan.target.path, &current) == 0, current.st_ino == original.st_ino, current.st_dev == original.st_dev,
                  UpdateInstallation.runningInstances().isEmpty else { record("installation changed or another instance running; original unchanged"); throw UpdateInstallation.Failure.busy }
            guard renamex_np(plan.target.path, candidate.path, UInt32(RENAME_SWAP)) == 0 else { record("atomic exchange failed; original unchanged"); throw UpdateInstallation.Failure.command }
            originalToRelaunch = nil
            record("exchanged; previous bundle retained")
            var launched: NSRunningApplication?
            var launchedIdentity: UpdateInstallation.ProcessIdentity?
            var launchedByThisRequest = false
            do {
                let config = NSWorkspace.OpenConfiguration()
                config.arguments = ["--quota-update-receipt", workspace.path, plan.token]
                config.createsNewApplicationInstance = true
                var requestedAt = timeval(); gettimeofday(&requestedAt, nil)
                launched = try await NSWorkspace.shared.openApplication(at: plan.target, configuration: config)
                launchedIdentity = launched.flatMap { UpdateInstallation.processIdentity($0.processIdentifier) }
                if let identity = launchedIdentity {
                    launchedByThisRequest = identity.seconds > UInt64(requestedAt.tv_sec)
                        || (identity.seconds == UInt64(requestedAt.tv_sec) && identity.microseconds >= UInt64(requestedAt.tv_usec))
                }
                guard launchedByThisRequest else { throw UpdateInstallation.Failure.launchFailed }
                guard let launched, launched.bundleURL.flatMap { try? UpdateInstallation.canonical($0) } == plan.target else { throw UpdateInstallation.Failure.launchFailed }
                guard let identity = launchedIdentity else { throw UpdateInstallation.Failure.launchFailed }
                let deadline = Date().addingTimeInterval(20)
                while !UpdateInstallation.hasExited(identity) && Date() < deadline {
                    let data = try? Data(contentsOf: workspace.appendingPathComponent("launched"))
                    let receipt = data.flatMap { try? JSONDecoder().decode(UpdateInstallation.Receipt.self, from: $0) }
                    if receipt?.token == plan.token, receipt?.pid == launched.processIdentifier, receipt?.target == plan.target, receipt?.tag == plan.tag {
                        record("launch acknowledged; this is not a continuing health guarantee; previous bundle retained")
                        try? FileManager.default.removeItem(at: workspace)
                        exit(0)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                throw UpdateInstallation.Failure.launchFailed
            } catch {
                if let launched, !launchedByThisRequest, UpdateInstallation.processMayBeRunning(launched.processIdentifier) {
                    record("returned launch instance could not be proven new; both bundles retained")
                    showRecovery(transaction); exit(4)
                }
                if let launched, let identity = launchedIdentity, !UpdateInstallation.hasExited(identity) {
                    launched.terminate()
                    let deadline = Date().addingTimeInterval(10)
                    while !UpdateInstallation.hasExited(identity) && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
                    guard UpdateInstallation.hasExited(identity) else {
                        record("new app has no acknowledgement and did not quit; both bundles retained, automatic rollback stopped")
                        showRecovery(transaction); exit(4)
                    }
                }
                guard UpdateInstallation.runningInstances().isEmpty else {
                    record("another instance is running; both bundles retained, automatic rollback stopped"); showRecovery(transaction); exit(4)
                }
                var installed = stat()
                var previous = stat()
                guard lstat(plan.target.path, &installed) == 0, lstat(candidate.path, &previous) == 0,
                      previous.st_ino == original.st_ino, previous.st_dev == original.st_dev,
                      installed.st_ino == incoming.st_ino, installed.st_dev == incoming.st_dev,
                      renamex_np(plan.target.path, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
                    record("rollback failed; both bundles retained"); showRecovery(transaction); exit(4)
                }
                record("rolled back after launch failure; failed candidate retained")
                do {
                    let config = NSWorkspace.OpenConfiguration(); config.arguments = ["--quota-update-recovered", transaction.path]
                    _ = try await NSWorkspace.shared.openApplication(at: plan.target, configuration: config)
                }
                catch { record("rolled back; old app relaunch failed, open target manually"); showRecovery(transaction) }
                exit(3)
            }
        } catch {
            let message = "Update stopped before installation, or recovery is required. Existing bundles were retained. Recovery: \(recovery?.path ?? "none"). Error: \(error)\n"
            try? Data(message.utf8).write(to: workspace.appendingPathComponent("error.txt"), options: .atomic)
            if let originalToRelaunch {
                var stillOriginal = stat()
                guard lstat(originalToRelaunch.url.path, &stillOriginal) == 0,
                      stillOriginal.st_ino == originalToRelaunch.inode, stillOriginal.st_dev == originalToRelaunch.device,
                      (try? UpdateInstallation.validateTarget(originalToRelaunch.url)) != nil else { showRecovery(recovery); exit(4) }
                let config = NSWorkspace.OpenConfiguration()
                config.arguments = ["--quota-update-recovered", recovery?.path ?? workspace.path]
                do { _ = try await NSWorkspace.shared.openApplication(at: originalToRelaunch.url, configuration: config) }
                catch { showRecovery(recovery) }
            }
            exit(2)
        }
    }
}
