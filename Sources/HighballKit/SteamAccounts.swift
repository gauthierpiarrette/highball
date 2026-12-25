import Foundation

/// A Steam account that has signed in to an environment's Steam, known by its display name only:
/// the profile name friends see. Steam also keeps each account's sign-in name beside it
/// (loginusers.vdf's AccountName), half of what signs in, so it is never read.
public struct SteamAccount: Sendable, Hashable {
    /// The 64-bit Steam ID, which install records (LastOwner) and loginusers.vdf name accounts
    /// by; the registry and userdata use the 32-bit account ID, its offset from steamIDBase.
    public let id: UInt64
    public let displayName: String
    /// When the account last signed in to this Steam.
    public let lastSignIn: Date?

    public init(id: UInt64, displayName: String, lastSignIn: Date? = nil) {
        self.id = id; self.displayName = displayName; self.lastSignIn = lastSignIn
    }
}

/// Which Steam accounts use an environment's Steam, which one is signed in, and which one
/// installed a game, so a game page can say "Installed by" and warn when Steam is signed in to
/// another account, which may not have the game (a household sharing one Mac).
/// Read from files already on the Mac, never sent anywhere. Ownership itself is not knowable:
/// Steam's per-account license list (userdata/<id>/config/licensecache) is encrypted.
public enum SteamAccounts {
    /// The first 64-bit Steam ID; an account ID (the registry's, userdata's) is the offset from it.
    static let steamIDBase: UInt64 = 76561197960265728

    /// The accounts in Steam's config/loginusers.vdf, newest sign-in first.
    public static func known(steamRoot: URL) -> [SteamAccount] {
        guard let text = try? String(contentsOf: steamRoot.appending(path: "config/loginusers.vdf"), encoding: .utf8)
        else { return [] }
        return parse(loginUsers: text)
    }

    static func parse(loginUsers text: String) -> [SteamAccount] {
        let users = TextKeyValues.parse(text).child("users")?.children ?? []
        let accounts = users.compactMap { key, block -> SteamAccount? in
            // Only these two values are taken; the sign-in name beside them never leaves the file.
            guard let id = UInt64(key), let name = block.child("personaname")?.string, !name.isEmpty else { return nil }
            let signedIn = block.child("timestamp")?.string.flatMap(TimeInterval.init).map { Date(timeIntervalSince1970: $0) }
            return SteamAccount(id: id, displayName: name, lastSignIn: signedIn)
        }
        return accounts.sorted { ($0.lastSignIn ?? .distantPast) > ($1.lastSignIn ?? .distantPast) }
    }

    /// The registry's ActiveUser, in the environment's user.reg: the account Steam is signed in
    /// to while it runs. Steam can leave it set after quitting, so with Steam closed it is the
    /// account signed in last; only a running Steam (AppState.steamClients) makes it the one
    /// signed in now. nil when it is 0 (no account) or missing.
    public static func signedIn(bottleURL: URL) -> UInt64? {
        guard let text = try? String(contentsOf: bottleURL.appending(path: "user.reg"), encoding: .utf8) else { return nil }
        return activeUser(inRegistry: text)
    }

    static func activeUser(inRegistry text: String) -> UInt64? {
        guard let match = text.firstMatch(of: #/"ActiveUser"=dword:([0-9a-fA-F]{8})/#),
              let account = UInt64(match.1, radix: 16), account != 0 else { return nil }
        return steamIDBase + account
    }

    /// What a Steam game's page says about accounts, or nil when there is nothing worth saying:
    /// one account across the Steams that hold the game (or on Play's Steam when note is not given
    /// `known`), or no record of who installed it that one of those Steams knows.
    public struct GameNote: Sendable, Equatable {
        public let installedBy: SteamAccount
        /// The account Steam is signed in to, or signed in to last when it is not, when that one
        /// may not have the game.
        public let otherAccount: SteamAccount?
        /// Whether Steam runs now, signed in to `otherAccount`; when not, that is the account it
        /// signed in to last.
        public let signedInNow: Bool
    }

    /// `activeUser` is the registry's (signedIn(bottleURL:)), `steamRunning` whether this Steam
    /// runs now: ActiveUser can outlive Steam, so only then is it who is signed in. Without it,
    /// the account signed in last is loginusers.vdf's newest. The accounts that have the game are
    /// `owners`, as the Account row shows them (the player's choice, else every sign), else the
    /// installer; the warning names the current account only when it is not among them.
    /// `accounts` are the Steam that Play uses, the tile's own; `known`, when given, are those of
    /// every Steam holding a copy (accounts(in:byBottle:)), which decide whether there is anything
    /// to say and name the installer: a copy carried from another environment keeps its installer,
    /// whom a one-account Steam that never saw them must still be warned about.
    public static func note(installedBy owner: UInt64?, accounts: [SteamAccount], known: [SteamAccount]? = nil,
                            activeUser: UInt64?, steamRunning: Bool, owners: Set<UInt64>? = nil) -> GameNote? {
        let named = known ?? accounts
        guard named.count > 1, let owner, let installer = named.first(where: { $0.id == owner }) else { return nil }
        let active = activeUser.flatMap { id in accounts.first { $0.id == id } }
        let current = active ?? (activeUser == nil ? accounts.first : nil)
        let haveIt: Set<UInt64> = owners.flatMap { $0.isEmpty ? nil : $0 } ?? [owner]
        return GameNote(installedBy: installer, otherAccount: current.flatMap { haveIt.contains($0.id) ? nil : $0 },
                        signedInNow: steamRunning && active != nil)
    }
}

// MARK: Whose games

extension SteamAccounts {
    /// When each account first signed in to this Steam: its userdata folder is made then.
    public static func firstSignIns(steamRoot: URL) -> [UInt64: Date] {
        let userdata = steamRoot.appending(path: "userdata", directoryHint: .isDirectory)
        let folders = (try? FileManager.default.contentsOfDirectory(at: userdata, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return Dictionary(folders.compactMap { folder in
            guard let account = UInt64(folder.lastPathComponent),
                  let made = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate else { return nil }
            return (steamIDBase + account, made)
        }, uniquingKeysWith: min)
    }

    /// Games that appeared in the library (OwnedSteamGame.cachedAt) while only one account had
    /// ever signed in to this Steam: that account's. On a Steam one person used alone before a
    /// second signed in, that is the whole first library. Later arrivals are noteArrivals'.
    public static func earlyArrivals(_ appeared: [Int: Date], firstSignIns: [UInt64: Date]) -> [Int: UInt64] {
        let order = firstSignIns.sorted { $0.value < $1.value }
        guard let first = order.first else { return [:] }
        let secondSignIn = order.dropFirst().first?.value ?? .distantFuture
        return appeared.filter { $0.value < secondSignIn }.mapValues { _ in first.key }
    }

    /// Whose a Steam game is, as far as this Mac can tell, and why: what the player chose, else
    /// every account with a sign of it (installed it, or was the one signed in when it first
    /// appeared in the library), else, with no sign, any account here. Ownership itself is not
    /// readable (the license list is encrypted).
    public struct Owners: Sendable, Equatable {
        /// `unknown`: no sign of any account here, so `accounts` is every one of them: the game
        /// stays under each account's filter until the player says whose it is.
        public enum Reason: Sendable, Equatable { case chosen, installed, added, unknown }
        public let accounts: Set<UInt64>
        /// The strongest sign among them.
        public let reason: Reason

        public init(accounts: Set<UInt64>, reason: Reason) { self.accounts = accounts; self.reason = reason }
    }

    /// Puts the games among `appIDs` not seen before down to the account signed in, and marks
    /// them seen. The first look of all only marks: when those games arrived is not known.
    /// Returns whether anything changed.
    @discardableResult
    public static func noteArrivals(_ appIDs: Set<Int>, signedIn: UInt64?, firstLook: Bool,
                                    seen: inout Set<Int>, added: inout [Int: UInt64]) -> Bool {
        let new = appIDs.subtracting(seen)
        guard !new.isEmpty else { return false }
        if !firstLook, let signedIn { for id in new { added[id] = signedIn } }
        seen.formUnion(new)
        return true
    }

    /// Whose a game is among `present`, the accounts in loginusers.vdf now. An account that has
    /// left it counts for nothing: a choice of only such accounts gives way to the signs, and a
    /// game with no sign of a present account is `unknown`, so it never drops out of every
    /// account's filter, and its page still offers to set it. `installedBy` holds every copy's
    /// installer: a game installed in two environments by two accounts is both accounts'.
    public static func owners(appID: Int, installedBy: Set<UInt64>, added: [Int: UInt64],
                              chosen: [Int: Set<UInt64>], present: Set<UInt64>) -> Owners {
        if let picked = chosen[appID]?.intersection(present), !picked.isEmpty { return Owners(accounts: picked, reason: .chosen) }
        var accounts = installedBy.intersection(present)
        var reason: Owners.Reason? = accounts.isEmpty ? nil : .installed
        if let adder = added[appID], present.contains(adder) { accounts.insert(adder); reason = reason ?? .added }
        return reason.map { Owners(accounts: accounts, reason: $0) } ?? Owners(accounts: present, reason: .unknown)
    }
}

extension SteamAccounts {
    /// The accounts of the Steams that hold a game, once each, newest sign-in first: its own
    /// environment's and those of its other copies (LibraryItem.otherBottles). One tile stands for
    /// every copy, so whose it is cannot hang on which copy the tile shows: a game installed by
    /// one account in a second environment stayed that account's only while the tile lived there,
    /// and fell to another account, the player's own choice included, once Play moved it to an
    /// environment whose Steam never saw that account (highball discussion #902).
    public static func accounts(in bottles: [String], byBottle: [String: [SteamAccount]]) -> [SteamAccount] {
        var newest: [UInt64: SteamAccount] = [:]
        for account in bottles.flatMap({ byBottle[$0] ?? [] }) {
            if let kept = newest[account.id], (kept.lastSignIn ?? .distantPast) >= (account.lastSignIn ?? .distantPast) { continue }
            newest[account.id] = account
        }
        return newest.values.sorted {
            let a = $0.lastSignIn ?? .distantPast, b = $1.lastSignIn ?? .distantPast
            return a != b ? a > b : $0.id < $1.id
        }
    }

    /// Every account across the environments' Steams, once each, sorted by display name: what the
    /// library's account menu lists and steamAccountName answers from. An account seen by two
    /// Steams keeps the profile name of the one it signed in to last (accounts(in:byBottle:)), so
    /// the library shows a renamed profile by its new name at every launch. Picking the first copy
    /// in dictionary order gave the old name or the new one depending on the launch. A game page
    /// names accounts from the Steams holding that game (AppState.steamAccounts(for:)).
    public static func everyAccount(byBottle: [String: [SteamAccount]]) -> [SteamAccount] {
        accounts(in: byBottle.keys.sorted(), byBottle: byBottle).sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            return order != .orderedSame ? order == .orderedAscending : $0.id < $1.id
        }
    }

    /// Which of a game's install records names its installer, in the order given (the tile's own
    /// copy first): the first whose account one of the Steams holding a copy knows, else the first.
    /// A record can outlive its account, and the page cannot name an account no Steam lists, so a
    /// later copy's known installer is worth more than an unknown first one.
    public static func installer(among records: [UInt64], known: Set<UInt64>) -> UInt64? {
        records.first(where: known.contains) ?? records.first
    }
}

/// Valve's text KeyValues (loginusers.vdf): quoted keys and values, nested
/// blocks in braces, backslash escapes, // comments. Keys are matched without case, as Steam does.
enum TextKeyValues {
    indirect enum Node {
        case string(String)
        case block([(key: String, value: Node)])

        var string: String? { if case let .string(s) = self { return s }; return nil }
        var children: [(key: String, value: Node)] { if case let .block(b) = self { return b }; return [] }
        func child(_ key: String) -> Node? { children.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value }
    }

    static func parse(_ text: String) -> Node {
        var tokens = tokenize(text)[...]
        return .block(block(&tokens))
    }

    private enum Token: Equatable { case word(String), open, close }

    private static func block(_ tokens: inout ArraySlice<Token>) -> [(key: String, value: Node)] {
        var entries: [(key: String, value: Node)] = []
        while let token = tokens.popFirst() {
            guard case let .word(key) = token else {
                if token == .close { return entries }
                continue   // a stray brace: skipped
            }
            switch tokens.first {
            case .word(let value)?: tokens.removeFirst(); entries.append((key, .string(value)))
            case .open?: tokens.removeFirst(); entries.append((key, .block(block(&tokens))))
            default: break
            }
        }
        return entries
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var chars = Array(text.unicodeScalars)[...]
        while let c = chars.popFirst() {
            switch c {
            case "{": tokens.append(.open)
            case "}": tokens.append(.close)
            case "\"":
                var word = String.UnicodeScalarView()
                while let d = chars.popFirst(), d != "\"" {
                    guard d == "\\", let e = chars.popFirst() else { word.append(d); continue }
                    switch e {
                    case "n": word.append("\n")
                    case "t": word.append("\t")
                    default: word.append(e)   // \" and \\ and anything else: the character itself
                    }
                }
                tokens.append(.word(String(word)))
            case "/" where chars.first == "/":
                while let d = chars.popFirst(), d != "\n" {}
            case _ where CharacterSet.whitespacesAndNewlines.contains(c):
                continue
            default:   // an unquoted word runs to whitespace or a brace
                var word = String.UnicodeScalarView([c])
                while let d = chars.first, d != "{", d != "}", d != "\"", !CharacterSet.whitespacesAndNewlines.contains(d) {
                    word.append(d); chars.removeFirst()
                }
                tokens.append(.word(String(word)))
            }
        }
        return tokens
    }
}
