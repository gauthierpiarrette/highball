import XCTest
@testable import HighballKit

/// Every engine manifest the app bundles must decode, and the ones with a purpose beyond the
/// default must carry the settings that purpose rests on: r6 exists to offer D3DMetal from
/// GPTK 4 on macOS 27 with its Metal 4 backend off (highball#85), and a manifest that lost any
/// of that would ship silently, since nothing else reads those fields before a user picks it.
final class BundledEngineTests: XCTestCase {
    private var engines: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "spike/engines")
    }

    private func manifests() throws -> [EngineManifest] {
        let files = try FileManager.default.contentsOfDirectory(at: engines, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertFalse(files.isEmpty, "no bundled manifests under spike/engines")
        return try files.map { try EngineManifest.load(from: $0) }
    }

    func testEveryBundledManifestDecodesWithAUniqueIdAndAFloor() throws {
        let all = try manifests()
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "duplicate engine ids among the bundled manifests")
        for m in all {
            XCTAssertNoThrow(try m.validate(), m.id)
            XCTAssertFalse(m.minMacOS.isEmpty, "\(m.id) has no minMacOS")
            XCTAssertTrue(m.runs(onMacOS: "99.0"), "\(m.id): a floor nothing satisfies")
        }
    }

    func testDefaultManifestMeetsTheEngineContract() throws {
        let manifest = try EngineManifest.load(from: engines.deletingLastPathComponent().appending(path: "engine-manifest.json"))
        XCTAssertNoThrow(try manifest.validate())
    }

    /// The arm64 line rests on what Apple added in macOS 26.5 (4 KB pages for a process, the x18 register, x86 memory
    /// ordering per thread), so no arm64 manifest may say it runs on anything older: 0.10.20 shipped r1, r3 and r5 with
    /// a floor of 15.0 and Play offered them on any macOS.
    func testEveryArm64EngineNeedsMacOS26_5() throws {
        let arm64 = try manifests().filter(\.isNativeARM64)
        XCTAssertFalse(arm64.isEmpty)
        for m in arm64 {
            XCTAssertFalse(m.runs(onMacOS: "26.4.9"), "\(m.id) says it runs below macOS 26.5")
            // The KosmicKrisp line asks for more: its driver has only been measured on macOS 27.
            if EngineManifest.line(of: m.id) == "arm64-kk-wine11.18" { XCTAssertEqual(m.minMacOS, "27.0"); continue }
            XCTAssertTrue(m.runs(onMacOS: "26.5"), "\(m.id) refuses macOS 26.5")
        }
    }

    func testR6CarriesGPTK4D3DMetalOnMacOS27WithTheMetal4BackendOff() throws {
        let r6 = try XCTUnwrap(try manifests().first { $0.id == "x64-sikarugir10.0_6-r6" }, "r6 manifest missing")
        XCTAssertEqual(r6.minMacOS, "27.0")
        XCTAssertFalse(r6.runs(onMacOS: "26.6.2"), "r6 was measured on 27 only and must not be offered below it")
        XCTAssertEqual(r6.baseEnv?["D3DM_MTL4"], "0", "the Metal 4 backend ends UE5 titles within a minute on 4.0b2")
        let d3dmetal = try XCTUnwrap(r6.components["d3dmetal"], "r6 has no d3dmetal component")
        XCTAssertEqual(d3dmetal.sha256, "96cbbe89b71cb07cc33bd761ae4b79452b9cdf3198593dfb779036caf85f07a9")
        XCTAssertEqual(d3dmetal.extract?.into, "renderers/d3dmetal", "rendererDir prefers the engine's own renderers/d3dmetal")
        XCTAssertEqual(d3dmetal.license, "apple-gptk-license-2023-08-17", "same licence text as GPTK 3, same gate")
    }

    /// r19 is r17 with a rebuilt Wine (patches 0017 to 0019) and the new shim; r18 is the same
    /// plus D3DMetal 4 for the games that need it (Forza Horizon 6), numbered below on purpose,
    /// like the Wine 10 line's r20 under r21: a recipe pinning an earlier Wine 11 revision is
    /// offered the newest revision carrying its pin, which must stay a D3DMetal 3 one, so the
    /// verified D3DMetal games on that line (Guardians, Persona 5 Royal...) keep their D3DMetal.
    func testR19IsR17WithTheNewWineAndShimAndR18AddsOnlyD3DMetal4() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        let r17 = try one("x64-crossover26.3-r17"), r18 = try one("x64-crossover26.3-r18"), r19 = try one("x64-crossover26.3-r19")
        XCTAssertEqual(r19.minMacOS, r17.minMacOS, "r19 must keep r17's floor")
        XCTAssertEqual(Set(r19.components.keys), Set(r17.components.keys))
        for (name, c) in r17.components where name != "wine" && name != "d3dmetal-tsshim" {
            XCTAssertEqual(r19.components[name]?.sha256, c.sha256, "\(name) drifted from r17, so its download is not reused")
        }
        XCTAssertNotEqual(r19.components["wine"]?.sha256, r17.components["wine"]?.sha256, "r19 carries the rebuilt Wine")
        for (name, c) in r19.components {
            XCTAssertEqual(r18.components[name]?.sha256, c.sha256, "r18 must carry r19's \(name) unchanged")
        }
        XCTAssertEqual(Set(r18.components.keys), Set(r19.components.keys).union(["d3dmetal"]))
        XCTAssertEqual(r18.minMacOS, "27.0")
        XCTAssertFalse(r18.runs(onMacOS: "26.6.2"), "D3DMetal 4 is measured on macOS 27 only")
        XCTAssertEqual(r18.baseEnv?["D3DM_MTL4"], "0", "the Metal 4 backend ends UE5 titles within a minute on 4.0b2")
        XCTAssertEqual(r18.components["d3dmetal"]?.sha256, try one("x64-sikarugir10.0_6-r20").components["d3dmetal"]?.sha256,
                       "the same D3DMetal 4 component as the Wine 10 line, downloaded once")
        XCTAssertFalse(EngineManifest.satisfies(current: r19, wanted: r18), "r19 lacks D3DMetal 4")
        XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: r19, to: r18), "same Wine: moving between the two is cheap")
    }

    /// r21 is r19 and r20 is r18 with the Wine rebuilt for patch 0020 (the Mac driver stops doubling
    /// HORZRES and VERTRES in retina mode, highball#261), 0021 (GL_ARB_ES2_compatibility's calls in
    /// legacy OpenGL contexts, highball-db#349) and the refreshed 0012, numbered the same
    /// way: the D3DMetal 4 one below, so every older plain pin is offered the D3DMetal 3 revision
    /// and Forza Horizon 6's pin on r18 is offered r20.
    func testR21AndR20AreR19AndR18WithTheRetinaFixedWine() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        for (new, old) in [("x64-crossover26.3-r21", "x64-crossover26.3-r19"), ("x64-crossover26.3-r20", "x64-crossover26.3-r18")] {
            let n = try one(new), o = try one(old)
            XCTAssertEqual(Set(n.components.keys), Set(o.components.keys), "\(new) has \(old)'s components")
            for (name, c) in o.components where name != "wine" {
                XCTAssertEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) must be \(old)'s, only Wine is rebuilt")
            }
            XCTAssertNotEqual(n.components["wine"]?.sha256, o.components["wine"]?.sha256, "\(new) carries the rebuilt Wine")
            XCTAssertTrue(n.components["wine"]?.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/engine-wine-11.0-") == true)
            XCTAssertEqual(n.minMacOS, o.minMacOS)
            XCTAssertEqual(n.baseEnv, o.baseEnv)
        }
        XCTAssertEqual(try one("x64-crossover26.3-r20").components["wine"]?.sha256, try one("x64-crossover26.3-r21").components["wine"]?.sha256,
                       "one Wine build behind both, downloaded once")
        // Every older plain Wine 11 pin is offered the newest plain revision on macOS 27 (r37 since
        // the D3DMetal 4 line moved to r36, below), never a D3DMetal 4 one.
        for pin in ["x64-crossover26.3-r5", "x64-crossover26.3-r7", "x64-crossover26.3-r8", "x64-crossover26.3-r9", "x64-crossover26.3-r15", "x64-crossover26.3-r19",
                    "x64-crossover26.3-r21", "x64-crossover26.3-r23", "x64-crossover26.3-r25", "x64-crossover26.3-r27",
                    "x64-crossover26.3-r29", "x64-crossover26.3-r31", "x64-crossover26.3-r33", "x64-crossover26.3-r35"] {
            let wanted = try one(pin)
            let offered = all.filter { EngineManifest.satisfies(current: $0, wanted: wanted) && $0.runs(onMacOS: "27.0") }
                .max { (EngineManifest.revision(of: $0.id) ?? 0) < (EngineManifest.revision(of: $1.id) ?? 0) }
            XCTAssertEqual(offered?.id, "x64-crossover26.3-r37", "a pin on \(pin) must get the newest D3DMetal 3 revision")
        }
        let forzaPin = try one("x64-crossover26.3-r18")
        let forOffer = all.filter { EngineManifest.satisfies(current: $0, wanted: forzaPin) && $0.runs(onMacOS: "27.0") }
            .max { (EngineManifest.revision(of: $0.id) ?? 0) < (EngineManifest.revision(of: $1.id) ?? 0) }
        XCTAssertEqual(forOffer?.id, "x64-crossover26.3-r36", "Forza Horizon 6's pin gets the newest D3DMetal 4 revision")
        XCTAssertFalse(EngineManifest.satisfies(current: try one("x64-crossover26.3-r21"), wanted: forzaPin), "r21 lacks D3DMetal 4")
    }

    /// r23 is r21 and r22 is r20 with Highball's audio library added, the one the Wine 10 engines have carried
    /// since r19: its buffer cap is a no-op on top of patch 0015, and its limiter turns a float mix that goes
    /// over full scale down instead of letting the Mac clip it (Paperback, highball-db#349). Numbered like
    /// r21 and r20, the D3DMetal 4 one below, so plain pins are offered r23 and Forza Horizon 6's r22.
    func testR23AndR22AreR21AndR20WithTheAudioLibrary() throws {
        let all = try manifests() + [try EngineManifest.load(from: engines.deletingLastPathComponent().appending(path: "engine-manifest.json"))]
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        for (new, old) in [("x64-crossover26.3-r23", "x64-crossover26.3-r21"), ("x64-crossover26.3-r22", "x64-crossover26.3-r20")] {
            let n = try one(new), o = try one(old)
            XCTAssertEqual(Set(n.components.keys), Set(o.components.keys).union(["audiobuf"]), "\(new) is \(old) plus the audio library")
            for (name, c) in o.components {
                XCTAssertEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) must be \(old)'s, only the library is new")
            }
            let audio = try XCTUnwrap(n.components["audiobuf"])
            XCTAssertEqual(audio.extract?.into, "frameworks/libhbaudiobuf.dylib", "where Bottle.environment looks for it")
            XCTAssertEqual(audio.sha256, try one("x64-sikarugir10.0_6-r26").components["audiobuf"]?.sha256, "the same archive as the Wine 10 engines")
            XCTAssertEqual(n.minMacOS, o.minMacOS)
            XCTAssertEqual(n.baseEnv, o.baseEnv)
            XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: o, to: n), "same Wine: moving over skips the Windows setup")
        }
        XCTAssertFalse(EngineManifest.satisfies(current: try one("x64-crossover26.3-r23"), wanted: try one("x64-crossover26.3-r18")), "r23 lacks D3DMetal 4")
    }

    /// r25 is r23 and r24 is r22 with three components rebuilt: Wine with patches 0022 to 0024 (Tx's spatial
    /// audio fold-down for Forza Horizon 6, highball#313, and the app package lookups Forza Horizon 4 waits
    /// on), the D3DMetal shim with its opt-in 64-bit atomics answer (Capcom's RE Engine), and MoltenVK with
    /// the shadow readback the Wine 10 engines have had since their r24 (highball#283). Numbered like r23 and
    /// r22, the D3DMetal 4 one below.
    func testR25AndR24AreR23AndR22WithTheNewWineShimAndMoltenVK() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        let rebuilt: Set<String> = ["wine", "d3dmetal-tsshim", "moltenvk"]
        for (new, old) in [("x64-crossover26.3-r25", "x64-crossover26.3-r23"), ("x64-crossover26.3-r24", "x64-crossover26.3-r22")] {
            let n = try one(new), o = try one(old)
            XCTAssertEqual(Set(n.components.keys), Set(o.components.keys), "\(new) has \(old)'s components")
            for (name, c) in o.components {
                if rebuilt.contains(name) {
                    XCTAssertNotEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) is rebuilt")
                    XCTAssertEqual(n.components[name]?.extract?.into, c.extract?.into, "\(new)/\(name) unpacks where \(old)'s did")
                } else {
                    XCTAssertEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) must be \(old)'s")
                }
            }
            XCTAssertEqual(n.minMacOS, o.minMacOS)
            XCTAssertEqual(n.baseEnv, o.baseEnv)
            XCTAssertTrue(EngineManifest.needsPrefixRefresh(from: o, to: n), "a new Wine: moving over runs the Windows setup")
        }
        for name in rebuilt {
            XCTAssertEqual(try one("x64-crossover26.3-r24").components[name]?.sha256, try one("x64-crossover26.3-r25").components[name]?.sha256,
                           "one \(name) archive behind both, downloaded once")
        }
        let readback = try XCTUnwrap(try one("x64-crossover26.3-r25").components["moltenvk"])
        XCTAssertTrue(readback.url.absoluteString.hasSuffix("moltenvk-1.4.2-shadow-import-1-linear-fallback-1-shadow-readback-1-x86_64.tar.gz"))
        XCTAssertFalse(EngineManifest.satisfies(current: try one("x64-crossover26.3-r25"), wanted: try one("x64-crossover26.3-r18")), "r25 lacks D3DMetal 4")
    }

    /// r26 is r24 with Apple's D3DMetal from Game Porting Toolkit 4.0 beta 3 (D3D12GetInterface and a
    /// d3d12core.dll for the Agility SDK, shader model 6.7) and the shim built for it, whose exports follow
    /// beta 3's ordinals. r27 is r25 under a new number, every archive the same, so plain pins keep landing
    /// on a D3DMetal 3 revision above the D3DMetal 4 one.
    func testR26IsR24WithD3DMetal4Beta3AndR27IsR25Renumbered() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        let r24 = try one("x64-crossover26.3-r24"), r25 = try one("x64-crossover26.3-r25")
        let r26 = try one("x64-crossover26.3-r26"), r27 = try one("x64-crossover26.3-r27")
        XCTAssertEqual(Set(r26.components.keys), Set(r24.components.keys))
        for (name, c) in r24.components {
            if name == "d3dmetal" || name == "d3dmetal-tsshim" {
                XCTAssertNotEqual(r26.components[name]?.sha256, c.sha256, "r26/\(name) is new")
                XCTAssertEqual(r26.components[name]?.extract?.into, c.extract?.into, "r26/\(name) unpacks where r24's did")
            } else {
                XCTAssertEqual(r26.components[name]?.sha256, c.sha256, "r26/\(name) must be r24's")
            }
        }
        XCTAssertTrue(r26.components["d3dmetal"]?.url.absoluteString.hasSuffix("d3dmetal-4.0b3-gptk4.tar.xz") == true)
        XCTAssertEqual(r26.components["d3dmetal"]?.license, r24.components["d3dmetal"]?.license, "the same Apple licence text")
        XCTAssertEqual(r26.minMacOS, "27.0")
        XCTAssertEqual(r26.baseEnv, r24.baseEnv, "D3DM_MTL4=0 stays")
        XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: r24, to: r26), "same Wine: moving over skips the Windows setup")
        XCTAssertEqual(Set(r27.components.keys), Set(r25.components.keys))
        for (name, c) in r25.components { XCTAssertEqual(r27.components[name]?.sha256, c.sha256, "r27/\(name) must be r25's") }
        XCTAssertEqual(r27.minMacOS, r25.minMacOS)
        XCTAssertEqual(r27.baseEnv, r25.baseEnv)
        XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: r25, to: r27))
        XCTAssertFalse(EngineManifest.satisfies(current: r27, wanted: try one("x64-crossover26.3-r18")), "r27 lacks D3DMetal 4")
    }

    /// r28 is r26 with the D3DMetal shim rebuilt to write out input layout offsets given as
    /// D3D12_APPEND_ALIGNED_ELEMENT, which D3DMetal 4.0 beta 2 and beta 3 place wrongly (Forza Horizon 6's
    /// liveries, highball#290). r29 is r27 under a new number, every archive the same, so plain pins keep
    /// landing on a D3DMetal 3 revision above the D3DMetal 4 one.
    func testR28IsR26WithTheInputLayoutShimAndR29IsR27Renumbered() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        let r26 = try one("x64-crossover26.3-r26"), r27 = try one("x64-crossover26.3-r27")
        let r28 = try one("x64-crossover26.3-r28"), r29 = try one("x64-crossover26.3-r29")
        XCTAssertEqual(Set(r28.components.keys), Set(r26.components.keys))
        for (name, c) in r26.components {
            if name == "d3dmetal-tsshim" {
                XCTAssertNotEqual(r28.components[name]?.sha256, c.sha256, "r28/\(name) is new")
                XCTAssertEqual(r28.components[name]?.extract?.into, c.extract?.into, "r28/\(name) unpacks where r26's did")
            } else {
                XCTAssertEqual(r28.components[name]?.sha256, c.sha256, "r28/\(name) must be r26's")
            }
        }
        let shim = try XCTUnwrap(r28.components["d3dmetal-tsshim"])
        XCTAssertTrue(shim.url.absoluteString.hasSuffix("/d3dmetal-tsshim-20261020/d3dmetal-tsshim-20261020.tar.xz"))
        XCTAssertEqual(r28.minMacOS, r26.minMacOS)
        XCTAssertEqual(r28.baseEnv, r26.baseEnv)
        XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: r26, to: r28), "same Wine: moving over skips the Windows setup")
        XCTAssertTrue(EngineManifest.satisfies(current: r28, wanted: try one("x64-crossover26.3-r18")), "r28 carries D3DMetal 4")
        XCTAssertEqual(Set(r29.components.keys), Set(r27.components.keys))
        for (name, c) in r27.components { XCTAssertEqual(r29.components[name]?.sha256, c.sha256, "r29/\(name) must be r27's") }
        XCTAssertEqual(r29.minMacOS, r27.minMacOS)
        XCTAssertEqual(r29.baseEnv, r27.baseEnv)
        XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: r27, to: r29))
        XCTAssertFalse(EngineManifest.satisfies(current: r29, wanted: try one("x64-crossover26.3-r18")), "r29 lacks D3DMetal 4")
    }

    /// r30 and r31 are r28 and r29 with one new Wine build between them (patches 0025 to 0029, the 32-bit side
    /// built with SSE2 maths), a new MoltenVK and audio library, and athei's x87 sidecar added; the renderers and
    /// D3DMetal stay. r31 is numbered above r30 so plain pins keep landing on D3DMetal 3.
    func testR30AndR31AreR28AndR29WithTheNewWine() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        let rebuilt: Set<String> = ["wine", "moltenvk", "audiobuf"]
        for (old, new) in [("x64-crossover26.3-r28", "x64-crossover26.3-r30"), ("x64-crossover26.3-r29", "x64-crossover26.3-r31")] {
            let o = try one(old), n = try one(new)
            XCTAssertEqual(Set(n.components.keys), Set(o.components.keys).union(["x87sidecar"]), "\(new) adds only the x87 sidecar")
            for (name, c) in o.components {
                if rebuilt.contains(name) { XCTAssertNotEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) is new") }
                else { XCTAssertEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) must be \(old)'s") }
            }
            XCTAssertEqual(n.minMacOS, o.minMacOS)
            XCTAssertEqual(n.baseEnv, o.baseEnv)
            XCTAssertTrue(n.components["wine"]?.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/engine-wine-11.0-") == true)
        }
        let r30 = try one("x64-crossover26.3-r30"), r31 = try one("x64-crossover26.3-r31")
        XCTAssertEqual(r30.components["wine"]?.sha256, r31.components["wine"]?.sha256, "one Wine build behind both, downloaded once")
        XCTAssertTrue(EngineManifest.satisfies(current: r30, wanted: try one("x64-crossover26.3-r18")), "r30 carries D3DMetal 4")
        XCTAssertFalse(EngineManifest.satisfies(current: r31, wanted: try one("x64-crossover26.3-r18")), "r31 lacks D3DMetal 4")
    }

    /// r32 and r33 are r30 and r31 with one rebuilt Wine: patch 0030 (gdi32 exports
    /// D3DKMTSetProcessSchedulingPriorityClass for Steam's client service, highball#699) and a Unix side
    /// with no Homebrew paths (highball#698). Every other archive is the base's, so only Wine downloads.
    func testR32AndR33AreR30AndR31WithTheNewWine() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        for (old, new) in [("x64-crossover26.3-r30", "x64-crossover26.3-r32"), ("x64-crossover26.3-r31", "x64-crossover26.3-r33")] {
            let o = try one(old), n = try one(new)
            XCTAssertEqual(Set(n.components.keys), Set(o.components.keys), "\(new) has \(old)'s components")
            for (name, c) in o.components where name != "wine" {
                XCTAssertEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) must be \(old)'s, only Wine is rebuilt")
            }
            XCTAssertNotEqual(n.components["wine"]?.sha256, o.components["wine"]?.sha256, "\(new) carries the rebuilt Wine")
            XCTAssertTrue(n.components["wine"]?.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/engine-wine-11.0-") == true)
            XCTAssertEqual(n.minMacOS, o.minMacOS)
            XCTAssertEqual(n.baseEnv, o.baseEnv)
        }
        let r32 = try one("x64-crossover26.3-r32"), r33 = try one("x64-crossover26.3-r33")
        XCTAssertEqual(r32.components["wine"]?.sha256, r33.components["wine"]?.sha256, "one Wine build behind both, downloaded once")
        XCTAssertTrue(EngineManifest.satisfies(current: r32, wanted: try one("x64-crossover26.3-r18")), "r32 carries D3DMetal 4")
        XCTAssertFalse(EngineManifest.satisfies(current: r33, wanted: try one("x64-crossover26.3-r18")), "r33 lacks D3DMetal 4")
    }

    /// r34 and r35 are r32 and r33 with one rebuilt Wine: patch 0031, which lets a game's recipe keep the macOS QoS
    /// value in %gs:0x20 with HB_FIBER_MIRROR=0 instead of the fiber mirror (Diablo II: Resurrected, highball#371).
    /// Every other archive is the base's, so only Wine downloads.
    func testR34AndR35AreR32AndR33WithTheFiberSwitchWine() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        for (old, new) in [("x64-crossover26.3-r32", "x64-crossover26.3-r34"), ("x64-crossover26.3-r33", "x64-crossover26.3-r35")] {
            let o = try one(old), n = try one(new)
            XCTAssertEqual(Set(n.components.keys), Set(o.components.keys), "\(new) has \(old)'s components")
            for (name, c) in o.components where name != "wine" {
                XCTAssertEqual(n.components[name]?.sha256, c.sha256, "\(new)/\(name) must be \(old)'s, only Wine is rebuilt")
            }
            XCTAssertNotEqual(n.components["wine"]?.sha256, o.components["wine"]?.sha256, "\(new) carries the rebuilt Wine")
            XCTAssertEqual(n.components["wine"]?.url.absoluteString,
                           "https://github.com/gauthierpiarrette/highball-engine/releases/download/engine-wine-11.0-20261114T185735Z-fiber-mirror-switch/engine-wine-11.0-20261114T185735Z-fiber-mirror-switch.tar.gz")
            XCTAssertEqual(n.minMacOS, o.minMacOS)
            XCTAssertEqual(n.baseEnv, o.baseEnv)
            XCTAssertEqual(n.displayName, o.displayName.replacingOccurrences(of: String(old.suffix(3)), with: String(new.suffix(3))))
        }
        let r34 = try one("x64-crossover26.3-r34"), r35 = try one("x64-crossover26.3-r35")
        XCTAssertEqual(r34.components["wine"]?.sha256, r35.components["wine"]?.sha256, "one Wine build behind both, downloaded once")
        XCTAssertTrue(EngineManifest.satisfies(current: r34, wanted: try one("x64-crossover26.3-r18")), "r34 carries D3DMetal 4")
        XCTAssertFalse(EngineManifest.satisfies(current: r35, wanted: try one("x64-crossover26.3-r18")), "r35 lacks D3DMetal 4")
    }

    /// r36 and r37 are r34 and r35 with one rebuilt Wine, the newer x87 helper and two more MoltenVK patches. The Wine adds
    /// patches 0032 to 0035, 0037, 0043 to 0047 and 0055 to 0058: 0044 (AES-ECB decryption divided by zero, Astroneer,
    /// highball#912), 0045 (HB_MF_SYSMEM_VIDEO=1, Drunken Goddess Reflux, highball#903), 0046 (a TCP socket's port read
    /// again under a content filter, highball#953), 0047 (no wineserver assert when TCP sockets change state during a
    /// table read), 0055 (an msync WaitAll on an abandoned mutex returns), 0056 (upstream RtlVirtualUnwind2 with NULL
    /// outputs, highball#268), 0057 (F2 and F3 on a rotate or shift under Rosetta, highball-db#1480) and 0058
    /// (HB_VK_VENDOR_ID and its companions, highball#666). The helper is athei's x87sidecar at 052944f with x87sidecar
    /// patch 0003, which Age of Empires IV's 0032 and 0043 need. The MoltenVK adds idtech-features (HB_MVK_IDTECH_FEATURES=1,
    /// highball#985) and fragment-inputs (HB_MVK_LENIENT_INTERFACES=1, highball#882) to r34's and r35's patches. Nothing
    /// else differs, not even the Steam browser defaults or the Direct3D 9 rule, so only those three download.
    func testR36AndR37AreR34AndR35WithTheNewWineX87HelperAndMoltenVK() throws {
        let all = try manifests()
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for (old, new) in [("x64-crossover26.3-r34", "x64-crossover26.3-r36"), ("x64-crossover26.3-r35", "x64-crossover26.3-r37")] {
            let o = try one(old), n = try one(new)
            let wine = try XCTUnwrap(n.components["wine"])
            XCTAssertNotEqual(wine.sha256, o.components["wine"]?.sha256, "\(new) carries the rebuilt Wine")
            XCTAssertEqual(wine.sha256, "ac3212fd95b20b1460c3e9a73c5f3a49ad8a761744733840f9f47f7088837e43")
            XCTAssertEqual(wine.size, 335_795_010)
            XCTAssertEqual(wine.url.absoluteString,
                           "https://github.com/gauthierpiarrette/highball-engine/releases/download/engine-wine-11.0-20261225T230017Z-main-0055-0058/engine-wine-11.0-20261225T230017Z-main-0055-0058.tar.gz")
            let mvk = try XCTUnwrap(n.components["moltenvk"])
            XCTAssertNotEqual(mvk.sha256, o.components["moltenvk"]?.sha256, "\(new) carries the MoltenVK with idtech-features and fragment-inputs")
            XCTAssertEqual(mvk.sha256, "169f4b1f1d03578aba2ca9bd60b0158b060a32314a7cb18504e545984f61c183")
            XCTAssertEqual(mvk.size, 1_738_427)
            XCTAssertEqual(mvk.url.absoluteString,
                           "https://github.com/gauthierpiarrette/highball/releases/download/engine-components/moltenvk-1.4.2-shadow-import-1-linear-fallback-1-shadow-readback-1-device-memory-cap-1-cache-drawid-present-1-lenient-interfaces-1-idtech-features-1-fragment-inputs-1-x86_64.tar.gz")
            XCTAssertEqual(mvk.version, (o.components["moltenvk"]?.version ?? "") + "+idtech-features-1+fragment-inputs-1", "the base's patches plus two")
            let x87 = try XCTUnwrap(n.components["x87sidecar"])
            XCTAssertEqual(x87.sha256, "14fcf1baa0f8b74dc816cc74c3412250cf9c87d9381c3920a54a93d761020588", "\(new) carries the 052944f helper with patch 0003")
            XCTAssertEqual(x87.size, 195_040)
            XCTAssertEqual(x87.url.absoluteString,
                           "https://github.com/gauthierpiarrette/highball-engine/releases/download/x87sidecar-052944f-20261225T083553Z/x87sidecar-052944f-20261225T083553Z.tar.xz")
            XCTAssertEqual(n.displayName, o.displayName.replacingOccurrences(of: String(old.suffix(3)), with: String(new.suffix(3))))
            XCTAssertEqual(n.notes?.dropFirst().map { $0 }, o.notes, "\(new)'s notes are \(old)'s under one new first note")
            XCTAssertTrue(n.notes?.first?.hasPrefix(String(new.suffix(3)) + " (") == true)
            // Everything but the id, the name, the notes and the url, sha256, size, version and note of the Wine archive,
            // the x87 helper and MoltenVK is the base's, byte for byte once encoded, the three components' kind, licence,
            // extraction and order included.
            var same = n
            same.id = o.id; same.displayName = o.displayName; same.notes = o.notes
            for key in ["wine", "x87sidecar", "moltenvk"] {
                let base = try XCTUnwrap(o.components[key]), now = try XCTUnwrap(n.components[key])
                var back = now
                back.url = base.url; back.sha256 = base.sha256; back.size = base.size
                back.version = base.version; back.note = base.note
                same.components[key] = back
            }
            XCTAssertEqual(String(decoding: try encoder.encode(same), as: UTF8.self), String(decoding: try encoder.encode(o), as: UTF8.self),
                           "\(new) differs from \(old) by more than its Wine archive, its x87 helper and its MoltenVK")
        }
        let r34 = try one("x64-crossover26.3-r34"), r35 = try one("x64-crossover26.3-r35")
        let r36 = try one("x64-crossover26.3-r36"), r37 = try one("x64-crossover26.3-r37")
        XCTAssertEqual(r36.components["wine"]?.sha256, r37.components["wine"]?.sha256, "one Wine build behind both, downloaded once")
        XCTAssertEqual(r36.components["x87sidecar"]?.sha256, r37.components["x87sidecar"]?.sha256, "one helper behind both")
        XCTAssertEqual(r36.components["moltenvk"]?.sha256, r37.components["moltenvk"]?.sha256, "one MoltenVK behind both")
        XCTAssertTrue(EngineManifest.satisfies(current: r36, wanted: try one("x64-crossover26.3-r18")), "r36 carries D3DMetal 4")
        XCTAssertFalse(EngineManifest.satisfies(current: r37, wanted: try one("x64-crossover26.3-r18")), "r37 lacks D3DMetal 4")
        // Who gets them: a pin is offered the newest revision that carries it, so a new environment (on the default
        // engine) given a recipe that pins r34 is offered r36 on macOS 27, and one that pins r35 is offered r37 on any
        // macOS. An environment already on r34 or r35 satisfies its pin and is not asked to move.
        let def = try EngineManifest.load(from: engines.deletingLastPathComponent().appending(path: "engine-manifest.json"))
        let known = all + [def]
        func pin(_ id: String) throws -> Recipe {
            try JSONDecoder().decode(Recipe.self, from: Data(#"{"id": "pin", "kind": "game", "title": "Pin", "steps": [], "engine": "\#(id)"}"#.utf8))
        }
        XCTAssertEqual(try pin(r34.id).engineToOffer(current: def, known: known, macOS: "27.0")?.id, r36.id)
        XCTAssertEqual(try pin(r35.id).engineToOffer(current: def, known: known, macOS: "27.0")?.id, r37.id)
        XCTAssertEqual(try pin(r35.id).engineToOffer(current: def, known: known, macOS: "26.0")?.id, r37.id)
        XCTAssertEqual(try pin(r35.id).engineToOffer(current: def, known: known, macOS: "14.0")?.id, r37.id)
        XCTAssertNil(try pin(r34.id).engineToOffer(current: r34, known: known, macOS: "27.0"), "an environment on r34 stays there")
        XCTAssertNil(try pin(r35.id).engineToOffer(current: r35, known: known, macOS: "27.0"), "an environment on r35 stays there")
    }

    /// Under D3DMetal and DXMT on macOS 27 Steam's browser draws in its own process: without it
    /// D3DMetal's separate GPU process dies on setDisplaySyncEnabled, and in both modes the in-game
    /// overlay stays hidden. DXVK doesn't get the flag, since it makes Steam's window flicker there
    /// (highball#743).
    func testCurrentWine11EnginesGiveSteamsBrowserInProcessGPUUnderD3DMetalAndDXMTOnly() throws {
        let all = try manifests()
        for id in ["x64-crossover26.3-r34", "x64-crossover26.3-r35", "x64-crossover26.3-r36", "x64-crossover26.3-r37"] {
            let m = try XCTUnwrap(all.first { $0.id == id }, "\(id) missing")
            for mode in Renderer.allCases {
                XCTAssertEqual(m.appDefaults(for: mode)["steamwebhelper.exe"]?["CommandLineAppend"],
                               [.d3dmetal, .dxmt].contains(mode) ? "--in-process-gpu" : nil, "\(id) \(mode.rawValue)")
            }
        }
    }

    /// Frame generation left Highball on 2026-09-27 at its author's request (itsOwen's lsfg-metal,
    /// highball#171): no engine may ship the component any more. The revisions since are their
    /// bases (r5 on the main line, r6 on the GPTK 4 line) with DXMT swapped and one file added.
    /// DXMT moved from upstream's v0.80 release to Highball's own build on 2026-09-28, because
    /// v0.80's D3DKMT adapter lookup fails on this Wine and every shared texture then died at
    /// creation (ContractVille, highball#202). The Mac driver's winemac.so is replaced on
    /// 2026-09-30 so a game gets its focus back after the player leaves it (highball#182), and
    /// wineserver and ntdll.so on 2026-10-01 so msync stops leaking wait registrations (highball#224),
    /// and the audio buffer library is added the same day so games stop dropping sound (highball#127).
    /// On 2026-10-03 ntdll.so is replaced again (wineserver comes from the same archive) so data
    /// execution prevention stays on under Rosetta, where Wine turning it off made every write to
    /// an executable page fault (highball#165).
    /// On 2026-10-06 winemac.so gains a fourth edit so retina mode stops doubling HORZRES and
    /// VERTRES (highball#261), on the default line (r22) and on the D3DMetal 4 line (r23).
    /// On 2026-10-07 MoltenVK gains the shadow-readback patch, so a 32-bit Vulkan game's GPU results
    /// reach it under MVK_SHADOW_IMPORT=1 (The Sims' thumbnails, highball#283): r24 and r25.
    /// On 2026-10-08 the audio library gains a limiter, so a game whose float mix goes over full scale
    /// is turned down instead of clipped (highball-db#349): r26 and r27.
    /// On 2026-10-18 DXMT gains Steep's sample count fallback (highball-db#465): r28 and r29.
    /// On 2026-11-14 the audio library the Wine 11 engines carry since r30 (microphones, a real time
    /// audio clock, following the Mac's output; highball#350, #444, #460): r30 and r31.
    /// Everything else is byte-identical, so it is not downloaded again, and every new archive
    /// comes from Highball's own release pages (a component URL has to be ours to stay immutable,
    /// #27/#28).
    func testNoEngineShipsFrameGenerationAndTheCurrentRevisionsAreTheirBasesPlusOurDXMTAndDriver() throws {
        let all = try manifests() + [try EngineManifest.load(from: engines.deletingLastPathComponent().appending(path: "engine-manifest.json"))]
        for m in all {
            XCTAssertNil(m.components["lsfg"], "\(m.id) still ships the lsfg component")
            for (name, c) in m.components {
                XCTAssertFalse(c.url.absoluteString.lowercased().contains("lsfg"), "\(m.id)/\(name) still points at an lsfg archive")
            }
        }
        func one(_ id: String) throws -> EngineManifest { try XCTUnwrap(all.first { $0.id == id }, "\(id) missing") }
        for (current, baseID) in [("x64-sikarugir10.0_6-r19", "x64-sikarugir10.0_6-r5"), ("x64-sikarugir10.0_6-r21", "x64-sikarugir10.0_6-r5"),
                                  ("x64-sikarugir10.0_6-r22", "x64-sikarugir10.0_6-r5"), ("x64-sikarugir10.0_6-r24", "x64-sikarugir10.0_6-r5"),
                                  ("x64-sikarugir10.0_6-r20", "x64-sikarugir10.0_6-r6"), ("x64-sikarugir10.0_6-r23", "x64-sikarugir10.0_6-r6"),
                                  ("x64-sikarugir10.0_6-r25", "x64-sikarugir10.0_6-r6"), ("x64-sikarugir10.0_6-r26", "x64-sikarugir10.0_6-r5"),
                                  ("x64-sikarugir10.0_6-r27", "x64-sikarugir10.0_6-r6"), ("x64-sikarugir10.0_6-r28", "x64-sikarugir10.0_6-r5"),
                                  ("x64-sikarugir10.0_6-r29", "x64-sikarugir10.0_6-r6"), ("x64-sikarugir10.0_6-r30", "x64-sikarugir10.0_6-r5"),
                                  ("x64-sikarugir10.0_6-r31", "x64-sikarugir10.0_6-r6")] {
            let r = try one(current), base = try one(baseID)
            XCTAssertEqual(r.minMacOS, base.minMacOS, "\(current) must keep \(baseID)'s floor")
            XCTAssertEqual(r.baseEnv?["D3DM_MTL4"], base.baseEnv?["D3DM_MTL4"], "\(current) must keep \(baseID)'s Metal 4 setting")
            XCTAssertEqual(Set(r.components.keys), Set(base.components.keys).union(["winemac", "wineserver", "ntdll-unix", "audiobuf"]),
                           "\(current) has exactly \(baseID)'s components plus the driver, the msync fix and the audio library")
            let readback: Set = ["x64-sikarugir10.0_6-r24", "x64-sikarugir10.0_6-r25", "x64-sikarugir10.0_6-r26", "x64-sikarugir10.0_6-r27",
                                 "x64-sikarugir10.0_6-r28", "x64-sikarugir10.0_6-r29", "x64-sikarugir10.0_6-r30", "x64-sikarugir10.0_6-r31"]
            for (name, component) in base.components where name != "dxmt" && !(name == "moltenvk" && readback.contains(current)) {
                XCTAssertEqual(r.components[name]?.sha256, component.sha256, "\(name) drifted from \(baseID), so its download is not reused")
            }
            let dxmt = try XCTUnwrap(r.components["dxmt"])
            XCTAssertTrue(dxmt.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/dxmt-highball-"),
                          "\(current)'s DXMT must be Highball's own build from its release page: \(dxmt.url)")
            XCTAssertNotEqual(dxmt.sha256, base.components["dxmt"]?.sha256, "\(current) must not carry \(baseID)'s v0.80 DXMT")

            // The driver file is three byte edits to the Wine archive's own winemac.so
            // (Scripts/build-winemac-focus.sh checks every byte it touches), so it is only valid
            // over that exact archive, and only if it lands after it and on that one file.
            let winemac = try XCTUnwrap(r.components["winemac"])
            XCTAssertEqual(r.components["wine"]?.sha256, "9da7ee0cbf386522f3a9906943726d9c3c125dbbd9ab120e3cde80e88d6091b2",
                           "\(current)'s driver was made for the Sikarugir 10.0_6 archive and no other")
            XCTAssertEqual(winemac.extract?.into, "engine/lib/wine/x86_64-unix/winemac.so", "the driver replaces one file, the Wine archive's own")
            XCTAssertGreaterThan(winemac.order ?? 0, r.components["wine"]?.order ?? 0, "the driver must unpack after the Wine archive it replaces a file of")
            XCTAssertTrue(winemac.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/winemac-focus-"),
                          "\(current)'s driver must come from Highball's own release page: \(winemac.url)")

            // The msync fix is byte edits to the same archive's wineserver and ntdll.so
            // (Scripts/build-wine10-msync.sh), one archive behind two single-file components. r21's
            // archive (Scripts/build-wine10-dep.sh) carries those edits plus the DEP one.
            let archive = ["x64-sikarugir10.0_6-r21", "x64-sikarugir10.0_6-r22", "x64-sikarugir10.0_6-r24", "x64-sikarugir10.0_6-r26",
                           "x64-sikarugir10.0_6-r28", "x64-sikarugir10.0_6-r30"].contains(current) ? "wine10-dep-" : "wine10-msync-"
            for (name, into) in [("wineserver", "engine/bin/wineserver"), ("ntdll-unix", "engine/lib/wine/x86_64-unix/ntdll.so")] {
                let c = try XCTUnwrap(r.components[name])
                XCTAssertEqual(c.extract?.into, into, "\(current)/\(name) replaces one file, the Wine archive's own")
                XCTAssertGreaterThan(c.order ?? 0, r.components["wine"]?.order ?? 0, "\(current)/\(name) must unpack after the Wine archive")
                XCTAssertTrue(c.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/\(archive)"),
                              "\(current)/\(name) must come from Highball's own release page: \(c.url)")
            }
            XCTAssertEqual(r.components["wineserver"]?.sha256, r.components["ntdll-unix"]?.sha256, "both files come from one archive, downloaded once")
            XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: base, to: r), "\(current) keeps the Wine archive, so environments move without the Windows setup")

            // The audio library lands where InstalledEngine.audioBufferLibrary looks for it, from
            // Highball's own release page.
            let audio = try XCTUnwrap(r.components["audiobuf"])
            XCTAssertEqual(audio.extract?.into, "frameworks/libhbaudiobuf.dylib", "\(current)'s audio library must land where Bottle.environment looks")
            XCTAssertTrue(audio.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/audiobuf-"),
                          "\(current)'s audio library must come from Highball's own release page: \(audio.url)")
        }
        XCTAssertEqual(all.last?.id, "x64-sikarugir10.0_6-r30", "r30 is the default engine")
        // r22 and r23 are r21 and r20 with only the driver changed: the retina fix rides one new
        // archive, and every other download is reused.
        for (fixed, before) in [("x64-sikarugir10.0_6-r22", "x64-sikarugir10.0_6-r21"), ("x64-sikarugir10.0_6-r23", "x64-sikarugir10.0_6-r20")] {
            let r = try one(fixed), b = try one(before)
            XCTAssertEqual(r.components["winemac"]?.version, "20261006", "\(fixed) carries the retina-fixed driver")
            XCTAssertEqual(b.components["winemac"]?.version, "20260930", "\(before) keeps the driver it shipped with")
            for (name, c) in b.components where name != "winemac" {
                XCTAssertEqual(r.components[name]?.sha256, c.sha256, "\(fixed)/\(name) must be \(before)'s, only the driver changes")
            }
            XCTAssertEqual(r.minMacOS, b.minMacOS)
        }
        // r24 and r25 are r22 and r23 with only MoltenVK changed: one 1.7 MB archive, the same for both
        // lines, and every other download reused.
        for (fixed, before) in [("x64-sikarugir10.0_6-r24", "x64-sikarugir10.0_6-r22"), ("x64-sikarugir10.0_6-r25", "x64-sikarugir10.0_6-r23")] {
            let r = try one(fixed), b = try one(before)
            XCTAssertEqual(r.components["moltenvk"]?.version, "1.4.1+shadow-import-1+shadow-readback-1", "\(fixed) carries the readback MoltenVK")
            XCTAssertEqual(b.components["moltenvk"]?.version, "1.4.1+shadow-import-1", "\(before) keeps the MoltenVK it shipped with")
            XCTAssertTrue(r.components["moltenvk"]?.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball/releases/download/engine-components/moltenvk-1.4.1-shadow-import-1-shadow-readback-1") == true,
                          "\(fixed)'s MoltenVK must come from Highball's own release page")
            XCTAssertEqual(r.components["moltenvk"]?.extract?.into, b.components["moltenvk"]?.extract?.into, "it replaces the same file")
            XCTAssertEqual(Set(r.components.keys), Set(b.components.keys))
            for (name, c) in b.components where name != "moltenvk" {
                XCTAssertEqual(r.components[name]?.sha256, c.sha256, "\(fixed)/\(name) must be \(before)'s, only MoltenVK changes")
            }
            XCTAssertEqual(r.minMacOS, b.minMacOS)
            XCTAssertEqual(r.baseEnv, b.baseEnv)
            XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: b, to: r), "\(fixed) keeps the Wine archive, so environments move without the Windows setup")
        }
        XCTAssertEqual(try one("x64-sikarugir10.0_6-r24").components["moltenvk"]?.sha256, try one("x64-sikarugir10.0_6-r25").components["moltenvk"]?.sha256,
                       "one MoltenVK archive behind both lines, downloaded once")
        // r26 and r27 are r24 and r25 with only the audio library changed: the limiter rides one 6 KB
        // archive, the same for both lines, and every other download is reused.
        for (fixed, before) in [("x64-sikarugir10.0_6-r26", "x64-sikarugir10.0_6-r24"), ("x64-sikarugir10.0_6-r27", "x64-sikarugir10.0_6-r25")] {
            let r = try one(fixed), b = try one(before)
            XCTAssertEqual(r.components["audiobuf"]?.version, "20261008", "\(fixed) carries the limiting audio library")
            XCTAssertEqual(b.components["audiobuf"]?.version, "20261001", "\(before) keeps the library it shipped with")
            XCTAssertTrue(r.components["audiobuf"]?.url.absoluteString.hasPrefix("https://github.com/gauthierpiarrette/highball-engine/releases/download/audiobuf-20261008/") == true,
                          "\(fixed)'s audio library must come from Highball's own release page")
            XCTAssertEqual(r.components["audiobuf"]?.extract?.into, b.components["audiobuf"]?.extract?.into, "it replaces the same file")
            XCTAssertEqual(Set(r.components.keys), Set(b.components.keys))
            for (name, c) in b.components where name != "audiobuf" {
                XCTAssertEqual(r.components[name]?.sha256, c.sha256, "\(fixed)/\(name) must be \(before)'s, only the audio library changes")
            }
            XCTAssertEqual(r.minMacOS, b.minMacOS)
            XCTAssertEqual(r.baseEnv, b.baseEnv)
            XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: b, to: r), "\(fixed) keeps the Wine archive, so environments move without the Windows setup")
        }
        XCTAssertEqual(try one("x64-sikarugir10.0_6-r26").components["audiobuf"]?.sha256, try one("x64-sikarugir10.0_6-r27").components["audiobuf"]?.sha256,
                       "one audio library archive behind both lines, downloaded once")
        // r28 and r29 are r26 and r27 with only DXMT changed: Highball's DXMT branch plus Steep's sample
        // count fallback (highball-db#465), one archive for both lines, every other download reused.
        for (fixed, before) in [("x64-sikarugir10.0_6-r28", "x64-sikarugir10.0_6-r26"), ("x64-sikarugir10.0_6-r29", "x64-sikarugir10.0_6-r27")] {
            let r = try one(fixed), b = try one(before)
            let dxmt = try XCTUnwrap(r.components["dxmt"])
            XCTAssertTrue(dxmt.url.absoluteString.contains("-331c552/"), "\(fixed) carries the DXMT build with Steep's fix: \(dxmt.url)")
            XCTAssertNotEqual(dxmt.sha256, b.components["dxmt"]?.sha256, "\(fixed) must not carry \(before)'s DXMT")
            XCTAssertEqual(dxmt.extract?.into, b.components["dxmt"]?.extract?.into, "it lands where the DXMT it replaces did")
            XCTAssertEqual(dxmt.extract?.subpath, b.components["dxmt"]?.extract?.subpath)
            XCTAssertEqual(Set(r.components.keys), Set(b.components.keys))
            for (name, c) in b.components where name != "dxmt" {
                XCTAssertEqual(r.components[name]?.sha256, c.sha256, "\(fixed)/\(name) must be \(before)'s, only DXMT changes")
            }
            XCTAssertEqual(r.minMacOS, b.minMacOS)
            XCTAssertEqual(r.baseEnv, b.baseEnv)
            XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: b, to: r), "\(fixed) keeps the Wine archive, so environments move without the Windows setup")
        }
        XCTAssertEqual(try one("x64-sikarugir10.0_6-r28").components["dxmt"]?.sha256, try one("x64-sikarugir10.0_6-r29").components["dxmt"]?.sha256,
                       "one DXMT archive behind both lines, downloaded once")
        // r30 and r31 are r28 and r29 with only the audio library changed, to the 8 KB archive the Wine 11
        // engines carry since r30, so a Mac with both lines downloads it once.
        let wine11Audio = try one("x64-crossover26.3-r31").components["audiobuf"]
        for (fixed, before) in [("x64-sikarugir10.0_6-r30", "x64-sikarugir10.0_6-r28"), ("x64-sikarugir10.0_6-r31", "x64-sikarugir10.0_6-r29")] {
            let r = try one(fixed), b = try one(before)
            let audio = try XCTUnwrap(r.components["audiobuf"])
            XCTAssertEqual(audio.version, "20261103", "\(fixed) carries the microphone and real time clock library")
            XCTAssertEqual(b.components["audiobuf"]?.version, "20261008", "\(before) keeps the library it shipped with")
            XCTAssertEqual(audio.sha256, wine11Audio?.sha256, "\(fixed)'s audio library is the Wine 11 engines' archive")
            XCTAssertEqual(audio.url, wine11Audio?.url)
            XCTAssertEqual(audio.extract?.into, b.components["audiobuf"]?.extract?.into, "it replaces the same file")
            XCTAssertEqual(Set(r.components.keys), Set(b.components.keys))
            for (name, c) in b.components where name != "audiobuf" {
                XCTAssertEqual(r.components[name]?.sha256, c.sha256, "\(fixed)/\(name) must be \(before)'s, only the audio library changes")
            }
            XCTAssertEqual(r.minMacOS, b.minMacOS)
            XCTAssertEqual(r.baseEnv, b.baseEnv)
            XCTAssertEqual(r.displayName, b.displayName.replacingOccurrences(of: before.suffix(3), with: fixed.suffix(3)))
            XCTAssertFalse(EngineManifest.needsPrefixRefresh(from: b, to: r), "\(fixed) keeps the Wine archive, so environments move without the Windows setup")
        }
        // The update to r21 moves r17 and r19 environments straight over, and leaves GPTK 4 ones (r18)
        // for their own line's r20, which is where the walk must send them.
        let shipped = Set(all.flatMap { $0.components.keys })
        for from in ["x64-sikarugir10.0_6-r17", "x64-sikarugir10.0_6-r19", "x64-sikarugir10.0_6-r21", "x64-sikarugir10.0_6-r22", "x64-sikarugir10.0_6-r24",
                     "x64-sikarugir10.0_6-r26", "x64-sikarugir10.0_6-r28"] {
            XCTAssertTrue(EngineStore.canMoveBottle(on: try one(from), to: try one("x64-sikarugir10.0_6-r30"), shipped: shipped), "\(from) moves to r30")
        }
        XCTAssertFalse(EngineStore.canMoveBottle(on: try one("x64-sikarugir10.0_6-r18"), to: try one("x64-sikarugir10.0_6-r30"), shipped: shipped))
        for gptk4 in ["x64-sikarugir10.0_6-r18", "x64-sikarugir10.0_6-r20", "x64-sikarugir10.0_6-r23", "x64-sikarugir10.0_6-r25", "x64-sikarugir10.0_6-r27",
                      "x64-sikarugir10.0_6-r29"] {
            XCTAssertEqual(EngineStore.successor(for: try one(gptk4), among: all, shipped: shipped, macOS: "27.0")?.id,
                           "x64-sikarugir10.0_6-r31", "\(gptk4) environments stay on the D3DMetal 4 line and get its fixes")
        }
        // r31 is numbered above r30, but a default-line environment left behind still takes r30: the walk
        // prefers the variant adding no component over the newest.
        for left in ["x64-sikarugir10.0_6-r22", "x64-sikarugir10.0_6-r24", "x64-sikarugir10.0_6-r26", "x64-sikarugir10.0_6-r28"] {
            XCTAssertEqual(EngineStore.successor(for: try one(left), among: all, shipped: shipped, macOS: "27.0")?.id,
                           "x64-sikarugir10.0_6-r30", "a default-line environment on \(left) must not move to the D3DMetal 4 line")
        }
        for rollback in ["x64-sikarugir10.0_6-r13", "x64-sikarugir10.0_6-r15", "x64-sikarugir10.0_6-r17", "x64-sikarugir10.0_6-r19", "x64-sikarugir10.0_6-r21",
                         "x64-sikarugir10.0_6-r22", "x64-sikarugir10.0_6-r23", "x64-sikarugir10.0_6-r24", "x64-sikarugir10.0_6-r25",
                         "x64-sikarugir10.0_6-r26", "x64-sikarugir10.0_6-r27", "x64-sikarugir10.0_6-r28", "x64-sikarugir10.0_6-r29"] {
            XCTAssertNotNil(all.first { $0.id == rollback }, "\(rollback) stays offered for rollback")
        }
    }
}
