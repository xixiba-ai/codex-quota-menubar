import Foundation
import AppKit
import Combine

/// One operation for the lifetime of the app, independent of the About window.
@MainActor
final class AppUpdateCoordinator: ObservableObject {
    enum State: Equatable { case idle, checking, current, available, downloading(Double), verifying, preparingRestart, failed(String) }
    @Published private(set) var state: State = .idle
    @Published private(set) var release: AppRelease?
    @Published var automatic = UserDefaults.standard.bool(forKey:"quota.automaticUpdates") {
        didSet {
            UserDefaults.standard.set(automatic,forKey:"quota.automaticUpdates")
            if automatic { checkIfDue() }
        }
    }
    @Published private(set) var lastSuccess = UserDefaults.standard.object(forKey:"quota.updateSuccess") as? Date
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval:3600,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer,forMode:.common)
        self.timer = timer
        checkIfDue()
    }

    private func checkIfDue() {
        let elapsed = Date.now.timeIntervalSince1970 - UserDefaults.standard.double(forKey:"quota.lastUpdateAttempt")
        if automatic && (elapsed >= 86400 || elapsed < 0) { check() }
    }

    private var operation: Task<Void, Never>?
    private let checker: AppUpdateChecker
    private let currentTag: String
    private var helper: Process?

    init(currentTag: String = AppVersion.currentTag(), checker: AppUpdateChecker = .init()) {
        self.currentTag = currentTag; self.checker = checker
    }
    var busy: Bool {
        switch state { case .checking, .downloading, .verifying, .preparingRestart: return true; default: return false }
    }
    var canCancel: Bool {
        switch state { case .checking, .downloading, .verifying: return true; default: return false }
    }
    func cancel() { guard canCancel else { return }; operation?.cancel() }
    func check() {
        guard !busy else { return }
        UserDefaults.standard.set(Date.now.timeIntervalSince1970,forKey:"quota.lastUpdateAttempt")
        state = .checking
        operation = Task {
            do {
                let result = try await checker.check(currentTag: currentTag)
                try Task.checkCancellation()
                lastSuccess = Date.now
                UserDefaults.standard.set(lastSuccess,forKey:"quota.updateSuccess")
                switch result {
                case .upToDate: release = nil; state = .current
                case .updateAvailable(let found): release = found; state = .available
                }
            } catch {
                state = Task.isCancelled ? (release == nil ? .idle : .available) : .failed(L10n.tr("无法检查更新，请稍后重试。"))
            }
            operation = nil
        }
    }
    func updateAndRestart() {
        guard !busy, let release, let assets = release.updateAssets,
              let current = AppVersion(tag: currentTag), let next = AppVersion(tag: release.tag), next > current else { return }
        state = .downloading(0)
        operation = Task {
            var workspace: URL?
            var handedOff = false
            defer {
                if !handedOff, let workspace { try? FileManager.default.removeItem(at: workspace) }
                operation = nil
            }
            do {
                let target = Bundle.main.bundleURL
                try UpdateInstallation.validateTarget(target)
                guard UpdateInstallation.runningInstances().count == 1 else { throw UpdateInstallation.Failure.busy }
                // Both digests are mandatory. Missing metadata never silently weakens verification.
                guard let imageDigest = try UpdateChecksum.digest(assets.image.digest),
                      let manifestDigest = try UpdateChecksum.digest(assets.checksums.digest), assets.checksums.size <= 64 * 1024 else { throw UpdateHTTPClient.Failure.checksum }
                let work = UpdateInstallation.temporaryRoot.appendingPathComponent("codex-quota-update-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                workspace = work
                let manifest = work.appendingPathComponent("SHA256SUMS.txt")
                _ = try await UpdateHTTPClient(limit: 64 * 1024, expectedSize: assets.checksums.size).download(request: URLRequest(url: assets.checksums.url), to: manifest)
                guard try UpdateChecksum.sha256(manifest) == manifestDigest else { throw UpdateHTTPClient.Failure.checksum }
                let checksum = try UpdateChecksum.manifestHash(Data(contentsOf: manifest), name: assets.image.name)
                guard checksum == imageDigest else { throw UpdateHTTPClient.Failure.checksum }
                let image = work.appendingPathComponent("update.dmg")
                _ = try await UpdateHTTPClient(limit: min(assets.image.size, 300 * 1024 * 1024), expectedSize: assets.image.size, progress: { [weak self] received in
                    Task { @MainActor in
                        if case .downloading = self?.state { self?.state = .downloading(Double(received) / Double(assets.image.size)) }
                    }
                }).download(request: URLRequest(url: assets.image.url), to: image)
                try UpdateInstallation.quarantine(image, source: assets.image.url)
                state = .verifying
                // Detached work never outlives this operation: cancellation waits for unmount/cleanup.
                let preparation = Task.detached {
                    guard try UpdateChecksum.sha256(image) == imageDigest else { throw UpdateHTTPClient.Failure.checksum }
                    let staged = try UpdateInstallation.stage(image: image, target: target, tag: release.tag, workspace: work)
                    guard Bundle(url: staged)?.object(forInfoDictionaryKey: "CodexQuotaUpdateProtocol") as? Int == 1 else { throw UpdateInstallation.Failure.incompatible }
                    return staged
                }
                let staged = try await preparation.value
                try Task.checkCancellation()
                let token = UUID().uuidString
                let plan = UpdateInstallation.Plan(target: target, staged: staged, workspace: work, tag: release.tag, parentPID: getpid(), parentLaunch: NSRunningApplication.current.launchDate ?? Date(), token: token)
                try JSONEncoder().encode(plan).write(to: work.appendingPathComponent("plan.json"), options: .atomic)
                let helperURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CodexQuotaUpdater")
                guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { throw UpdateInstallation.Failure.invalidBundle }
                _ = try UpdateInstallation.run("/usr/bin/codesign", ["--verify", "--strict", helperURL.path])
                state = .preparingRestart
                let process = Process(); process.executableURL = helperURL; process.arguments = [work.path]
                process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                try process.run(); helper = process
                let deadline = Date().addingTimeInterval(15)
                while process.isRunning && Date() < deadline {
                    if (try? String(contentsOf: work.appendingPathComponent("ready"), encoding: .utf8)) == token {
                        try Data(token.utf8).write(to: work.appendingPathComponent("commit"), options: .atomic)
                        handedOff = true
                        // Delegate's applicationWillTerminate stops CLI, monitors and scheduler normally.
                        NSApp.terminate(nil)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                // Do not kill a helper: it will abandon without replacing a still-running parent.
                if process.isRunning {
                    try? Data(token.utf8).write(to: work.appendingPathComponent("abort"), options: .atomic)
                    handedOff = true
                    throw UpdateInstallation.Failure.parentRunning
                }
                throw UpdateInstallation.Failure.command
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    state = .available
                } else if error is UpdateHTTPClient.Failure {
                    state = .failed(L10n.tr("下载或校验失败，旧版本未更改。请重试或手动下载。"))
                } else {
                    state = .failed(L10n.tr("无法自动安装。请确认应用位于可写的 Applications 文件夹，或手动下载更新。旧版本已保留。"))
                }
            }
        }
    }
}
