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

@Suite final class HookPayloadTests {
    private static let nativeFiles = ["lsfghook.so", "liblsfgbridge.dylib", "liblssbridge.dylib"]
    private let fm = FileManager.default
    private let folder = FileManager.default.temporaryDirectory.appending(path: "lsfg-payload-\(UUID().uuidString)")
    private var source: URL { folder.appending(path: "source") }
    private var root: URL { folder.appending(path: "install") }
    private var builtin: URL { HookFiles.builtinDir(in: root) }
    private var marker: URL { root.appending(path: "hook.version") }
    private var legacyRoot: URL { folder.appending(path: "legacy") }

    init() throws {
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        for name in Self.nativeFiles + ["lsfghook.dll", "lsfghook.placeholder.dll", "dinput8.dll", "version.dll", "winmm.dll"] {
            try (Self.nativeFiles.contains(name) ? Self.universal : Data()).write(to: source.appending(path: name))
        }
    }

    deinit { try? fm.removeItem(at: folder) }

    @Test(arguments: nativeFiles, [false, true])
    func invalidNativeSourceLeavesCurrentInstallUntouched(name: String, linked: Bool) throws {
        try installCurrent()
        let file = source.appending(path: name)
        if linked {
            let target = folder.appending(path: "universal-target")
            try fm.moveItem(at: file, to: target)
            try fm.createSymbolicLink(at: file, withDestinationURL: target)
        } else {
            try Self.x86Slice.write(to: file)
        }

        try #require(try Data(contentsOf: builtin.appending(path: name)) == Self.universal)
        try #require(try Data(contentsOf: marker) == Data(String(HookFiles.version).utf8))
        try expectRefusal(requiresScaling: !linked, linkedFile: linked ? file : nil, alsoFresh: true)
    }

    @Test(arguments: [false, true])
    func thinInstalledPayloadNeedsRepair(retainsThinScaling: Bool) throws {
        try installCurrent()
        #expect(!needsUpdate())
        for name in retainsThinScaling ? ["liblssbridge.dylib"] : Self.nativeFiles {
            try Self.x86Slice.write(to: builtin.appending(path: name))
        }
        #expect(HookFiles.installedVersion(in: marker) == HookFiles.version)
        #expect(needsUpdate())
        guard retainsThinScaling else { return }
        try "\(HookFiles.version)\n".write(to: marker, atomically: true, encoding: .utf8)
        try fm.removeItem(at: source.appending(path: "liblssbridge.dylib"))
        try expectRefusal(requiresScaling: false)
    }

    @Test(arguments: [false, true], [false, true])
    func managedLegacyLibPathIsRepairedOnlyWhenStale(generatedWineSection: Bool, aliasesCurrentInstall: Bool) throws {
        try installCurrent()
        let before = generatedWineSection ? "[Bottle]\n; unrelated\n;; lsfg-metal: begin\n[Wine]\n"
            : "[Wine]\n; before the block\n;; lsfg-metal: begin\n"
        let after = "\n;; lsfg-metal: end\n; after the block\n[EnvironmentVariables]\n\"KEEP\" = \"1\"\n"
        let legacyEntry = #""LibPath" = "${CX_ROOT}/lib:\#(legacyRoot.path)""#
        let original = before + legacyEntry + after
        let managed = try makeBottle("managed", conf: original)
        if aliasesCurrentInstall {
            try fm.createSymbolicLink(at: legacyRoot, withDestinationURL: root)
            #expect(!needsUpdate(bottles: [managed]))
            try setUp(managed)
            #expect(try Data(contentsOf: managed.conf) == Data(original.utf8))
            return
        }

        let oldModule = HookFiles.builtinDir(in: legacyRoot).appending(path: "lsfghook.so")
        try fm.createDirectory(at: oldModule.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.x86Slice.write(to: oldModule)
        let customText = "[Wine]\n" + legacyEntry + "\n"
        let custom = try makeBottle("custom", conf: customText)
        let modifiedText = before + #""LibPath" = "${CX_ROOT}/lib:\#(legacyRoot.path):/custom""# + after
        let modified = try makeBottle("modified", conf: modifiedText)

        #expect(!needsUpdate(bottles: [custom, modified]))
        #expect(needsUpdate(bottles: [managed, custom, modified]))
        try String(HookFiles.version + 1).write(to: marker, atomically: true, encoding: .utf8)
        #expect(!needsUpdate(bottles: [managed]))
        try String(HookFiles.version).write(to: marker, atomically: true, encoding: .utf8)

        let expected = before + #""LibPath" = "${CX_ROOT}/lib:\#(root.path)""# + after
        for _ in 0..<2 {
            try setUp(managed)
            #expect(try Data(contentsOf: managed.conf) == Data(expected.utf8))
            #expect(!needsUpdate(bottles: [managed, custom, modified]))
        }
        #expect(throws: InstallError.self) { try setUp(custom) }
        try setUp(modified)
        #expect(try Data(contentsOf: custom.conf) == Data(customText.utf8))
        #expect(try Data(contentsOf: modified.conf) == Data(modifiedText.utf8))
        #expect(try Data(contentsOf: oldModule) == Self.x86Slice)
        #expect(HookFiles.installedVersion(in: marker) == HookFiles.version)
    }

    @Test func regularNativeSourceRepairsDestinationLinksWithoutWritingThroughThem() throws {
        try fm.createDirectory(at: builtin, withIntermediateDirectories: true)
        let missing = folder.appending(path: "missing-target")
        let existing = folder.appending(path: "existing-target")
        try Self.x86Slice.write(to: existing)
        let files = Self.nativeFiles.map { builtin.appending(path: $0) }
        for (file, target) in zip(files, [missing, existing, missing]) {
            try fm.createSymbolicLink(at: file, withDestinationURL: target)
        }

        try installCurrent()
        for file in files {
            #expect(try Data(contentsOf: file) == Self.universal)
            #expect(try fileType(file) == .typeRegular)
        }
        #expect(!fm.fileExists(atPath: missing.path))
        #expect(try Data(contentsOf: existing) == Self.x86Slice)
        #expect(!needsUpdate())
    }

    @Test func packagedInstallRequiresScalingButDevInstallCanOmitIt() throws {
        try fm.removeItem(at: source.appending(path: "liblssbridge.dylib"))
        #expect(throws: InstallError.self) {
            try HookInstaller.installBuiltin(from: source, in: root, requiresScaling: true)
        }
        #expect(!fm.fileExists(atPath: builtin.path))

        try HookInstaller.installBuiltin(from: source, in: root, requiresScaling: false)
        #expect(!fm.fileExists(atPath: builtin.appending(path: "liblssbridge.dylib").path))
        #expect(throws: InstallError.self) { try HookFiles.recordInstall(in: root, requiresScaling: true) }
        #expect(HookFiles.installedVersion(in: marker) == nil)
        try HookFiles.recordInstall(in: root, requiresScaling: false)
        #expect(!needsUpdate(requiresScaling: false))
        #expect(needsUpdate())
    }

    @Test func newerMarkerIsNotDowngradedByRefreshOrInstall() throws {
        try fm.createDirectory(at: builtin, withIntermediateDirectories: true)
        try Self.x86Slice.write(to: builtin.appending(path: "lsfghook.so"))
        let newer = HookFiles.version + 1
        try String(newer).write(to: marker, atomically: true, encoding: .utf8)
        #expect(!needsUpdate() && HookFiles.installedVersion(in: marker) == newer)
        try expectRefusal()
    }

    private func installCurrent() throws {
        try HookInstaller.installBuiltin(from: source, in: root, requiresScaling: true)
        try HookFiles.recordInstall(in: root, requiresScaling: true)
        try #require(try Data(contentsOf: builtin.appending(path: "lsfghook.dll")).isEmpty)
    }

    private func needsUpdate(requiresScaling: Bool = true, bottles: Set<Bottle> = []) -> Bool {
        HookFiles.needsUpdate(in: root, requiresScaling: requiresScaling, installedBottles: bottles, legacyRoot: legacyRoot)
    }

    private func fileType(_ file: URL) throws -> FileAttributeType? {
        try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
    }

    private func expectRefusal(requiresScaling: Bool = true, linkedFile: URL? = nil, alsoFresh: Bool = false) throws {
        let names = try fm.contentsOfDirectory(atPath: builtin.path).sorted()
        let files = names.map { builtin.appending(path: $0) } + [marker]
        let before = try files.map { try Data(contentsOf: $0) }
        try #require(files.allSatisfy { try fileType($0) == .typeRegular })
        // Make a partial copy visible even when the source's other files still match the install.
        try Data([1]).write(to: source.appending(path: "lsfghook.dll"))
        let freshRoot = folder.appending(path: "fresh-install")
        for destination in alsoFresh ? [root, freshRoot] : [root] {
            #expect {
                try HookInstaller.installBuiltin(from: source, in: destination, requiresScaling: requiresScaling)
            } throws: { error in
                guard let linkedFile else { return error is InstallError }
                guard case let .linkedHookSource(file) = error as? InstallError else { return false }
                return file.path == linkedFile.path
            }
        }
        if alsoFresh { #expect(!fm.fileExists(atPath: freshRoot.path)) }
        #expect(try fm.contentsOfDirectory(atPath: builtin.path).sorted() == names)
        #expect(try files.map { try Data(contentsOf: $0) } == before)
        #expect(try files.allSatisfy { try fileType($0) == .typeRegular })
    }

    private func makeBottle(_ name: String, conf: String) throws -> Bottle {
        let bottle = Bottle(url: folder.appending(path: name))
        try fm.createDirectory(at: bottle.system32, withIntermediateDirectories: true)
        try conf.write(to: bottle.conf, atomically: true, encoding: .utf8)
        return bottle
    }

    private func setUp(_ bottle: Bottle) throws {
        try HookInstaller.setUpBottle(bottle, source: source, root: root, legacyRoot: legacyRoot)
    }

    // Thin Mach-O dylib headers with LC_ID_DYLIB, then a fat header with two aligned slices. Never loaded or linked.
    private static let x86Slice = thin(cpu: 0x0100_0007, subtype: 3)
    private static let armSlice = thin(cpu: 0x0100_000c, subtype: 0)
    private static let fatHeader: [UInt32] = [0xcafe_babe, 2,
                                              0x0100_0007, 3, 0x1000, UInt32(x86Slice.count), 12,
                                              0x0100_000c, 0, 0x4000, UInt32(armSlice.count), 14]
    private static let universal = Data(fatHeader.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) })
        + Data(count: 0x1000 - fatHeader.count * 4) + x86Slice
        + Data(count: 0x4000 - 0x1000 - x86Slice.count) + armSlice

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
