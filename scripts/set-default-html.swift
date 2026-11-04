import AppKit
import UniformTypeIdentifiers

let usage = "Usage: swift scripts/set-default-html.swift [--check | --apply]"
let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments {
case [], ["--check"]:
    let current = NSWorkspace.shared.urlForApplication(toOpen: UTType.html)
    print("HTML files currently open with: \(current?.path ?? "none")")
    print("To use Browser Chooser: swift scripts/set-default-html.swift --apply")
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
let previous = workspace.urlForApplication(toOpen: UTType.html)
print("Previous HTML opener: \(previous?.path ?? "none")")

DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
    fputs("Timed out waiting for macOS to change the HTML file handler.\n", stderr)
    exit(124)
}

workspace.setDefaultApplication(at: app, toOpen: UTType.html) { error in
    if let error {
        fputs("HTML handler: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        let current = workspace.urlForApplication(toOpen: UTType.html)
        print("Current HTML opener: \(current?.path ?? "none")")
        if current != app {
            fputs("macOS did not confirm Browser Chooser as the HTML file handler.\n", stderr)
            exit(1)
        }
        if let previous, previous != app {
            print("To restore \(previous.path): select an HTML file in Finder, choose Get Info > Open with > \(previous.lastPathComponent) > Change All.")
        }
        exit(0)
    }
}
RunLoop.main.run()
