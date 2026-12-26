import XCTest
@testable import HighballKit

/// Issue #61: a bottle set to D3DMetal on an engine that carries the files but has no licence
/// accepted for them died at launch with "missing: d3dmetal renderer … (optional component not
/// installed?)", the message was wrong, and nothing offered a way out short of a new bottle.
/// A renderer the engine cannot run must be reported for what it is, a bottle-level setting
/// must degrade to a mode that runs, and a recipe must not install such a setting.
final class RendererAvailabilityTests: EnglishCopyTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "hb-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func manifest() throws -> EngineManifest {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "spike/engine-manifest.json")
        return try EngineManifest.load(from: url)
    }

    /// An engine like the shipped one: the runtime template carries every renderer, D3DMetal
    /// included; `accepted` decides whether the licence is on record.
    private func engine(ships: [String] = ["dxmt", "dxvk", "d9vk", "d3dmetal"], accepted: Bool) throws -> InstalledEngine {
        var m = try manifest()
        m.acceptedLicenses = accepted ? [EngineManifest.gatedRenderers["d3dmetal"]!] : nil
        // Each engine gets its own root: one test builds several, and files from a full engine
        // must not leak into the one that is meant to lack a renderer.
        let engineRoot = root.appending(path: UUID().uuidString)
        for name in ships {
            try FileManager.default.createDirectory(at: engineRoot.appending(path: "frameworks/renderer/\(name)/wine"), withIntermediateDirectories: true)
        }
        return InstalledEngine(manifest: m, root: engineRoot)
    }

    private func bottle(renderer: Renderer, explicit: Bool = false) -> Bottle {
        var b = Bottle(url: URL(fileURLWithPath: "/tmp/hb-test-bottle-61"), settings: BottleSettings(name: "t", engineID: "e"))
        b.settings.renderer = renderer
        b.settings.rendererExplicit = explicit
        return b
    }

    // MARK: A new environment's mode

    func testANewEnvironmentStartsOnTheFirstModeItsEngineRuns() throws {
        XCTAssertEqual(Renderer.defaultMode(for: try engine(accepted: false)), .dxmt, "every Intel engine keeps DXMT")
        XCTAssertEqual(Renderer.defaultMode(for: try engine(ships: ["dxvk", "vkd3d"], accepted: false)), .dxvk,
                       "no DXMT (the arm64 line): DXVK, not a DXMT setting that degrades at every launch")
        XCTAssertEqual(Renderer.defaultMode(for: try engine(ships: [], accepted: false)), .wined3d)
    }

    /// DXMT's built-in shaders need macOS 15 (highball#584: Palia drew only its cursor on macOS 14.8
    /// on an M2 Pro). Below it DXMT is unavailable, so nothing picks it on its own.
    func testDXMTNeedsMacOS15() throws {
        let e = try engine(accepted: false)
        XCTAssertEqual(Renderer.dxmt.availability(in: e, macOSMajor: 14), .needsMacOS(15))
        XCTAssertEqual(Renderer.dxmt.availability(in: e, macOSMajor: 15), .available)
        XCTAssertEqual(Renderer.dxvk.availability(in: e, macOSMajor: 14), .available, "DXVK has no such floor")
        XCTAssertEqual(Renderer.defaultMode(for: e, macOSMajor: 14), .dxvk, "a new environment on macOS 14 starts on DXVK")
        XCTAssertEqual(Renderer.defaultMode(for: e, macOSMajor: 27), .dxmt)
        XCTAssertEqual(Renderer.fallback(for: .dxmt, in: e, macOSMajor: 14), .dxvk)
        let why = try XCTUnwrap(Renderer.dxmt.unavailableReason(in: e, macOSMajor: 14))
        XCTAssertTrue(why.contains("macOS 15"), why)
        XCTAssertNil(Renderer.dxmt.unavailableReason(in: e, macOSMajor: 26))
        // An engine without DXMT says so, whatever the macOS.
        XCTAssertEqual(Renderer.dxmt.availability(in: try engine(ships: ["dxvk"], accepted: false), macOSMajor: 14), .notShipped)
    }

    // MARK: Direct3D 12-only programs (highball#139)

    func testADirect3D12OnlyProgramGetsAModeThatHasIt() throws {
        let full = try engine(accepted: true)
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .dxmt, engine: full), .d3dmetal)
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .dxvk, engine: full), .d3dmetal)
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .wined3d, engine: full), .d3dmetal)
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .d3dmetal, engine: full), .d3dmetal, "already serves it")
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .vkd3d, engine: full), .vkd3d, "already serves it")
        // The licence still to accept is the caller's ask, not a reason to pick something else.
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .dxmt, engine: try engine(accepted: false)), .d3dmetal)
        // No D3DMetal at all: vkd3d when the engine carries it, else the choice stands and the
        // launch fails the way it did.
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .dxmt, engine: try engine(ships: ["dxmt", "dxvk", "d9vk", "vkd3d"], accepted: true)), .vkd3d)
        XCTAssertEqual(Renderer.forDirect3D12Only(chosen: .dxmt, engine: try engine(ships: ["dxmt", "dxvk", "d9vk"], accepted: true)), .dxmt)
    }

    /// Forza Horizon 6 imports Direct3D 12 and no other graphics API, its row says D3DMetal, and on
    /// an environment set to DXMT by hand Play launched it on DXMT, where it stalled (0.10.9 release
    /// pass, M4, 2026-10-06). The environment's explicit mode stands for every game it can run.
    func testAnExplicitEnvironmentModeGivesWayOnlyToAProgramItCannotRun() throws {
        let full = try engine(accepted: true)
        func takeOver(chosen: Renderer = .dxmt, requested: Renderer? = nil, gameOverride: Renderer? = nil, row: Renderer?,
                      explicit: Bool, nativeVulkan: Bool = false, needs12: Bool, engine: InstalledEngine? = nil) -> Renderer? {
            Renderer.direct3D12TakeOver(chosen: chosen, requested: requested, gameOverride: gameOverride, row: row,
                                        environmentExplicit: explicit, nativeVulkan: nativeVulkan, engine: engine ?? full,
                                        programNeedsDirect3D12: { needs12 })
        }
        // The case of the pass: explicit DXMT, the row's D3DMetal, a Direct3D 12-only program.
        XCTAssertEqual(takeOver(row: .d3dmetal, explicit: true, needs12: true), .d3dmetal)
        // The row's own Direct3D 12 mode is preferred over the generic choice.
        XCTAssertEqual(takeOver(row: .vkd3d, explicit: true, needs12: true, engine: try engine(ships: ["dxmt", "dxvk", "d9vk", "d3dmetal", "vkd3d"], accepted: true)), .vkd3d)
        // A row without Direct3D 12 does not stop the switch when the environment overrode it.
        XCTAssertEqual(takeOver(row: .dxvk, explicit: true, needs12: true), .d3dmetal)
        // A program with another graphics path keeps the environment's explicit mode: the promise stands.
        XCTAssertNil(takeOver(row: .d3dmetal, explicit: true, needs12: false))
        // Without a row the switch was already made for an explicit environment (highball#139).
        XCTAssertEqual(takeOver(row: nil, explicit: true, needs12: true), .d3dmetal)
        XCTAssertEqual(takeOver(row: nil, explicit: false, needs12: true), .d3dmetal)
        // A row that chose (environment on Automatic) stands, whatever it says.
        XCTAssertNil(takeOver(row: .dxvk, explicit: false, needs12: true))
        // A choice for this game alone always stands, and so does a native Vulkan title.
        XCTAssertNil(takeOver(requested: .dxmt, row: .d3dmetal, explicit: true, needs12: true))
        XCTAssertNil(takeOver(gameOverride: .dxmt, row: .d3dmetal, explicit: true, needs12: true))
        XCTAssertNil(takeOver(row: .d3dmetal, explicit: true, nativeVulkan: true, needs12: true))
        // A chosen mode with Direct3D 12 never switches.
        XCTAssertNil(takeOver(chosen: .d3dmetal, row: .d3dmetal, explicit: true, needs12: true))
        // An engine with no Direct3D 12 mode at all: nothing to switch to, the launch fails as before.
        XCTAssertNil(takeOver(row: .d3dmetal, explicit: true, needs12: true, engine: try engine(ships: ["dxmt", "dxvk", "d9vk"], accepted: true)))
        // The import check is the expensive part: it is not asked when something else decides.
        var asked = false
        _ = Renderer.direct3D12TakeOver(chosen: .dxmt, requested: nil, gameOverride: .dxmt, row: .d3dmetal, environmentExplicit: true,
                                        nativeVulkan: false, engine: full, programNeedsDirect3D12: { asked = true; return true })
        XCTAssertFalse(asked, "a per-game choice decides without reading the program")
    }

    // MARK: Availability

    func testAvailabilityTellsLicenceFromAbsence() throws {
        let unaccepted = try engine(accepted: false)
        XCTAssertEqual(Renderer.d3dmetal.availability(in: unaccepted), .needsLicence("apple-gptk-license-2023-08-17"))
        XCTAssertEqual(Renderer.dxmt.availability(in: unaccepted), .available)
        XCTAssertEqual(Renderer.wined3d.availability(in: unaccepted), .available, "Wine's own D3D is always there")
        let accepted = try engine(accepted: true)
        XCTAssertEqual(Renderer.d3dmetal.availability(in: accepted), .available)
        let without = try engine(ships: ["dxmt", "dxvk", "d9vk"], accepted: true)
        XCTAssertEqual(Renderer.d3dmetal.availability(in: without), .notShipped, "an accepted licence does not conjure files")
    }

    func testReasonsNameTheActionNotAMissingComponent() throws {
        let why = Renderer.d3dmetal.unavailableReason(in: try engine(accepted: false))!
        XCTAssertTrue(why.contains("licence"), why)
        XCTAssertTrue(why.contains("Review licence") || why.contains("accept"), why)
        XCTAssertFalse(why.contains("not installed"), "the files are there; saying otherwise sent #61 to reinstalling")
        let none = Renderer.d3dmetal.unavailableReason(in: try engine(ships: ["dxmt"], accepted: true))!
        XCTAssertTrue(none.contains("engine"), none)
        XCTAssertNil(Renderer.dxmt.unavailableReason(in: try engine(accepted: false)))
    }

    func testFallbackPrefersTheDefaultThenVulkanThenWine() throws {
        XCTAssertEqual(Renderer.fallback(for: .d3dmetal, in: try engine(accepted: false)), .dxmt)
        XCTAssertEqual(Renderer.fallback(for: .d3dmetal, in: try engine(ships: ["dxvk", "d9vk"], accepted: false)), .dxvk)
        XCTAssertEqual(Renderer.fallback(for: .d3dmetal, in: try engine(ships: [], accepted: false)), .wined3d)
        XCTAssertEqual(Renderer.fallback(for: .dxmt, in: try engine(ships: ["dxvk", "d9vk"], accepted: false)), .dxvk, "never the mode that failed")
    }

    // MARK: A launch

    func testBottleSettingDegradesWithANoteAndAnExplicitRequestRefuses() throws {
        let e = try engine(accepted: false)
        let b = bottle(renderer: .d3dmetal)
        let (r, note) = try b.effectiveRenderer(requested: nil, engine: e)
        XCTAssertEqual(r, .dxmt)
        XCTAssertNotNil(note)
        XCTAssertTrue(note!.contains("DXMT") || note!.contains("dxmt"), note!)
        XCTAssertThrowsError(try b.effectiveRenderer(requested: .d3dmetal, engine: e)) { error in
            let text = String(describing: error)
            XCTAssertTrue(text.contains("licence"), text)
            XCTAssertFalse(text.contains("not installed"), text)
        }
        let fine = try b.effectiveRenderer(requested: nil, engine: try engine(accepted: true))
        XCTAssertEqual(fine.renderer, .d3dmetal)
        XCTAssertNil(fine.note)
    }

    /// A game's recipe asks for athei's x87sidecar with HB_X87SIDECAR=1 (highball#165), and the
    /// launch gets ROSETTA_X87_PATH only where the engine ships the sidecar.
    func testTheX87SidecarIsSetOnlyForAGameThatAsksAndAnEngineThatShipsIt() throws {
        let e = try engine(accepted: false)
        var asks = bottle(renderer: .dxmt)
        asks.settings.environment = ["HB_X87SIDECAR": "1"]
        XCTAssertNil(try asks.environment(engine: e)["ROSETTA_X87_PATH"], "no sidecar in this engine")
        let tool = e.root.appending(path: "x87sidecar/x87sidecar")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tool.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(try asks.environment(engine: e)["ROSETTA_X87_PATH"], tool.path)
        XCTAssertNil(try bottle(renderer: .dxmt).environment(engine: e)["ROSETTA_X87_PATH"], "a game that doesn't ask")
        var stale = bottle(renderer: .dxmt)
        stale.settings.environment = ["ROSETTA_X87_PATH": "/somewhere/else"]
        XCTAssertNil(try stale.environment(engine: e)["ROSETTA_X87_PATH"], "only the switch sets it")
    }

    /// A recipe names a file of the environment's own engine with ${frameworks} or ${renderers}, as an engine
    /// manifest's baseEnv does (Diablo II: Resurrected's CX_APPLEGPTK_LIBD3DSHARED_PATH, highball#371).
    func testARecipeVariableCanNameAFileOfTheEnvironmentsEngine() throws {
        let e = try engine(accepted: false)
        var b = bottle(renderer: .dxmt)
        b.settings.environment = ["CX_APPLEGPTK_LIBD3DSHARED_PATH": "${frameworks}/renderer/d3dmetal/external/libd3dshared.dylib",
                                  "HB_SOME_RENDERER_FILE": "${renderers}/dxmt/wine"]
        let env = try b.environment(engine: e)
        XCTAssertEqual(env["CX_APPLEGPTK_LIBD3DSHARED_PATH"], e.frameworksDir.path + "/renderer/d3dmetal/external/libd3dshared.dylib")
        XCTAssertEqual(env["HB_SOME_RENDERER_FILE"], e.renderersDir.path + "/dxmt/wine")
        XCTAssertFalse(env.values.contains { $0.contains("${frameworks}") || $0.contains("${renderers}") })
    }

    func testEnvironmentFollowsTheDegradedRendererInsteadOfThrowing() throws {
        let e = try engine(accepted: false)
        let env = try bottle(renderer: .d3dmetal).environment(engine: e)
        XCTAssertNil(env["CX_D3DMETALPATH"], "no D3DMetal variables when it is not running")
        XCTAssertTrue(env["WINEDLLPATH_PREPEND"]?.contains("/dxmt/") == true, "the fallback's overlay is on the path")
        XCTAssertThrowsError(try bottle(renderer: .dxmt).environment(engine: e, renderer: .d3dmetal), "an explicit request stays strict")
    }

    // MARK: D3DMetal timestamp shim (#63)

    func testTimestampShimGoesInFrontOfD3DMetalWithTheRealFilesBesideIt() throws {
        let e = try engine(accepted: true)
        let fm = FileManager.default
        let real = e.root.appending(path: "frameworks/renderer/d3dmetal/wine")
        try fm.createDirectory(at: real.appending(path: "x86_64-windows"), withIntermediateDirectories: true)
        try fm.createDirectory(at: real.appending(path: "x86_64-unix"), withIntermediateDirectories: true)
        try SyntheticPE.make(exportName: "d3d12.dll").write(to: real.appending(path: "x86_64-windows/d3d12.dll"))
        try Data("so".utf8).write(to: real.appending(path: "x86_64-unix/d3d12.so"))
        let shim = e.root.appending(path: "renderers/d3dmetal-tsshim/wine")
        try fm.createDirectory(at: shim.appending(path: "x86_64-windows"), withIntermediateDirectories: true)
        try fm.createDirectory(at: shim.appending(path: "x86_64-unix"), withIntermediateDirectories: true)
        try Data("shim".utf8).write(to: shim.appending(path: "x86_64-windows/d3d12.dll"))
        // The 0.9.0 layout, which Wine 11 resolved back to the shim: it must go.
        try Data("old".utf8).write(to: shim.appending(path: "x86_64-windows/d3d12_d3dmetal.dll"))
        try fm.createSymbolicLink(at: shim.appending(path: "x86_64-unix/d3d12_d3dmetal.so"), withDestinationURL: real.appending(path: "x86_64-unix/d3d12.so"))

        let env = try bottle(renderer: .d3dmetal).environment(engine: e)
        XCTAssertTrue(env["WINEDLLPATH_PREPEND"]?.hasPrefix(shim.path) == true, "the shim overlay comes first: \(env["WINEDLLPATH_PREPEND"] ?? "")")
        XCTAssertTrue(env["WINEDLLPATH_PREPEND"]?.contains("/d3dmetal/wine") == true, "D3DMetal itself stays on the path")
        let copy = shim.appending(path: "x86_64-windows/apd12.dll")
        XCTAssertEqual(PEExportName.read(try Data(contentsOf: copy)), "apd12.dll",
                       "the real PE sits beside the shim under a name of its own, inside and out")
        XCTAssertEqual(try Data(contentsOf: copy).count, SyntheticPE.make(exportName: "d3d12.dll").count, "same bytes otherwise")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: shim.appending(path: "x86_64-unix/apd12.so").path),
                       real.appending(path: "x86_64-unix/d3d12.so").path, "and its Mach-O half is a link, not a copy")
        XCTAssertEqual(env["HB_D3D12_REAL"], "Z:" + shim.path.replacingOccurrences(of: "/", with: "\\") + "\\x86_64-windows\\apd12.dll",
                       "the shim gets the real one's Windows path")
        XCTAssertFalse(fm.fileExists(atPath: shim.appending(path: "x86_64-windows/d3d12_d3dmetal.dll").path), "the colliding layout is removed")
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: shim.appending(path: "x86_64-unix/d3d12_d3dmetal.so").path))
        let stamp = try fm.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date
        _ = try bottle(renderer: .d3dmetal).environment(engine: e)   // a second launch changes nothing
        XCTAssertEqual(try fm.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date, stamp, "the copy is not rewritten every launch")

        let plain = try engine(accepted: true)
        let env2 = try bottle(renderer: .d3dmetal).environment(engine: plain)
        XCTAssertFalse(env2["WINEDLLPATH_PREPEND"]?.contains("tsshim") == true, "no shim shipped, no shim on the path")
        XCTAssertNil(env2["HB_D3D12_REAL"])
    }

    // MARK: DirectX 12 through Vulkan

    /// The vkd3d-proton route (#63): its overlay carries DXGI, D3D11 and D3D12 together, native
    /// first, and the switches that let both libraries start on MoltenVK. Absent from an engine
    /// that lacks the overlay, and never a general fallback.
    func testVkd3dEnvironmentAndAvailability() throws {
        let e = try engine(ships: ["dxmt", "dxvk", "d9vk", "vkd3d"], accepted: false)
        XCTAssertEqual(Renderer.vkd3d.availability(in: e), .available)
        let env = try Renderer.vkd3d.environment(engine: e)
        XCTAssertTrue(env["WINEDLLPATH_PREPEND"]!.contains("/vkd3d/wine"), "the overlay leads the search path")
        XCTAssertTrue(env["WINEDLLPATH_PREPEND"]!.contains("/d9vk/wine"), "D3D9 still comes from DXVK")
        XCTAssertEqual(env["WINEDLLOVERRIDES+"], "dxgi,d3d11,d3d10core,d3d12,d3d12core=n,b")
        XCTAssertEqual(env["VKD3D_FEATURE_LEVEL"], "12_0")
        XCTAssertEqual(env["VKD3D_SHADER_MODEL"], "6_6")
        XCTAssertEqual(env["VKD3D_RELAX_DEVICE_CAPS"], "1")
        XCTAssertEqual(env["DXVK_RELAX_FEATURES"], "1")
        XCTAssertEqual(env["VKD3D_SHADER_CACHE_PATH"], "C:\\highball\\cache\\vkd3d\\" + e.manifest.vkd3dCacheKey,
                       "B2: the pipeline cache lives in the prefix, one folder per engine build")
        let without = try engine(ships: ["dxmt", "dxvk", "d9vk"], accepted: false)
        XCTAssertEqual(Renderer.vkd3d.availability(in: without), .notShipped)
        XCTAssertThrowsError(try Renderer.vkd3d.environment(engine: without))
        XCTAssertEqual(Renderer.fallback(for: .vkd3d, in: e), .dxmt, "a bottle set to it degrades to the default, never to another DirectX 12 route")
        XCTAssertFalse(Renderer.fallbackOrder.contains(.vkd3d), "never a fallback for other modes")
    }

    /// A variable the bottle carries, from a recipe or the player, outranks the route's declared
    /// defaults: Microsoft Flight Simulator 2024 asks for Shader Model 6.7 and its recipe says so,
    /// and the first launch through the app had it replaced by the route's 6_6 (2026-10-15).
    func testBottleVariablesOutrankTheRouteDefaults() throws {
        let e = try engine(ships: ["dxmt", "dxvk", "d9vk", "vkd3d"], accepted: false)
        var b = bottle(renderer: .vkd3d, explicit: true)
        b.settings.environment["VKD3D_SHADER_MODEL"] = "6_7"
        b.settings.environment["VKD3D_FEATURE_LEVEL"] = "12_1"
        let env = try b.environment(engine: e)
        XCTAssertEqual(env["VKD3D_SHADER_MODEL"], "6_7")
        XCTAssertEqual(env["VKD3D_FEATURE_LEVEL"], "12_1")
        XCTAssertEqual(env["VKD3D_RELAX_DEVICE_CAPS"], "1", "the route's other defaults still apply")
        XCTAssertTrue(env["WINEDLLOVERRIDES"]!.contains("d3d12core=n,b"), "the composed entries still compose")
        XCTAssertTrue(env["WINEDLLPATH_PREPEND"]!.contains("/vkd3d/wine"))
    }

    /// B2: a pipeline cache compiled by one MoltenVK build and read by another gave wrong or hung
    /// pipelines on the arm64 line. The key follows every component's checksum, so a rebuilt
    /// component (same version, new patch) starts a new cache, and nothing else moves it.
    func testVkd3dCacheKeyFollowsTheComponentsBuild() throws {
        let m = try manifest()
        XCTAssertEqual(m.vkd3dCacheKey, try manifest().vkd3dCacheKey, "stable for one build")
        XCTAssertTrue(m.vkd3dCacheKey.hasPrefix(m.id + "-"))
        XCTAssertEqual(m.vkd3dCacheKey.count, m.id.count + 9)
        var rebuilt = m
        let name = m.components.keys.sorted().last!
        rebuilt.components[name]!.sha256 = String(repeating: "0", count: 64)
        XCTAssertNotEqual(rebuilt.vkd3dCacheKey, m.vkd3dCacheKey, "a rebuilt component starts a new cache")
        var renamed = m
        renamed.displayName = "Something else"
        renamed.notes = ["a note"]
        XCTAssertEqual(renamed.vkd3dCacheKey, m.vkd3dCacheKey, "only the binaries count")
    }

    func testALaunchMakesItsCacheFolderAndDropsOtherBuildsCaches() throws {
        let fm = FileManager.default
        let b = Bottle(url: root.appending(path: "bottle"), settings: BottleSettings(name: "t", engineID: "e"))
        let stale = b.vkd3dCacheRoot.appending(path: "old-engine-12345678")
        try fm.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stale.appending(path: "vkd3d-proton.cache"))
        b.prepareVkd3dCache(environment: ["VKD3D_SHADER_CACHE_PATH": "C:\\highball\\cache\\vkd3d\\new-engine-abcdef01"])
        XCTAssertTrue(fm.fileExists(atPath: b.vkd3dCacheRoot.appending(path: "new-engine-abcdef01").path))
        XCTAssertFalse(fm.fileExists(atPath: stale.path), "another build's cache is removed")

        let kept = b.vkd3dCacheRoot.appending(path: "new-engine-abcdef01/vkd3d-proton.cache")
        try Data("y".utf8).write(to: kept)
        b.prepareVkd3dCache(environment: ["VKD3D_SHADER_CACHE_PATH": "C:\\highball\\cache\\vkd3d\\new-engine-abcdef01"])
        XCTAssertTrue(fm.fileExists(atPath: kept.path), "the current build's cache survives the next launch")

        b.prepareVkd3dCache(environment: ["VKD3D_SHADER_CACHE_PATH": "C:\\games\\cache"])
        b.prepareVkd3dCache(environment: [:])
        XCTAssertTrue(fm.fileExists(atPath: kept.path), "a path a recipe set elsewhere, or none, touches nothing")
    }

    func testSuggestionOffersTheOtherDirectX12RouteAfterAppleFails() {
        XCTAssertEqual(Renderer.suggestion(after: .d3dmetal, vkd3dAvailable: true), .vkd3d)
        XCTAssertEqual(Renderer.suggestion(after: .d3dmetal, vkd3dAvailable: false), .dxvk)
        XCTAssertEqual(Renderer.suggestion(after: .vkd3d), .dxvk)
        XCTAssertEqual(Renderer.suggestion(after: .dxmt, d3dmetalAvailable: false, vkd3dAvailable: true), .vkd3d, "no licence, but the other DirectX 12 route exists")
    }

    // MARK: The ask

    func testAskCopySaysWhereTheSettingCameFromWhenNoRowNeedsIt() {
        let fromEnvironment = GamePageCopy.d3dMetalAsk(title: "Deliver At All Costs Demo", entry: nil)
        XCTAssertTrue(fromEnvironment.contains("environment"), fromEnvironment)
        XCTAssertTrue(fromEnvironment.contains("DXMT"), "the way out is named")
        XCTAssertFalse(fromEnvironment.contains("nothing else to try"), "that sentence belongs to rows with no working alternative")
    }

    // MARK: A recipe

    func testLibraryPlayKeepsTheProgramsModeAheadOfItsRecipe() throws {
        var settings = bottle(renderer: .dxmt).settings
        let pin = Pin(name: "One", path: "One.exe", renderer: .dxvk)
        let row = try JSONDecoder().decode(GameDBEntry.self, from: Data("""
        {"id":"one","title":"One","status":"community"}
        """.utf8))
        XCTAssertNil(settings.launchRenderer(for: row, pin: pin.renderer), "a pin alone is not an explicit launch request")
        settings.gameRenderers[row.id] = .d3dmetal
        let request = settings.launchRenderer(for: row, pin: pin.renderer)
        XCTAssertNil(request, "a program's own mode sets the recipe's aside without becoming a request")
        XCTAssertEqual(Renderer.choose(requested: request, gameOverride: nil, row: row.effectiveRenderer(), environmentExplicit: false,
                                       pin: pin.renderer, environment: settings.renderer), .dxvk)
        XCTAssertEqual(pin.launching(with: request).renderer, .dxvk)
        XCTAssertEqual(settings.launchRenderer(for: row, gameOverride: .wined3d, pin: pin.renderer), .wined3d)
        XCTAssertEqual(settings.launchRenderer(for: row, requested: .dxmt, gameOverride: .wined3d, pin: pin.renderer), .dxmt)
        XCTAssertEqual(settings.launchRenderer(for: row), .d3dmetal)
    }

    /// A program set to DXVK that only has Direct3D 12 still gets the take-over when its game's
    /// recipe has a mode. Its own mode sets the recipe's aside without becoming a launch request,
    /// which the take-over leaves alone (highball#138, #139; the review of highball#929).
    func testAProgramsOwnModeStillGivesWayToDirect3D12WhenItsGameHasARecipeMode() throws {
        let full = try engine(accepted: true)
        var settings = bottle(renderer: .dxmt).settings
        settings.gameRenderers["one"] = .dxmt
        let pin = Pin(name: "One", path: "One.exe", renderer: .dxvk)
        let row = try JSONDecoder().decode(GameDBEntry.self, from: Data("""
        {"id":"one","title":"One","status":"community"}
        """.utf8))
        // What AppState.launch(_:in:renderer:) does for a Library Play of the program.
        func play(gameOverride: Renderer? = nil) -> Renderer? {
            var renderer = settings.launchRenderer(for: row, gameOverride: gameOverride, pin: pin.renderer)
            let wanted = Renderer.choose(requested: renderer, gameOverride: gameOverride, row: row.effectiveRenderer(),
                                         environmentExplicit: settings.rendererExplicit, pin: pin.renderer,
                                         environment: settings.renderer, nativeVulkan: row.nativeVulkan == true)
            if let instead = Renderer.direct3D12TakeOver(chosen: wanted, requested: renderer, gameOverride: gameOverride,
                                                         row: row.effectiveRenderer(), environmentExplicit: settings.rendererExplicit,
                                                         nativeVulkan: row.nativeVulkan == true, engine: full,
                                                         programNeedsDirect3D12: { true }) {
                renderer = instead
            }
            return pin.launching(with: renderer).renderer
        }
        XCTAssertEqual(play(), .d3dmetal, "the program's DXVK has no Direct3D 12, so the take-over decides, not the recipe's DXMT")
        XCTAssertEqual(play(gameOverride: .dxvk), .dxvk, "the player's Mode for this game still stands")
    }

    func testSavedModesWithoutALicencePromptFallBackToTheEnvironment() throws {
        let b = bottle(renderer: .dxvk, explicit: true)
        var notes: [String] = []
        for eng in [try engine(accepted: false), try engine(ships: ["dxvk"], accepted: true)] {
            let request = Renderer.d3dmetal.ifAvailable(in: eng, for: "One") { notes.append($0) }
            XCTAssertNil(request)
            XCTAssertEqual(try b.effectiveRenderer(requested: request, engine: eng).renderer, .dxvk)
            XCTAssertThrowsError(try b.effectiveRenderer(requested: .d3dmetal, engine: eng))
        }
        let available = try engine(accepted: true)
        XCTAssertEqual(Renderer.d3dmetal.ifAvailable(in: available, for: "One") { notes.append($0) }, .d3dmetal)
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes.first?.contains("licence") == true)
        XCTAssertTrue(notes.last?.contains("has no D3DMetal") == true)
    }

    func testGameRendererAndRendererStepAreRejectedBeforeAnyChanges() async throws {
        let b = Bottle(url: root, settings: bottle(renderer: .dxmt).settings)
        var runner = RecipeRunner(engine: try engine(accepted: true), bottle: b)
        let recipe = Recipe(id: "one", kind: .game, title: "One", gameRenderer: .d3dmetal,
                            steps: [.environment(name: "FLAG", value: "1"), .renderer(.dxvk)])
        do {
            _ = try await runner.apply(recipe)
            XCTFail("Expected a conflicting renderer step to fail")
        } catch HighballError.invalid(let message) {
            XCTAssertTrue(message.contains("gameRenderer"))
        }
        XCTAssertEqual(runner.bottle.settings.renderer, .dxmt)
        XCTAssertTrue(runner.bottle.settings.gameRenderers.isEmpty)
        XCTAssertTrue(runner.bottle.settings.gameEnvironment.isEmpty)
        XCTAssertTrue(runner.bottle.settings.recipes.isEmpty)
    }

    func testGameRendererSurvivesReloadAndOnlyChangesThatGamesLaunch() async throws {
        let eng = try engine(accepted: true)
        let bottle = Bottle(url: root, settings: bottle(renderer: .dxmt, explicit: true).settings)
        let recipe = try JSONDecoder().decode(Recipe.self, from: Data("""
        {"id":"one","title":"One","kind":"game","optIn":true,"gameRenderer":"d3dmetal","steps":[]}
        """.utf8))
        var row = try JSONDecoder().decode(GameDBEntry.self, from: Data("""
        {"id":"one","title":"One","status":"community","renderer":"dxvk"}
        """.utf8))
        XCTAssertNil(bottle.settings.launchRenderer(for: row), "an unapplied optional fix has no effect")
        var runner = RecipeRunner(engine: eng, bottle: bottle)
        _ = try await runner.apply(recipe)
        let saved = try Bottle.load(root)
        XCTAssertEqual(saved.settings.renderer, .dxmt)
        XCTAssertTrue(saved.settings.rendererExplicit)
        let request = saved.settings.launchRenderer(for: row)
        XCTAssertEqual(request, .d3dmetal)
        XCTAssertEqual(Renderer.choose(requested: request, gameOverride: nil, row: row.renderer, environmentExplicit: true,
                                       pin: .wined3d, environment: .dxmt), .d3dmetal)
        XCTAssertEqual(saved.settings.launchRenderer(for: row, gameOverride: .dxvk), .dxvk)
        XCTAssertEqual(saved.settings.launchRenderer(for: row, requested: .wined3d, gameOverride: .dxvk), .wined3d)
        XCTAssertEqual(request?.availability(in: try engine(accepted: false)), .needsLicence("apple-gptk-license-2023-08-17"))
        XCTAssertNil(saved.settings.launchRenderer(for: nil))
        row.nativeVulkan = true
        XCTAssertNil(saved.settings.launchRenderer(for: row))
        row.nativeVulkan = false
        row.id = "two"
        let other = saved.settings.launchRenderer(for: row)
        XCTAssertNil(other)
        let game = try saved.environment(engine: eng, renderer: request)
        let usual = try saved.environment(engine: eng, renderer: other)
        XCTAssertNotNil(SteamRestart.reason(live: usual, wanted: game, wantedRenderer: "d3dmetal"))
        XCTAssertNotNil(SteamRestart.reason(live: game, wanted: usual, wantedRenderer: "dxmt"))
        XCTAssertNil(SteamRestart.reason(live: game, wanted: game, wantedRenderer: "d3dmetal"))
    }

    func testReapplyingChangesOrClearsOnlyThisGamesRenderer() async throws {
        let old = try JSONDecoder().decode(BottleSettings.self, from: Data(#"{"name":"t","engineID":"e"}"#.utf8))
        XCTAssertTrue(old.gameRenderers.isEmpty)
        var runner = RecipeRunner(engine: try engine(accepted: true), bottle: Bottle(url: root, settings: old))
        var recipe = Recipe(id: "one", kind: .game, title: "One", gameRenderer: .dxvk, steps: [])
        runner.bottle.settings.gameRenderers["two"] = .wined3d
        _ = try await runner.apply(recipe)
        recipe.gameRenderer = .d3dmetal
        _ = try await runner.apply(recipe)
        XCTAssertEqual(runner.bottle.settings.gameRenderers, ["one": .d3dmetal, "two": .wined3d])
        recipe.gameRenderer = nil
        _ = try await runner.apply(recipe)
        let settings = try Bottle.load(root).settings
        XCTAssertEqual(settings.gameRenderers, ["two": .wined3d])
        XCTAssertEqual(settings.renderer, .dxmt)
        XCTAssertFalse(settings.rendererExplicit)
        recipe.steps = [.renderer(.dxvk)]
        _ = try await runner.apply(recipe)
        XCTAssertEqual(runner.bottle.settings.renderer, .dxvk, "existing renderer steps still set the bottle mode")
    }

    func testPreviewRouteCanSetAGameModeWithoutClaimingTheBottleDefault() async throws {
        var recipe = try JSONDecoder().decode(Recipe.self, from: Data("""
        {"id":"one","title":"One","kind":"game","renderer":"dxvk","steps":[],
         "previewRoute":{"engine":"arm64-b-r1","gameRenderer":"wined3d","steps":[]}}
        """.utf8))
        var runner = RecipeRunner(engine: try engine(accepted: true), bottle: Bottle(url: root, settings: bottle(renderer: .dxmt).settings))
        _ = try await runner.apply(recipe.routed(onEngine: "arm64-b-r2"))
        XCTAssertEqual(runner.bottle.settings.gameRenderers["one"], .wined3d)
        XCTAssertEqual(runner.bottle.settings.renderer, .dxmt)
        XCTAssertFalse(runner.bottle.settings.rendererExplicit)
        recipe.gameRenderer = .d3dmetal
        recipe.previewRoute?.gameRenderer = nil
        recipe.previewRoute?.renderer = .dxvk
        XCTAssertNil(recipe.route?.gameRenderer, "a route naming its own bottle mode replaces the base game's request")
    }

    /// A route whose own steps set the mode does not take the base game's gameRenderer: RecipeRunner.apply refuses the
    /// two together, and Play, which drops that error, launched without the route every time. At 3849c98 the route
    /// inherited it (the review of 0.10.33).
    func testARouteWithARendererStepDoesNotInheritTheGameMode() async throws {
        let recipe = try JSONDecoder.highball.decode(Recipe.self, from: Data("""
        {"id":"one","title":"One","kind":"game","gameRenderer":"d3dmetal","steps":[],
         "previewRoute":{"engine":"arm64-b-r1","steps":[{"type":"environment","name":"FLAG","value":"1"},{"type":"renderer","renderer":"vkd3d"}]}}
        """.utf8))
        let route = try XCTUnwrap(recipe.route)
        XCTAssertNil(route.gameRenderer, "the route's renderer step sets its mode")
        var runner = RecipeRunner(engine: try engine(ships: ["dxmt", "dxvk", "d9vk", "vkd3d"], accepted: true),
                                  bottle: Bottle(url: root, settings: bottle(renderer: .dxmt).settings))
        _ = try await runner.apply(recipe.routed(onEngine: "arm64-b-r2"))
        XCTAssertEqual(runner.bottle.settings.renderer, .vkd3d, "the step applied")
        XCTAssertNil(runner.bottle.settings.gameRenderers["one"])
        XCTAssertEqual(runner.bottle.settings.gameEnvironment["one"], ["FLAG": "1"])
        // A route with neither a mode nor a renderer step still inherits it, and one with its own gameRenderer keeps it.
        var plain = recipe
        plain.previewRoute?.steps = [.environment(name: "FLAG", value: "1")]
        XCTAssertEqual(plain.route?.gameRenderer, .d3dmetal)
        plain.previewRoute?.gameRenderer = .dxvk
        XCTAssertEqual(plain.route?.gameRenderer, .dxvk)
    }

    func testInvalidOrFailedRecipeDoesNotSetAGameMode() async throws {
        var runner = RecipeRunner(engine: try engine(accepted: true), bottle: Bottle(url: root, settings: bottle(renderer: .dxmt).settings))
        for kind in [Recipe.Kind.launcher, .tweak, .game] {
            let steps: [Recipe.Step] = kind == .game ? [.copy(from: "missing", to: "unused", asNative: false)] : []
            let recipe = Recipe(id: "one", kind: kind, title: "One", gameRenderer: .d3dmetal, steps: steps)
            do {
                _ = try await runner.apply(recipe)
                XCTFail("Should reject a non-game recipe or fail the missing copy")
            } catch {
                XCTAssertTrue(runner.bottle.settings.gameRenderers.isEmpty)
                XCTAssertTrue(runner.bottle.settings.recipes.isEmpty)
            }
        }
    }

    func testRecipeDoesNotSetAModeTheEngineCannotRun() {
        let settings = BottleSettings(name: "t", engineID: "e")
        XCTAssertEqual(RecipeRunner.rendererToApply(recipeRenderer: .d3dmetal, settings: settings, available: true), .d3dmetal)
        XCTAssertNil(RecipeRunner.rendererToApply(recipeRenderer: .d3dmetal, settings: settings, available: false), "#61: the recipe's mode must not outlive what the engine can do")
        var explicit = settings; explicit.renderer = .dxvk; explicit.rendererExplicit = true
        XCTAssertNil(RecipeRunner.rendererToApply(recipeRenderer: .d3dmetal, settings: explicit, available: true), "#29 still holds")
    }
}
