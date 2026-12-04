#if UPDATE_INSTALLER_TEST || UPDATE_PUBLIC_STAGE_TEST
import Foundation
@main
struct FixtureStage {
    static func main() throws {
        let args = CommandLine.arguments
        if args[1] == "stage" {
            let image = URL(fileURLWithPath: args[2])
            try UpdateInstallation.quarantine(image, source: URL(string: "https://github.com/xixiba-ai/codex-quota-menubar/releases/download/v1.0.1-dev/Codex-Quota-1.0.1-dev-universal.dmg")!)
            let staged = try UpdateInstallation.stage(image: image, target: URL(fileURLWithPath: args[3]), tag: args[4], workspace: URL(fileURLWithPath: args[5], isDirectory: true))
            print("Staged signed quarantined fixture: " + staged.path)
        } else {
            try UpdateInstallation.validateTarget(URL(fileURLWithPath: args[2]))
            print("validated target")
        }
    }
}
#endif
