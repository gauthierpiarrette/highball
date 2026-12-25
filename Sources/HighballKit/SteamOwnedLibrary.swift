import Foundation

/// A game the signed-in Steam account owns, installed or not.
public struct OwnedSteamGame: Sendable, Hashable {
    public let appid: Int
    public let name: String
    /// The client's own copies of the artwork in librarycache, when it has them.
    public var localCapsule: URL? = nil
    public var localHeader: URL? = nil
    /// appinfo's `common.oslist` names macOS. Not proof of a Mac build that still runs (Portal's
    /// 32-bit one is still listed), only which games are worth asking the store about (MacFlagStore).
    public var listsMac = false
    /// What appinfo says about the Mac build: 64-bit, 32-bit only, or none (MacAppInfoBuild).
    public var macBuild: MacAppInfoBuild = .absent
    /// When the game first appeared in this Steam's library: when the client made its
    /// librarycache folder (SteamAccounts.earlyArrivals).
    public var cachedAt: Date? = nil
    /// appinfo's `ufs` gives the game room in Steam Cloud, which Steam syncs per account.
    public var steamCloud = false

    public init(appid: Int, name: String, localCapsule: URL? = nil, localHeader: URL? = nil, listsMac: Bool = false,
                macBuild: MacAppInfoBuild = .absent, steamCloud: Bool = false, cachedAt: Date? = nil) {
        self.appid = appid; self.name = name; self.localCapsule = localCapsule; self.localHeader = localHeader
        self.listsMac = listsMac; self.macBuild = macBuild; self.steamCloud = steamCloud; self.cachedAt = cachedAt
    }

    /// Local art first: newer apps keep theirs at hashed store paths, so the fixed CDN name
    /// 404s (BALL x PIT, 2062430, checked 2026-09-25) while the client already has the file.
    public var capsuleImage: URL { localCapsule ?? URL(string: "https://cdn.akamai.steamstatic.com/steam/apps/\(appid)/library_600x900.jpg")! }
    public var headerImage: URL { localHeader ?? URL(string: "https://cdn.akamai.steamstatic.com/steam/apps/\(appid)/header.jpg")! }
}

/// The account's library, read from what the environment's own Windows Steam client keeps on
/// disk: no network, no credentials, no Web API key (highball#199).
///
/// - `appcache/librarycache/<appid>/` holds each library app's artwork. The client writes one
///   folder per app once it has loaded the library, so the folder names are the owned appids
///   (games, DLC, tools and soundtracks alike).
/// - Steam's binary app database (`appcache/appinfo/`, or `appcache/appinfo.vdf` before the client
///   of December 2026, see SteamAppInfo) gives each app's `common.type`, which keeps the games and
///   the demos, as Steam's own library does. Without demos, one installed on a drive that was then
///   unplugged dropped out of the library while games on the same drive stayed (highball#432).
///
/// Nothing is there before the first sign-in, which reads as an empty library, not an error.
public enum SteamOwnedLibrary {
    public static func games(in bottle: Bottle) -> [OwnedSteamGame] {
        guard let root = SteamLibrary.steamRoot(of: bottle) else { return [] }
        return games(steamRoot: root)
    }

    /// Cheap change check for a running client: the library fills in after sign-in, and the app
    /// database is rewritten as Steam learns about apps. Folder count plus the newest date among
    /// appinfo.vdf and the shards that replaced it (highball#951: with the file gone the date
    /// stayed 0 and a new purchase never showed).
    public static func signature(steamRoot: URL) -> String {
        let fm = FileManager.default
        let count = (try? fm.contentsOfDirectory(atPath: steamRoot.appending(path: "appcache/librarycache").path))?.count ?? 0
        let files = [steamRoot.appending(path: "appcache/appinfo.vdf")] + SteamAppInfo.shardFiles(steamRoot: steamRoot)
        let date = files.compactMap { (try? fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date)?.timeIntervalSince1970 }
            .max() ?? 0
        return "\(count)|\(date)"
    }

    /// The apps a package other than Steam's package 0 licenses, or nil when packageinfo.vdf has
    /// none to read. Package 0 is the license every account gets, and Steam makes a librarycache
    /// folder for its old demos too (Europa Universalis III Demo, Portal: First Slice, highball#791)
    /// while its own library leaves them out; a demo the player added comes with its own package.
    static func demosThePlayerAdded(steamRoot: URL) -> Set<Int>? {
        let packages = SteamPackageInfo.read(steamRoot: steamRoot)
        guard !packages.isEmpty else { return nil }
        return packages.filter { $0.id != 0 }.reduce(into: Set<Int>()) { $0.formUnion($1.appIDs) }
    }

    static func games(steamRoot: URL) -> [OwnedSteamGame] {
        let cache = steamRoot.appending(path: "appcache/librarycache")
        let owned = Set(((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []).compactMap(Int.init))
        guard !owned.isEmpty,
              let apps = try? SteamAppInfo.read(steamRoot: steamRoot, only: owned) else { return [] }
        // A demo of a game the account owns is left out: the game stands for it (highball#432,
        // Fireside Feelings and its demo both listed).
        let ownedGames = Set(owned.filter { apps[$0]?.type?.lowercased() == "game" })
        let addedDemos = demosThePlayerAdded(steamRoot: steamRoot)
        return owned.compactMap { appid in
            guard let app = apps[appid], ["game", "demo"].contains(app.type?.lowercased() ?? ""), let name = app.name else { return nil }
            if app.type?.lowercased() == "demo", let parent = app.parent, ownedGames.contains(parent) { return nil }
            if app.type?.lowercased() == "demo", let addedDemos, !addedDemos.contains(appid) { return nil }
            let folder = cache.appending(path: String(appid))
            let art = artwork(in: folder)
            return OwnedSteamGame(appid: appid, name: name, localCapsule: art["library_600x900.jpg"],
                                  localHeader: art["library_header.jpg"] ?? art["header.jpg"],
                                  listsMac: app.oslist?.lowercased().contains("macos") ?? false,
                                  macBuild: app.macBuild, steamCloud: app.steamCloudQuota > 0,
                                  cachedAt: try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

extension SteamOwnedLibrary {
    /// Artwork files in one app's librarycache folder, by name. The client keeps them either at
    /// the top or one level down in a folder named for the asset's hash.
    static func artwork(in folder: URL) -> [String: URL] {
        let fm = FileManager.default
        var found: [String: URL] = [:]
        for entry in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] {
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                for file in (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? [] where found[file.lastPathComponent] == nil {
                    found[file.lastPathComponent] = file
                }
            } else {
                found[entry.lastPathComponent] = entry   // top level wins over a hashed copy
            }
        }
        return found
    }
}

/// Reader for Steam's binary app database: `appcache/appinfo.vdf` (formats 28 and 29), and since
/// the client of December 2026 the 256 shards `appcache/appinfo/appinfo_00.vdf` to `_ff.vdf`
/// that replace it (format 0x2A, the Windows client from package 1797451042 and Steam for Mac
/// alike, highball#951). Only the fields the library needs are kept.
///
/// appinfo.vdf: magic, universe, (v29) the offset of a key-string table at the end of the file,
/// then per app: appid, size, info state, last updated, PICS token, text SHA-1, change number,
/// binary SHA-1, and a binary KeyValues tree whose root is `appinfo`. Type bytes: 0x00 object,
/// 0x01 string, 0x02 int32, 0x03 float, 0x07 uint64, 0x0A int64, 0x08 end of object. In v29
/// keys are int32 indexes into the string table; in v28 they're inline C strings.
///
/// A shard: a 44-byte header (magic, universe, the shard's number, the shard count, the app
/// count, the index's size, the key-string table's count and size, the data's size, 8 more
/// bytes), an index row per app (appid, offset into the data, size, then info state, change
/// number, last updated, PICS token and hashes), the key strings, then the data: per app its
/// binary SHA-1 and its KeyValues tree, keys as indexes into the shard's strings as in v29.
/// Read from Steam for Mac's shards on 2026-12-22 (270 apps, every entry ending where its row says).
public enum SteamAppInfo {
    public struct App: Sendable, Equatable {
        public var name: String?
        public var type: String?
        public var oslist: String?
        /// `common.osextended`: "macos64", "macosapplesilicon" and "macosnotarized" among others.
        public var osextended: String? = nil
        /// The `osarch` of each macOS launch entry under `config.launch`, "" for one naming none.
        public var macLaunchArchs: [String] = []
        /// The app's depots: the pieces Steam downloads, with their sizes (SteamDownloadSize).
        public var depots: [Depot] = []
        /// `ufs.quota`: the room the game has in Steam Cloud, 0 for a game Steam Cloud does not keep.
        public var steamCloudQuota: Int64 = 0
        /// `common.parent`: the full game a demo (or other child app) belongs to.
        public var parent: Int? = nil
        /// The `executable` of each launch entry under `config.launch` that Windows Steam can
        /// start (its oslist names Windows or nothing), in the entries' order and as Steam wrote
        /// it, relative to the install folder: the programs Play actually runs (GamePrograms).
        public var windowsLaunchExecutables: [String] = []

        public struct Depot: Sendable, Equatable {
            public let id: Int
            public var oslist = ""
            public var language = ""
            /// Set for a depot only some regions or editions get (low-violence, Steam China).
            public var restricted = false
            /// The DLC app whose purchase brings the depot, 0 for the game's own.
            public var dlcAppID = 0
            /// Installed and download size of the public branch's manifest, 0 when Steam's data has none.
            public var size: Int64 = 0
            public var download: Int64 = 0
        }

        public var macBuild: MacAppInfoBuild {
            MacAppInfoBuild(oslist: oslist, osextended: osextended, macLaunchArchs: macLaunchArchs)
        }
    }

    public struct ParseError: Error, CustomStringConvertible {
        public let message: String
        public var description: String { "Steam app database: \(message)" }
    }

    static let magic28: UInt32 = 0x0756_4428
    static let magic29: UInt32 = 0x0756_4429
    static let magicShard: UInt32 = 0x0756_442A

    public static func read(_ url: URL, only wanted: Set<Int>? = nil) throws -> [Int: App] {
        try parse(Data(contentsOf: url, options: .mappedIfSafe), only: wanted)
    }

    /// The app database of a Steam folder, sharded or not. The shards win over an appinfo.vdf an
    /// older client left beside them. A shard that doesn't read (Steam writing it right then) is
    /// skipped, the next library check reads it again; the error is thrown only when none reads.
    public static func read(steamRoot: URL, only wanted: Set<Int>? = nil) throws -> [Int: App] {
        let shards = shardFiles(steamRoot: steamRoot)
        guard !shards.isEmpty else { return try read(steamRoot.appending(path: "appcache/appinfo.vdf"), only: wanted) }
        var apps: [Int: App] = [:]
        var firstError: Error?
        var readAny = false
        for shard in shards {
            do {
                apps.merge(try read(shard, only: wanted)) { _, new in new }
                readAny = true
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if !readAny, let firstError { throw firstError }
        return apps
    }

    /// `appcache/appinfo/appinfo_<hex>.vdf`, in name order.
    static func shardFiles(steamRoot: URL) -> [URL] {
        let folder = steamRoot.appending(path: "appcache/appinfo")
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("appinfo_") && $0.pathExtension == "vdf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func parse(_ data: Data, only wanted: Set<Int>? = nil) throws -> [Int: App] {
        var r = Reader(bytes: [UInt8](data))
        let magic = try r.u32()
        if magic == magicShard { return try parseShard(r, only: wanted) }
        guard magic == magic28 || magic == magic29 else { throw ParseError(message: String(format: "unknown magic %08x", magic)) }
        _ = try r.u32()   // universe
        var strings: [String]?
        if magic == magic29 {
            var t = Reader(bytes: r.bytes, offset: Int(try r.i64()))
            strings = try (0..<Int(try t.u32())).map { _ in try t.cString() }
        }
        var apps: [Int: App] = [:]
        while true {
            let appid = Int(try r.u32())
            if appid == 0 { break }
            let size = Int(try r.u32())
            let end = r.offset + size
            defer { r.offset = end }
            if let wanted, !wanted.contains(appid) { continue }
            r.offset += 4 + 4 + 8 + 20 + 4 + 20
            apps[appid] = app(try r.object(strings))
        }
        return apps
    }

    /// One shard, `r` just past its magic (see the type's notes for the layout).
    static func parseShard(_ header: Reader, only wanted: Set<Int>?) throws -> [Int: App] {
        var r = header
        _ = try r.u32(); _ = try r.u32(); _ = try r.u32()   // universe, the shard's number, the shard count
        let count = Int(try r.u32()), indexSize = Int(try r.u32())
        let stringCount = Int(try r.u32()), stringSize = Int(try r.u32()), dataSize = Int(try r.u32())
        _ = try r.take(8)
        let indexStart = r.offset, stringStart = indexStart + indexSize, dataStart = stringStart + stringSize
        guard dataStart + dataSize <= r.bytes.count else { throw ParseError(message: "shard shorter than its header says") }
        guard count == 0 || (indexSize % count == 0 && indexSize / count >= 12) else {
            throw ParseError(message: "index of \(indexSize) bytes for \(count) apps")
        }
        let stride = count == 0 ? 0 : indexSize / count
        var t = Reader(bytes: r.bytes, offset: stringStart)
        let strings = try (0..<stringCount).map { _ in try t.cString() }
        guard t.offset <= dataStart else { throw ParseError(message: "key strings run into the data") }
        var apps: [Int: App] = [:]
        for i in 0..<count {
            var row = Reader(bytes: r.bytes, offset: indexStart + i * stride)
            let appid = Int(try row.u32()), offset = Int(try row.u32()), size = Int(try row.u32())
            if let wanted, !wanted.contains(appid) { continue }
            guard size >= 20, offset + size <= dataSize else { throw ParseError(message: "app \(appid) runs past the data") }
            var d = Reader(bytes: r.bytes, offset: dataStart + offset + 20)   // past the binary SHA-1
            apps[appid] = app(try d.object(strings))
        }
        return apps
    }

    /// The fields the library keeps, from one app's KeyValues tree.
    static func app(_ root: [String: Node]) -> App {
            let info = root["appinfo"]?.object ?? root
            let common = info["common"]?.object
            let macArchs = (info["config"]?.object?["launch"]?.object ?? [:]).values
                .compactMap { $0.object?["config"]?.object }
                .filter { ($0["oslist"]?.string ?? "").lowercased().contains("macos") }
                .map { $0["osarch"]?.string ?? "" }.sorted()
            // Entries are keyed "0", "1", ... and Steam offers them in that order.
            let windowsLaunch = (info["config"]?.object?["launch"]?.object ?? [:])
                .sorted { (Int($0.key) ?? .max, $0.key) < (Int($1.key) ?? .max, $1.key) }
                .compactMap { $0.value.object }
                .filter { entry in
                    let os = (entry["config"]?.object?["oslist"]?.string ?? "").lowercased()
                    return os.isEmpty || os.contains("windows")
                }
                .compactMap { $0["executable"]?.string }.filter { !$0.isEmpty }
            let depots = (info["depots"]?.object ?? [:]).compactMap { key, node -> App.Depot? in
                guard let id = Int(key), let o = node.object, o["sharedinstall"] == nil, o["depotfromapp"] == nil else { return nil }
                let config = o["config"]?.object ?? [:]
                let manifest = o["manifests"]?.object?["public"]?.object
                return App.Depot(id: id, oslist: config["oslist"]?.string ?? "", language: config["language"]?.string ?? "",
                                 restricted: config["lowviolence"]?.string == "1" || config["realm"] != nil,
                                 dlcAppID: Int(o["dlcappid"]?.string ?? "") ?? 0,
                                 size: Int64(manifest?["size"]?.string ?? "") ?? 0, download: Int64(manifest?["download"]?.string ?? "") ?? 0)
            }.sorted { $0.id < $1.id }
            return App(name: common?["name"]?.string, type: common?["type"]?.string, oslist: common?["oslist"]?.string,
                       osextended: common?["osextended"]?.string, macLaunchArchs: macArchs, depots: depots,
                       steamCloudQuota: Int64(info["ufs"]?.object?["quota"]?.string ?? "") ?? 0,
                       parent: Int(common?["parent"]?.string ?? ""), windowsLaunchExecutables: windowsLaunch)
    }

    enum Node {
        case string(String)
        case object([String: Node])
        var string: String? { if case let .string(s) = self { return s }; return nil }
        var object: [String: Node]? { if case let .object(o) = self { return o }; return nil }
    }

    struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard offset + n <= bytes.count else { throw ParseError(message: "truncated at \(offset)") }
            defer { offset += n }
            return bytes[offset..<offset + n]
        }
        mutating func u8() throws -> UInt8 { try take(1).first! }
        mutating func u32() throws -> UInt32 { try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        mutating func u64() throws -> UInt64 { try take(8).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        mutating func i64() throws -> Int64 { Int64(bitPattern: try u64()) }
        mutating func cString() throws -> String {
            let start = offset
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            guard offset < bytes.count else { throw ParseError(message: "unterminated string at \(start)") }
            defer { offset += 1 }
            return String(decoding: bytes[start..<offset], as: UTF8.self)
        }
        mutating func key(_ strings: [String]?) throws -> String {
            guard let strings else { return try cString() }
            let i = Int(try u32())
            guard i < strings.count else { throw ParseError(message: "key index \(i) out of range") }
            return strings[i]
        }
        /// Keys are case-insensitive in Valve's reader; stored lowercased here, so look up lowercase.
        mutating func object(_ strings: [String]?) throws -> [String: Node] {
            var out: [String: Node] = [:]
            while true {
                let type = try u8()
                if type == 0x08 { return out }
                let name = try key(strings).lowercased()
                switch type {
                case 0x00: out[name] = .object(try object(strings))
                case 0x01: out[name] = .string(try cString())
                case 0x02, 0x04, 0x06: out[name] = .string(String(Int32(bitPattern: try u32())))
                case 0x03: out[name] = .string(String(Float(bitPattern: try u32())))
                case 0x07: out[name] = .string(String(try u64()))
                case 0x0A: out[name] = .string(String(try i64()))
                default: throw ParseError(message: "unknown value type \(type) at \(offset - 1)")
                }
            }
        }
    }
}
