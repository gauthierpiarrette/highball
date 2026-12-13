import Darwin
import Foundation

/// Serializes changes to the bundles and the maps a running Steam client can read.
public actor SteamGameIdentity {
    public static let shared = SteamGameIdentity()
    private let fm = FileManager.default

    public func prepare(_ game: SteamGame, in bottle: Bottle, engine: InstalledEngine) throws {
        guard game.appid > 0 else { return }
        guard engine.manifest.nativeGameIdentity == true, !engine.manifest.isNativeARM64 else {
            try clear(in: bottle.url)
            return
        }
        let root = bottle.url.appending(path: "highball-identities", directoryHint: .isDirectory)
        guard let steamRoot = SteamLibrary.steamRoot(of: bottle), !game.installdir.isEmpty else {
            try clear(game.appid, in: root)
            return
        }
        let folder = game.installFolder ?? steamRoot.appending(path: "steamapps/common/\(game.installdir)")
        do {
            let info = try SteamAppInfo.read(steamRoot.appending(path: "appcache/appinfo.vdf"), only: [game.appid])[game.appid]
            let paths = Self.launchPaths(info?.windowsLaunchExecutables ?? [], in: folder)
            guard !paths.isEmpty else { try clear(game.appid, in: root); return }
            let unix = engine.engineDir.appending(path: "lib/wine/\(engine.manifest.unixLibDir)")
            try publish(appid: game.appid, name: game.name, paths: paths, root: root, unix: unix)
        } catch {
            // A partially prepared identity must not direct Steam to an old loader.
            try removeMap(game.appid, in: root)
            throw error
        }
    }

    /// Dock uses the bundle filename for the game name. The app ID remains stable across renames.
    func publish(appid: Int, name: String, paths: [String], root: URL, unix: URL) throws {
        let key = "steam-\(appid)"
        let container = root.appending(path: key, directoryHint: .isDirectory)
        try ensureDirectory(root)
        try ensureDirectory(container)
        let bundleName = MacAppStub.appName(for: name) + ".app"
        guard !bundleName.contains("\n"), !bundleName.contains("\r") else { throw HighballError.invalid("Invalid game bundle name") }
        let destination = container.appending(path: bundleName, directoryHint: .isDirectory)
        let map = root.appending(path: key + ".paths")
        let existing = type(of: destination) != nil
        if existing && !owns(destination, appid: appid) { throw CocoaError(.fileWriteFileExists) }
        let mapping = ([bundleName] + paths).joined(separator: "\n") + "\n"
        let sameMap = type(of: map) == .typeRegular && (try? String(contentsOf: map, encoding: .utf8)) == mapping
        // Finder can remove a bundle while its map survives. Recreate it when the existing map
        // is exactly what Steam's current appinfo calls for, without replacing that file.
        if type(of: map) != nil && !sameMap && !ownsMap(appid, root: root) { throw CocoaError(.fileWriteFileExists) }

        let source = unix.appending(path: "wine")
        let ntdll = unix.appending(path: "ntdll.so")
        guard fm.fileExists(atPath: ntdll.path) else { throw HighballError.missing(ntdll.path) }
        let digest = try EngineStore().sha256(of: source)
        let plist = identityPlist(destination)
        let current = existing && plist?["HighballEngineLoaderSHA256"] as? String == digest
            && plist?["LSUIElement"] as? Bool == true && plist?["CFBundleDisplayName"] as? String == name
            && (try? fm.destinationOfSymbolicLink(atPath: destination.appending(path: "Contents/MacOS/ntdll.so").path)) == ntdll.path
            && (try? Shell.run("/usr/bin/codesign", ["--verify", destination.path])) != nil
        if !current {
            let staging = container.appending(path: ".highball-\(UUID().uuidString)", directoryHint: .isDirectory)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: staging) }
            let bundle = staging.appending(path: bundleName)
            let contents = bundle.appending(path: "Contents")
            let macOS = contents.appending(path: "MacOS")
            try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: macOS.appending(path: "wine"))
            try fm.createSymbolicLink(at: macOS.appending(path: "ntdll.so"), withDestinationURL: ntdll)
            var info: [String: Any] = [
                "CFBundleExecutable": "wine", "CFBundleIdentifier": "app.highball.game.steam.\(appid)",
                "CFBundleName": name, "CFBundleDisplayName": name, "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
                "LSApplicationCategoryType": "public.app-category.games", "LSUIElement": true,
                "HighballEngineLoaderSHA256": digest,
                "NSMicrophoneUsageDescription": "This Windows game can use the microphone for voice chat.",
                "NSLocalNetworkUsageDescription": "This Windows game can use the local network for multiplayer."
            ]
            if let png = paths.lazy.compactMap({ PEIcon.png(from: URL(fileURLWithPath: $0)) }).first {
                let input = staging.appending(path: "icon.png")
                let resources = contents.appending(path: "Resources")
                try fm.createDirectory(at: resources, withIntermediateDirectories: true)
                if (try? png.write(to: input)) != nil,
                   (try? MacAppStub.makeIcon(from: input, to: resources.appending(path: "GameIcon.icns"))) != nil {
                    info["CFBundleIconFile"] = "GameIcon.icns"
                }
            }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
            try Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", bundle.path])
            try Shell.run("/usr/bin/codesign", ["--verify", bundle.path])
            if existing {
                guard owns(destination, appid: appid) else { throw CocoaError(.fileWriteFileExists) }
                _ = try fm.replaceItemAt(destination, withItemAt: bundle, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: bundle, to: destination)
            }
        }
        if !sameMap { try mapping.write(to: map, atomically: true, encoding: .utf8) }
        try pruneBundles(appid, container: container, keeping: bundleName)
    }

    public func clear(in prefix: URL) throws {
        let root = prefix.appending(path: "highball-identities", directoryHint: .isDirectory)
        guard type(of: root) == .typeDirectory else { return }
        for item in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let key = item.deletingPathExtension().lastPathComponent
            guard key.hasPrefix("steam-"), let id = Int(key.dropFirst(6)), id > 0, key == "steam-\(id)" else { continue }
            try clear(id, in: root)
        }
    }

    /// Only remove an uninstalled game's identity when its original Steam library is readable.
    /// An unplugged disk, or an ACF Steam is still writing, can also omit a game from the scan.
    public func pruneUninstalled(in bottle: Bottle, installed: Set<Int>) throws {
        let root = bottle.url.appending(path: "highball-identities", directoryHint: .isDirectory)
        guard type(of: root) == .typeDirectory, let steam = SteamLibrary.steamRoot(of: bottle) else { return }
        let libraries = SteamLibrary.libraryFolders(steamRoot: steam, bottleURL: bottle.url)
        for map in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where map.pathExtension == "paths" {
            let key = map.deletingPathExtension().lastPathComponent
            guard key.hasPrefix("steam-"), let id = Int(key.dropFirst(6)), key == "steam-\(id)", !installed.contains(id),
                  ownsMap(id, root: root) else { continue }
            let paths = try String(contentsOf: map, encoding: .utf8).split(separator: "\n").dropFirst()
            for library in libraries {
                let steamapps = library.appending(path: "steamapps")
                let common = steamapps.appending(path: "common").resolvingSymlinksInPath().standardizedFileURL.path + "/"
                guard paths.contains(where: { $0.hasPrefix(common) }),
                      let files = try? fm.contentsOfDirectory(atPath: steamapps.path),
                      !files.contains("appmanifest_\(id).acf") else { continue }
                try clear(id, in: root)
                break
            }
        }
    }

    private func clear(_ appid: Int, in root: URL) throws {
        guard type(of: root) == .typeDirectory else { return }
        try removeMap(appid, in: root)
        let container = root.appending(path: "steam-\(appid)", directoryHint: .isDirectory)
        guard type(of: container) == .typeDirectory else { return }
        try pruneBundles(appid, container: container, keeping: nil)
        // rmdir only removes an empty directory, including if another file was just added.
        _ = rmdir(container.path)
    }

    private func removeMap(_ id: Int, in root: URL) throws {
        guard type(of: root) == .typeDirectory, ownsMap(id, root: root) else { return }
        try fm.removeItem(at: root.appending(path: "steam-\(id).paths"))
    }

    private func ownsMap(_ id: Int, root: URL) -> Bool {
        let container = root.appending(path: "steam-\(id)")
        let map = root.appending(path: "steam-\(id).paths")
        guard type(of: container) == .typeDirectory, type(of: map) == .typeRegular,
              let text = try? String(contentsOf: map, encoding: .utf8) else { return false }
        let lines = text.split(separator: "\n")
        guard let name = lines.first, !name.contains("/"), name.hasSuffix(".app"), lines.count >= 2,
              lines.dropFirst().allSatisfy({ $0.hasPrefix("/") && $0.lowercased().hasSuffix(".exe") }) else { return false }
        return owns(container.appending(path: String(name)), appid: id)
    }

    private func pruneBundles(_ id: Int, container: URL, keeping: String?) throws {
        for app in try fm.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
            where app.lastPathComponent != keeping && owns(app, appid: id) {
            try fm.removeItem(at: app)
        }
    }

    private func owns(_ app: URL, appid: Int) -> Bool {
        guard app.pathExtension == "app", type(of: app) == .typeDirectory,
              let plist = identityPlist(app),
              type(of: app.appending(path: "Contents/MacOS")) == .typeDirectory,
              type(of: app.appending(path: "Contents/MacOS/wine")) == .typeRegular,
              type(of: app.appending(path: "Contents/MacOS/ntdll.so")) == .typeSymbolicLink else { return false }
        return plist["CFBundleIdentifier"] as? String == "app.highball.game.steam.\(appid)"
            && plist["CFBundleExecutable"] as? String == "wine" && plist["CFBundlePackageType"] as? String == "APPL"
    }

    private func identityPlist(_ app: URL) -> [String: Any]? {
        let contents = app.appending(path: "Contents")
        let file = contents.appending(path: "Info.plist")
        guard type(of: contents) == .typeDirectory, type(of: file) == .typeRegular,
              let data = try? Data(contentsOf: file) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    private func type(of url: URL) -> FileAttributeType? { (try? fm.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType }

    private func ensureDirectory(_ url: URL) throws {
        if let existing = type(of: url) {
            guard existing == .typeDirectory else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
    }

    static func launchPaths(_ names: [String], in folder: URL) -> [String] {
        // Match Wine's realpath(3), including Darwin aliases such as /tmp and /private/tmp.
        func canonicalPath(_ url: URL) -> String? {
            guard let path = realpath(url.path, nil) else { return nil }
            defer { free(path) }
            return String(cString: path)
        }
        guard let base = canonicalPath(folder) else { return [] }
        let directory = URL(fileURLWithPath: base, isDirectory: true)
        return Set(names.compactMap { name -> String? in
            let relative = name.replacingOccurrences(of: "\\", with: "/")
            guard relative.lowercased().hasSuffix(".exe"), !relative.hasPrefix("/"), !relative.contains(":"),
                  !relative.split(separator: "/").contains("..") else { return nil }
            var isDirectory: ObjCBool = false
            guard let candidate = canonicalPath(directory.appending(path: relative)),
                  candidate.hasPrefix(base + "/"), candidate.utf8.count < Int(PATH_MAX),
                  !candidate.contains("\n"), !candidate.contains("\r"),
                  FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
            return candidate
        }).sorted()
    }
}
