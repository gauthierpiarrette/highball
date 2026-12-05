import Darwin
import SwiftUI

struct CommandLineToolSettings: View {
    @State private var busy = false
    @State private var installedLink: URL?
    @State private var message: String?
    @State private var askingToAddPath = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Use the highball command in Terminal or a frontend like ES-DE."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(L("Install Command-Line Tool")) {
                    perform {
                        installedLink = try await Task.detached { try CommandLineToolInstaller.install() }.value
                    }
                }
                if installedLink != nil {
                    Button(L("Add to Terminal PATH…")) { askingToAddPath = true }
                }
            }
            if let installedLink {
                Text(String(format: L("Installed at %@."), installedLink.path))
                    .font(.callout).textSelection(.enabled)
            }
            if let message {
                Text(message).font(.callout).textSelection(.enabled)
            }
        }
        .disabled(busy)
        .alert(L("Add Highball to Terminal PATH?"), isPresented: $askingToAddPath) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Add to PATH")) {
                perform {
                    try await Task.detached { try CommandLineToolInstaller.addToZshPath() }.value
                    message = L("Open a new Terminal window and run highball --help.")
                }
            }
        } message: {
            Text(L("Highball will add ~/.local/bin to ~/.zprofile for new zsh login shells."))
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { message = error.localizedDescription }
        }
    }
}

enum CommandLineToolInstaller {
    static func install() throws -> URL {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app",
              let executable = bundle.executableURL,
              try bundle.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
            throw InstallError.copyApp
        }

        let manager = FileManager.default
        let directory = manager.homeDirectoryForCurrentUser.appending(path: ".local/bin", directoryHint: .isDirectory)
        let link = directory.appending(path: "highball")
        if let destination = try? manager.destinationOfSymbolicLink(atPath: link.path) {
            guard destination == executable.path else { throw InstallError.occupied(link) }
            return link
        }
        guard !manager.fileExists(atPath: link.path) else { throw InstallError.occupied(link) }

        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: executable)
        return link
    }

    static func addToZshPath() throws {
        let profile = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".zprofile")
        let fd = open(profile.path, O_RDWR | O_APPEND | O_CREAT | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw InstallError.invalidProfile }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        // Keep any existing profile bytes and append the block at most once.
        let contents = try handle.readToEnd() ?? Data()
        let setup = Data("""
            # Highball command-line tool
            case ":$PATH:" in
                *":$HOME/.local/bin:"*) ;;
                *) export PATH="${PATH:+$PATH:}$HOME/.local/bin" ;;
            esac

            """.utf8)
        guard contents.range(of: setup) == nil else { return }
        try handle.write(contentsOf: contents.isEmpty ? setup : Data([0x0A]) + setup)
    }

    private enum InstallError: LocalizedError {
        case copyApp
        case occupied(URL)
        case invalidProfile

        var errorDescription: String? {
            switch self {
            case .copyApp:
                L("Copy Highball to Applications and open that copy before installing the command-line tool.")
            case .occupied(let link):
                String(format: L("A file already exists at %@. Move it before installing this copy."), link.path)
            case .invalidProfile:
                L("Highball can add to PATH when ~/.zprofile is a regular file.")
            }
        }
    }
}
