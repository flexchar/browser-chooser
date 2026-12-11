import AppKit

let usage = "Usage: swift scripts/set-default-mailto.swift [--check | --apply]"
let arguments = Array(CommandLine.arguments.dropFirst())
let probeURL = URL(string: "mailto:example@example.com")!

switch arguments {
case [], ["--check"]:
    let current = NSWorkspace.shared.urlForApplication(toOpen: probeURL)
    print("mailto links currently open with: \(current?.path ?? "none")")
    print("To use Browser Chooser: swift scripts/set-default-mailto.swift --apply")
    exit(0)
case ["--help"]:
    print(usage)
    exit(0)
case ["--apply"]:
    break
default:
    fputs("\(usage)\n", stderr)
    exit(2)
}

let app = URL(fileURLWithPath: "/Applications/Browser Chooser.app")
guard Bundle(url: app)?.bundleIdentifier == "dk.lvc.browserchooser" else {
    fputs("Install Browser Chooser in /Applications first.\n", stderr)
    exit(1)
}

let workspace = NSWorkspace.shared
let previous = workspace.urlForApplication(toOpen: probeURL)
print("Previous mailto handler: \(previous?.path ?? "none")")

DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
    fputs("Timed out waiting for macOS to change the mailto handler.\n", stderr)
    exit(124)
}

workspace.setDefaultApplication(at: app, toOpenURLsWithScheme: "mailto") { error in
    if let error {
        fputs("mailto: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        let current = workspace.urlForApplication(toOpen: probeURL)
        print("Current mailto handler: \(current?.path ?? "none")")
        if current != app {
            fputs("macOS did not confirm Browser Chooser as the mailto handler.\n", stderr)
            exit(1)
        }
        if let previous, previous != app {
            print("To restore \(previous.path): open Mail > Settings > General > Default email reader.")
        }
        exit(0)
    }
}
RunLoop.main.run()
