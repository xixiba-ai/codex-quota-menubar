import Foundation
import AppKit
import Darwin
import CoreServices

/// Shared validation and transaction code, also compiled into the source-built helper.
enum UpdateInstallation {
#if UPDATE_INSTALLER_TEST
    static let bundleID = "com.example.CodexQuotaMenuBar.UpdateFixture"
#else
    static let bundleID = "com.example.CodexQuotaMenuBar"
#endif

    static func canonical(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw Failure.unsafePath }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }
    static var temporaryRoot: URL { (try? canonical(FileManager.default.temporaryDirectory)) ?? FileManager.default.temporaryDirectory }

    enum Failure: Error { case unsafePath, incompatible, invalidBundle, command, busy, parentRunning, launchFailed }

    struct ProcessIdentity: Equatable {
        let pid: Int32
        let seconds: UInt64
        let microseconds: UInt64
    }
    static func processIdentity(_ pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_status != 5 else { return nil } // SZOMB has already exited.
        return ProcessIdentity(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
    static func hasExited(_ identity: ProcessIdentity) -> Bool {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        if proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size {
            return info.pbi_status == 5 || info.pbi_start_tvsec != identity.seconds || info.pbi_start_tvusec != identity.microseconds
        }
        // Unknown is still running. Only ESRCH proves absence when proc inspection fails.
        return kill(identity.pid, 0) == -1 && errno == ESRCH
    }
    static func processMayBeRunning(_ pid: Int32) -> Bool {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size { return info.pbi_status != 5 }
        return !(kill(pid, 0) == -1 && errno == ESRCH)
    }
    static func runningInstances() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { processMayBeRunning($0.processIdentifier) }
    }

    struct Receipt: Codable {
        let token: String
        let pid: Int32
        let target: URL
        let tag: String
    }

    struct Plan: Codable {
        let target: URL
        let staged: URL
        let workspace: URL
        let tag: String
        let parentPID: Int32
        let parentLaunch: Date
        let token: String
    }

    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 60) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quota-command-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure.command }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: file) }
        process.standardOutput = handle; process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate(); Thread.sleep(forTimeInterval: 0.1); if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.command }
        return try Data(contentsOf: file)
    }

    static func noSymlinkComponents(_ url: URL) throws {
        guard url.isFileURL, !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else { throw Failure.unsafePath }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.pathComponents.dropFirst() {
            current.appendPathComponent(component)
            var info = stat()
            guard lstat(current.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { throw Failure.unsafePath }
        }
    }

    static func validateTarget(_ target: URL) throws {
        let parent = target.deletingLastPathComponent()
        #if UPDATE_INSTALLER_TEST
        let root = try canonical(parent.deletingLastPathComponent())
        let temporaryFixture = root.path.hasPrefix(temporaryRoot.path + "/") && root.lastPathComponent.hasPrefix("quota-update-fixture-")
        let applicationsFixture = root.deletingLastPathComponent().path == "/Applications" && root.lastPathComponent.hasPrefix(".CodexQuotaUpdateFixture-")
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard (temporaryFixture || applicationsFixture), attributes[.posixPermissions] as? Int == 0o700,
              attributes[.ownerAccountID] as? UInt32 == getuid() else { throw Failure.unsafePath }
        let allowed = [root.appendingPathComponent("Applications")]
#else
        let allowed = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
#endif
        guard allowed.contains(parent), target.pathExtension == "app", !target.lastPathComponent.hasPrefix("."),
              !target.path.contains("AppTranslocation"), !target.path.hasPrefix("/Volumes/"),
              FileManager.default.isWritableFile(atPath: parent.path), FileManager.default.isWritableFile(atPath: target.path) else { throw Failure.unsafePath }
        try noSymlinkComponents(target)
        let values = try target.resourceValues(forKeys: [.volumeIsReadOnlyKey, .isDirectoryKey])
        guard values.volumeIsReadOnly == false, values.isDirectory == true,
              Bundle(url: target)?.bundleIdentifier == bundleID else { throw Failure.unsafePath }
    }

    static func validateBundle(_ app: URL, tag: String, expectedID: String = bundleID) throws {
        try noSymlinkComponents(app)
        let releaseVersion = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == expectedID,
              bundle.object(forInfoDictionaryKey: "CodexQuotaReleaseVersion") as? String == releaseVersion,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == releaseVersion.split(separator: "-")[0].description,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty,
              let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String,
              let executable = bundle.executableURL,
              (try? canonical(executable.deletingLastPathComponent()).path) == (try? canonical(app.appendingPathComponent("Contents/MacOS")).path),
              FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.invalidBundle }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let installed = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        guard installed.compare(minimum, options: .numeric) != .orderedAscending else { throw Failure.incompatible }
        // Reject links escaping the signed bundle, including a linked executable.
        guard let enumerator = FileManager.default.enumerator(at: app, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { throw Failure.invalidBundle }
        for case let file as URL in enumerator {
            if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                let resolved = try canonical(file).path
                guard resolved.hasPrefix(app.path + "/") else { throw Failure.invalidBundle }
            }
        }
        let archs = bundle.executableArchitectures ?? []
#if arch(arm64)
        let hostArch = NSNumber(value: 0x0100000c)
#else
        let hostArch = NSNumber(value: 0x01000007)
#endif
        guard archs.contains(hostArch) else { throw Failure.incompatible }
        _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    static func stage(image: URL, target: URL, tag: String, workspace: URL) throws -> URL {
        try validateTarget(target)
        let mount = workspace.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        // Track the whole image device, so multi-partition or partially failed
        // attaches cannot leave a second mounted filesystem behind.
        var devices: [String] = []
        func imageDevices(_ data: Data) -> [String] {
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let entities = plist["system-entities"] as? [[String: Any]] else { return [] }
            return entities.compactMap { $0["dev-entry"] as? String }.filter {
                $0.range(of: #"^/dev/disk[0-9]+(?:s[0-9]+)*$"#, options: .regularExpression) != nil
            }.sorted { $0.count < $1.count }
        }
        defer {
            if devices.isEmpty, let info = try? run("/usr/bin/hdiutil", ["info", "-plist"], timeout: 10),
               let plist = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
               let images = plist["images"] as? [[String: Any]] {
                for entry in images {
                    guard let path = entry["image-path"] as? String,
                          (try? canonical(URL(fileURLWithPath: path))) == (try? canonical(image)),
                          let data = try? PropertyListSerialization.data(fromPropertyList: entry, format: .xml, options: 0) else { continue }
                    devices += imageDevices(data)
                }
            }
            if devices.isEmpty { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path], timeout: 15) }
            else {
                for device in devices {
                    if (try? run("/usr/bin/hdiutil", ["detach", device], timeout: 15)) != nil { break }
                }
            }
        }
        let attachment = try run("/usr/bin/hdiutil", ["attach", "-plist", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path], timeout: 90)
        devices = imageDevices(attachment)
        guard !devices.isEmpty else { throw Failure.command }
        let apps = try FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil).filter { $0.pathExtension == "app" }
        guard apps.count == 1, apps[0].lastPathComponent == "Codex Quota.app" else { throw Failure.invalidBundle }
        try validateBundle(apps[0], tag: tag)
        let staged = workspace.appendingPathComponent("Codex Quota.app", isDirectory: true)
        _ = try run("/usr/bin/ditto", [apps[0].path, staged.path])
        try propagateQuarantine(from: image, to: staged)
        try validateBundle(staged, tag: tag)
        return staged
    }

    static func quarantine(_ file: URL, source: URL) throws {
        // Preserve an existing quarantine record; never mark a download user-approved.
        if getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 { return }
        let properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Codex Quota",
            kLSQuarantineAgentBundleIdentifierKey as String: bundleID,
            kLSQuarantineTimeStampKey as String: Date(),
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineDataURLKey as String: source,
            kLSQuarantineOriginURLKey as String: URL(string: "https://github.com/xixiba-ai/codex-quota-menubar/releases")!
        ]
        try (file as NSURL).setResourceValue(properties, forKey: .quarantinePropertiesKey)
        guard getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0 else { throw Failure.unsafePath }
    }

    static func propagateQuarantine(from source: URL, to destination: URL) throws {
        let length = getxattr(source.path, "com.apple.quarantine", nil, 0, 0, 0)
#if UPDATE_INSTALLER_TEST
        // Test-only injection for locally compiled fixtures that have never had
        // quarantine. Production retains its strict required-metadata check.
        if length == -1 && errno == ENOATTR { return }
#endif
        guard length > 0, length < 4096 else { throw Failure.unsafePath }
        var bytes = [UInt8](repeating: 0, count: length)
        guard getxattr(source.path, "com.apple.quarantine", &bytes, bytes.count, 0, 0) == length,
              setxattr(destination.path, "com.apple.quarantine", bytes, bytes.count, 0, 0) == 0 else { throw Failure.unsafePath }
        var copied = [UInt8](repeating: 0, count: length)
        guard getxattr(destination.path, "com.apple.quarantine", &copied, copied.count, 0, 0) == length, copied == bytes else { throw Failure.unsafePath }
    }

    static func acknowledgeLaunch() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--quota-update-receipt"), args.indices.contains(index + 2),
              UUID(uuidString: args[index + 2]) != nil else { return }
        let workspace = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        // Receipts are only written in the user's private temporary workspace.
        guard workspace.deletingLastPathComponent().standardizedFileURL == temporaryRoot.standardizedFileURL,
              workspace.lastPathComponent.hasPrefix("codex-quota-update-"),
              (try? noSymlinkComponents(workspace)) != nil,
              let data = try? Data(contentsOf: workspace.appendingPathComponent("plan.json")),
              let plan = try? JSONDecoder().decode(Plan.self, from: data), plan.token == args[index + 2],
              (try? canonical(Bundle.main.bundleURL)) == plan.target,
              (try? validateBundle(plan.target, tag: plan.tag)) != nil else { return }
        let receipt = Receipt(token: plan.token, pid: getpid(), target: plan.target, tag: plan.tag)
        if let data = try? JSONEncoder().encode(receipt) {
            try? data.write(to: workspace.appendingPathComponent("launched"), options: .atomic)
        }
    }
}
