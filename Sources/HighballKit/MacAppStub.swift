import Foundation

/// "Make a Mac app": a real, tiny app bundle in the chosen folder, named after the game,
/// with its cover as the icon, whose only job is to open one play URL and exit. Locally created,
/// ad-hoc signed with the system's codesign, so it has a stable identity and no quarantine flag.
/// Nothing touches the Dock's preferences: the person drags it there like any app (UX plan §3.9).
public enum MacAppStub {
    public static func folder() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Highball", directoryHint: .isDirectory)
    }

    /// A file-system-safe app name from a title ("Portal 2" -> "Portal 2", "Half-Life: Alyx" -> "Half-Life Alyx").
    public static func appName(for title: String) -> String {
        let cleaned = title.replacingOccurrences(of: "[/:\\\\]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Highball game" : String(cleaned.prefix(60))
    }

    public static func infoPlist(appName: String, bundleID: String, libraryID: String? = nil) -> String {
        // A title is text, not markup: "Mount & Blade II" left a bare ampersand in the plist,
        // which plutil rejects and macOS cannot read the app's name or executable from.
        let owner = libraryID.map { "<key>HighballShortcutLibraryID</key><string>\(xmlEscaped($0))</string>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleExecutable</key><string>launch</string>
          <key>CFBundleIdentifier</key><string>\(xmlEscaped(bundleID))</string>
          <key>CFBundleName</key><string>\(xmlEscaped(appName))</string>
          <key>CFBundleDisplayName</key><string>\(xmlEscaped(appName))</string>
          <key>CFBundlePackageType</key><string>APPL</string>
          <key>CFBundleShortVersionString</key><string>1.0</string>
          <key>CFBundleVersion</key><string>1</string>
          <key>CFBundleIconFile</key><string>icon</string>
          <key>LSMinimumSystemVersion</key><string>14.0</string>
          <key>LSUIElement</key><true/>
          \(owner)
        </dict></plist>
        """
    }

    /// The launcher: opens the play URL and exits. `open` hands the URL to Highball whether it
    /// is running or not; `-g` keeps Highball in the background so the game, not the library,
    /// is what comes to the front (issue #53).
    /// The URL sits in single quotes: a play link keeps `$` unescaped, so in double quotes sh
    /// expanded part of an environment's name ("Cash$$" opened a link naming sh's process id).
    public static func launchScript(url: URL) -> String {
        "#!/bin/sh\nexec /usr/bin/open -g \(shellQuoted(url.absoluteString))\n"
    }

    static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func xmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    public static func bundleID(for libraryID: String) -> String {
        let safe = libraryID.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
        return "app.highball.stub.\(safe)"
    }

    public struct Shortcut: Sendable {
        public let libraryID: String
        public let app: URL
    }

    /// Search the chosen folder first. Existing shortcuts stay in their original folder.
    public static func index(in folders: [URL], currentPins: Set<String> = []) -> [String: Shortcut] {
        var shortcuts: [String: Shortcut] = [:]
        for folder in folders {
            let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
            for app in apps {
                if let id = libraryID(of: app), shortcuts[id] == nil {
                    shortcuts[id] = Shortcut(libraryID: id, app: app)
                }
            }
        }
        // Renaming a bottle changes the pin's library ID but keeps its UUID (#753). A copied
        // bottle can keep the same UUID too: only alias a unique live pin to a unique owner.
        let owners = uniquePins(shortcuts.keys)
        for (uuid, id) in uniquePins(currentPins) where shortcuts[id] == nil {
            if let owner = owners[uuid] { shortcuts[id] = shortcuts[owner] }
        }
        return shortcuts
    }

    private static func uniquePins(_ ids: some Sequence<String>) -> [UUID: String] {
        var groups: [UUID: [String]] = [:]
        for id in ids {
            if case let .pin(_, uuid)? = PlayLink.Target(libraryID: id) { groups[uuid, default: []].append(id) }
        }
        return groups.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    private static func libraryID(of app: URL) -> String? {
        guard app.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              let values = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false,
              let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let bundle = plist["CFBundleIdentifier"] as? String, bundle.hasPrefix("app.highball.stub."),
              plist["CFBundleExecutable"] as? String == "launch" else { return nil }
        let owner = plist["HighballShortcutLibraryID"] as? String ?? legacyLibraryID(of: app)
        guard let owner, bundle == bundleID(for: owner) else { return nil }
        return owner
    }

    /// Old stubs identify the exact game only in their play link. Read the script formats
    /// Highball shipped. Two library IDs can have the same sanitized bundle identifier.
    private static func legacyLibraryID(of app: URL) -> String? {
        let prefix = "#!/bin/sh\nexec /usr/bin/open "
        guard let script = try? String(contentsOf: app.appending(path: "Contents/MacOS/launch"), encoding: .utf8),
              script.hasPrefix(prefix) else { return nil }
        var arguments = script.dropFirst(prefix.count)
        if arguments.hasPrefix("-g ") { arguments = arguments.dropFirst(3) }
        let argument = arguments.trimmingCharacters(in: .newlines)
        guard let quote = argument.first, quote == argument.last, quote == "\"" || quote == "'" else { return nil }
        let raw = String(argument.dropFirst().dropLast())
        let link = quote == "'" ? raw.replacingOccurrences(of: "'\\''", with: "'") : raw
        return URL(string: link).flatMap(PlayLink.parse)?.target.libraryID
    }

    /// Moves the game's or launcher's own shortcut to the Trash (issue #97). Nothing else references it.
    @discardableResult
    public static func remove(libraryID: String, at app: URL) throws -> Bool {
        do {
            guard Self.libraryID(of: app) == libraryID else {
                // Finder may already have removed it. A different app at the same path must stay.
                _ = try FileManager.default.attributesOfItem(atPath: app.path)
                throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: app])
            }
            try FileManager.default.trashItem(at: app, resultingItemURL: nil)
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    /// Writes (or rewrites) the bundle and returns its location. The program icon or cover
    /// becomes its icon when sips and iconutil can convert it. The stub also works without one.
    @discardableResult
    public static func write(title: String, libraryID: String, url: URL, cover: URL?, icon: URL? = nil,
                             in folder: URL = folder(), otherFolders: [URL] = [], currentPins: Set<String> = []) throws -> URL {
        let fm = FileManager.default
        let existing = index(in: [folder] + otherFolders, currentPins: currentPins)[libraryID]
        let folder = existing?.app.deletingLastPathComponent() ?? folder
        var isDirectory: ObjCBool = false
        if folder.standardizedFileURL.path == Self.folder().standardizedFileURL.path {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: folder])
        }
        let name = appName(for: title)
        var destination = folder.appending(path: "\(name).app", directoryHint: .isDirectory)
        if let existing { destination = existing.app }
        else {
            var n = 2
            while fm.fileExists(atPath: destination.path) || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil {
                destination = folder.appending(path: "\(name) \(n).app", directoryHint: .isDirectory)
                n += 1
            }
        }
        let staging = folder.appending(path: ".highball-shortcut-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let app = staging.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        try fm.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
        try infoPlist(appName: name, bundleID: bundleID(for: libraryID), libraryID: libraryID).write(to: contents.appending(path: "Info.plist"), atomically: true, encoding: .utf8)
        let script = contents.appending(path: "MacOS/launch")
        try launchScript(url: url).write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        // The program's own icon when it has one (item 8), else the cover cropped square.
        if let icon { try? makeIcon(from: icon, to: contents.appending(path: "Resources/icon.icns")) }
        else if let cover { try? makeIcon(from: cover, to: contents.appending(path: "Resources/icon.icns")) }
        // Ad-hoc signature: a stable identity for macOS, no certificate needed for a local file.
        _ = try? Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        if let existing {
            guard Self.libraryID(of: destination) == existing.libraryID else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination])
            }
            _ = try fm.replaceItemAt(destination, withItemAt: app, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: app, to: destination)
        }
        return destination
    }

    /// Cover to .icns through the system's own tools; a square crop at 512 and the standard set.
    static func makeIcon(from cover: URL, to icns: URL) throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "hb-icon-\(UUID().uuidString)")
        let iconset = work.appending(path: "icon.iconset", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let base = work.appending(path: "base.png")
        try Shell.run("/usr/bin/sips", ["-s", "format", "png", "-Z", "1024", cover.path, "--out", base.path])
        // Square it: sips crops from the center when both dimensions are given.
        try Shell.run("/usr/bin/sips", ["-c", "1024", "1024", base.path, "--out", base.path])
        for (size, name) in [(16, "icon_16x16"), (32, "icon_16x16@2x"), (32, "icon_32x32"), (64, "icon_32x32@2x"),
                             (128, "icon_128x128"), (256, "icon_128x128@2x"), (256, "icon_256x256"), (512, "icon_256x256@2x"),
                             (512, "icon_512x512"), (1024, "icon_512x512@2x")] {
            try Shell.run("/usr/bin/sips", ["-z", String(size), String(size), base.path, "--out", iconset.appending(path: "\(name).png").path])
        }
        try Shell.run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", icns.path])
    }
}
