import Foundation
import Darwin

public enum EpicUpdateStatus: Equatable, Sendable {
    case current
    case available(installed: String, latest: String, canPlayInstalled: Bool)
    case unavailable(String, canPlayInstalled: Bool)

    public var canPlayInstalled: Bool {
        switch self {
        case .current: return true
        case .available(_, _, let canPlay), .unavailable(_, let canPlay): return canPlay
        }
    }
}

public extension EpicStore {
    /// Refreshes Epic's asset list before comparing versions. `info` and the cached owned
    /// library alone are not an update check. Legendary exits 0 on a failed login here, so
    /// its stderr must also be checked before trusting assets.json.
    func checkForUpdate(_ app: String, install: URL, platform: String, online: Bool = true,
                        timeout: TimeInterval = 10, control: LegendaryControl = LegendaryControl(grace: 0.25)) -> EpicUpdateStatus {
        guard online else {
            return .unavailable("This Mac is offline.", canPlayInstalled: canPlayInstalled(app, install: install, platform: platform))
        }
        return checkForUpdate(app, install: install, platform: platform, finishingUpdate: false, timeout: timeout, control: control)
    }

    func canPlayInstalled(_ app: String, install: URL, platform: String) -> Bool {
        guard let record = updateRecord(app), Self.matches(record, install: install, platform: platform) else { return false }
        return record.needs_verification != true && !updatePending(app, install: install, platform: platform) && !updateRunning(app)
    }

    /// Updates only an existing install. Stop/failure keeps a marker so the next Play offers
    /// to finish the update instead of starting files which may have been partly replaced.
    func updateForLaunch(_ app: String, install: URL, platform: String,
                         control: LegendaryControl = LegendaryControl(),
                         onLine: (@Sendable (String) -> Void)? = nil) throws {
        guard let before = updateRecord(app), Self.matches(before, install: install, platform: platform) else {
            throw HighballError.failed("The Epic installation changed. Refresh the library and try Play again.")
        }
        // Two Highball processes must not overwrite or clear each other's pending marker.
        // Legendary's own lock still protects against downloads from other clients.
        let lockFile = updateMarker(app).appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw HighballError.failed("Highball couldn't lock this Epic update.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HighballError.failed("An update for this Epic game is already running.") }
        defer { flock(fd, LOCK_UN) }
        let wasPending = updatePending(app, install: install, platform: platform)
        let repair = before.needs_verification == true || wasPending
        let marker = updateMarker(app)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(PendingUpdate(path: install.standardizedFileURL.path, platform: platform))
            .write(to: marker, options: .atomic)
        let failures = Collector(), refused = Collector(), completed = Collector(), tail = LegendaryTail()
        let status = try runStreaming(Self.updateArguments(app, platform: platform, repair: repair, savePath: before.save_path), control: control) { line in
            tail.append(line)
            if line.contains("[cli] INFO: Finished installation process")
                || line.contains("[cli] INFO: Download size is 0,") { completed.append(line) }
            if Self.refusedForLock(line) {
                refused.append(line)
                failures.append("Another Epic download is running. Wait for it to finish, then try Play again.")
            }
            if let why = Self.updateFailure(line, repairing: repair) { failures.append(why) }
            if platform == "Mac", Self.fellBackToWindows(line) {
                failures.append("Epic no longer offers this game's Mac build. The update was stopped.")
                control.stop()
            }
            onLine?(line)
        }
        if !refused.lines.isEmpty, !wasPending { try? FileManager.default.removeItem(at: marker) }
        guard status == 0, failures.lines.isEmpty else {
            throw HighballError.processFailed(command: "epic update", status: status,
                                              output: failures.lines.first ?? tail.text)
        }
        // Legendary can swallow a downloader exception and still exit 0. For a repair
        // the installed version may already be current, so versions alone prove nothing.
        guard !repair || !completed.lines.isEmpty else {
            throw HighballError.failed("Epic did not confirm that the repair completed. Try Play again to finish the repair.\n" + tail.text)
        }
        // A zero exit can also mean Legendary refused to do anything. Recheck the installed
        // version against a fresh asset list before permitting the game to start.
        guard checkForUpdate(app, install: install, platform: platform, finishingUpdate: true) == .current else {
            throw HighballError.failed("Highball couldn't confirm that the Epic update finished. Try Play again to finish the update.")
        }
        try refreshInstalledSize(app, install: install, platform: platform)
        try FileManager.default.removeItem(at: marker)
    }
}

extension EpicStore {
    static func updateFailure(_ line: String, repairing: Bool) -> String? {
        // Repair findings are logged as ERROR before replacements download. Split carriage-
        // return progress lines so those findings do not hide actual installer errors.
        for part in line.split(whereSeparator: \.isNewline) {
            let entry = String(part).trimmingCharacters(in: .whitespaces)
            if repairing, entry.hasPrefix("[cli] ERROR: File is missing: \"")
                || entry.hasPrefix("[cli] ERROR: File does not match hash: \"")
                || entry.hasPrefix("[cli] ERROR: Other failure (see log), treating file as missing: \"")
                || entry.hasPrefix("[cli] ERROR: Verification failed, ") { continue }
            if let failure = installFailure(entry) { return failure }
        }
        return nil
    }

    static func updateArguments(_ app: String, platform: String, repair: Bool = false, savePath: String? = nil) -> [String] {
        var args = ["update", app, "--update-only", "--platform", platform, "-y", "--skip-sdl", "--skip-dlcs"]
        if repair { args += ["--repair", "--repair-and-update"] }
        if let savePath, !savePath.isEmpty { args += ["--save-path", savePath] }
        return args
    }

    private struct SizeFile: Decodable {
        let file_size: Int64
        let install_tags: [String]
    }

    /// Legendary's SDL analysis counts the patch payload as install_size, even for a
    /// normal update. Rebuild the full selected size from the new installed manifest.
    private func refreshInstalledSize(_ app: String, install: URL, platform: String) throws {
        guard let snapshot = updateRecord(app), Self.matches(snapshot, install: install, platform: platform),
              let manifest = installedManifest(app) else {
            throw HighballError.failed("Epic's updated installation or manifest could not be found.")
        }
        let output = try captureWithLog(Self.listFilesArguments(manifest: manifest), control: LegendaryControl(grace: 0.25), timeout: 10)
        let files = try JSONDecoder().decode([SizeFile].self, from: Data(output.out.utf8))
        let tags = snapshot.install_tags.map(Set.init)
        let size = files.filter { file in
            guard let tags, !tags.isEmpty else { return true }
            return file.install_tags.isEmpty ? tags.contains("") : !tags.isDisjoint(with: file.install_tags)
        }.reduce(Int64(0)) { $0 + $1.file_size }
        let file = configDir.appending(path: "installed.json")
        let fd = open(file.path + ".lock", O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw HighballError.failed("Highball couldn't lock Epic's install records.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HighballError.failed("Legendary is busy with another task. Try Play again.") }
        defer { flock(fd, LOCK_UN) }
        guard let record = updateRecord(app), Self.matches(record, install: install, platform: platform), record.version == snapshot.version else {
            throw HighballError.failed("The Epic installation changed while its size was being refreshed. Try Play again.")
        }
        guard var all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              var game = all[app] as? [String: Any] else { throw HighballError.failed("Epic's install records could not be read.") }
        game["install_size"] = size
        all[app] = game
        try JSONSerialization.data(withJSONObject: all, options: [.sortedKeys, .prettyPrinted]).write(to: file, options: .atomic)
    }

    private struct Asset: Decodable { let app_name: String; let build_version: String }
    private struct PendingUpdate: Codable { let path: String; let platform: String }

    private func updateMarker(_ app: String) -> URL {
        configDir.appending(path: "highball-updates/\(Self.cleanFilename(app)).json")
    }

    private func updateRunning(_ app: String) -> Bool {
        let fd = open(updateMarker(app).appendingPathExtension("lock").path, O_RDWR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return true }
        flock(fd, LOCK_UN)
        return false
    }

    private func updatePending(_ app: String, install: URL, platform: String) -> Bool {
        let file = updateMarker(app)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        guard let data = try? Data(contentsOf: file), let pending = try? JSONDecoder().decode(PendingUpdate.self, from: data) else { return true }
        return pending.path == install.standardizedFileURL.path && pending.platform == platform
    }

    private func updateRecord(_ app: String) -> InstalledGame? {
        guard let data = try? Data(contentsOf: configDir.appending(path: "installed.json")),
              let records = try? JSONDecoder().decode([String: InstalledGame].self, from: data) else { return nil }
        return records[app]
    }

    private static func matches(_ record: InstalledGame, install: URL, platform: String) -> Bool {
        guard let path = record.install_path else { return false }
        // Foundation may infer a symlink as a file URL, while Play explicitly constructs a
        // directory URL. Compare paths so their trailing-slash hints cannot reject one install.
        return URL(fileURLWithPath: path).standardizedFileURL.path == install.standardizedFileURL.path
            && (record.platform ?? "Windows") == platform
            && FileManager.default.fileExists(atPath: path)
    }

    private func checkForUpdate(_ app: String, install: URL, platform: String, finishingUpdate: Bool,
                                timeout: TimeInterval = 10, control: LegendaryControl = LegendaryControl(grace: 0.25)) -> EpicUpdateStatus {
        let canPlay = canPlayInstalled(app, install: install, platform: platform)
        do {
            let result = try captureWithLog(["list-installed", "--check-updates", "--json"], control: control, timeout: timeout)
            guard !result.log.contains("Login failed"), !result.log.contains("Failed to acquire") else {
                throw HighballError.failed("Epic's update check could not sign in or acquire its install lock.")
            }
            let records = try JSONDecoder().decode([InstalledGame].self, from: Data(result.out.utf8))
            let assets = try JSONDecoder().decode([String: [Asset]].self, from: Data(contentsOf: configDir.appending(path: "assets.json")))
            guard let record = records.first(where: { $0.app_name == app }), Self.matches(record, install: install, platform: platform),
                  let installed = record.version, !installed.isEmpty,
                  let latest = assets[platform]?.first(where: { $0.app_name == app })?.build_version, !latest.isEmpty else {
                throw HighballError.failed("Epic did not return this installation's current and available versions.")
            }
            let pending = !finishingUpdate && (updatePending(app, install: install, platform: platform) || updateRunning(app))
            if installed == latest, record.needs_verification != true, !pending { return .current }
            return .available(installed: installed, latest: latest, canPlayInstalled: canPlay && record.needs_verification != true)
        } catch {
            return .unavailable((error as? HighballError)?.description ?? error.localizedDescription, canPlayInstalled: canPlay)
        }
    }
}
