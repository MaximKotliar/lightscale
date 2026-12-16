import Foundation
import Testing
@testable import LSFGMetalApp

@Test func bottleConfBlockRemovalRestoresFileExactly() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "lsfg-conf-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "cxbottle.conf")
    let original = "[Bottle]\n\"Template\" = \"win10_64\"\n\n[EnvironmentVariables]\n\"WINEMSYNC\" = \"1\"\n"
    try original.write(to: url, atomically: true, encoding: .utf8)

    let conf = BottleConf(url: url)
    try conf.setBlock("lsfg-metal", section: "Wine", lines: ["\"LibPath\" = \"x\""])   // new section
    try conf.setBlock("other", section: "EnvironmentVariables", lines: ["\"A\" = \"1\""]) // existing section
    #expect(conf.blockLines("other") == ["\"A\" = \"1\""])
    try conf.removeBlock("lsfg-metal")
    try conf.removeBlock("other")
    #expect(try String(contentsOf: url, encoding: .utf8) == original)
}

@Test func profilesEncodeTheKeysTheHookReads() throws {
    var file = ProfileFile()
    file.games["witcher3.exe"] = GameProfile(enabled: false, multiplier: 4, performance: false, flowScale: 0.5, bufferMs: 12)
    let json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(file)) as? [String: Any]
    let game = (json?["games"] as? [String: Any])?["witcher3.exe"] as? [String: Any]
    #expect(game?["enabled"] as? Bool == false)
    #expect(game?["performance"] as? Bool == false)
    #expect(game?["flowScale"] as? Double == 0.5)
    #expect(game?["bufferMs"] as? Double == 12)
    #expect(game?["multiplier"] as? Int == 4)
    #expect(json?["default"] != nil)
}

@Test func profileLevelMapsToEnabledAndMultiplier() {
    var p = GameProfile()
    #expect(p.level == 1)
    p.level = 2
    #expect(p.enabled && p.multiplier == 4)
    p.level = 0
    #expect(!p.enabled && p.level == 0)
    p.level = 1
    #expect(p.enabled && p.multiplier == 2)
}

@Test func olderProfileFilesStillLoad() throws {
    // Written before `multiplier` and `custom` existed.
    let json = #"{"default":{"enabled":true,"performance":true,"flowScale":1,"bufferMs":8},"games":{"a.exe":{"enabled":false}}}"#
    let file = try JSONDecoder().decode(ProfileFile.self, from: Data(json.utf8))
    #expect(file.default.multiplier == 2)
    #expect(file.games["a.exe"]?.enabled == false)
    #expect(file.games["a.exe"]?.bufferMs == 8)
    #expect(file.custom.isEmpty)
}

/// Full install and uninstall through the app's code, against the throwaway test bottle
/// (LSFG_TEST_BOTTLE). Skipped when it isn't set up.
@Test func installAndUninstallRoundTrip() async throws {
    guard let path = ProcessInfo.processInfo.environment["LSFG_TEST_BOTTLE"],
          let crossOver = CrossOverInstall.find(), HookFiles.source != nil else { return }
    let bottle = Bottle(url: URL(fileURLWithPath: path))
    let gameDir = bottle.url.appending(path: "drive_c/game")
    let exe = gameDir.appending(path: "vertest.exe")
    guard FileManager.default.fileExists(atPath: exe.path) else { return }
    let confBefore = try String(contentsOf: bottle.conf, encoding: .utf8)

    var game = GameScanner.game(exe: exe, bottle: bottle)
    #expect(game.status == .blocked(GameScanner.noProxyReason)) // vertest only imports kernel32
    game.status = .ready(.version)                                            // force the path for the test
    try await HookInstaller.install(game, crossOver: crossOver)
    #expect(HookFiles.isOurProxy(gameDir.appending(path: "version.dll")))
    #expect(HookInstaller.bottleIsSetUp(bottle))
    #expect(GameScanner.status(exe: exe) == .installed(.version))

    game.status = .installed(.version)
    try await HookInstaller.uninstall(game, crossOver: crossOver, lastInBottle: true)
    #expect(!FileManager.default.fileExists(atPath: gameDir.appending(path: "version.dll").path))
    #expect(!HookInstaller.bottleIsSetUp(bottle))
    #expect(try String(contentsOf: bottle.conf, encoding: .utf8) == confBefore)
}

@Test func profilesApplyToEverySiblingExe() throws {
    // TLOU Part II: the scan lists tlou-ii-l.exe, but the launcher runs tlou-ii.exe.
    let folder = FileManager.default.temporaryDirectory.appending(path: "lsfg-siblings-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for name in ["tlou-ii-l.exe", "TLOU-II.exe", "launcher.exe", "readme.txt"] {
        try Data().write(to: folder.appending(path: name))
    }
    let game = Game(name: "TLOU", bottle: Bottle(url: folder), exe: folder.appending(path: "tlou-ii-l.exe"), status: .blocked("test"))
    #expect(ProfileFile.keys(for: game) == ["tlou-ii-l.exe", "launcher.exe", "tlou-ii.exe"])

    var file = ProfileFile()
    file.setProfile(GameProfile(enabled: false), for: game)
    #expect(file.games["tlou-ii.exe"]?.enabled == false)
    #expect(file.games["tlou-ii-l.exe"]?.enabled == false)
    #expect(file.profile(for: game).enabled == false)

    // A profile saved only under the sibling's name (older app versions) is still found.
    var older = ProfileFile()
    older.games["tlou-ii.exe"] = GameProfile(multiplier: 4)
    #expect(older.profile(for: game).multiplier == 4)

    file.setProfile(nil, for: game)
    #expect(file.games.isEmpty)
}

@Test func gameFolderProfileRoundTrip() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "lsfg-folder-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let game = Game(name: "Test", bottle: Bottle(url: folder), exe: folder.appending(path: "game.exe"), status: .blocked("test"))
    #expect(GameFolderProfile.load(for: game) == nil)
    try GameFolderProfile.save(GameProfile(enabled: false, multiplier: 4), for: game)
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: ".lsfg/profile.json").path))
    let loaded = GameFolderProfile.load(for: game)
    #expect(loaded?.enabled == false && loaded?.multiplier == 4)
    // The hook reads these keys (gameMode and cursorFix are the app's own).
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: GameFolderProfile.url(for: game))) as? [String: Any]
    #expect(Set(json?.keys.map { $0 } ?? []) == ["enabled", "multiplier", "performance", "flowScale", "bufferMs", "upscaler", "nssQuality",
                                                  "scaler", "scalerSharpness", "scalerPerformance", "hud", "hudScale", "fpsCap",
                                                  "gameMode", "cursorFix"])
    GameFolderProfile.remove(for: game)
    #expect(!FileManager.default.fileExists(atPath: folder.appending(path: ".lsfg").path))
}

@Test func liveStatsCountOnlyTheGamesOwnFrames() throws {
    let line: Substring = "[10521.739 pid 74884] per second: drawable.present=45 mtl4queue.signalDrawable=9 layer.nextDrawable=9 generated=27 link.updates=120 | on screen 37 fps, interval 27.8 ms ±9.2, max 58.3, dropped 0"
    let sample = try #require(LiveStats.parse(line))
    #expect(sample.realFPS == 9)
    #expect(sample.shownFPS == 37)
    #expect(sample.generated == 27)
}

@Test func detectsUpscalerLibraries() throws {
    #expect(UpscalerTech.matching(fileName: "nvngx_dlss.dll") == .dlss)
    #expect(UpscalerTech.matching(fileName: "sl.dlss.dll") == .dlss)
    #expect(UpscalerTech.matching(fileName: "amd_fidelityfx_dx12.dll") == .fsr)
    #expect(UpscalerTech.matching(fileName: "ffx_fsr2_api_dx12_x64.dll") == .fsr)
    #expect(UpscalerTech.matching(fileName: "libxess.dll") == .xess)
    #expect(UpscalerTech.matching(fileName: "nvngx_dlss.txt") == nil)
    #expect(UpscalerTech.matching(fileName: "sl.interposer.dll") == nil)
    // deep, like an Unreal plugin
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "lsfg-up-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: folder) }
    let deep = folder.appending(path: "Game/Plugins/DLSS/Binaries/ThirdParty/Win64")
    try fm.createDirectory(at: deep, withIntermediateDirectories: true)
    try Data().write(to: deep.appending(path: "nvngx_dlss.dll"))
    try Data().write(to: folder.appending(path: "amd_fidelityfx_dx12.dll"))
    #expect(GameScanner.upscalers(in: folder) == [.dlss, .fsr])
}

@Test func readsBottleDLSSSetting() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: "lsfg-bottle-\(UUID().uuidString)")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let bottle = Bottle(url: folder)
    try Data("[EnvironmentVariables]\n;\"D3DM_ENABLE_METALFX\"=\"1\"\n".utf8).write(to: bottle.conf)
    #expect(!bottle.dlssEnabled)
    try Data("[EnvironmentVariables]\n\"D3DM_ENABLE_METALFX\" = \"1\"\n".utf8).write(to: bottle.conf)
    #expect(bottle.dlssEnabled)
}

@Test func installedHookVersionReadsNumbersAndOlderHashes() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "lsfg-hook-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "hook.version")
    #expect(HookFiles.installedVersion(in: file) == nil)                 // never installed
    try Data("3\n".utf8).write(to: file)
    #expect(HookFiles.installedVersion(in: file) == 3)
    try Data("d25f7885bdfa03f2".utf8).write(to: file)                   // 0.18's hook
    #expect(HookFiles.installedVersion(in: file) == 1)
    try Data("ceb1c109fe3f1e2c".utf8).write(to: file)                   // 0.16's: older than version 1
    #expect(HookFiles.installedVersion(in: file) == nil)
}

@Suite struct HookPayloadTests {
    @Test(arguments: ["lsfghook.so", "liblsfgbridge.dylib", "liblssbridge.dylib"])
    func thinSelectedSourceLeavesCurrentInstallUntouched(file: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)

        // A name-only check would accept this source and start replacing shared files.
        try Self.x86Slice.write(to: f.source.appending(path: file))
        try Data([1]).write(to: f.source.appending(path: "lsfghook.dll"))
        #expect(throws: InstallError.self) {
            try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        }
        #expect(try Data(contentsOf: f.builtin.appending(path: "lsfghook.dll")).isEmpty)
        #expect(try Data(contentsOf: f.builtin.appending(path: file)) == Self.universal)
        #expect(HookFiles.installedVersion(in: f.marker) == HookFiles.version)
    }

    @Test func oldShellOverwriteInvalidatesAnEqualMarker() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)
        #expect(!HookFiles.needsUpdate(in: f.root, requiresScaling: true))

        // Old hook/install.sh copied these files into the same directory, leaving hook.version alone.
        for file in ["lsfghook.so", "liblsfgbridge.dylib", "liblssbridge.dylib"] {
            try Self.x86Slice.write(to: f.builtin.appending(path: file))
        }
        #expect(HookFiles.installedVersion(in: f.marker) == HookFiles.version)
        #expect(HookFiles.needsUpdate(in: f.root, requiresScaling: true))
    }

    @Test(arguments: [false, true])
    func equalMarkerRepairsOnlyTheManagedLegacyLibPath(generatedWineSection: Bool) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        let legacyBuiltin = HookFiles.builtinDir(in: f.legacyRoot)
        try FileManager.default.createDirectory(at: legacyBuiltin, withIntermediateDirectories: true)
        let oldModule = legacyBuiltin.appending(path: "lsfghook.so")
        try Self.x86Slice.write(to: oldModule)
        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)

        let legacyEntry = #""LibPath" = "${CX_ROOT}/lib:\#(f.legacyRoot.path)""#
        let currentEntry = #""LibPath" = "${CX_ROOT}/lib:\#(f.root.path)""#
        let before = generatedWineSection ? "[Bottle]\n; unrelated\n;; lsfg-metal: begin\n[Wine]\n"
            : "[Wine]\n; before the block\n;; lsfg-metal: begin\n"
        let after = "\n;; lsfg-metal: end\n; after the block\n[EnvironmentVariables]\n\"KEEP\" = \"1\"\n"
        let managed = try f.makeBottle(named: "managed", conf: before + legacyEntry + after)
        let customText = "[Wine]\n" + legacyEntry + "\n"
        let custom = try f.makeBottle(named: "custom", conf: customText)
        let modifiedEntry = #""LibPath" = "${CX_ROOT}/lib:\#(f.legacyRoot.path):/custom""#
        let modifiedBlock = before + modifiedEntry + after
        let modified = try f.makeBottle(named: "modified", conf: modifiedBlock)

        func needsUpdate(_ bottles: Set<Bottle>) -> Bool {
            HookFiles.needsUpdate(in: f.root, requiresScaling: true, installedBottles: bottles, legacyRoot: f.legacyRoot)
        }
        #expect(!needsUpdate([custom, modified]))
        #expect(needsUpdate([managed, custom, modified]))
        try String(HookFiles.version + 1).write(to: f.marker, atomically: true, encoding: .utf8)
        #expect(!needsUpdate([managed]))
        try String(HookFiles.version).write(to: f.marker, atomically: true, encoding: .utf8)

        let expected = before + currentEntry + after
        for _ in 0..<2 {
            try HookInstaller.setUpBottle(managed, source: f.source, root: f.root, legacyRoot: f.legacyRoot)
            #expect(try String(contentsOf: managed.conf, encoding: .utf8) == expected)
            #expect(!needsUpdate([managed, custom, modified]))
        }
        #expect(throws: InstallError.self) {
            try HookInstaller.setUpBottle(custom, source: f.source, root: f.root, legacyRoot: f.legacyRoot)
        }
        try HookInstaller.setUpBottle(modified, source: f.source, root: f.root, legacyRoot: f.legacyRoot)
        #expect(try String(contentsOf: custom.conf, encoding: .utf8) == customText)
        #expect(try String(contentsOf: modified.conf, encoding: .utf8) == modifiedBlock)
        #expect(try Data(contentsOf: oldModule) == Self.x86Slice)
        #expect(HookFiles.installedVersion(in: f.marker) == HookFiles.version)
    }

    @Test func workingLegacySymlinkDoesNotNeedLibPathRepair() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)
        try FileManager.default.createSymbolicLink(at: f.legacyRoot, withDestinationURL: f.root)
        let entry = #""LibPath" = "${CX_ROOT}/lib:\#(f.legacyRoot.path)""#
        let text = "[Wine]\n;; lsfg-metal: begin\n" + entry + "\n;; lsfg-metal: end\n"
        let bottle = try f.makeBottle(named: "managed", conf: text)

        #expect(!HookFiles.needsUpdate(in: f.root, requiresScaling: true, installedBottles: [bottle], legacyRoot: f.legacyRoot))
        try HookInstaller.setUpBottle(bottle, source: f.source, root: f.root, legacyRoot: f.legacyRoot)
        #expect(try String(contentsOf: bottle.conf, encoding: .utf8) == text)
    }

    @Test(arguments: ["lsfghook.so", "liblsfgbridge.dylib", "liblssbridge.dylib"])
    func linkedNativeSourceLeavesSharedFilesAndMarkerUntouched(file: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)
        let sourceFile = f.source.appending(path: file)
        let target = f.folder.appending(path: "universal-target")
        let fm = FileManager.default
        try fm.moveItem(at: sourceFile, to: target)
        try fm.createSymbolicLink(at: sourceFile, withDestinationURL: target)
        try Data([1]).write(to: f.source.appending(path: "lsfghook.dll"))
        let installed = ["lsfghook.dll", "lsfghook.so", "liblsfgbridge.dylib", "liblssbridge.dylib"].map {
            f.builtin.appending(path: $0)
        } + [f.marker]
        let before = try installed.map { try Data(contentsOf: $0) }

        do {
            try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: false)
            Issue.record("Expected the linked native source to be rejected")
        } catch InstallError.linkedHookSource(let linkedFile) {
            #expect(linkedFile.path == sourceFile.path)
        }
        #expect(try installed.map { try Data(contentsOf: $0) } == before)
        for installedFile in installed.dropLast() {
            #expect(try fm.attributesOfItem(atPath: installedFile.path)[.type] as? FileAttributeType == .typeRegular)
        }
        let freshRoot = f.folder.appending(path: "fresh-install")
        #expect(throws: InstallError.self) {
            try HookInstaller.installBuiltin(from: f.source, in: freshRoot, requiresScaling: false)
        }
        #expect(!fm.fileExists(atPath: freshRoot.path))
    }

    @Test func regularNativeSourceRepairsDestinationLinksWithoutWritingThroughThem() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        let fm = FileManager.default
        try fm.createDirectory(at: f.builtin, withIntermediateDirectories: true)
        let missing = f.folder.appending(path: "missing-target")
        let existing = f.folder.appending(path: "existing-target")
        try Self.x86Slice.write(to: existing)
        let module = f.builtin.appending(path: "lsfghook.so")
        let bridge = f.builtin.appending(path: "liblsfgbridge.dylib")
        let scaling = f.builtin.appending(path: "liblssbridge.dylib")
        try fm.createSymbolicLink(at: module, withDestinationURL: missing)
        try fm.createSymbolicLink(at: bridge, withDestinationURL: existing)
        try fm.createSymbolicLink(at: scaling, withDestinationURL: missing)

        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)
        for file in [module, bridge, scaling] {
            #expect(try Data(contentsOf: file) == Self.universal)
            #expect(try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular)
        }
        #expect(!fm.fileExists(atPath: missing.path))
        #expect(try Data(contentsOf: existing) == Self.x86Slice)
        #expect(!HookFiles.needsUpdate(in: f.root, requiresScaling: true))
    }

    @Test func packagedInstallRequiresScalingButDevInstallCanOmitIt() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource(scaling: false)
        #expect(throws: InstallError.self) {
            try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        }
        #expect(!FileManager.default.fileExists(atPath: f.builtin.path))

        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: false)
        #expect(!FileManager.default.fileExists(atPath: f.builtin.appending(path: "liblssbridge.dylib").path))
        #expect(throws: InstallError.self) { try HookFiles.recordInstall(in: f.root, requiresScaling: true) }
        #expect(HookFiles.installedVersion(in: f.marker) == nil)
        try HookFiles.recordInstall(in: f.root, requiresScaling: false)
        #expect(!HookFiles.needsUpdate(in: f.root, requiresScaling: false))
        #expect(HookFiles.needsUpdate(in: f.root, requiresScaling: true))
    }

    @Test func devPayloadWithoutScalingCannotReplaceAnInstallWithThinScaling() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        try HookFiles.recordInstall(in: f.root, requiresScaling: true)
        let bridge = "liblssbridge.dylib"
        try Self.x86Slice.write(to: f.builtin.appending(path: bridge))
        try "\(HookFiles.version)\n".write(to: f.marker, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: f.source.appending(path: bridge))
        try Data([1]).write(to: f.source.appending(path: "lsfghook.dll"))

        let installed = ["lsfghook.dll", "lsfghook.so", "liblsfgbridge.dylib", bridge].map { f.builtin.appending(path: $0) }
            + [f.marker]
        let before = try installed.map { try Data(contentsOf: $0) }
        #expect(throws: InstallError.self) {
            try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: false)
        }
        #expect(try installed.map { try Data(contentsOf: $0) } == before)
    }

    @Test func newerMarkerIsNotDowngradedByRefreshOrInstall() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.makeSource()
        try FileManager.default.createDirectory(at: f.builtin, withIntermediateDirectories: true)
        let installedModule = f.builtin.appending(path: "lsfghook.so")
        try Self.x86Slice.write(to: installedModule)
        let newer = HookFiles.version + 1
        try String(newer).write(to: f.marker, atomically: true, encoding: .utf8)

        #expect(!HookFiles.needsUpdate(in: f.root, requiresScaling: true))
        #expect(throws: InstallError.self) {
            try HookInstaller.installBuiltin(from: f.source, in: f.root, requiresScaling: true)
        }
        #expect(try Data(contentsOf: installedModule) == Self.x86Slice)
        #expect(HookFiles.installedVersion(in: f.marker) == newer)
    }

    private struct Fixture {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lsfg-payload-\(UUID().uuidString)")
        var source: URL { folder.appending(path: "source") }
        var root: URL { folder.appending(path: "install") }
        var legacyRoot: URL { folder.appending(path: "legacy") }
        var builtin: URL { root.appending(path: "wine/x86_64-windows") }
        var marker: URL { root.appending(path: "hook.version") }

        init() throws { try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true) }
        func cleanUp() { try? FileManager.default.removeItem(at: folder) }

        func makeBottle(named name: String, conf: String) throws -> Bottle {
            let bottle = Bottle(url: folder.appending(path: name))
            try FileManager.default.createDirectory(at: bottle.system32, withIntermediateDirectories: true)
            try conf.write(to: bottle.conf, atomically: true, encoding: .utf8)
            return bottle
        }

        func makeSource(scaling: Bool = true) throws {
            for file in ["lsfghook.dll", "lsfghook.placeholder.dll", "dinput8.dll", "version.dll", "winmm.dll"] {
                try Data().write(to: source.appending(path: file))
            }
            for file in ["lsfghook.so", "liblsfgbridge.dylib"] + (scaling ? ["liblssbridge.dylib"] : []) {
                try HookPayloadTests.universal.write(to: source.appending(path: file))
            }
        }
    }

    // Thin Mach-O dylib headers with LC_ID_DYLIB, then a fat header with two aligned slices. Never loaded or linked.
    private static let x86Slice = thin(cpu: 0x0100_0007, subtype: 3)
    private static let universal: Data = {
        let armSlice = thin(cpu: 0x0100_000c, subtype: 0)
        let x86Offset = 1 << 12, armOffset = 1 << 14
        let header: [UInt32] = [0xcafe_babe, 2,
                               0x0100_0007, 3, UInt32(x86Offset), UInt32(x86Slice.count), 12,
                               0x0100_000c, 0, UInt32(armOffset), UInt32(armSlice.count), 14]
        var bytes = Data(count: armOffset + armSlice.count)
        bytes.replaceSubrange(0..<(header.count * 4), with: header.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) })
        bytes.replaceSubrange(x86Offset..<(x86Offset + x86Slice.count), with: x86Slice)
        bytes.replaceSubrange(armOffset..<(armOffset + armSlice.count), with: armSlice)
        return bytes
    }()

    private static func thin(cpu: UInt32, subtype: UInt32) -> Data {
        let header: [UInt32] = [0xfeed_facf, cpu, subtype, 6, 1, 40, 0, 0, 0xd, 40, 24, 0, 0, 0]
        return Data(header.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) } + Array("fixture.dylib".utf8) + [0, 0, 0])
    }
}

@Test func gamesReachedTwiceAreListedOnce() throws {
    // Crash in 0.21: the same game through two paths gave two games with one id.
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "lsfg-dupes-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let folder = root.appending(path: "Game")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data().write(to: folder.appending(path: "game.exe"))
    try fm.createSymbolicLink(at: root.appending(path: "Link"), withDestinationURL: folder)
    let bottle = Bottle(url: root)
    let games = [folder.appending(path: "game.exe"), root.appending(path: "Link/game.exe"),
                 root.appending(path: "GAME/game.exe"), folder.appending(path: "game.exe")]
        .map { Game(name: "Game", bottle: bottle, exe: $0, status: .blocked("test")) }
    #expect(GameScanner.unique(games).count == 1)
}
