import Foundation

/// Per-executable Mac driver policy, read by Wine when the game process starts.
public enum NativeGameWindow: String, CaseIterable, Codable, Sendable {
    case standard = "n"
    case native = "y"
    case freeCursor = "free"

    static let valueName = "NativeGameWindow"

    static func registryPath(for executable: URL) -> String {
        "Software\\Wine\\AppDefaults\\\(executable.lastPathComponent)\\Mac Driver"
    }

    public static func configured(in bottle: Bottle, executable: URL) -> Self? {
        guard let text = try? String(contentsOf: bottle.url.appending(path: "user.reg"), encoding: .utf8) else { return nil }
        return mode(userReg: text, executable: executable)
    }

    public static func hasLegacyOverrides(in bottle: Bottle) -> Bool {
        guard let data = try? Data(contentsOf: bottle.url.appending(path: "user.reg"), options: .mappedIfSafe),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.range(of: #""NativeGameWindow"="(?:y|free)""#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func mode(userReg: String, executable: URL) -> Self? {
        let value = RegistryText.value(in: userReg, key: registryPath(for: executable), name: valueName)
        return Self.allCases.first { value?.lowercased() == "\"\($0.rawValue)\"" }
    }

    static func read(userReg: String, executable: URL) -> Self { mode(userReg: userReg, executable: executable) ?? .standard }

    public func write(in runner: WineRunner, executable: URL) async throws {
        try await NativeWindowSettings.shared.apply(self, executable: executable, in: runner)
    }
}

/// A previous version wrote only the Wine value. Its unmarked settings can be reset explicitly,
/// but cannot be distinguished from settings the player added with regedit.
actor NativeWindowSettings {
    static let shared = NativeWindowSettings()
    typealias Command = @Sendable ([String]) async throws -> (Int32, String)

    struct Receipt: Codable {
        let written: NativeGameWindow
        let previous: NativeGameWindow?
        var replacing: NativeGameWindow?
    }
    private struct Ledger: Codable {
        let format: String
        var entries: [String: Receipt]
    }

    // The app and CLI can reconcile the same prefix at once. Lock its directory so no lock
    // file can be replaced during an atomic ledger write, and neither process loses an entry.
    private func withLock(in prefix: URL, _ operation: () async throws -> Void) async throws {
        let fd = open(prefix.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await operation()
    }

    func apply(_ value: NativeGameWindow, executable: URL, in runner: WineRunner) async throws {
        try await set(value, executable: executable.lastPathComponent, prefix: runner.bottle.url, command: Self.command(runner))
    }

    func set(_ value: NativeGameWindow, executable: String, prefix: URL, command: @escaping Command) async throws {
        try await withLock(in: prefix) {
            guard Self.valid(executable) else { throw HighballError.invalid("Invalid executable name") }
            let name = executable.lowercased()
            var ledger = try Self.load(prefix)
            let current = try await Self.query(name, command)
            let prior = ledger.entries[name]
            if let current, NativeGameWindow(rawValue: current) == nil {
                throw HighballError.invalid("The existing NativeGameWindow registry value is not a Highball window mode.")
            }
            if value == .standard {
                if current != nil { try await Self.write(nil, name: name, command) }
                if prior != nil {
                    ledger.entries.removeValue(forKey: name)
                    try Self.save(ledger, prefix: prefix)
                }
                return
            }
            if current == value.rawValue { return }
            let replacing = prior.flatMap { $0.written.rawValue == current ? $0.written : nil }
            let previous = replacing != nil ? prior?.previous : current.flatMap(NativeGameWindow.init(rawValue:))
            // Record the intended write first, so quitting between the disk and registry writes
            // cannot leave an untracked opt-in. Cleanup always compares the live value first.
            ledger.entries[name] = Receipt(written: value, previous: previous, replacing: replacing)
            try Self.save(ledger, prefix: prefix)
            do { try await Self.write(value, name: name, command) }
            catch {
                ledger.entries[name] = prior
                try Self.save(ledger, prefix: prefix)
                throw error
            }
            if replacing != nil {
                ledger.entries[name]?.replacing = nil
                try Self.save(ledger, prefix: prefix)
            }
        }
    }

    func clear(in runner: WineRunner) async throws {
        try await clear(prefix: runner.bottle.url, command: Self.command(runner))
    }

    func clear(prefix: URL, command: @escaping Command) async throws {
        // A stock prefix has no ledger. In particular, never start Wine just to probe it.
        guard FileManager.default.fileExists(atPath: Self.file(prefix).path) else { return }
        try await withLock(in: prefix) {
            var ledger = try Self.load(prefix)
            for (name, entry) in ledger.entries {
                guard Self.valid(name) else { throw HighballError.invalid("Invalid managed window entry") }
                if let current = try await Self.query(name, command),
                   current == entry.written.rawValue || current == entry.replacing?.rawValue {
                    try await Self.write(entry.previous, name: name, command)
                }
                ledger.entries.removeValue(forKey: name)
                try Self.save(ledger, prefix: prefix)
            }
        }
    }

    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    private static let format = "highball-native-window-settings-v1"
    private static func file(_ prefix: URL) -> URL { prefix.appending(path: ".highball-native-window-settings.json") }

    private static func load(_ prefix: URL) throws -> Ledger {
        let url = file(prefix)
        do {
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Ledger(format: format, entries: [:])
        }
        let ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url))
        guard ledger.format == format else { throw HighballError.invalid("Unknown managed window settings format") }
        return ledger
    }

    private static func save(_ ledger: Ledger, prefix: URL) throws {
        if ledger.entries.isEmpty { try FileManager.default.removeItem(at: file(prefix)) }
        else { try JSONEncoder().encode(ledger).write(to: file(prefix), options: .atomic) }
    }

    private static func command(_ runner: WineRunner) -> Command {
        { arguments in
            let result = try await runner.run(["reg"] + arguments, renderer: .wined3d, label: "reg")
            return (result.exitStatus, try String(contentsOf: result.log, encoding: .utf8))
        }
    }

    private static func key(_ name: String) -> String {
        "HKCU\\" + NativeGameWindow.registryPath(for: URL(fileURLWithPath: name))
    }

    private static func query(_ name: String, _ command: Command) async throws -> String? {
        let (status, output) = try await command(["query", key(name), "/v", NativeGameWindow.valueName])
        if status == 1 { return nil } // reg.exe reports a missing key or value.
        guard status == 0 else { throw HighballError.processFailed(command: "reg query", status: status, output: output) }
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, fields[0].lowercased() == NativeGameWindow.valueName.lowercased() else { continue }
            guard fields[1] == "REG_SZ" else { return "<other registry type>" }
            return fields[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        throw HighballError.invalid("Wine returned no readable NativeGameWindow value.")
    }

    private static func write(_ value: NativeGameWindow?, name: String, _ command: Command) async throws {
        let arguments = value.map { ["add", key(name), "/v", NativeGameWindow.valueName, "/t", "REG_SZ", "/d", $0.rawValue, "/f"] }
            ?? ["delete", key(name), "/v", NativeGameWindow.valueName, "/f"]
        let (status, output) = try await command(arguments)
        guard status == 0 else { throw HighballError.processFailed(command: "reg " + arguments[0], status: status, output: output) }
    }
}
