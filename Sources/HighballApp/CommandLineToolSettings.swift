import SwiftUI

struct CommandLineToolSettings: View {
    @State private var installing = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Use the highball command in Terminal or a frontend like ES-DE. macOS may ask for administrator approval."))
                .font(.callout).foregroundStyle(.secondary)
            Button(L("Install Command-Line Tool")) {
                installing = true
                message = nil
                Task {
                    defer { installing = false }
                    do {
                        let installed = try await Task.detached { try CommandLineToolInstaller.install() }.value
                        if installed {
                            message = L("Installed at /usr/local/bin/highball. Run highball --help in Terminal.")
                        }
                    } catch {
                        message = error.localizedDescription
                    }
                }
            }
            .disabled(installing)
            if let message {
                Text(message).font(.callout).textSelection(.enabled)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }
}

enum CommandLineToolInstaller {
    static func install() throws -> Bool {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app",
              let executable = bundle.executableURL,
              try bundle.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
            throw InstallError.copyApp
        }

        let manager = FileManager.default
        let directory = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        let link = directory.appending(path: "highball")
        if let destination = try? manager.destinationOfSymbolicLink(atPath: link.path) {
            guard destination == executable.path else { throw InstallError.occupied }
            return true
        }
        guard !manager.fileExists(atPath: link.path) else { throw InstallError.occupied }

        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: link, withDestinationURL: executable)
            return true
        } catch let error as CocoaError where error.code == .fileWriteNoPermission {
            return try installWithAdministratorApproval(executable: executable)
        }
    }

    private static func installWithAdministratorApproval(executable: URL) throws -> Bool {
        // The only variable shell argument is quoted by AppleScript. Check the destination
        // again after authorization and use ln without force to preserve any existing entry.
        let script = """
            on run argv
                set targetPath to quoted form of item 1 of argv
                try
                    do shell script "set -e; /bin/mkdir -p /usr/local/bin; " & ¬
                        "test ! -e /usr/local/bin/highball; test ! -L /usr/local/bin/highball; " & ¬
                        "/bin/ln -sh " & targetPath & " /usr/local/bin/highball" with administrator privileges
                on error number -128
                    return "cancelled"
                end try
            end run
            """
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, executable.path]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw InstallError.authorization(result) }
        return result != "cancelled"
    }

    private enum InstallError: LocalizedError {
        case copyApp
        case occupied
        case authorization(String)

        var errorDescription: String? {
            switch self {
            case .copyApp:
                L("Copy Highball to Applications and open that copy before installing the command-line tool.")
            case .occupied:
                L("A file already exists at /usr/local/bin/highball. Move it before installing this copy.")
            case .authorization(let detail):
                String(format: L("The command-line tool could not be installed. %@"), detail)
            }
        }
    }
}
